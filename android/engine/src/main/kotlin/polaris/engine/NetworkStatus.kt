package polaris.engine

import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import java.time.Clock
import java.time.Duration
import java.time.Instant

/**
 * TfL's view of the whole network right now: every line's status, and every
 * station that's closed or skipped. It's checked against every source's routes,
 * because the planner that knew about a closure routes round it and says nothing,
 * while the ones that didn't know put you straight through it.
 * Ported from Polaris/Providers/TfLStatus.swift.
 */
data class NetworkStatus(val lines: List<Line>, val stops: List<Stop>) {
    data class Period(val from: Instant, val to: Instant) {
        operator fun contains(date: Instant): Boolean = date >= from && date <= to
    }

    data class Line(
        val name: String,
        val key: String,
        /** TfL's severity: 10 is good service, lower is worse. */
        val severity: Int,
        val summary: String,
        val reason: String,
        val isNationalRail: Boolean,
        val periods: List<Period>,
    )

    data class Stop(
        val name: String,
        val key: String,
        val mode: LegMode,
        /** The whole station is shut, rather than part of it or one line through it. */
        val isClosure: Boolean,
        val description: String,
        val period: Period?,
        /** The line the notice is about when it opens with one ("WINDRUSH LINE: …"). */
        val line: String?,
    )

    /** What TfL says about each ride in a journey. */
    fun notices(journey: Journey): List<ServiceNotice> = journey.legs.filter { it.mode.isTransit }.flatMap(::notices)

    fun notices(leg: Leg): List<ServiceNotice> {
        val mode = leg.mode.refined(leg.line, null)
        if (mode !in setOf(LegMode.tube, LegMode.dlr, LegMode.elizabeth, LegMode.overground, LegMode.tram, LegMode.rail)) return emptyList()
        val lineKey = leg.line?.let(Journey::normalise)
        val label = leg.line ?: mode.label
        val ends = listOf(leg.fromName, leg.toName).map(::stationKey)
        val calls = ends + leg.intermediateStops.map(::stationKey)
        // In the order the ride makes them, to tell where it meets a stretch.
        val route = listOf(leg.fromName) + leg.intermediateStops + listOf(leg.toName)

        val found = mutableListOf<ServiceNotice>()
        // Stations, grouped by notice: one closure is listed against every station it covers.
        val relevant = stops.filter { stop ->
            stop.mode == mode && (stop.period?.contains(leg.departure) ?: true) &&
                (stop.line == null || lineKey == null || stop.line == lineKey)
        }
        for ((description, group) in relevant.groupBy { it.description }.toSortedMap()) {
            val keys = group.map { it.key }.toSet()
            val lower = description.lowercase()
            if ("no service" in lower || "suspended" in lower) {
                // A stretch of line: riding within it (two of its stations) won't work; touching
                // one end of it may well, since the end station is usually still served. A station
                // inside it, not one of the ends the notice names, has no trains on the line at all.
                val touched = calls.toSet().intersect(keys)
                if (touched.isEmpty()) continue
                val named = stretches(description).flatMap { it.from + it.to }
                val inside = named.isNotEmpty() && ends.any { end -> end in keys && named.none { isCalled(it, setOf(end)) } }
                val clause = clauses(description).firstOrNull { it.sections.isNotEmpty() }
                found += ServiceNotice(
                    "Part closure on the $label", description,
                    if (touched.size >= 2 || inside) ServiceNotice.Severity.closed else ServiceNotice.Severity.delays, ProviderID.tfl, leg.id,
                    section = clause?.let { placement(route, it).named }, isClosure = true,
                )
            } else {
                val stop = group.firstOrNull { it.key in ends } ?: continue
                // One station. Trains not calling one way only still call the other way.
                val oneWay = listOf("westbound", "eastbound", "northbound", "southbound").any { it in lower }
                found += ServiceNotice(
                    if (stop.isClosure) "${stop.name} station closed" else "${stop.name} part closed ($label)",
                    description,
                    if (stop.isClosure || !oneWay) ServiceNotice.Severity.closed else ServiceNotice.Severity.delays, ProviderID.tfl, leg.id,
                    isClosure = true,
                )
            }
        }

        // The line's own status: one, the worst that holds on this ride. TfL gives a line several at
        // once when its parts differ ("Severe delays between … MINOR DELAYS on the rest of the line"),
        // each carrying the whole message, so each is checked against the part of the line it names.
        if (lineKey != null) {
            val statuses = lines.filter { it.key == lineKey && (it.periods.isEmpty() || it.periods.any { p -> leg.departure in p }) }
            // The first of the worst, as Swift's `max` keeps.
            var worst: ServiceNotice? = null
            for (line in statuses) {
                val notice = lineNotice(line, statuses, leg, label, mode, calls, route) ?: continue
                if (worst == null || notice.severity > worst.severity) worst = notice
            }
            if (worst != null) found += worst
        }
        val seen = mutableSetOf<String>()
        return found.filter { seen.add(it.title + it.detail) }
    }

