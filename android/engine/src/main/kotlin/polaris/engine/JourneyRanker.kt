package polaris.engine

import java.time.Instant
import kotlin.math.abs

// Ported from Polaris/Engine/JourneyMerger.swift and Polaris/Engine/JourneyRanker.swift.

/**
 * Folds every source's copy of the same journey into one, keeping all their badges.
 *
 * A merged journey is one departure. Copies are taken in `mergeOrder`, and each joins the first
 * merged journey whose leading copy boards within 4 minutes of its own first boarding; otherwise
 * it leads a new one. Copies are compared with the leader, never with each other, so departures
 * 3 minutes apart don't chain into one: 12:01, 12:04 and 12:07 on the same lines become 12:01
 * (with 12:04 folded in) and 12:07, and the ranker's card then offers 12:07 as "Or leave at".
 * A merged journey's times, legs and platforms are its leader's (the highest-priority source's
 * earliest copy); its fare is the first one in merge order; its sources are all of them. A ride
 * its source gave no stops for takes them from another copy of the same ride (`withStops`), and
 * the other buses any copy knows of for a ride are kept on it (`Leg.alternativeLines`), as is
 * what was said about it when its own copy said nothing (`Leg.reports`).
 * Swift's `JourneyMerger` follows the same rule.
 */
object JourneyMerger {
    /** Same lines boarding within this window of the leading copy are the same journey. */
    const val sameDepartureWindow: Double = 4 * 60.0

    fun merge(journeys: List<Journey>): List<Journey> {
        val merged = mutableListOf<Journey>()
        val ordered = journeys.sortedWith(mergeOrder)
        for (journey in ordered) {
            val i = merged.indexOfFirst { isSame(it, journey) }
            if (i >= 0) {
                val kept = merged[i]
                merged[i] = kept.copy(
                    sources = kept.sources + journey.sources.filter { it !in kept.sources }.distinct(),
                    fare = kept.fare ?: journey.fare,
                    hasDisruption = kept.hasDisruption || journey.hasDisruption,
                ).withRides(journey) { mine, theirs ->
                    mine.withAlternatives(theirs.alternativeLines).let { if (it.reports.isEmpty() && theirs.reports.isNotEmpty()) it.copy(reports = theirs.reports) else it }
                }
            } else {
                merged += journey
            }
        }
        return merged.map { withStops(it, ordered) }
    }

    /**
     * Rides with no calling points (Google gives none) take them from another copy of the same
     * ride, the same line between the same stations: the copies merged into it first, then the
     * same ride at another time that takes as long. Either way it must call as often as the ride
     * says it does (`stopCount`), since a line can have two ways between the same stations. TfL's
     * closures are checked against these stops, as a departure board checks its trains', so the
     * card says what the board will.
     */
    fun withStops(journey: Journey, copies: List<Journey>): Journey {
        val same = copies.filter { isSame(journey, it) }.flatMap { it.legs }
        val other = copies.flatMap { it.legs }
        val legs = journey.legs.map { leg ->
            if (!leg.mode.isTransit || leg.intermediateStops.isNotEmpty()) return@map leg
            val donor = same.firstOrNull { fits(it, leg) } ?: other.firstOrNull { fits(it, leg) && abs(it.duration - leg.duration) <= 120 }
            if (donor == null) leg else leg.copy(intermediateStops = donor.intermediateStops)
        }
        return if (legs == journey.legs) journey else journey.copy(legs = legs)
    }

    private fun fits(donor: Leg, leg: Leg): Boolean =
        donor.intermediateStops.isNotEmpty() && rideKey(donor) == rideKey(leg) &&
            (leg.stopCount == null || leg.stopCount == donor.intermediateStops.size + 1)

    /** The line and the stations at each end, as TfL's notices are matched. */
    fun rideKey(leg: Leg): String =
        listOf(leg.line?.let(Journey::normalise) ?: leg.mode.name, NetworkStatus.stationKey(leg.fromName), NetworkStatus.stationKey(leg.toName))
            .joinToString("|")

