package polaris.engine

import java.time.Instant
import kotlin.math.abs

// Ported from Polaris/Engine/BusSnapshot.swift and PlannedTrip.swift.

/**
 * The departure a ride is going for: enough to find it again on the next board, which may know the
 * same bus by TfL's number rather than the timetable's.
 */
data class DeparturePick(
    val id: String,
    val line: String,
    val time: Instant,
    /** You tapped it, so it stays until it goes. */
    val byYou: Boolean = false,
) {
    constructor(departure: Departure, byYou: Boolean = false) : this(departure.id, departure.line, departure.expected, byYou)

    /** The same departure on [board], as it stands now. */
    fun find(board: DepartureBoard): Departure? {
        board.departures.firstOrNull { it.id == id }?.let { return it }
        val key = Journey.normalise(line)
        val wasTracked = BusSnapshot.vehicle(id) != null
        // Another bus TfL is following is another bus, however close behind.
        val same = board.departures.filter { Journey.normalise(it.line) == key && !(wasTracked && it.isTracked) }
        same.minByOrNull { abs(it.expected since time) }?.takeIf { abs(it.expected since time) <= SAME_BUS_SECONDS }?.let { return it }
        // Picked off the timetable, and TfL now follows that line's buses: it is running late, and
        // is the first of them from its time on.
        return same.firstOrNull { it.isTracked && it.expected > time }
    }

    /** The same choice, its time not moved enough to write down again. */
    fun isSettled(other: DeparturePick): Boolean = id == other.id && byYou == other.byYou && abs(time since other.time) < 15

    companion object {
        /** Two times this close on one line are the same bus. */
        const val SAME_BUS_SECONDS = 4 * 60.0
    }
}

/** A bus TfL is following, rather than one the timetable says will come. */
val Departure.isTracked: Boolean get() = BusSnapshot.vehicle(id) != null

/** Gone, with a minute's grace for doors closing and a board a little behind. */
fun Departure.hasGone(now: Instant): Boolean = expected.plusSeconds(StaleResults.GRACE_SECONDS) < now

/**
 * Metres from [ride]'s own stop to the one this leaves from, where it's another stop. The letters
 * on their flags settle it; without them, sources put one stop up to 60 m apart.
 */
fun Departure.otherStop(ride: Leg): Double? {
    val start = ride.start
    if (start == null || mode != LegMode.bus) return null
    val metres = start.distance(stopCoordinate)
    if (metres >= 1_000) return null
    val own = ride.platform?.let(::flag)
    val other = platform?.let(::flag)
    if (own != null && other != null) return if (own == other) null else metres
    return metres.takeIf { it > 60 }
}

/** The walk on to that stop, in seconds at a walking pace along streets. */
fun Departure.extraWalk(ride: Leg): Double = otherStop(ride)?.let { it * 1.3 / Connection.walkingSpeed } ?: 0.0

/** The letter on a bus stop's flag: "e" from "E", "Stop E" or "stop e". */
private fun flag(platform: String): String? =
    platform.lowercase().replace("stop", "").filter(::isLetterOrNumber).ifEmpty { null }

/** How far ahead TfL lists a line's buses: half an hour, from the first stop of a route to the last. */
internal const val LIVE_COVER_SECONDS = 28 * 60L

/**
 * A ride's departures from TfL's [live] buses, with the timetable after them. As far ahead as TfL
 * looks, the buses it follows are the ones really coming, so the timetable's for the same line are
 * left out: they are the same buses, or buses that aren't running. Later ones follow on, not marked
 * live, so what missing the last live bus costs is still there to see. A line TfL has nothing for
 * keeps its timetable.
 */
fun DepartureBoard.Companion.merging(live: List<Departure>, ride: Leg, timetable: DepartureBoard?, now: Instant): DepartureBoard {
    val last = live.groupBy { Journey.normalise(it.line) }.mapValues { (_, buses) -> buses.maxOf { it.expected } }
    val after = timetable?.departures.orEmpty().filter { departure ->
        val end = last[Journey.normalise(departure.line)]
        departure.mode != LegMode.bus || end == null || departure.expected > maxOf(end.plusSeconds(5 * 60), now.plusSeconds(LIVE_COVER_SECONDS))
    }
    val all = (live + after).sortedBy { it.expected }
    return DepartureBoard(
        stopName = live.firstOrNull()?.stopName ?: timetable?.stopName ?: ride.fromName,
        departures = all,
        plannedId = nearest(timetable?.planned?.expected ?: ride.departure, ride.line, all.filter { !it.isCancelled })?.id,
        alerts = timetable?.alerts.orEmpty(),
    )
}

/**
 * Which departure the plan means, when nothing has been picked: one of the ride's own [line] within
 * a few minutes of the planned time (so an earlier bus of another line that can't be reached on foot
 * never stands in for it), failing that the first to come after it.
 */
internal fun nearest(target: Instant, line: String?, departures: List<Departure>): Departure? {
    val key = line?.let(Journey::normalise)
    val early = target.plusSeconds(-DeparturePick.SAME_BUS_SECONDS)
    fun gap(departure: Departure) = abs(departure.expected since target)
    return departures.filter { key != null && Journey.normalise(it.line) == key && it.expected >= early && it.expected <= target.plusSeconds(6 * 60) }.minByOrNull(::gap)
        ?: departures.filter { it.expected >= target }.minByOrNull { it.expected }
        ?: departures.filter { it.expected >= early }.minByOrNull(::gap)
}