    /** What one of a line's statuses says about a ride, or null when it doesn't hold there. */
    private fun lineNotice(
        line: Line, statuses: List<Line>, leg: Leg, label: String, mode: LegMode, calls: List<String>, route: List<String>,
    ): ServiceNotice? {
        var severity = severity(line.severity) ?: return null
        val partClosure = line.severity in setOf(3, 5, 11)
        // A part closure TfL lists at its stations is told by them above, on the rides that touch it.
        if (partClosure && stationsTell(line, mode, leg.departure)) return null
        val clauses = clauses(line.reason)
        var section: String? = null
        val clause = clause(line, clauses)
        if (clause != null) {
            if (clause.isRest) {
                // Everywhere the line's other statuses don't name.
                val named = statuses.mapNotNull { clause(it, clauses) }.filter { it.sections.isNotEmpty() }
                if (named.any { placement(route, it).placement != Placement.none }) return null
            } else if (clause.sections.isNotEmpty()) {
                val (placement, named) = placement(route, clause)
                if (placement == Placement.none) {
                    // Calling at none of what it names, the ride may be elsewhere or wholly inside:
                    // without the line's station order the two look alike. So it is told, naming
                    // the stretch; the worst status still goes first. Never milder, never left off.
                    section = clause.sections.joinToString(" and ") { it.text }
                } else {
                    section = named
                }
            }
        }
        if (partClosure) {
            // No station listed it: TfL names the stretch only in words. Riding from one of its ends to
            // the other goes through it; anything else is only worth knowing, but shown as a closure.
            if (ridesThrough(line.reason, calls)) {
                return ServiceNotice(
                    "Part closure on the $label", line.reason, ServiceNotice.Severity.closed, ProviderID.tfl, leg.id,
                    section = section, isClosure = true,
                )
            }
            severity = ServiceNotice.Severity.minor
        }
        val name = if (line.isNationalRail) line.name else "the ${line.name}"
        val summary = line.summary.take(1).uppercase() + line.summary.drop(1).lowercase()
        return ServiceNotice(
            if (severity == ServiceNotice.Severity.closed) "${line.name}: ${summary.lowercase()}" else "$summary on $name",
            line.reason, severity, ProviderID.tfl, leg.id,
            section = section, isClosure = if (partClosure || severity == ServiceNotice.Severity.closed) true else null,
        )
    }

    /** TfL's station notices list this line's stretch with no service, so they tell it. */
    private fun stationsTell(line: Line, mode: LegMode, date: Instant): Boolean {
        val listed = stops.filter { stop ->
            val lower = stop.description.lowercase()
            stop.mode == mode && stop.line == line.key && (stop.period?.contains(date) ?: true) &&
                ("no service" in lower || "suspended" in lower)
        }
        if (listed.isEmpty()) return false
        val told = listed.flatMap { stretches(it.description) }.map { (it.from + it.to).toSet() }.toSet()
        return stretches(line.reason).all { (it.from + it.to).toSet() in told }
    }

    /** The closure that stops this ride running, if TfL reports one. */
    fun closure(leg: Leg): ServiceNotice? = notices(leg).firstOrNull { it.severity == ServiceNotice.Severity.closed }

    /** A stretch with no service, each end with its alternatives, lower case as written. */
    data class Stretch(val from: List<String>, val to: List<String>)

    /** One part of TfL's message: a status in its words and where it holds. */
    data class Clause(
        /** Lower case: "severe delays", "minor delays", "no service", "good service". */
        val status: String,
        val sections: List<Section> = emptyList(),
        /** Stations the stretch is said to go by ("via Charing Cross"). */
        val via: List<String> = emptyList(),
        /** "On the rest of the line": everywhere the other clauses don't name. */
        val isRest: Boolean = false,
    )

