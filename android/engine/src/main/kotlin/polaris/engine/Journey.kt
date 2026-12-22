package polaris.engine

import java.text.Normalizer
import java.time.Instant
import java.util.UUID
import kotlin.math.roundToInt

// Ported from Polaris/Models/Journey.swift. Names and behaviour follow the Swift so the two
// platforms stay comparable; the shared expectations in PolarisTests/Fixtures keep them honest.

@Suppress("EnumEntryName")
enum class ProviderID(val displayName: String, val badge: String, val mergePriority: Int) {
    // Declared in Swift's order: `ProviderID.allCases` orders a card's providers.
    google("Google", "G", 1),
    tfl("TfL", "TfL", 0),
    transitous("Transitous", "Tr", 2),
    apple("Apple", "A", 3),
}

/** Which provider found a journey, and with which of its query variants ("Fewer changes", "Rail only", ...). */
data class SourceTag(val provider: ProviderID, val variant: String)

@Suppress("EnumEntryName")
enum class LegMode(val label: String) {
    walk("Walk"), bus("Bus"), tube("Underground"), rail("Rail"), overground("Overground"),
    elizabeth("Elizabeth line"), dlr("DLR"), tram("Tram"), ferry("Boat"), cableCar("Cable car"),
    coach("Coach"), cycle("Cycle"), other("Transit");

    val isTransit: Boolean get() = this != walk && this != cycle

    /**
     * Coarse grouping for matching across sources, which disagree on whether the
     * Elizabeth line is "rail" or "subway" and the Overground "rail" or "overground".
     */
    val family: String
        get() = when (this) {
            rail, overground, elizabeth, tube, dlr, tram -> "rail"
            bus, coach -> "road"
            else -> name
        }

    /**
     * Sources describe the Elizabeth line, DLR and Overground as generic rail or
     * subway; their names say which they really are.
     */
    fun refined(line: String?, agency: String?): LegMode {
        val text = "${line ?: ""} ${agency ?: ""}".lowercase()
        if ("elizabeth" in text) return elizabeth
        if ("dlr" in text || "docklands" in text) return dlr
        if ("overground" in text) return overground
        if (line != null && Journey.normalise(line) in LineColors.overgroundLines) return overground
        if ("london underground" in text && this == rail) return tube
        return this
    }
}

/** sRGB colour from a provider's hex string. */
data class RGB(val r: Double, val g: Double, val b: Double) {
    /** Relative luminance, to pick legible text on a line pill. */
    val luminance: Double get() = 0.2126 * r + 0.7152 * g + 0.0722 * b

    companion object {
        fun hex(hex: String?): RGB? {
            var s = hex?.trim { it == ' ' || it == '\t' } ?: return null
            if (s.isEmpty()) return null
            if (s.startsWith("#")) s = s.drop(1)
            if (s.length != 6) return null
            val v = s.toUIntOrNull(16)?.toLong() ?: return null
            return RGB(((v shr 16) and 0xFF) / 255.0, ((v shr 8) and 0xFF) / 255.0, (v and 0xFF) / 255.0)
        }
    }
}