    /**
     * The order copies are taken in, so the result doesn't depend on which source or deep-search
     * variant answered first: source by `mergePriority`, then the earliest boarding, departure and
     * arrival, then lines, variant, fare, number of legs and, last, every leg's details, so two
     * copies differing only in a platform still come out the same way. Swift's `mergeOrder` is
     * the same; text compares as Swift's `<` does (`Text.compare`).
     */
    val mergeOrder: Comparator<Journey> = compareBy<Journey> { it.sources.firstOrNull()?.provider?.mergePriority ?: 9 }
        .thenBy { it.firstBoarding }
        .thenBy { it.departure }
        .thenBy { it.arrival }
        .thenComparing({ it.routeSignature }, Text::compare)
        .thenComparing({ it.sources.firstOrNull()?.variant ?: "" }, Text::compare)
        .thenComparing({ it.fare ?: "" }, Text::compare)
        .thenBy { it.legs.size }
        .thenComparing({ legKey(it) }, Text::compare)

    /** Every leg's details in one string, the last tie-break. */
    fun legKey(journey: Journey): String = journey.legs.joinToString(";") { l ->
        listOf(l.mode.name, l.line ?: "", l.fromName, l.toName, l.platform ?: "", Time.isoString(l.departure),
            Time.isoString(l.arrival), l.stopCount?.toString() ?: "").joinToString("|")
    }

    fun isSame(a: Journey, b: Journey): Boolean =
        a.routeSignature == b.routeSignature && abs(a.firstBoarding.seconds - b.firstBoarding.seconds) <= sameDepartureWindow
}

/**
 * How the list is ordered. Each order weighs time against changes and walking
 * rather than sorting on one key, so a couple of minutes less walking never
 * lifts a route above one that's an hour quicker.
 */
@Suppress("EnumEntryName")
enum class SortOrder(val label: String, val changeWeight: Double, val walkMinuteWeight: Double) {
    // Minutes of travel a change is worth, and what each minute on foot costs on top of the time it takes.
    best("Best", 5.0, 1.0),
    fastest("Fastest", 1.0, 0.25),
    fewestChanges("Fewest changes", 25.0, 0.5),
    leastWalking("Least walking", 4.0, 3.0),
}

/** Modes grouped the way people think about avoiding them. */
@Suppress("EnumEntryName")
enum class ModeGroup(val label: String) {
    tube("Underground"), rail("Trains"), light("DLR and trams"), bus("Buses and coaches"), water("Boats and cable car");

    val detail: String? get() = if (this == rail) "National Rail, Overground, Elizabeth line" else null

    companion object {
        /** By its stored name, as Swift's `ModeGroup(rawValue:)`: a name this version doesn't know is null. */
        fun named(name: String): ModeGroup? = entries.firstOrNull { it.name == name }

        fun of(mode: LegMode): ModeGroup? = when (mode) {
            LegMode.tube -> tube
            LegMode.rail, LegMode.overground, LegMode.elizabeth -> rail
            LegMode.dlr, LegMode.tram -> light
            LegMode.bus, LegMode.coach -> bus
            LegMode.ferry, LegMode.cableCar -> water
            LegMode.walk, LegMode.cycle, LegMode.other -> null
        }
    }
}

data class RouteFilter(
    val maxChanges: Int? = null,
    val maxWalkMinutes: Int? = null,
    val avoided: Set<ModeGroup> = emptySet(),
) {
    val activeCount: Int get() = listOf(maxChanges != null, maxWalkMinutes != null, avoided.isNotEmpty()).count { it }

    fun allows(journey: Journey): Boolean {
        if (maxChanges != null && journey.changes > maxChanges) return false
        // Half a minute's grace: sources round walks differently.
        if (maxWalkMinutes != null && journey.walkingTime > (maxWalkMinutes * 60 + 30).toDouble()) return false
        return journey.transitLegs.none { leg -> ModeGroup.of(leg.mode)?.let { it in avoided } ?: false }
    }
}

/**
 * One card on the list: the best-placed departure of a sequence of lines, with the other
 * departures on the same lines folded into it, and those of other buses that do the same job.
 */
