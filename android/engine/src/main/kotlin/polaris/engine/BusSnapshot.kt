package polaris.engine

import java.time.Instant
import java.util.Locale

/**
 * What TfL last said about the buses for one ride: the planned line and the others that would do.
 * It never changes; ask it about a moment, and check [isFresh] before trusting the minutes.
 */
data class BusSnapshot(
    val watch: BusWatch,
    /** The lines found on TfL's routes so far, the planned one first. */
    val lines: List<Line>,
    /** TfL's last answer, every line together. */
    val predictions: List<TfLBuses.Prediction>,
    /** When TfL last answered about any of the lines. */
    val updatedAt: Instant,
    /** Calls behind each bus, left out of the last answer: only for placing it on the road. */
    val passed: List<TfLBuses.Prediction> = emptyList(),
) {
    /** A watched line on TfL's route for it, from the stop you get on at to the one you get off at. */
    data class Line(
        val line: BusWatch.WatchedLine,
        val route: TfLBuses.Route,
        /** Null when none of the route's stops is the ride's. */
        val stopIndex: Int?,
        val endIndex: Int?,
        /** When TfL last answered about this line. Null on every line: they were all answered together. */
        val answeredAt: Instant? = null,
    ) {
        val stop: TfLBuses.Route.Stop? get() = stopIndex?.let(route.stops::getOrNull)
    }

    /** A bus still to reach the ride's stop. */
    data class Approach(
        val vehicleID: String,
        val lineID: String,
        val lineName: String,
        val destination: String,
        /** When it's due at [stop]. */
        val due: Instant,
        /** 1 when your stop is its next, 0 when it's due there now. */
        val stopsAway: Int,
        /** The stop it's coming up to. */
        val nextStopName: String,
        val stop: TfLBuses.Route.Stop,
        /** When it's due where you get off, once TfL looks that far ahead. */
        val arrival: Instant?,
    )

    /** Whether TfL answered recently enough at [at] to go by. */
    fun isFresh(at: Instant): Boolean = (at since updatedAt) <= FRESH_SECONDS

    /** When TfL answered about [line], or null where it hasn't. */
    private fun answered(line: Line): Instant? = line.answeredAt ?: updatedAt.takeIf { lines.none { it.answeredAt != null } }

    /** The same as [isFresh] for one line: with several, TfL can answer about one and not another. */
    fun isFresh(line: Line, at: Instant): Boolean = answered(line)?.let { (at since it) <= FRESH_SECONDS } ?: false

    /** The lines TfL has just said which buses are coming for: one of theirs it doesn't list isn't. */
    fun followed(at: Instant): Set<String> =
        lines.filter { it.stop != null && isFresh(it, at) }.map { Journey.normalise(it.line.lineName) }.toSet()

    /** The buses still to reach your stop, on any of the lines, soonest first. */
    fun approaching(at: Instant): List<Approach> =
        lines.flatMap { approaching(it, at) }.sortedBy { it.due }.distinctBy { it.vehicleID }

    private fun approaching(line: Line, at: Instant): List<Approach> {
        val stopIndex = line.stopIndex ?: return emptyList()
        val stop = line.stop ?: return emptyList()
        // One line's times gone old while the others' were kept up say nothing now. (With all of them
        // old, whoever asks says so.)
        val answered = answered(line)?.takeIf { isFresh(line, at) || !isFresh(at) } ?: return emptyList()
        return line.route.own(predictions).groupBy { it.vehicleID }.mapNotNull { (vehicle, times) ->
            val calls = times.mapNotNull { time -> line.route.indexOf(time.stopID)?.let { it to time.expected } }.sortedBy { it.first }
            val due = calls.firstOrNull { it.first == stopIndex }?.second ?: return@mapNotNull null
            val dueNow = due <= at
            // TfL leaves a bus out once it has gone, so one that was still to come is late, not gone,
            // until a newer answer says so. Only for a while: nothing newer may be coming.
            if (dueNow && (due <= answered || (at since due) > DUE_NOW_SECONDS)) return@mapNotNull null
            if (finishesShort(vehicle, times.first().destination, calls, line, answered)) return@mapNotNull null
            val next = if (dueNow) stopIndex else calls.first { it.second > at }.first
            Approach(
                vehicleID = vehicle,
                lineID = line.line.lineID,
                lineName = line.line.lineName,
                destination = times.first().destination,
                due = due,
                stopsAway = if (dueNow) 0 else stopIndex - next + 1,
                nextStopName = line.route.stops[next].name,
                stop = stop,
                arrival = line.endIndex?.let { end -> calls.firstOrNull { it.first == end }?.second },
            )
        }
    }

    /**
     * A bus TfL has no time for where you get off, though it would be well inside the half hour TfL
     * looks ahead: it turns or finishes before then. One with none past your own stop finishes there
     * if that's where it says it's going, or if TfL does list the stops after it for another of the line.
     */
    fun finishesShort(bus: TfLBuses.Bus, line: Line): Boolean {
        val answered = answered(line) ?: return false
        val calls = line.route.stops.mapIndexedNotNull { index, stop -> bus.due[stop.id]?.let { index to it } }
        return finishesShort(bus.id, bus.destination, calls, line, answered)
    }

    private fun finishesShort(vehicle: String, destination: String, calls: List<Pair<Int, Instant>>, line: Line, answered: Instant): Boolean {
        val end = line.endIndex ?: return false
        val stopIndex = line.stopIndex ?: return false
        val (last, due) = calls.lastOrNull() ?: return false
        if (last < stopIndex || last >= end) return false
        val stops = line.route.stops
        // It says so on the front, however far off it is: the name fits its last stop and none after it.
        if (isPlace(destination, stops[last].name) && stops.drop(last + 1).none { isPlace(destination, it.name) }) return true
        if ((due since answered) >= SURELY_LISTED_SECONDS) return false
        if (last > stopIndex) return true
        val later = stops.subList(last + 1, end + 1).map { it.id }.toSet()
        return line.route.own(predictions).any { it.vehicleID != vehicle && it.stopID in later }
    }

    /**
     * The same buses as departures for [ride]. TfL gives one time, so each is scheduled when it's
     * expected; one with no time yet where you get off is given as long as another of its line takes.
     */
    fun departures(ride: Leg, at: Instant): List<Departure> {
        val coming = approaching(at)
        val rideTimes = coming.mapNotNull { bus -> bus.arrival?.let { bus.lineID to (it since bus.due) } }.asReversed().toMap()
        val colors = lines.associate { it.line.lineID to it.line.lineColor }
        return coming.map { bus ->
            Departure(
                id = departureID(bus.vehicleID),
                line = bus.lineName,
                mode = LegMode.bus,
                lineColor = colors[bus.lineID] ?: ride.lineColor,
                headsign = bus.destination,
                stopName = bus.stop.name,
                stopCoordinate = bus.stop.coordinate,
                scheduled = bus.due,
                expected = bus.due,
                isRealtime = true,
                isCancelled = false,
                platform = bus.stop.letter,
                arrivalThere = bus.arrival ?: bus.due.plusSeconds(rideTimes[bus.lineID] ?: ride.duration),
            )
        }
    }

    /** Where [line]'s buses are on its road, for the map. */
    fun buses(line: Line, at: Instant): List<TfLBuses.Bus> =
        TfLBuses.buses(line.route, predictions + passed, at, observedAt = line.answeredAt ?: updatedAt)

    /** The bus a departure is, while it's still coming. */
    fun approach(departureID: String, at: Instant): Approach? = vehicle(departureID)?.let { id -> approaching(at).firstOrNull { it.vehicleID == id } }

    companion object {
        private const val TRACKED = "tfl-"

        /** A bus's destination names this stop: "Lewisham Station" for "Lewisham Station / Station Road". */
        private fun isPlace(destination: String, stop: String): Boolean {
            val going = words(destination)
            return if (going.isNotEmpty()) words(stop).containsAll(going) else destination.isNotEmpty() && destination.equals(stop, ignoreCase = true)
        }

        /** The words in a place name that say where it is, without the ones every stop has. */
        private fun words(name: String): Set<String> =
            name.lowercase(Locale.ROOT).split(Regex("[^\\p{L}]+")).filter { it.length >= 3 && it !in COMMON_WORDS }.toSet()

        private val COMMON_WORDS = setOf(
            "the", "and", "for", "via", "london", "station", "stn", "bus", "road", "street", "lane", "avenue", "stop", "centre", "center",
            "park", "high", "upper", "lower", "north", "south", "east", "west", "new",
        )

        /** The departure a bus is on a board, and back. */
        fun departureID(vehicleID: String): String = TRACKED + vehicleID
        fun vehicle(departureID: String): String? = if (departureID.startsWith(TRACKED)) departureID.drop(TRACKED.length) else null

        /** TfL's times are good for this long after it gave them. */
        const val FRESH_SECONDS = 120.0

        /** How long a bus that was still to come stays "due now" past its time: as long as a trip waits before calling one gone. */
        const val DUE_NOW_SECONDS = 60.0

        /** TfL lists a bus's stops half an hour ahead; times that end sooner than this end because the bus does. */
        const val SURELY_LISTED_SECONDS = 20 * 60.0
    }
}