data class Leg(
    val id: String = UUID.randomUUID().toString(),
    val mode: LegMode,
    /** "Northern", "25", "Thameslink". Null for walking. */
    val line: String? = null,
    val lineColor: RGB? = null,
    val headsign: String? = null,
    val fromName: String,
    val toName: String,
    val departure: Instant,
    val arrival: Instant,
    val stopCount: Int? = null,
    val distanceMeters: Double? = null,
    val path: List<Coordinate> = emptyList(),
    val isRealtime: Boolean = false,
    /** Platform or stand at the boarding stop, where the source knows it. */
    val platform: String? = null,
    /** Stops called at between boarding and alighting, in order. */
    val intermediateStops: List<String> = emptyList(),
    /** Other buses that do this ride just as well, at most [MAX_ALTERNATIVES]: whichever comes first will do. */
    val alternativeLines: List<AlternativeLine> = emptyList(),
    /** What was said about this ride in the journey itself. */
    val reports: List<Report> = emptyList(),
) {
    /** Something its source said about a ride in the journey itself, in the operator's words. */
    data class Report(
        /** "Planned work on the 73", "Planned work at Bank". */
        val title: String,
        val detail: String,
        /** About its line, rather than a stop on the way. */
        val isLine: Boolean,
    )

    /** Another bus for the same ride, with its own stops when it leaves from a different one nearby. */
    data class AlternativeLine(
        val line: String,
        val lineColor: RGB? = null,
        val headsign: String? = null,
        val fromName: String? = null,
        val start: Coordinate? = null,
        val end: Coordinate? = null,
    )

    /** Every line that will do for this ride, the planned one first, each once: "244", "380". */
    val allLines: List<String>
        get() = (listOfNotNull(line) + alternativeLines.map { it.line }).filter { it.isNotEmpty() }.distinctBy(Journey::normalise)

    /** The other lines that leave from a different stop to the planned one: a little way off, or with another name. */
    val fromOtherStops: List<AlternativeLine>
        get() = alternativeLines.filter { other ->
            val name = other.fromName?.takeIf { it.isNotEmpty() } ?: return@filter false
            val far = other.start?.let { there -> start?.let { it.distance(there) > LiveBusStore.SAME_STOP_METRES } } ?: false
            far || NetworkStatus.stationKey(name) != NetworkStatus.stationKey(fromName)
        }

    /** This ride's own line as another ride would list it, or null for a ride with no line. */
    internal val asAlternative: AlternativeLine?
        get() = line?.takeIf { it.isNotEmpty() }?.let { AlternativeLine(it, lineColor, headsign, fromName.ifEmpty { null }, start, end) }

    /** This ride with [others] added to its lines: only the ones it hasn't got, up to [MAX_ALTERNATIVES] in all. */
    fun withAlternatives(others: List<AlternativeLine>): Leg {
        val seen = allLines.map(Journey::normalise).toMutableSet()
        val list = alternativeLines.toMutableList()
        for (other in others) {
            if (list.size >= MAX_ALTERNATIVES) break
            if (other.line.isNotEmpty() && seen.add(Journey.normalise(other.line))) list += other
        }
        return if (list.size == alternativeLines.size) this else copy(alternativeLines = list)
    }

    /** Seconds, as Swift's `TimeInterval`. */
    val duration: Double get() = arrival.seconds - departure.seconds

    /** A walk of nothing ("Walk 0 min, 10 m"): the stop is right where you start, change or finish. */
    val isNoWalk: Boolean get() = !mode.isTransit && duration < 30 && (distanceMeters ?: 0.0) < 50

    val start: Coordinate? get() = path.firstOrNull()
    val end: Coordinate? get() = path.lastOrNull()

    companion object {
        /** As many other lines as the live map can follow beside the planned one. */
        const val MAX_ALTERNATIVES = 4
    }
}