    /** A stretch of line, each end with its alternatives, as TfL spells them. */
    data class Section(val from: List<String>, val to: List<String>) {
        val text: String get() = "${from.joinToString(" / ") { display(it) }} to ${to.joinToString(" / ") { display(it) }}"

        companion object {
            /** A name as the screen shows it: "Heathrow*" (any Heathrow station) is "Heathrow". */
            fun display(name: String): String = if (name.endsWith("*")) name.dropLast(1) else name
        }
    }

    @Suppress("EnumEntryName")
    enum class Placement { none, touches, rides }

    /** Where a ride meets a clause's stretches, and the stretch as it meets it. */
    data class Placed(val placement: Placement, val named: String?)

    companion object {
        /**
         * The stretches a notice says have no service: "no service between Surrey Quays and
         * Clapham Junction / Battersea Park" is (["surrey quays"], ["clapham junction", "battersea park"]).
         * Only the "between" that follows "no service" or "suspended" closely counts: a notice also
         * names where replacement buses run ("operates between Canada Water and Clapham Junction").
         * "St." loses its full stop, which isn't the end of the name; "Heathrow (all terminals)" is
         * "heathrow*", every station whose name starts so; any other bracket is an aside and goes.
         */
        fun stretches(text: String): List<Stretch> {
            val lower = text.lowercase()
                .replace(Regex("""\bst\.\s*"""), "st ")
                .replace(Regex("""\s*\(all [^)]*\)"""), "*")
                .replace(Regex("""\s*\([^)]*\)"""), "")
            val stops = listOf(
                ".", ",", ";", ":", " while", " until", " due", " because", " following", " after ", " on ", " from ",
                " and ", " - ", " except", " to allow", " for ", " with ", " at ", " via ",
            )
            val found = mutableListOf<Stretch>()
            var start = 0
            while (true) {
                val keyword = listOf("no service", "suspended")
                    .mapNotNull { k -> lower.indexOf(k, start).takeIf { it >= 0 }?.let { it + k.length } }
                    .minOrNull() ?: break
                val near = lower.substring(keyword, minOf(lower.length, keyword + 40))
                val between = near.indexOf("between ")
                if (between < 0) {
                    start = keyword
                    continue
                }
                val after = keyword + between + "between ".length
                val and = lower.indexOf(" and ", after)
                if (and < 0) break
                val tail = and + " and ".length
                val end = stops.mapNotNull { s -> lower.indexOf(s, tail).takeIf { it >= 0 } }.minOrNull() ?: lower.length
                fun names(part: String) = part.split("/").map { it.trim() }.filter { it.isNotEmpty() }
                val from = names(lower.substring(after, and))
                val to = names(lower.substring(tail, end))
                if (from.isNotEmpty() && to.isNotEmpty()) found += Stretch(from, to)
                start = end
            }
            return found
        }

        /**
         * The words a status starts with in TfL's messages, longest first so "part suspended" wins
         * over "suspended".
         */
        val statusWords = listOf(
            "severe delays", "minor delays", "no service", "good service", "reduced service", "part suspended",
            "part closure", "suspended", "bus service", "special service", "diverted",
        )

        /**
         * TfL's message in its parts: "Severe delays between White City and Ealing Broadway / West
         * Ruislip and between Leytonstone and Epping / Hainault via Newbury Park MINOR DELAYS on the
         * rest of the line" is severe delays on two stretches (by Newbury Park) and minor delays on the
         * rest. A status with no stretch and no "rest of the line" holds on the whole line. Names keep
         * TfL's spelling, except that "St." loses its full stop and brackets go ("Heathrow (all
         * terminals)" is "Heathrow*", any Heathrow station).
         */
        fun clauses(raw: String): List<Clause> {
            val text = raw
                .replace(Regex("""\b(St|ST|st)\.\s*"""), "$1 ")
                .replace(Regex("""\s*\((all|ALL) [^)]*\)"""), "*")
                .replace(Regex("""\s*\([^)]*\)"""), "")
            // Where each status's words are, in order, not counting words inside longer ones.
            val starts = mutableListOf<Pair<IntRange, String>>()
            for (words in statusWords) {
                var from = 0
                while (true) {
                    val at = text.indexOf(words, from, ignoreCase = true)
                    if (at < 0) break
                    val range = at until at + words.length
                    from = range.last + 1
                    if (starts.none { it.first.first <= range.last && range.first <= it.first.last }) starts += range to words
                }
            }
            starts.sortBy { it.first.first }
            return starts.mapIndexed { index, (range, words) ->
                val end = if (index + 1 < starts.size) starts[index + 1].first.first else text.length
                val after = range.last + 1
                val near = minOf(end, after + 40)
                val rest = text.indexOf("rest of", after, ignoreCase = true).takeIf { it >= after && it + "rest of".length <= end }
                val between = text.substring(after, near).indexOf("between ", ignoreCase = true)
                when {
                    rest != null && rest - after <= 12 -> Clause(words, isRest = true)
                    between >= 0 -> sections(text, after + between + "between ".length, end).let { (sections, via) -> Clause(words, sections, via) }
                    else -> Clause(words)
                }
            }
        }

        /**
         * "White City and Ealing Broadway / West Ruislip and between Leytonstone and Epping / Hainault
         * via Newbury Park …": the stretches and the stations they go by, up to `end`.
         */
        private fun sections(text: String, start: Int, end: Int): Pair<List<Section>, List<String>> {
            val stops = listOf(
                ".", ",", ";", ":", " while", " until", " due", " because", " following", " after ", " on ", " from ",
                " and ", " - ", " except", " to allow", " for ", " with ", " at ", " via ", " but ", " as ", " towards ",
            )
            fun find(words: String, from: Int): Int? = text.indexOf(words, from, ignoreCase = true).takeIf { it >= from && it + words.length <= end }
            fun opens(words: String, at: Int) = text.regionMatches(at, words, 0, words.length, ignoreCase = true) && at + words.length <= end
            fun names(from: Int, to: Int) = text.substring(from, to).split("/").map { it.trim() }.filter { it.isNotEmpty() }
            fun nameEnd(after: Int) = stops.mapNotNull { find(it, after) }.minOrNull() ?: end
            val found = mutableListOf<Section>()
            val via = mutableListOf<String>()
            var index = start
            while (true) {
                // "between, Leytonstone": TfL sometimes leaves a comma there.
                while (index < end && (text[index] == ',' || text[index] == ' ')) index++
                val and = find(" and ", index) ?: break
                val toEnd = nameEnd(and + " and ".length)
                val from = names(index, and)
                val to = names(and + " and ".length, toEnd)
                if (from.isEmpty() || to.isEmpty() || from.any { it.length > 40 }) break
                found += Section(from, to)
                index = toEnd
                if (opens(" via ", index)) {
                    val viaStart = index + 5
                    val viaEnd = nameEnd(viaStart)
                    via += names(viaStart, viaEnd)
                    index = viaEnd
                }
                if (!opens(" and between", index)) break
                index += " and between".length
            }
            return found to via
        }

        /**
         * The part of TfL's message that is this status's: "minor delays" for Minor Delays, "no
         * service" for a part closure. Null when TfL words it otherwise, and then it holds everywhere.
         */
        fun clause(line: Line, clauses: List<Clause>): Clause? {
            val words = if (line.severity in setOf(2, 3, 5, 11)) listOf("no service", "part suspended", "suspended", "part closure")
            else listOf(line.summary.lowercase())
            val matching = clauses.filter { it.status in words }
            val first = matching.firstOrNull() ?: return null
            val sections = matching.flatMap { it.sections }
            return Clause(first.status, sections, matching.flatMap { it.via }, sections.isEmpty() && matching.all { it.isRest })
        }

        /**
         * Where a ride, by its stations in order, meets a clause's stretches: through one (calling at
         * both its ends, passing an end on the way, or calling where it goes via), touching one
         * (starting or ending at an end, which may be either side of it), or none (elsewhere, or
         * wholly inside: without the line's station order the two look alike). With the stretch as
         * the ride meets it: "Ealing Broadway to White City" riding east from Ealing Broadway.
         */
        fun placement(route: List<String>, clause: Clause): Placed {
            val keys = route.map(::stationKey)
            val last = keys.size - 1
            fun index(names: List<String>): Pair<Int, String>? {
                for ((i, key) in keys.withIndex()) names.firstOrNull { isCalled(it, setOf(key)) }?.let { return i to it }
                return null
            }
            var best = Placement.none
            val named = mutableListOf<String>()
            fun note(placement: Placement, name: String) {
                if (placement > best) {
                    best = placement
                    named.clear()
                    named += name
                } else if (placement == best && placement != Placement.none && name !in named) {
                    named += name
                }
            }
            for (section in clause.sections) {
                val from = index(section.from)
                val to = index(section.to)
                if (from != null && to != null) {
                    val (a, b) = if (from.first <= to.first) from.second to to.second else to.second to from.second
                    note(Placement.rides, "${Section.display(a)} to ${Section.display(b)}")
                } else {
                    val end = from ?: to ?: continue
                    note(if (end.first > 0 && end.first < last) Placement.rides else Placement.touches, section.text)
                }
            }
            val lastSection = clause.sections.lastOrNull()
            if (lastSection != null && clause.via.any { name -> keys.any { isCalled(name, setOf(it)) } }) note(Placement.rides, lastSection.text)
            return Placed(best, if (named.isEmpty()) null else named.joinToString(" and "))
        }

        /** The ride calls at both ends of a stretch with no service, so it runs through it. */
        fun ridesThrough(text: String, calls: List<String>): Boolean {
            val keys = calls.map(::stationKey).toSet()
            return stretches(text).any { stretch -> stretch.from.any { isCalled(it, keys) } && stretch.to.any { isCalled(it, keys) } }
        }

        /** One end of a stretch is among a ride's calls: "heathrow*" is any Heathrow station. */
        fun isCalled(end: String, calls: Set<String>): Boolean {
            if (!end.endsWith("*")) return stationKey(end) in calls
            val start = stationKey(end.dropLast(1))
            return start.isNotEmpty() && calls.any { it.startsWith(start) }
        }

        const val modes = "tube,dlr,elizabeth-line,overground,tram,national-rail"

        /** Two requests: every line's status, and every station's disruptions. */
        fun requests(appKey: String?): List<HttpRequest> =
            listOf("Line/Mode/$modes/Status", "StopPoint/Mode/$modes/Disruption").map { path ->
                HttpRequest(HTTP.url("https://api.tfl.gov.uk/$path", if (appKey.isNullOrEmpty()) emptyList() else listOf("app_key" to appKey)))
            }

        suspend fun fetch(http: HTTP, appKey: String?): NetworkStatus = coroutineScope {
            val requests = requests(appKey)
            val lines = async { http.data(requests[0]) }
            val stops = async { http.data(requests[1]) }
            parse(lines.await(), stops.await())
        }

        fun parse(lines: ByteArray, stops: ByteArray): NetworkStatus {
            val lineDTOs = HTTP.decode<List<LineDTO>>(lines)
            val parsedLines = lineDTOs.flatMap { line ->
                line.lineStatuses.map { status ->
                    Line(
                        name = line.name, key = Journey.normalise(line.name), severity = status.statusSeverity,
                        summary = status.statusSeverityDescription, reason = status.reason ?: "",
                        isNationalRail = line.modeName == "national-rail",
                        periods = (status.validityPeriods ?: emptyList()).mapNotNull { period ->
                            val from = Time.iso(period.fromDate) ?: return@mapNotNull null
                            val to = Time.iso(period.toDate) ?: return@mapNotNull null
                            if (from <= to) Period(from, to) else null
                        },
                    )
                }
            }
            val lineKeys = parsedLines.map { it.key }.toSet()
            val parsedStops = HTTP.decode<List<StopDTO>>(stops).mapNotNull { stop ->
                if (stop.type != "Closure" && stop.type != "Part Closure") return@mapNotNull null
                val mode = mode(stop.mode) ?: return@mapNotNull null
                val name = stop.commonName ?: return@mapNotNull null
                val description = stop.description ?: return@mapNotNull null
                val from = Time.iso(stop.fromDate)
                val to = Time.iso(stop.toDate)
                // "MILDMAY LINE: no service between …" is about that line only, though it's listed
                // against every station on the way, which other lines share.
                val opening = description.split(":", limit = 2).firstOrNull { it.isNotEmpty() } ?: ""
                val line = if (":" in description && Journey.normalise(opening) in lineKeys) Journey.normalise(opening) else null
                Stop(
                    name = TfLProvider.cleanName(name), key = stationKey(name), mode = mode, isClosure = stop.type == "Closure",
                    description = description, period = if (from != null && to != null && from <= to) Period(from, to) else null, line = line,
                )
            }
            return NetworkStatus(parsedLines, parsedStops)
        }

        /** How much a line status matters to a route on that line; null when it doesn't. */
        fun severity(tfl: Int): ServiceNotice.Severity? = when (tfl) {
            1, 2, 4, 16, 20 -> ServiceNotice.Severity.closed
            6, 7, 8, 15, 17 -> ServiceNotice.Severity.delays
            3, 5, 9, 11 -> ServiceNotice.Severity.minor
            // Good service, step-free notes, and National Rail's "special service" (a link to its site).
            else -> null
        }

        fun mode(tfl: String?): LegMode? = when (tfl) {
            "tube" -> LegMode.tube
            "dlr" -> LegMode.dlr
            "elizabeth-line" -> LegMode.elizabeth
            "overground" -> LegMode.overground
            "tram" -> LegMode.tram
            "national-rail" -> LegMode.rail
            else -> null
        }

        /** Station names as different sources spell them: "Shepherd's Bush", "Shepherds Bush Rail Station". */
        fun stationKey(name: String): String {
            var result = name.lowercase()
            while (true) {
                val open = result.indexOf('(')
                if (open < 0) break
                val close = result.indexOf(')', open)
                if (close < 0) break
                result = result.removeRange(open, close + 1)
            }
            for (suffix in listOf(" underground station", " rail station", " dlr station", " station")) {
                if (result.endsWith(suffix)) result = result.dropLast(suffix.length)
            }
            return Normalizer.nfc(result.replace("&", "and")).filter(::isLetterOrNumber)
        }
    }