data class RouteOption(
    val journey: Journey,
    /** When else you could leave and take the same lines. */
    val otherDepartures: List<Instant> = emptyList(),
    /** The sources that found this departure: what the journey's own page says found it. */
    val providers: List<ProviderID> = emptyList(),
    /**
     * How much later than the quickest route on the list this gets you there by the timetable
     * (arriving by a time: how much earlier you leave), in whole minutes between the clock times shown.
     */
    val minutesLater: Int = 0,
    /**
     * Why it sits where it does when the times alone don't say: what it has over a route below
     * it that arrives sooner, or the delays that put it below one arriving later.
     */
    val reasons: List<RouteReason> = emptyList(),
    /** Arriving by a time, "+N min" reads "leave N min earlier". */
    val arriveBy: Boolean = false,
    /**
     * The lines (`routeSignature`) of every route folded into this card, its own included: what it
     * is known by when another of its buses leads. Empty when nothing else was folded in.
     */
    val foldedSignatures: Set<String> = emptySet(),
) {
    val id: String get() = journey.id

    /** "+6 min, Central delays", "+2 min, no change", "Central delays"; null when there's nothing to say. */
    val note: String?
        get() {
            val why = RouteReason.text(reasons)
            if (minutesLater <= 0) return why?.let { it.take(1).uppercase() + it.drop(1) }
            val later = if (arriveBy) "leave $minutesLater\u00A0min earlier" else "+$minutesLater\u00A0min"
            return why?.let { "$later, $it" } ?: later
        }

    /** The same, as a screen reader reads it. */
    val spokenNote: String?
        get() {
            val why = RouteReason.text(reasons)
            if (minutesLater <= 0) return why
            val later = if (arriveBy) "leave $minutesLater min earlier" else "$minutesLater min later than the quickest"
            return why?.let { "$later, $it" } ?: later
        }
}

/** What a route has over one below it that arrives sooner, or what holds it back. Swift's `RouteReason`. */
sealed interface RouteReason {
    val text: String

    object NoChange : RouteReason { override val text get() = "no change" }
    object FewerChanges : RouteReason { override val text get() = "fewer changes" }
    object LessWalking : RouteReason { override val text get() = "less walking" }

    /** A walk above a ride: it costs nothing and there's no wait. */
    object Free : RouteReason { override val text get() = "free" }

    /** Less time on the way (it leaves later), though it arrives a little later. */
    object ShorterTrip : RouteReason { override val text get() = "shorter trip" }

    /** The route below arrives sooner by the timetable but rides these delayed lines, which this one doesn't. */
    data class Avoids(val lines: List<String>, val word: String) : RouteReason {
        override val text get() = "avoids ${join(lines)} $word"
    }

    /** Both ride these delayed lines, this one for less of the way. */
    data class LessOf(val lines: List<String>, val word: String) : RouteReason {
        override val text get() = "less of the ${join(lines)} $word"
    }

    /** Costs this much less than the next route on its list, which nothing else on the cards tells apart. */
    data class Cheaper(val pence: Int) : RouteReason {
        override val text get() = "${money(pence)} cheaper"
    }

    /** This route rides these lines, which TfL reports delayed or disrupted. */
    data class Delays(val lines: List<String>, val word: String) : RouteReason {
        override val text get() = "${join(lines)} $word"
    }

    companion object {
        fun text(reasons: List<RouteReason>): String? = if (reasons.isEmpty()) null else join(reasons.map { it.text })

        /** Money as it's written in Britain: "£4.20", "£4", "50p". */
        fun money(pence: Int): String = when {
            pence < 100 -> "${pence}p"
            pence % 100 == 0 -> "£${pence / 100}"
            else -> String.format(java.util.Locale.ROOT, "£%d.%02d", pence / 100, pence % 100)
        }

        /** "a", "a and b", "a, b and c". */
        fun join(items: List<String>): String =
            if (items.size <= 1) items.joinToString("") else items.dropLast(1).joinToString(", ") + " and " + items.last()
    }
}

object JourneyRanker {
    data class Ranked(
        /** Worth a look, in order. */
        val top: List<RouteOption> = emptyList(),
        /** Beaten outright by another route, far behind the best, or not running. */
        val more: List<RouteOption> = emptyList(),
        /** Routes the filters took out. */
        val hidden: Int = 0,
    )

    /** Sources disagree by a minute or so; differences this small don't count. */
    const val timeTolerance: Double = 60.0
    const val walkTolerance: Double = 120.0

    /**
     * How far the route that led the last search may fall behind on the score and still lead,
     * so the pick doesn't swap between searches a few minutes apart over noise.
     */
    const val keepLeadWithin: Double = 3.0

