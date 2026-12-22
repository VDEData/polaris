package polaris.engine

import java.time.Instant
import kotlin.math.abs

// Ported from Polaris/Engine/BusSnapshot.swift and PlannedTrip.swift.

/**
 * The departure a ride is going for: the one picked for you, or the one you tapped. Kept whole, as
 * the same bus changes id when TfL starts (or stops) following it, and to go by while nobody can
 * say more.
 */
data class DeparturePick(
    /** As it last stood. */
    val departure: Departure,
    /** You tapped it, so it stays until it goes. */
    val byYou: Boolean = false,
    /** When it was last on a board. */
    val seen: Instant? = null,
) {
    val id: String get() = departure.id
    val line: String get() = departure.line
    val time: Instant get() = departure.expected

    /** The same departure on [board], as it stands now. */
    fun find(board: DepartureBoard): Departure? {
        board.departures.firstOrNull { it.id == id }?.let { return it }
        val key = Journey.normalise(line)
        // Another bus TfL is following is another bus, however close behind.
        val same = board.departures.filter { Journey.normalise(it.line) == key && !(departure.isTracked && it.isTracked) }
        same.minByOrNull { abs(it.expected since time) }?.takeIf { abs(it.expected since time) <= SAME_BUS_SECONDS }?.let { return it }
        // Picked off the timetable, and TfL now follows that line's buses: it is running late, and
        // is the first of them from its time on. A quarter of an hour on is another bus.
        return same.firstOrNull { it.isTracked && it.expected > time && it.expected <= time.plusSeconds(NOT_OUT_YET_SECONDS) }
    }

    /** Whether you can still go for it, by the board as it is now. */
    sealed interface Standing {
        data class On(val departure: Departure) : Standing
        /** Not on the board, which can't say it isn't coming. */
        data object Unseen : Standing
        data class Lost(val reason: PlannedTrip.Lost.Reason) : Standing
    }

    fun standing(board: DepartureBoard, now: Instant): Standing {
        find(board)?.let { found ->
            return when {
                found.isCancelled -> Standing.Lost(PlannedTrip.Lost.Reason.cancelled)
                found.hasGone(now) -> Standing.Lost(PlannedTrip.Lost.Reason.gone)
                else -> Standing.On(found)
            }
        }
        if (departure.hasGone(now)) return Standing.Lost(PlannedTrip.Lost.Reason.gone)
        val isFollowed = Journey.normalise(line) in board.followed
        val isOff = when {
            departure.isTracked -> isFollowed && (seen == null || (now since seen) >= MISSED_SECONDS)
            // TfL may not have picked up a timetable's bus yet, and nothing says it won't run. Due this
            // soon, one on a line TfL is following would be on the road by now.
            departure.mode == LegMode.bus -> isFollowed && time < now.plusSeconds(NOT_OUT_YET_SECONDS)
            else -> (board.departures.lastOrNull()?.expected ?: Instant.MIN) >= time
        }
        return if (isOff) Standing.Lost(PlannedTrip.Lost.Reason.notComing) else Standing.Unseen
    }

    /** The same choice, its time not moved enough to write down again. */
    fun isSettled(other: DeparturePick): Boolean = id == other.id && byYou == other.byYou && abs(time since other.time) < 15 &&
        (seen == other.seen || (seen != null && other.seen != null && abs(seen since other.seen) < 15))

    companion object {
        /** Two times this close on one line are the same bus. */
        const val SAME_BUS_SECONDS = 4 * 60.0

        /** One of TfL's answers can miss a bus out: it takes two running to say it isn't coming. */
        const val MISSED_SECONDS = 45.0
    }
}

/** A bus TfL is following, rather than one the timetable says will come. */
val Departure.isTracked: Boolean get() = isLive

/** Gone, with a minute's grace for doors closing and a board a little behind. */
fun Departure.hasGone(now: Instant): Boolean = expected.plusSeconds(TripTimeline.catchGrace) < now

/** It leaves before you could be at its stop, even running there. */
fun Departure.isTooSoon(reach: BusReach): Boolean = !reach.canCatch(expected, stop)

/** The same for [ride]'s own stop: [ready] is when you can be there at a walk, and [run] how many seconds sooner a run would have you there. */
fun Departure.isTooSoon(ride: Leg, ready: Instant, run: Double = 0.0): Boolean = isTooSoon(BusReach.of(ready, run, now = ready, at = ride.stop))

/** Walking, you'd be there after it has left; running, in time. Nobody's told to run for one that may not be coming. */
fun Departure.needsRun(reach: BusReach): Boolean = reportedClosed == null && reach.needsRun(expected, stop)

/** The stop a bus leaves from. */
val Departure.stop: BusReach.Stop? get() = if (mode == LegMode.bus) BusReach.Stop.of(stopCoordinate, platform) else null

/** The stop a bus ride leaves from. */
val Leg.stop: BusReach.Stop? get() = if (mode == LegMode.bus) start?.let { BusReach.Stop.of(it, platform) } else null

/**
 * Metres from [ride]'s own stop to the one this leaves from, where it's another stop. The letters
 * on their flags settle it; without them, sources put one stop up to 60 m apart.
 */