data class Journey(
    val id: String = UUID.randomUUID().toString(),
    val departure: Instant,
    val arrival: Instant,
    val legs: List<Leg>,
    val sources: List<SourceTag>,
    /** e.g. "£2.80", when the source could price every leg. */
    val fare: String? = null,
    val hasDisruption: Boolean = false,
    /** What TfL reports about the lines and stations this journey uses. */
    val notices: List<ServiceNotice> = emptyList(),
) {
    /** A reported closure means this journey probably won't work as planned. */
    val isBlocked: Boolean get() = notices.any { it.severity == ServiceNotice.Severity.closed }
    val worstNotice: ServiceNotice? get() = notices.maxByOrNull { it.severity }

    /** Why this journey can't run as planned: the first ride's closure, in the order you'd meet it. */
    val notRunning: ServiceNotice?
        get() = legs.firstNotNullOfOrNull { leg -> notices.firstOrNull { it.leg == leg.id && it.severity == ServiceNotice.Severity.closed } }
            ?: notices.firstOrNull { it.severity == ServiceNotice.Severity.closed }

    /** No ride at all: a walk the whole way. */
    val isWalkOnly: Boolean get() = transitLegs.isEmpty()

    val duration: Double get() = arrival.seconds - departure.seconds
    val transitLegs: List<Leg> get() = legs.filter { it.mode.isTransit }

    /** The legs that are a step of their own, by index: every one but a walk of nothing beside a ride. */
    val steps: List<Int> get() = legs.indices.filter { isWalkOnly || !legs[it].isNoWalk }

    /**
     * This journey with each of its rides changed by [change], given the same ride of [other], or
     * as it is when the two don't have the same number of rides.
     */
    internal fun withRides(other: Journey, change: (mine: Leg, theirs: Leg) -> Leg): Journey {
        val theirs = other.transitLegs
        if (theirs.size != transitLegs.size) return this
        val next = theirs.iterator()
        return copy(legs = legs.map { if (it.mode.isTransit) change(it, next.next()) else it })
    }

    /** Minutes on foot before the first ride, or null when it starts at the stop. */
    val walkToFirstRide: Int?
        get() = legs.takeWhile { !it.mode.isTransit }.filter { it.mode == LegMode.walk }.sumOf { it.duration }
            .takeIf { it > 0 && !isWalkOnly }?.let { maxOf(1, (it / 60).roundToInt()) }

    val changes: Int get() = maxOf(0, transitLegs.size - 1)
    val walkingTime: Double get() = legs.filter { it.mode == LegMode.walk }.fold(0.0) { sum, leg -> sum + leg.duration }
    val isRealtime: Boolean get() = legs.any { it.isRealtime }
    val providers: List<ProviderID> get() = sources.map { it.provider }.distinct()

    /** Same sequence of lines = same journey, whichever source found it. */
    val routeSignature: String
        get() {
            val parts = transitLegs.map { "${it.mode.family}:${normalise(it.line ?: it.mode.name)}" }
            return if (parts.isEmpty()) "walk" else parts.joinToString(">")
        }

    /** First boarding time, used to tell apart the same route on different departures. */
    val firstBoarding: Instant get() = transitLegs.firstOrNull()?.departure ?: departure

    companion object {
        fun normalise(line: String): String =
            Normalizer.normalize(line.lowercase(), Normalizer.Form.NFC)
                .replace("&", "and")
                .replace(" line", "")
                .filter(::isLetterOrNumber)
    }
}

/**
 * Text compared as Swift's `<` compares it: canonically equivalent strings are equal, and order
 * is by Unicode scalar value. So both sides are put in NFC and compared code point by code point
 * (Kotlin's own `compareTo` goes by UTF-16 unit, which differs past U+FFFF and for decomposed
 * accents).
 */
object Text {
    fun compare(a: String, b: String): Int {
        val x = Normalizer.normalize(a, Normalizer.Form.NFC).codePoints().toArray()
        val y = Normalizer.normalize(b, Normalizer.Form.NFC).codePoints().toArray()
        for (i in 0 until minOf(x.size, y.size)) if (x[i] != y[i]) return x[i].compareTo(y[i])
        return x.size.compareTo(y.size)
    }
}

/** Swift's `Character.isLetter || isNumber`: numbers include ½ and Roman numerals, not just digits. */
internal fun isLetterOrNumber(c: Char): Boolean = c.isLetter() || when (Character.getType(c).toByte()) {
    Character.DECIMAL_DIGIT_NUMBER, Character.LETTER_NUMBER, Character.OTHER_NUMBER -> true
    else -> false
}

/** Seconds since 1 January 2001, Swift's `timeIntervalSinceReferenceDate`, so scores match to the bit. */
internal val Instant.seconds: Double get() = (epochSecond - 978_307_200L).toDouble() + nano / 1e9

internal fun Instant.plusSeconds(seconds: Double): Instant =
    plusNanos(Math.round(seconds * 1e9))