    /**
     * @param keeping the lines (`routeSignature`) of the route that led the last search for this
     *   trip. It keeps the lead while it's within `keepLeadWithin` of the best and every route it
     *   stays above still reads honestly beside it.
     * @param asOf when the trip starts from: the time asked for, or the search. A planner can answer
     *   with a trip that set off minutes before it. Its card leads with the route's next one, so that
     *   is what it's ranked by, and a route with no other goes below every one still to catch.
     */
    fun rank(
        journeys: List<Journey>, arriveBy: Boolean, sort: SortOrder = SortOrder.best, filter: RouteFilter = RouteFilter(),
        keeping: String? = null, asOf: Instant? = null,
    ): Ranked {
        val allowed = journeys.filter(filter::allows)
        val gone = missed(allowed, asOf)
        val hidden = (journeys.map { it.routeSignature }.toSet() - allowed.map { it.routeSignature }.toSet()).size

        val cost = { journey: Journey -> score(journey, arriveBy, sort) }
        val precedes = { a: Journey, b: Journey ->
            when {
                // A route that isn't running goes after every one that is.
                a.isBlocked != b.isBlocked -> !a.isBlocked
                (a.id in gone) != (b.id in gone) -> b.id in gone
                cost(a) != cost(b) -> cost(a) < cost(b)
                a.departure != b.departure -> a.departure > b.departure
                else -> Text.compare(a.routeSignature, b.routeSignature) < 0
            }
        }
        val order = Comparator<Journey> { a, b -> if (precedes(a, b)) -1 else if (precedes(b, a)) 1 else 0 }

        val options = allowed.groupBy { it.routeSignature }.values
            .map { group ->
                val sorted = group.sortedWith(order)
                val lead = sorted[0]
                // Leave times a minute or so apart are the same train, timed by different sources.
                val others = distinctDepartures(lead.departure, emptyList(), sorted.drop(1).map { it.departure })
                RouteOption(lead, if (lead.isBlocked) emptyList() else others, lead.providers, arriveBy = arriveBy)
            }
            .sortedWith { a, b -> order.compare(a.journey, b.journey) }
            .let(::foldAlternativeBuses)

        // A route earns a card if it's close to the best on the balanced score, or on the chosen
        // order's own terms, or gets you there sooner than the best does (it's never filed under
        // "slower"). Switching order can bring routes up (a direct one for "Fewest changes") but
        // never hides the balanced picks. Anything beaten outright on time, changes and walking
        // stays under "more", as does anything not running.
        val orders = if (sort == SortOrder.best) listOf(SortOrder.best) else listOf(SortOrder.best, sort)
        val thresholds = orders.mapNotNull { o ->
            val lead = options.filter { !it.journey.isBlocked && it.id !in gone }.minByOrNull { score(it.journey, arriveBy, o) } ?: return@mapNotNull null
            o to score(lead.journey, arriveBy, o) + maxOf(10.0, lead.journey.duration / 60 * 0.35)
        }
        val leader = options.firstOrNull { !it.journey.isBlocked && it.id !in gone }?.journey
        val top = mutableListOf<RouteOption>()
        val more = mutableListOf<RouteOption>()
        for (option in options) {
            // Only a route that should work can beat another; one not running never leads.
            val beaten = options.any { !it.journey.isBlocked && it.id !in gone && dominates(it.journey, option.journey, arriveBy) }
            val close = thresholds.any { (o, limit) -> score(option.journey, arriveBy, o) <= limit } ||
                (leader?.let { sooner(option.journey, it, arriveBy) } ?: false)
            if (option.journey.isBlocked || beaten || !close) more += option else top += option
        }

        // The last search's pick stays first while it's nearly as good and nothing it would sit
        // above arrives sooner without a reason the screen can give.
        if (keeping != null) {
            val i = top.indexOfFirst { it.journey.routeSignature == keeping || keeping in it.foldedSignatures }
            if (i > 0 && top[i].id !in gone) {
                val kept = top[i]
                if (cost(kept.journey) <= cost(top[0].journey) + keepLeadWithin &&
                    top.subList(0, i).none { mustFollow(kept.journey, it.journey, arriveBy) }
                ) {
                    top.removeAt(i)
                    top.add(0, kept)
                }
            }
        }
        // One that's gone has no time to be put by: it keeps its place at the end of its list.
        val (missedTop, stillTop) = top.partition { it.id in gone }
        val (missedMore, stillMore) = more.partition { it.id in gone }
        val ranked = explain(honour(Ranked(stillTop, stillMore, hidden), arriveBy), arriveBy)
        val (blocked, running) = ranked.more.partition { it.journey.isBlocked }
        return ranked.copy(top = ranked.top + missedTop, more = running + missedMore + blocked)
    }

