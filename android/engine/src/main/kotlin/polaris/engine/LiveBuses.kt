package polaris.engine

import java.time.Instant
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * TfL's live buses for the trip being travelled ([LiveRides]): the times at your stop, and once
 * you're aboard which bus is yours, the stops left on it and when it gets there. It keeps the ride
 * up through [rides], as the route's page does, so what the page last knew carries on into Go and
 * TfL is asked once for both. One per trip: it remembers which bus you're on.
 * Ported from the Go half of Polaris/Services/LiveBusStore.swift.
 */
class LiveBuses(
    private val rides: RideTimes,
    private val timetable: (Leg) -> DepartureBoard?,
    private val appKey: () -> String?,
    /** Where you are, as Go last heard. */
    private val whereYouAre: () -> LiveTrip.Fix?,
) : LiveRides {
    /** The bus you were last seen on, and the ride and boarding that was for. */
    private var yours: Triple<String, String?, String>? = null
    private var worked: Pair<List<Any?>, Pair<BusSnapshot.Line, TfLBuses.Bus>?>? = null
    private var asking = false
    /** What was last asked about, and when there's more to hear: as the map does, so the sign's minutes and the bus's change together. */
    private var asked: Pair<BusWatch, Instant>? = null

    private fun snapshot(ride: Leg, now: Instant): BusSnapshot? = BusWatch.fromLeg(ride)?.let(rides::snapshot)?.takeIf { it.isFresh(now) }

    override suspend fun follow(ride: Leg, now: Instant) {
        val watch = BusWatch.fromLeg(ride, isGoMode = true, extraLines = timetable(ride)?.alternativeBusLines(ride).orEmpty()) ?: return
        if (asking || asked?.let { (last, due) -> last == watch && now < due } == true) return
        asking = true
        try {
            rides.refresh(listOf(watch), appKey(), now)
        } finally {
            asked = watch to now.plusSeconds(rides.waitSeconds(listOf(watch)))
            asking = false
        }
    }

    override fun board(ride: Leg, timetable: DepartureBoard?, now: Instant): DepartureBoard? =
        if (ride.mode != LegMode.bus || !TripPlanner.isSoon(ride, now)) timetable else rides.board(ride, timetable, now)

    override fun arrival(ride: Leg, on: Departure?, now: Instant): Instant? =
        bus(ride, on, now)?.let { (line, bus) -> line.endIndex?.let { bus.due[line.route.stops[it].id] } }

    override fun stops(ride: Leg, on: Departure?, now: Instant): LiveRides.Stops? {
        val (line, bus) = bus(ride, on, now) ?: return null
        val end = line.endIndex ?: return null
        return LiveRides.Stops(max(0, end - bus.nextStop), line.route.stops.getOrNull(bus.nextStop)?.name)
    }

    override fun aboard(ride: Leg, on: Departure?, now: Instant): Departure? {
        val (line, bus) = bus(ride, on, now) ?: return null
        return Departure(
            id = BusSnapshot.departureID(bus.id), line = line.line.lineName, mode = LegMode.bus,
            lineColor = line.line.lineColor ?: ride.lineColor, headsign = bus.destination,
            stopName = line.stop?.name ?: ride.fromName, stopCoordinate = line.stop?.coordinate ?: ride.start ?: bus.coordinate,
            scheduled = on?.expected ?: now, expected = on?.expected ?: now, isRealtime = true, isCancelled = false, platform = line.stop?.letter,
            arrivalThere = line.endIndex?.let { bus.due[line.route.stops[it].id] },
        )
    }

    override fun movesWithYou(ride: Leg, fix: LiveTrip.Fix, now: Instant): Boolean =
        ride.mode == LegMode.bus && snapshot(ride, now)?.besideYou(fix.coordinate, null, now) != null

    override fun roads(ride: Leg): List<BoardingDetector.RoadPath> {
        val snapshot = BusWatch.fromLeg(ride)?.let(rides::snapshot) ?: return emptyList()
        return snapshot.lines.filter { it.line.lineID != snapshot.watch.lineID }.mapNotNull { line ->
            line.stopIndex?.let { line.route.legPath(it, line.endIndex) }?.takeIf { it.size > 1 }?.let { BoardingDetector.RoadPath(line.line.lineName, it) }
        }
    }

    /**
     * The bus you're on. Asked for many times in one look (the timeline, the card, the map), and
     * each answer goes through every bus on the road, so it's worked out once for each thing it goes by.
     */
    private fun bus(ride: Leg, on: Departure?, now: Instant): Pair<BusSnapshot.Line, TfLBuses.Bus>? {
        if (ride.mode != LegMode.bus) return null
        val snapshot = snapshot(ride, now) ?: return null
        val near = whereYouAre()?.takeIf { (now since it.at) <= LiveTrip.RIDE_FIX_SECONDS }?.coordinate
        val key = listOf(ride.id, on?.id, now, near, snapshot.updatedAt, snapshot.lines.size)
        worked?.let { (was, bus) -> if (was == key) return bus }
        val last = yours?.takeIf { it.first == ride.id && it.second == on?.id }?.third
        val found = snapshot.yours(near, last, on?.let { BusSnapshot.vehicle(it.id) }, now)
        if (found != null) yours = Triple(ride.id, on?.id, found.second.id)
        worked = key to found
        return found
    }
}