/** Something reported wrong on the network that touches one leg of a journey. */
data class ServiceNotice(
    /** "Canary Wharf part closed (Elizabeth line)", "Minor delays on the Jubilee". */
    val title: String,
    /** The operator's own words. */
    val detail: String,
    val severity: Severity,
    val source: ProviderID,
    val leg: String,
    /** The part of the line it covers, when TfL names one: "Ealing Broadway to White City". */
    val section: String? = null,
    /**
     * About a closure or suspension (of part of a line, or a station), whatever it means for this
     * ride: never shown as merely worth knowing.
     */
    val isClosure: Boolean? = null,
) {
    @Suppress("EnumEntryName")
    enum class Severity {
        /** Worth knowing. */
        minor,
        /** Expect it to take longer. */
        delays,
        /** The journey probably won't work as planned. */
        closed,
    }

    /**
     * The operator's words without the line or station they open with ("PICCADILLY LINE: "),
     * which the screen already shows: "No service between Rayners Lane and Uxbridge while we fix a
     * signal failure." The first sentence only with [firstSentence].
     */
    fun reason(firstSentence: Boolean = false): String = reason(detail.ifEmpty { title }, firstSentence)

    companion object {
        private val abbreviations = listOf("St", "Rd", "Ave")

        fun reason(words: String, firstSentence: Boolean = false): String {
            var text = words.trim()
            // "PICCADILLY LINE: …", "District Line: …", "BURNT OAK STATION: …", "Canary Wharf: …".
            val colon = text.indexOf(':')
            if (colon in 0..40 && text.take(colon).none { it in ".,;" }) text = text.drop(colon + 1).trim()
            if (firstSentence) {
                // A full stop then a capital ends a sentence, unless it's an abbreviation ("St. Pancras").
                var stop = text.indexOf('.')
                while (stop >= 0 && stop < text.lastIndex) {
                    val next = text.drop(stop + 1)
                    if (next.startsWith(" ") && next.trimStart().firstOrNull()?.isUpperCase() == true &&
                        text.take(stop).substringAfterLast(' ') !in abbreviations
                    ) {
                        text = text.take(stop)
                        break
                    }
                    stop = text.indexOf('.', stop + 1)
                }
                // One sentence, without its full stop, to sit after "Not running: ".
                if (text.endsWith(".") && abbreviations.none { text.endsWith("$it.") }) text = text.dropLast(1)
            }
            return text.replaceFirstChar { it.uppercase() }
        }
    }
}

data class Coordinate(val latitude: Double, val longitude: Double) {
    /** "lat,lon", the form every provider takes, always as plain decimals. */
    val pair: String get() = "${plain(latitude)},${plain(longitude)}"

    companion object {
        /**
         * Kotlin writes a longitude just off the Greenwich meridian as "-2.0E-5"; providers want
         * "-0.00002". Same digits, decimal point moved: the same steps as Swift's `Coordinate.plain`.
         */
        fun plain(value: Double): String {
            val text = value.toString()
            val e = text.indexOfFirst { it == 'e' || it == 'E' }
            if (e < 0) return text
            val exponent = text.substring(e + 1).toInt()
            var mantissa = text.substring(0, e)
            val negative = mantissa.startsWith("-")
            if (negative) mantissa = mantissa.drop(1)
            val parts = mantissa.split(".")
            val whole = parts[0]
            val fraction = if (parts.size > 1) parts[1] else ""
            var digits = whole + fraction
            var point = whole.length + exponent
            if (point <= 0) {
                digits = "0".repeat(1 - point) + digits
                point = 1
            } else if (point > digits.length) {
                digits += "0".repeat(point - digits.length)
            }
            val after = digits.drop(point).trimEnd('0')
            return (if (negative) "-" else "") + digits.take(point) + "." + after.ifEmpty { "0" }
        }
    }
}

data class Place(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val subtitle: String? = null,
    val coordinate: Coordinate,
    /** Resolved from GPS at search time rather than picked from search. */
    val isCurrentLocation: Boolean = false,
)

sealed interface TimeMode {
    data object LeaveNow : TimeMode
    data class DepartAt(val at: Instant) : TimeMode
    data class ArriveBy(val at: Instant) : TimeMode

    val date: Instant
        get() = when (this) {
            LeaveNow -> Instant.now()
            is DepartAt -> at
            is ArriveBy -> at
        }

    val isArriveBy: Boolean get() = this is ArriveBy
}

data class JourneyQuery(val origin: Place, val destination: Place, val time: TimeMode)