    /** The trips that had set off before [asOf], unless that's all there are. */
    private fun missed(journeys: List<Journey>, asOf: Instant?): Set<String> {
        if (asOf == null) return emptySet()
        val gone = journeys.filter { StaleResults.isGone(it, asOf) }
        return if (journeys.any { !it.isBlocked && !StaleResults.isGone(it, asOf) }) gone.map { it.id }.toSet() else emptySet()
    }

    /** [others] and [more] in order, less any within two minutes of [lead] or of one already there. */
    private fun distinctDepartures(lead: Instant, others: List<Instant>, more: List<Instant>): List<Instant> {
        val kept = others.toMutableList()
        for (departure in more.sorted()) {
            if ((listOf(lead) + kept).all { abs(it.seconds - departure.seconds) >= 120 }) kept += departure
        }
        return kept.sorted()
    }

    /**
     * Routes that differ only in which bus you take, between the same stops and for about as long,
     * become one card: the best placed leads and lists the others' lines (`Leg.alternativeLines`).
     */
    private fun foldAlternativeBuses(options: List<RouteOption>): List<RouteOption> {
        val kept = mutableListOf<RouteOption>()
        for (option in options) {
            val i = kept.indexOfFirst { doesTheSameJob(it.journey, option.journey) }
            if (i < 0) kept += option else kept[i] = fold(kept[i], option)
        }
        return kept
    }

    private fun doesTheSameJob(a: Journey, b: Journey): Boolean {
        // A delayed, disrupted or closed route is never folded silently behind a clean one, nor the other way round.
        if (listOf(a, b).any { j -> j.hasDisruption || j.notices.any { it.severity >= ServiceNotice.Severity.delays } }) return false
        val rides = a.transitLegs.zip(b.transitLegs)
        if (rides.isEmpty() || a.transitLegs.size != b.transitLegs.size) return false
        if (abs(a.walkingTime - b.walkingTime) > 4 * 60 || abs(a.duration - b.duration) > 10 * 60) return false
        var differentBus = false
        for ((mine, theirs) in rides) {
            val line = Journey.normalise(mine.line ?: "")
            val other = Journey.normalise(theirs.line ?: "")
            if (mine.mode.family == theirs.mode.family && line.isNotEmpty() && line == other) {
                // The same line: between the same places, as far as either source says where it goes.
                val known = (mine.start != null && theirs.start != null) || (mine.fromName.isNotEmpty() && theirs.fromName.isNotEmpty())
                if (known && !(sameStopArea(mine.fromName, mine.start, theirs.fromName, theirs.start, 250.0) &&
                        sameStopArea(mine.toName, mine.end, theirs.toName, theirs.end, 250.0))
                ) return false
                continue
            }
            if (mine.mode != LegMode.bus || theirs.mode != LegMode.bus || line.isEmpty() || other.isEmpty()) return false
            if (!sameStopArea(mine.fromName, mine.start, theirs.fromName, theirs.start, 220.0) ||
                !sameStopArea(mine.toName, mine.end, theirs.toName, theirs.end, 250.0) ||
                abs(mine.duration - theirs.duration) > 6 * 60
            ) return false
            // Past what the live map can follow, a bus keeps a card of its own rather than vanish.
            val listed = mine.allLines.map(Journey::normalise).toSet()
            val added = theirs.allLines.map(Journey::normalise).count { it !in listed }
            if (mine.alternativeLines.size + added > Leg.MAX_ALTERNATIVES) return false
            differentBus = true
        }
        return differentBus
    }

    private fun sameStopArea(nameA: String, a: Coordinate?, nameB: String, b: Coordinate?, metres: Double): Boolean {
        if (a != null && b != null) return a.distance(b) <= metres
        return nameA.isNotEmpty() && nameB.isNotEmpty() && NetworkStatus.stationKey(nameA) == NetworkStatus.stationKey(nameB)
    }