    @Serializable
    internal data class LineDTO(val name: String, val modeName: String? = null, val lineStatuses: List<StatusDTO>)

    @Serializable
    internal data class StatusDTO(
        val statusSeverity: Int,
        val statusSeverityDescription: String,
        val reason: String? = null,
        val validityPeriods: List<PeriodDTO>? = null,
    )

    @Serializable
    internal data class PeriodDTO(val fromDate: String? = null, val toDate: String? = null)

    @Serializable
    internal data class StopDTO(
        val commonName: String? = null,
        val description: String? = null,
        val type: String? = null,
        val mode: String? = null,
        val fromDate: String? = null,
        val toDate: String? = null,
    )
}

private object Normalizer {
    fun nfc(text: String): String = java.text.Normalizer.normalize(text, java.text.Normalizer.Form.NFC)
}

/**
 * TfL's network status: two requests, kept 3 minutes (`SearchModel.networkFreshFor` in Swift).
 * `shared` is the app-wide one; concurrent searches share one fetch.
 */
class NetworkStatusCache(private val clock: Clock = Clock.systemUTC()) {
    private val mutex = Mutex()
    private var cached: Pair<Instant, NetworkStatus>? = null

    suspend fun status(http: HTTP, appKey: String?): NetworkStatus? = mutex.withLock {
        cached?.let { (at, status) -> if (isFresh(at, clock.instant())) return@withLock status }
        val status = try {
            NetworkStatus.fetch(http, appKey)
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            // Without it the routes still show, just unchecked.
            return@withLock null
        }
        val now = clock.instant()
        cached = now to status
        last = Checked(status, now)
        status
    }

    /** A status and when it was fetched. */
    data class Checked(val status: NetworkStatus, val at: Instant)

    /** The last status fetched, for a departure board: it says how old it is, and isn't fetched for one. */
    @Volatile var last: Checked? = null
        private set

    /** Forgets the kept status (tests that use the shared cache start from empty). */
    internal suspend fun clear() = mutex.withLock { cached = null; last = null }

    companion object {
        val freshFor: Duration = Duration.ofMinutes(3)

        /** A status this old is as good as a new one: what a search would use without asking again. */
        fun isFresh(checked: Instant, now: Instant): Boolean = Duration.between(checked, now) < freshFor

        /** One for the whole app, as Swift's static `cachedNetwork` is: every search shares it. */
        val shared = NetworkStatusCache()
    }
}