/** The bus of [ride], live where TfL is following it, with the timetable after: what the page and Go both show. */
fun RideTimes.board(ride: Leg, timetable: DepartureBoard?, now: Instant): DepartureBoard? {
    val snapshot = BusWatch.fromLeg(ride)?.let(::snapshot)?.takeIf { it.isFresh(now) } ?: return timetable
    val live = snapshot.departures(ride, now)
    val board = if (live.isEmpty()) timetable else DepartureBoard.merging(live, ride, timetable, now)
    return board?.copy(followed = snapshot.followed(now))
}

private typealias Found = Pair<BusSnapshot.Line, TfLBuses.Bus>

/** One line's times gone old while another's were kept up say nothing about where its buses are. */
private fun BusSnapshot.onTheRoad(now: Instant): List<Found> =
    lines.filter { isFresh(it, now) || !isFresh(now) }.flatMap { line -> buses(line, now).filter { !it.waiting }.map { line to it } }

/** It has been by your stop. */
private val Found.hasLeft: Boolean get() = second.nextStop > (first.stopIndex ?: Int.MAX_VALUE)

/**
 * Metres from the bus to you, along its road only when you're close to that road, so a bus on a
 * parallel street never counts as level with you.
 */
private fun Found.distance(to: Coordinate): Double {
    val direct = second.coordinate.distance(to)
    val along = second.alongPath ?: return direct
    val here = PathProgress.locate(to, first.route.path)?.takeIf { it.distanceFromPath <= BESIDE_ROAD_METRES } ?: return direct
    return min(direct, abs(along - here.distanceAlong))
}

/**
 * The bus you're most likely on, out of the planned line's and the others you could take: one that
 * has left your stop before one still coming to it. [last] is the one it was a moment ago, kept to
 * in a bunch so it doesn't flicker, and let go of once it's away down another road with a bus right
 * beside you; [chosen] is the one you got on, as far as anyone knows.
 */
internal fun BusSnapshot.yours(near: Coordinate?, last: String?, chosen: String?, now: Instant): Pair<BusSnapshot.Line, TfLBuses.Bus>? {
    val all = onTheRoad(now)
    // Between where you get on and off, give or take a stop.
    val between = all.filter { (line, bus) -> bus.nextStop >= (line.stopIndex ?: 0) - 1 && (line.endIndex == null || bus.nextStop <= line.endIndex + 1) }
    val pool = between.ifEmpty { all }
    val left = pool.filter { it.hasLeft }
    fun nearest(among: List<Found>, within: Double, but: String? = null): Pair<Found, Double>? =
        near?.let { here -> among.filter { it.second.id != but }.map { it to it.distance(here) }.minByOrNull { it.second }?.takeIf { it.second < within } }

    pool.firstOrNull { it.second.id == last }?.let { locked ->
        if (near == null) return locked
        val away = locked.distance(near)
        val other = nearest(left, Double.MAX_VALUE, but = locked.second.id)
        if (!locked.hasLeft && other != null && other.second < 180) return other.first
        if (away <= 220) return locked
        if (other != null && other.second < 120 && other.second + 80 < away) return other.first
        if (away <= 450) return locked
        return nearest(left.ifEmpty { pool }, 180.0)?.first
    }
    pool.firstOrNull { it.second.id == chosen }?.let { mine ->
        val atStop = mine.first.stopIndex ?: 0
        if (near == null) {
            if (mine.second.nextStop >= atStop) return mine
        } else {
            val away = mine.distance(near)
            val other = nearest(left, Double.MAX_VALUE, but = mine.second.id)
            if (mine.second.nextStop > atStop && away <= 260) return if (other != null && other.second < 120 && away > 180) other.first else mine
            // Not at your stop yet: only with nothing that has left it nearby.
            if (mine.second.nextStop >= atStop && away <= 260 && (other == null || other.second > 260)) return mine
        }
    }
    return (nearest(left, 260.0) ?: nearest(pool, 260.0))?.first
}

/** A bus that has left your stop and is right by you: it bears out that you're on it, crawling in traffic. */
internal fun BusSnapshot.besideYou(near: Coordinate, chosen: String?, now: Instant): TfLBuses.Bus? =
    onTheRoad(now).filter { it.hasLeft }.map { it.second to it.distance(near) }.filter { it.second <= 250 }
        .minByOrNull { (bus, metres) -> metres - if (bus.id == chosen) 60 else 0 }?.first

private const val BESIDE_ROAD_METRES = 120.0