    private fun fold(leader: RouteOption, other: RouteOption): RouteOption = leader.copy(
        journey = StaleResults.copyAlternatives(other.journey, leader.journey),
        otherDepartures = distinctDepartures(leader.journey.departure, leader.otherDepartures, listOf(other.journey.departure) + other.otherDepartures),
        foldedSignatures = leader.foldedSignatures + other.foldedSignatures + leader.journey.routeSignature + other.journey.routeSignature,
    )

    /**
     * `a` can't sit above `b`: `b`'s card shows a sooner time and the screen has no reason to give
     * for `a` coming first.
     */
    fun mustFollow(a: Journey, b: Journey, arriveBy: Boolean): Boolean =
        !a.isBlocked && !b.isBlocked && shownSooner(b, a, arriveBy) && reasons(a, b, arriveBy).isEmpty()

    /**
     * Nothing on the cards tells `a` and `b` apart: the same time shown, and no reason either way.
     * Only then does a fare decide which goes first; it never lifts a route that's later.
     */
    fun tied(a: Journey, b: Journey, arriveBy: Boolean): Boolean =
        !a.isBlocked && !b.isBlocked && !shownSooner(a, b, arriveBy) && !shownSooner(b, a, arriveBy) &&
            reasons(a, b, arriveBy).isEmpty() && reasons(b, a, arriveBy).isEmpty()

    /** How much less `a` costs than `b`, a route it's tied with, when both fares are known. */
    fun saving(a: Journey, b: Journey, arriveBy: Boolean): Int? {
        val mine = pence(a.fare) ?: return null
        val theirs = pence(b.fare) ?: return null
        return if (theirs > mine && tied(a, b, arriveBy)) theirs - mine else null
    }

    /**
     * Nothing sits above a route whose card shows a sooner time unless the screen can say why: a
     * card under "more" that has to come before one on top joins the top, and each list then
     * keeps its order except where a later card has to move up. (Each such move goes towards a
     * sooner shown time, so they can't go round in a circle.) Last, fares break ties.
     */
    fun honour(ranked: Ranked, arriveBy: Boolean): Ranked {
        val top = ranked.top.toMutableList()
        val more = ranked.more.toMutableList()
        while (true) {
            val i = more.indexOfFirst { option -> top.any { mustFollow(it.journey, option.journey, arriveBy) } }
            if (i < 0) break
            top += more.removeAt(i)
        }
        return ranked.copy(top = cheaperFirst(settled(top, arriveBy), arriveBy), more = cheaperFirst(settled(more, arriveBy), arriveBy))
    }

    /**
     * Where two neighbours on a list are tied, the cheaper known fare goes first. Only neighbours
     * swap, so a fare never moves a route past any other: a tie with a route between stays as it is.
     * (Each swap puts one tied pair cheaper first and leaves every other pair as it was, so it ends.)
     */
    fun cheaperFirst(options: List<RouteOption>, arriveBy: Boolean): List<RouteOption> {
        val list = options.toMutableList()
        var swapped = true
        while (swapped) {
            swapped = false
            for (i in 0 until list.size - 1) {
                if (saving(list[i + 1].journey, list[i].journey, arriveBy) != null) {
                    list[i] = list[i + 1].also { list[i + 1] = list[i] }
                    swapped = true
                }
            }
        }
        return list
    }

    /** The same cards, each as early as it was, after every card it has to follow. */
    fun settled(options: List<RouteOption>, arriveBy: Boolean): List<RouteOption> {
        val left = options.toMutableList()
        val placed = mutableListOf<RouteOption>()
        while (left.isNotEmpty()) {
            val next = left.indexOfFirst { option -> left.none { mustFollow(option.journey, it.journey, arriveBy) } }.coerceAtLeast(0)
            placed += left.removeAt(next)
        }
        return placed
    }