fun Departure.otherStop(ride: Leg): Double? = stop?.let { stop -> ride.start?.let { otherStop(BusReach.Stop.of(it, ride.platform), stop) } }

private fun otherStop(own: BusReach.Stop, other: BusReach.Stop): Double? {
    val metres = own.at.distance(other.at)
    if (metres >= 1_000) return null
    if (own.letter != null && other.letter != null) return if (own.letter == other.letter) null else metres
    return metres.takeIf { it > SAME_STOP_METRES }
}

/** The walk on to that stop, in seconds at a walking pace along streets. */
fun Departure.extraWalk(ride: Leg): Double = otherStop(ride)?.let(::streetWalk) ?: 0.0

/** The walk from the stop another one leaves from. */
fun Departure.extraWalk(other: Departure): Double = stop?.let { extraWalk(BusReach.Stop.of(other.stopCoordinate, other.platform), it) } ?: 0.0

/** The walk on from one bus stop to another: the same rule for the buses on the map. */
internal fun extraWalk(own: BusReach.Stop, other: BusReach.Stop): Double = otherStop(own, other)?.let(::streetWalk) ?: 0.0

private fun streetWalk(metres: Double): Double = metres * ALONG_STREETS / Connection.walkingSpeed

/** How much further it is along the streets than in a straight line. */
internal const val ALONG_STREETS = 1.3

/** Two sources can put one stop this far apart. */
private const val SAME_STOP_METRES = 60.0

/** The letter on a bus stop's flag: "e" from "E", "Stop E" or "stop e". */
internal fun flag(platform: String): String? =
    platform.lowercase().replace("stop", "").filter(::isLetterOrNumber).ifEmpty { null }

/** How far ahead TfL lists a line's buses: half an hour, from the first stop of a route to the last. */
internal const val LIVE_COVER_SECONDS = 28 * 60L

/** Further off than this, a bus TfL isn't following may be one that hasn't started its run. */
private const val NOT_OUT_YET_SECONDS = 15 * 60L

/** A live bus this much later than the timetable's is still that bus. */
private const val LATE_BUS_SECONDS = 6 * 60.0

/**
 * A ride's departures from TfL's [live] buses, with the timetable after them. As far ahead as TfL
 * looks, the buses it follows are the ones really coming, so the timetable's for the same line are
 * left out: they are the same buses, or buses that aren't running. Later ones follow on, not marked
 * live, so what missing the last live bus costs is still there to see. A line TfL has nothing for
 * keeps its timetable.
 */
fun DepartureBoard.Companion.merging(live: List<Departure>, ride: Leg, timetable: DepartureBoard?, now: Instant): DepartureBoard {
    val last = live.groupBy { Journey.normalise(it.line) }.mapValues { (_, buses) -> buses.maxOf { it.expected } }
    /** The plan's own, far enough off that it may not have set out yet, and none of the live ones is it. */
    fun hasNotSetOut(departure: Departure): Boolean {
        if (departure.id != timetable?.plannedId || departure.expected <= now.plusSeconds(NOT_OUT_YET_SECONDS)) return false
        val followed = nearest(departure.expected, departure.line, live) ?: return true
        return (followed.expected since departure.expected) > LATE_BUS_SECONDS
    }
    val after = timetable?.departures.orEmpty().filter { departure ->
        val end = last[Journey.normalise(departure.line)]
        departure.mode != LegMode.bus || end == null || hasNotSetOut(departure) ||
            departure.expected > maxOf(end.plusSeconds(5 * 60), now.plusSeconds(LIVE_COVER_SECONDS))
    }
    val all = (live + after).sortedBy { it.expected }
    return DepartureBoard(
        stopName = live.firstOrNull()?.stopName ?: timetable?.stopName ?: ride.fromName,
        departures = all,
        plannedId = nearest(timetable?.planned?.expected ?: ride.departure, ride.line, all.filter { !it.isCancelled })?.id,
        alerts = timetable?.alerts.orEmpty(),
        isLiveOnly = timetable == null,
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
    return departures.filter { key != null && Journey.normalise(it.line) == key && it.expected >= early && it.expected <= target.plusSeconds(LATE_BUS_SECONDS) }.minByOrNull(::gap)
        ?: departures.filter { it.expected >= target }.minByOrNull { it.expected }
        ?: departures.filter { it.expected >= early }.minByOrNull(::gap)
}

/**
 * The board with the departure you tapped, by the last time it had, where it isn't listed and
 * nothing says it isn't coming: one of TfL's answers can miss a bus out. Null where it's listed, or lost.
 */
fun DepartureBoard.keeping(pick: DeparturePick, now: Instant): DepartureBoard? {
    if (!pick.byYou || pick.standing(this, now) != DeparturePick.Standing.Unseen) return null
    val last = pick.departure.copy(isRealtime = false)
    return copy(departures = (departures + last).sortedBy { it.expected }, plannedId = last.id, isInsisted = true)
}

/** The board with [pick] as the one the ride is going for, where it's still on it. */
fun DepartureBoard.going(pick: DeparturePick?): DepartureBoard =
    pick?.find(this)?.let { copy(plannedId = it.id, isInsisted = pick.byYou) } ?: this