    /**
     * Fills in each running card's "+N" against the quickest running route on the list, and why
     * it sits above a route that arrives sooner, or below one that arrives later.
     */
    fun explain(ranked: Ranked, arriveBy: Boolean): Ranked {
        val order = ranked.top + ranked.more
        val shown = order.filter { !it.journey.isBlocked }.map { it.journey }
        val reference = (if (arriveBy) shown.maxOfOrNull { it.departure } else shown.minOfOrNull { it.arrival }) ?: return ranked
        val filled = order.mapIndexed { index, option ->
            if (option.journey.isBlocked) return@mapIndexed option
            val journey = option.journey
            // Between the clock times the cards show (to the minute, seconds dropped), so "+7 min"
            // is what you'd work out from 12:28 and 12:35.
            val gap = if (arriveBy) minute(reference) - minute(journey.departure) else minute(journey.arrival) - minute(reference)
            val minutesLater = maxOf(0, gap)
            var why = mutableListOf<RouteReason>()
            for (below in order.drop(index + 1)) {
                if (below.journey.isBlocked || !shownSooner(below.journey, journey, arriveBy)) continue
                for (reason in reasons(journey, below.journey, arriveBy).take(1)) if (reason !in why) why += reason
            }
            // Delays say what a "+N" is up against, or why the soonest route isn't first; the
            // first card has nothing to explain.
            val delays = delays(journey)
            if (why.isEmpty() && delays != null &&
                (minutesLater > 0 || order.take(index).any { shownSooner(journey, it.journey, arriveBy) })
            ) {
                why = mutableListOf(delays)
            }
            // A fare put it above the next route on its list, which nothing else tells apart.
            val next = if (index < ranked.top.size) ranked.top.getOrNull(index + 1) else ranked.more.getOrNull(index - ranked.top.size + 1)
            next?.let { saving(journey, it.journey, arriveBy) }?.let { why += RouteReason.Cheaper(it) }
            option.copy(minutesLater = minutesLater, reasons = why)
        }
        return ranked.copy(top = filled.take(ranked.top.size), more = filled.drop(ranked.top.size))
    }

    /** A fare in pence, when it's in pounds ("£2.80"); null for anything else, which is never compared. */
    fun pence(fare: String?): Int? {
        val match = Regex("""£(\d+)(?:\.(\d{2}))?""").matchEntire(fare?.trim() ?: return null) ?: return null
        val pounds = match.groupValues[1].toIntOrNull() ?: return null
        return pounds * 100 + (match.groupValues[2].takeIf { it.isNotEmpty() }?.toInt() ?: 0)
    }

    /** The whole minute a time falls in, as a clock shows it. */
    fun minute(instant: Instant): Int = Math.floorDiv(instant.epochSecond, 60L).toInt()

    /** `a`'s card shows a sooner time than `b`'s: an earlier arrival minute (arriving by a time, a later leave minute). */
    fun shownSooner(a: Journey, b: Journey, arriveBy: Boolean): Boolean =
        if (arriveBy) minute(a.departure) > minute(b.departure) else minute(a.arrival) < minute(b.arrival)

    /**
     * `a` gets you there sooner than `b` by the timetable, beyond the noise between sources
     * (arriving by a time: lets you leave later).
     */
    fun sooner(a: Journey, b: Journey, arriveBy: Boolean): Boolean =
        if (arriveBy) a.departure.seconds - b.departure.seconds > timeTolerance else b.arrival.seconds - a.arrival.seconds > timeTolerance

    /** What `a` has over `b`, best reason first: what may lift it above `b` though `b` arrives sooner. */
    fun reasons(a: Journey, b: Journey, arriveBy: Boolean): List<RouteReason> {
        val found = mutableListOf<RouteReason>()
        // Reported delays first: on a bad day they're what the person needs to hear. Only the lines
        // `a` doesn't ride count as avoided; if it rides them all, it rides less of them.
        val delaysB = delays(b)
        if (allowance(b) > allowance(a) && delaysB is RouteReason.Delays) {
            val mine = allowanceByLine(a)
            val theirs = allowanceByLine(b)
            val avoided = delaysB.lines.filter { it !in mine }
            val less = delaysB.lines.filter { line -> mine[line]?.let { it < (theirs[line] ?: 0.0) } ?: false }
            val avoids = if (avoided.isNotEmpty()) delays(b, avoided) as? RouteReason.Delays else null
            val lessOf = if (less.isNotEmpty()) delays(b, less) as? RouteReason.Delays else null
            if (avoids != null) found += RouteReason.Avoids(avoids.lines, avoids.word)
            else if (lessOf != null) found += RouteReason.LessOf(lessOf.lines, lessOf.word)
        }
        if (a.changes < b.changes) found += if (a.changes == 0) RouteReason.NoChange else RouteReason.FewerChanges
        if (a.isWalkOnly && !b.isWalkOnly) found += RouteReason.Free
        if (!a.isWalkOnly && b.walkingTime - a.walkingTime >= timeTolerance) found += RouteReason.LessWalking
        if (!arriveBy && b.duration - a.duration > timeTolerance) found += RouteReason.ShorterTrip
        return found
    }

    /**
     * Minutes to allow for TfL's reported delays: for each ride on a line with delays or
     * disruption, 30% of the ride, at least 5 minutes and at most 15. A guess, so the screen never
     * shows it as a time, only names the lines; it only orders the list.
     */
    fun allowance(journey: Journey): Double = allowanceByLine(journey).values.sum()

    /** The allowance for each delayed line a journey rides, by the name `delays` gives it. */
    fun allowanceByLine(journey: Journey): Map<String, Double> {
        val found = linkedMapOf<String, Double>()
        for (leg in journey.legs) {
            if (journey.notices.none { it.leg == leg.id && it.severity == ServiceNotice.Severity.delays }) continue
            // Math.round, as Swift's `rounded()`: halves away from zero (these are never negative).
            val line = leg.line ?: leg.mode.label
            found[line] = (found[line] ?: 0.0) + minOf(15.0, maxOf(5.0, Math.round(leg.duration / 60 * 0.3).toDouble())) * 60
        }
        return found
    }

    /** The delayed lines a journey rides, in order: "Central delays", "Piccadilly disruption"; with `only`, just those of them. */
    fun delays(journey: Journey, only: List<String>? = null): RouteReason? {
        val lines = mutableListOf<String>()
        var allDelays = true
        for (leg in journey.legs) {
            val notices = journey.notices.filter { it.leg == leg.id && it.severity == ServiceNotice.Severity.delays }
            val line = leg.line ?: leg.mode.label
            if (notices.isEmpty() || (only != null && line !in only)) continue
            if (line !in lines) lines += line
            if (notices.none { "delay" in it.title.lowercase() }) allDelays = false
        }
        return if (lines.isEmpty()) null else RouteReason.Delays(lines, if (allDelays) "delays" else "disruption")
    }

    /**
     * Generalised cost in minutes: when you arrive (or, arriving by a deadline, how early you
     * have to leave), allowing for reported delays, plus what the changes and walking are worth.
     * A walk all the way counts its minutes at half on the balanced order: no wait, no fare and
     * nothing to be delayed. Times are seconds since 2001, as in Swift, so near-ties break the
     * same way on both.
     */
    fun score(journey: Journey, arriveBy: Boolean, sort: SortOrder): Double {
        val allowance = allowance(journey)
        val time = if (arriveBy) -journey.departure.seconds + allowance else journey.arrival.seconds + allowance
        val walkMinute = if (sort == SortOrder.best && journey.isWalkOnly) sort.walkMinuteWeight / 2 else sort.walkMinuteWeight
        return time / 60 + sort.changeWeight * journey.changes.toDouble() + walkMinute * journey.walkingTime / 60
    }

    /**
     * `a` is no worse than `b` on time (by the timetable and allowing for reported delays), time on
     * the way, changes and walking, allowing for noise between sources, and is clearly better on at
     * least one.
     */
    fun dominates(a: Journey, b: Journey, arriveBy: Boolean): Boolean {
        if (a.id == b.id) return false
        // Beaten on the timetable and once delays are allowed for: the allowance is a guess, so it
        // can put a route lower but never hide one that's sooner on paper.
        val planned = if (arriveBy) a.departure.seconds - b.departure.seconds else b.arrival.seconds - a.arrival.seconds
        val timeGain = minOf(planned, planned + allowance(b) - allowance(a))
        // Less time on the way: a route that leaves later and gets in a little later isn't beaten.
        val tripGain = if (arriveBy) 0.0 else b.duration - a.duration
        val walkGain = b.walkingTime - a.walkingTime
        val noWorse = timeGain >= -timeTolerance && tripGain >= -timeTolerance && a.changes <= b.changes && walkGain >= -walkTolerance
        val better = timeGain > timeTolerance || tripGain > timeTolerance || a.changes < b.changes || walkGain > walkTolerance
        return noWorse && better
    }
}
