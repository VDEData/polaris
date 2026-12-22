package polaris.engine

import java.time.Instant
import kotlin.math.abs
import kotlin.math.asin
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

// Ported from Polaris/Engine/PathProgress.swift: where you are along a path, how a walk lines up
// with the ride at its end, which leg you're on, what missing a ride costs, and the trip re-timed
// from what you've done. Names and rules follow the Swift.

/** Seconds from [other] to this instant (negative when this is earlier), as Swift's `timeIntervalSince`. */
internal infix fun Instant.since(other: Instant): Double = seconds - other.seconds

/** Metres between two points on the Earth (haversine), standing in for Core Location's distance. */
fun Coordinate.distance(to: Coordinate): Double {
    val r = 6_371_008.8
    val p1 = Math.toRadians(latitude)
    val p2 = Math.toRadians(to.latitude)
    val dp = p2 - p1
    val dl = Math.toRadians(to.longitude - longitude)
    val h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
    return 2 * r * asin(sqrt(min(1.0, h)))
}

/**
 * Where someone is along a path: how far they've come, how far is left, and how far they've
 * strayed from it. Flat-earth maths, fine over a walk.
 */
data class PathProgress(val distanceFromPath: Double, val distanceAlong: Double, val remaining: Double) {
    companion object {
        fun locate(point: Coordinate, path: List<Coordinate>): PathProgress? {
            val first = path.firstOrNull() ?: return null
            if (path.size < 2) return PathProgress(point.distance(first), 0.0, 0.0)
            val xy = path.map { metres(point, it) }
            var bestDistance = Double.POSITIVE_INFINITY
            var bestAlong = 0.0
            var travelled = 0.0
            for (i in 1 until xy.size) {
                val (ax, ay) = xy[i - 1]
                val (bx, by) = xy[i]
                val dx = bx - ax
                val dy = by - ay
                val length = sqrt(dx * dx + dy * dy)
                // The point itself sits at the origin.
                val t = if (length > 0) max(0.0, min(1.0, -(ax * dx + ay * dy) / (length * length))) else 0.0
                val px = ax + t * dx
                val py = ay + t * dy
                val distance = sqrt(px * px + py * py)
                if (distance < bestDistance) {
                    bestDistance = distance
                    bestAlong = travelled + t * length
                }
                travelled += length
            }
            return PathProgress(bestDistance, bestAlong, max(0.0, travelled - bestAlong))
        }

        /** The point [metres] along a path, clamped to its ends. */
        fun point(metres: Double, path: List<Coordinate>): Coordinate? {
            val first = path.firstOrNull() ?: return null
            var left = max(0.0, metres)
            for (i in 1 until path.size) {
                val a = path[i - 1]
                val b = path[i]
                val piece = length(listOf(a, b))
                if (piece > 0 && left <= piece) {
                    val t = left / piece
                    return Coordinate(a.latitude + (b.latitude - a.latitude) * t, a.longitude + (b.longitude - a.longitude) * t)
                }
                left -= piece
            }
            return path.lastOrNull() ?: first
        }

        /** A path as far as [metres] along it. */
        fun upTo(metres: Double, path: List<Coordinate>): List<Coordinate> {
            val cut = mutableListOf<Coordinate>()
            var travelled = 0.0
            for ((i, point) in path.withIndex()) {
                if (i > 0) travelled += length(listOf(path[i - 1], point))
                if (travelled >= metres) break
                cut += point
            }
            return cut + listOfNotNull(point(metres, path))
        }

        fun length(path: List<Coordinate>): Double {
            val first = path.firstOrNull() ?: return 0.0
            var total = 0.0
            for (i in 1 until path.size) {
                val (ax, ay) = metres(first, path[i - 1])
                val (bx, by) = metres(first, path[i])
                total += sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay))
            }
            return total
        }

        /** Which way a path heads [metres] along it, in degrees from north (0 to 360). */
        fun bearing(metres: Double, path: List<Coordinate>): Double? {
            val first = path.firstOrNull() ?: return null
            var travelled = 0.0
            var last: Double? = null
            for (i in 1 until path.size) {
                val (ax, ay) = metres(first, path[i - 1])
                val (bx, by) = metres(first, path[i])
                val piece = sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay))
                if (piece <= 0.5) continue
                val heading = (Math.toDegrees(atan2(bx - ax, by - ay)) + 360) % 360
                last = heading
                if (travelled + piece >= max(0.0, metres)) return heading
                travelled += piece
            }
            return last
        }

        /** The smaller angle between two headings, in degrees (0 to 180). */
        fun angleDifference(a: Double, b: Double): Double {
            val apart = abs(a - b) % 360
            return if (apart > 180) 360 - apart else apart
        }

        /** Equirectangular metres around an origin. */
        private fun metres(origin: Coordinate, c: Coordinate): Pair<Double, Double> {
            val k = cos(origin.latitude * Math.PI / 180)
            return Pair((c.longitude - origin.longitude) * 111_320 * k, (c.latitude - origin.latitude) * 110_540)
        }
    }
}

/**
 * A walking route. iOS gets turn-by-turn steps from MapKit; Android has no walking router, so a
 * walk is the source's own path with no steps (iOS's fallback when MapKit can't help).
 */
data class WalkRoute(val path: List<Coordinate>, val steps: List<Step>, val distance: Double, val expectedTime: Double) {
    data class Step(val instruction: String, val distance: Double)

    /** What to do next from a point along the route, and how far ahead it is. */
    fun guidance(along: Double): Pair<String?, Double> {
        val total = steps.sumOf { it.distance }
        if (total <= 0 || steps.isEmpty()) return Pair(null, max(0.0, distance - along))
        val scale = distance / total
        var end = 0.0
        for ((index, step) in steps.withIndex()) {
            end += step.distance * scale
            if (along < end - 5) {
                val next = steps.drop(index + 1).firstOrNull { it.instruction.isNotEmpty() }
                return Pair(next?.instruction, max(0.0, end - along))
            }
        }
        return Pair(null, max(0.0, distance - along))
    }

    companion object {
        /** A source's own walking path (iOS's `WalkRouter.fallback`). */
        fun fallback(leg: Leg): WalkRoute? {
            if (leg.path.size < 2) return null
            val distance = leg.distanceMeters ?: PathProgress.length(leg.path)
            return WalkRoute(leg.path, emptyList(), distance, leg.duration)
        }
    }
}

/** How a walk lines up with the vehicle at the end of it. */
data class Connection(
    /** When you'd be on the platform (or at the stop). */
    val ready: Instant,
    /** Seconds before it leaves; negative if you'd miss it. */
    val spare: Double,
) {
    @Suppress("EnumEntryName")
    enum class Verdict { comfortable, tight, missing }

    val verdict: Verdict get() = if (spare >= 120) Verdict.comfortable else if (spare >= 0) Verdict.tight else Verdict.missing

    companion object {
        /** Ordinary walking pace; a measured one replaces it while moving. */
        const val walkingSpeed = 1.35

        /** Time from the station door to the platform, which walking routes stop short of. */
        fun platformTime(mode: LegMode): Double = when (mode) {
            LegMode.bus, LegMode.coach, LegMode.tram -> 30.0
            LegMode.tube, LegMode.elizabeth, LegMode.dlr, LegMode.overground, LegMode.rail -> 90.0
            else -> 60.0
        }

        /**
         * A measured speed as a pace on foot: a run counts as no more than most can keep up, and an amble
         * as no less than a slow walk. Null where you're standing, or going faster than anybody runs for a bus.
         */
        fun pace(speed: Double?): Double? = speed?.takeIf { it > 0.6 && it <= 5 }?.coerceIn(0.8, 3.0)

        fun make(remaining: Double, speed: Double?, now: Instant, departure: Instant, mode: LegMode): Connection {
            val pace = speed?.let { min(max(it, 0.8), 3.0) } ?: walkingSpeed
            val ready = now.plusSeconds(remaining / pace + platformTime(mode))
            return Connection(ready, departure since ready)
        }
    }
}

/** Which leg of a journey you're on, worked out from the clock and where you are. */
object TripProgress {
    /** Within this of the destination, you've arrived. */
    const val arrivedDistance = 40.0
    /** A fix vaguer than this (a station's Wi-Fi, say) can't say which end of a leg you're at. */
    const val usableAccuracy = 65.0

    /**
     * Within this of a walk's end, you're there: the way into a large station is far from its pin,
     * where a bus stop is a pole on the pavement. Never more than a third of a walk to a ride, so
     * a short change isn't over the moment you step off the train; never under 20 m to a stop on a
     * street, as a good fix is that far out and a few steps must be able to end.
     */
    fun walkArrivedDistance(leg: Leg, next: LegMode?): Double {
        val base = when {
            next == null -> return arrivedDistance
            next.isOnRoad -> 55.0
            next.isTrain -> 75.0
            else -> 45.0
        }
        val start = leg.start ?: return base
        val end = leg.end ?: return base
        val span = start.distance(end)
        return if (span > 1) min(base, max(span * 0.35, if (next.isOnRoad) 20.0 else 0.0)) else base
    }

    /** Within this of where a ride gets off, you're there, whatever the clock says: a station is a building, and its pin can be far from the platform. */
    fun alightedDistance(mode: LegMode): Double = if (mode.isOnRoad) 60.0 else 150.0

    /**
     * Within this of where a ride starts, you're still there. Tight for a bus, so one held at the
     * lights just past the stop isn't taken for waiting, and never half of a very short ride.
     */
    fun atStartDistance(leg: Leg): Double {
        val base = if (leg.mode.isOnRoad) 65.0 else 150.0
        val span = leg.start?.let { start -> leg.end?.let { start.distance(it) } } ?: return base
        return if (span > 10) min(base, span * 0.45) else base
    }

    /** Faster than this (m/s) near its stop off, a ride is still going, not letting you off. */
    fun cruisingSpeed(mode: LegMode): Double = if (mode.isOnRoad) 5.0 else 8.0

    /** Where to start when a trip begins: the first leg not yet over. */
    fun initialLeg(journey: Journey, now: Instant): Int =
        journey.legs.indexOfFirst { it.arrival > now }.takeIf { it >= 0 } ?: max(0, journey.legs.size - 1)

    /**
     * Moves on past legs that are done ([finished]). A ride you haven't got on ([boarded] false: no
     * tap, not seen riding) never ends by the clock.
     */
    fun advance(
        journey: Journey,
        start: Int,
        now: Instant,
        location: Coordinate?,
        rideArrival: Instant? = null,
        arrivals: List<Instant>? = null,
        boarded: Boolean = true,
        speed: Double? = null,
        accuracy: Double? = null,
    ): Int {
        var index = start
        while (index < journey.legs.size - 1) {
            val due = (if (index == start) rideArrival else null) ?: arrivals?.getOrNull(index)
            if (!finished(journey.legs[index], now, location, due, index == start && boarded, journey.legs[index + 1].mode, speed, accuracy, isAfterRide = index > 0)) break
            index += 1
        }
        return index
    }

    /**
     * Whether a leg is over: a walk at its end; a ride at its stop off and not running through it, or,
     * once you're on it, when it's due in. A good fix that shows you still on the way outranks the
     * clock, so a late bus never puts you off mid-journey; one that shows you away from the route
     * waits two minutes past the time. A vague fix is no fix. A walk of nothing is over once you're
     * anywhere about its stop, or off the ride before it with no fix to say otherwise.
     */
    fun finished(
        leg: Leg,
        now: Instant,
        location: Coordinate?,
        due: Instant? = null,
        boarded: Boolean,
        next: LegMode? = null,
        speed: Double? = null,
        accuracy: Double? = null,
        isAfterRide: Boolean = false,
    ): Boolean {
        val here = location?.takeIf { accuracy == null || accuracy <= usableAccuracy }
        val end = leg.end
        if (!leg.mode.isTransit) {
            val isNothing = next != null && leg.isNoWalk
            if (here == null || end == null) return isNothing && isAfterRide
            return here.distance(end) < if (next != null && isNothing) alightedDistance(next) else walkArrivedDistance(leg, next)
        }
        val deadline = due ?: leg.arrival
        // Underground, or as good as: the clock decides.
        here ?: return boarded && now >= deadline.plusSeconds(-30.0)
        val atStart = leg.start?.let { here.distance(it) < atStartDistance(leg) } ?: false
        if (!atStart && end != null && here.distance(end) < alightedDistance(leg.mode)) return speed == null || speed <= cruisingSpeed(leg.mode)
        if (speed != null && speed >= 3.5) return false
        if (stillOnTheWay(leg, here)) return false
        return boarded && now >= deadline.plusSeconds(120.0)
    }

    /** As far from a ride's line as a fix on it may be: a road's drawn line is truer than a railway's. */
    fun onLineDistance(mode: LegMode): Double = if (mode.isOnRoad) 140.0 else 220.0

    /** On the ride's own line with more of it left than the stop's own reach. */
    fun stillOnTheWay(leg: Leg, here: Coordinate, path: List<Coordinate> = leg.path): Boolean {
        val margin = max(200.0, alightedDistance(leg.mode))
        val progress = if (path.size > 1) PathProgress.locate(here, path) else null
        if (progress != null) return progress.distanceFromPath <= onLineDistance(leg.mode) && progress.remaining > margin
        return leg.end?.let { here.distance(it) > margin } ?: false
    }

    /** Still at the stop, and not moving off, after the ride should have left ([departure], where it's known live): you missed it. */
    fun missed(leg: Leg, now: Instant, location: Coordinate?, departure: Instant? = null, speed: Double? = null): Boolean {
        if (!leg.mode.isTransit || now <= (departure ?: leg.departure).plusSeconds(60.0)) return false
        if (speed != null && speed >= 3) return false
        val start = leg.start ?: return false
        location ?: return false
        return location.distance(start) < atStartDistance(leg)
    }
}

/**
 * What missing a ride does to the whole journey: the next one instead, then each later change,
 * made or missed in turn.
 */
data class IfMissed(
    /** What you'd catch instead. */
    val next: Departure,
    /** Minutes later at the destination than if you make it; null when a missed change has no board to say what comes after it. */
    val cost: Int? = null,
    /** Nothing on a missed change's board leaves late enough: at least this late. */
    val costIsFloor: Boolean = false,
    /** The first later change you'd lose, or else the next one you'd still make. */
    val connection: Leg? = null,
    val losesConnection: Boolean = false,
) {
    private class Path {
        val changes = mutableListOf<Pair<Leg, Boolean>>()
        var arrival: Instant? = null
        var isFloor = false
    }

    companion object {
        /** Extra time to change when the next ride is late, on top of any walk between. */
        const val changeMargin = 60.0

        fun make(journey: Journey, ride: Int, board: (Leg) -> DepartureBoard?): IfMissed? {
            val leg = journey.legs[ride]
            val rideBoard = board(leg) ?: return null
            val planned = rideBoard.planned ?: return null
            val next = rideBoard.nextAfterPlanned ?: return null
            val lateBy = rideBoard.arrivalDifference(next) ?: (next.expected since planned.expected)
            val offset = planned.expected since leg.departure
            val made = follow(journey, ride, leg.arrival.plusSeconds(offset), board, 0.0)
            val missed = follow(journey, ride, leg.arrival.plusSeconds(offset + lateBy), board, changeMargin)

            var connection: Leg? = null
            var loses = false
            val lost = made.changes.zip(missed.changes).firstOrNull { (a, b) -> a.second && !b.second }
            if (lost != null) {
                connection = lost.first.first
                loses = true
            } else {
                missed.changes.firstOrNull()?.takeIf { it.second }?.let { connection = it.first }
            }
            var cost: Int? = null
            var floor = false
            val late = missed.arrival
            val onTime = made.arrival
            if (late != null && onTime != null) {
                cost = Strip.roundAway((late since onTime) / 60)
                floor = missed.isFloor
            }
            return IfMissed(next, cost, floor, connection, loses)
        }

        /** Travels the legs after [index], reaching the end of that ride at [start]. */
        private fun follow(journey: Journey, index: Int, start: Instant, board: (Leg) -> DepartureBoard?, margin: Double): Path {
            val path = Path()
            var at = start
            for (leg in journey.legs.drop(index + 1)) {
                if (!leg.mode.isTransit) {
                    at = at.plusSeconds(leg.duration)
                    continue
                }
                val known = board(leg)
                val delay = known?.planned?.let { it.expected since leg.departure } ?: 0.0
                if (leg.departure.plusSeconds(delay) >= at.plusSeconds(margin)) {
                    path.changes += leg to true
                    at = leg.arrival.plusSeconds(delay)
                    continue
                }
                path.changes += leg to false
                known ?: return path
                val running = known.departures.filter { !it.isCancelled }
                val ready = at.plusSeconds(margin)
                val there = { d: Departure -> d.arrivalThere ?: d.expected.plusSeconds(leg.duration) }
                val catchable = running.filter { it.expected >= ready }.minByOrNull { there(it) }
                if (catchable != null) {
                    at = there(catchable)
                } else {
                    // Nothing on the board leaves late enough, so the one that does leaves after the board ends.
                    val boardEnds = leg.departure.plusSeconds((DepartureProvider.BOARD_SPAN_SECONDS - DepartureProvider.BOARD_LEAD_SECONDS).toDouble())
                    at = maxOf(ready, boardEnds).plusSeconds(leg.duration)
                    path.isFloor = true
                }
            }
            path.arrival = at
            return path
        }
    }
}

/**
 * What has really happened on a trip so far: which departure you got on, and when you finished
 * each leg. Go writes it as you go; [TripTimeline] re-times the rest from it.
 */
data class TripLog(
    /** When Go started. */
    val began: Instant,
    /** By leg index. Stamped once, when you say so or Go sees you riding. */
    val boardings: Map<Int, Boarding> = emptyMap(),
    /** When each leg was finished: off a ride, or at a walk's end. */
    val ended: Map<Int, Instant> = emptyMap(),
) {
    data class Boarding(val at: Instant, val departure: Departure? = null)

    /** Jumped back to a leg by hand: forget what happened from there on. */
    fun rewound(index: Int) = copy(boardings = boardings.filterKeys { it < index }, ended = ended.filterKeys { it < index })

    companion object {
        /** Further than this from any departure on the board, the moment itself stands in. */
        const val snapWindow = 5 * 60.0

        /** The departure you got on at [at], off its board. */
        fun departure(at: Instant, board: DepartureBoard?): Departure? = board?.let { departure(at, it.departures) }

        /**
         * The departure you got on at [at], among [departures]: the one nearest that moment. Go hears
         * it once you're aboard, so one just left counts as nearer than one to come. One that left
         * before [notBefore] can't be it: you were at the stop, or said you missed it, after it had
         * gone. When two leave together, the one on [line], the line you were told to take.
         */
        fun departure(at: Instant, departures: List<Departure>, notBefore: Instant? = null, line: String? = null): Departure? {
            val wanted = line?.let(Journey::normalise)
            val distance = { d: Departure ->
                val gap = d.expected since at
                (if (gap > 0) gap * 1.5 else -gap) + if (wanted == null || Journey.normalise(d.line) == wanted) 0.0 else 20.0
            }
            val nearest = departures.filter { !it.isCancelled && (notBefore == null || it.expected.plusSeconds(30.0) >= notBefore) }
                .minByOrNull(distance) ?: return null
            return if (distance(nearest) <= snapWindow) nearest else null
        }
    }
}

/**
 * The journey as it's really going: every leg re-timed from what you've done ([TripLog]) and what
 * the departure boards already held say, through to the arrival. A ride you're on runs from the
 * departure you got on; one ahead is the planned departure until it has gone, then the soonest one
 * there you can still catch, and a guess past what the boards know.
 */
data class TripTimeline(
    /** The plan with each leg's times replaced by the re-timed ones (same legs, same ids). */
    val journey: Journey,
    /** One per leg. */
    val steps: List<Step>,
) {
    data class Step(
        val departure: Instant,
        val arrival: Instant,
        /** For a ride: the departure off its board you're on, or the one you'll now catch. */
        val service: Departure? = null,
        /** Past what the boards know (or with none): a guess at the soonest it could be. */
        val isEstimate: Boolean = false,
    )

    /**
     * How long it is to each of the stops the departures of the ride at hand leave from, in seconds:
     * from where you are, or with no fix by the plan's walk there. One rule for what's offered and
     * what's gone for, whichever stop comes first.
     */
    data class Ways(val to: List<Pair<BusReach.Stop, Double>>) {
        /** To [stop], by the shortest way: straight there, or on from another. */
        fun left(stop: BusReach.Stop): Double = to.minOf { (known, seconds) -> seconds + known.walk(stop) }
    }

    /** When you'll get there now. */
    val arrival: Instant get() = journey.arrival

    /**
     * The same, with the plan's own times from the leg at [index] on, as guesses: no earlier than
     * you'd be there for them.
     */
    fun asPlanned(plan: Journey, index: Int): TripTimeline {
        val late = if (index > 0) maxOf(0.0, steps[index - 1].arrival since plan.legs[index].departure) else 0.0
        val steps = steps.mapIndexed { at, step ->
            if (at < index) step else Step(plan.legs[at].departure.plusSeconds(late), plan.legs[at].arrival.plusSeconds(late), isEstimate = true)
        }
        val legs = journey.legs.mapIndexed { at, leg -> if (at < index) leg else leg.copy(departure = steps[at].departure, arrival = steps[at].arrival) }
        return TripTimeline(journey.copy(legs = legs, arrival = steps.lastOrNull()?.arrival ?: journey.arrival), steps)
    }

    companion object {
        /** Time to change trains, where the plan leaves at least that much. */
        const val changeMargin = 60.0
        /** Within this of the plan, you're on it: keep the planned departure. */
        const val onPlan = 60.0
        /** A departure can still be caught until this long after its time (doors closing, a board a little behind). After that, it's the next one. */
        const val catchGrace = 60.0

        /** The time itself on a whole minute, else the next whole minute. */
        fun nextMinute(time: Instant): Instant = Instant.ofEpochMilli(-Math.floorDiv(-time.toEpochMilli(), 60_000L) * 60_000L)

        /** The timeline before anything has happened. */
        fun plan(journey: Journey) = TripTimeline(journey, journey.legs.map { Step(it.departure, it.arrival) })

        /**
         * [current] is the leg you're on, [liveArrival] when the ride you're on gets in where
         * something better than its departure says, and [walkLeft] the seconds of walking left, from a fix.
         * [ways] are how far each stop of the ride at hand is, and [aim] the one the walk there is timed
         * to, when it isn't the ride's own.
         * [held] are the rides you've been told which departure to go for, worth running for on the way there.
         */
        fun make(
            plan: Journey,
            log: TripLog,
            current: Int,
            now: Instant,
            liveArrival: Instant? = null,
            walkLeft: Double? = null,
            ways: Ways? = null,
            aim: BusReach.Stop? = null,
            held: Set<String> = emptySet(),
            board: (Leg) -> DepartureBoard?,
        ): TripTimeline {
            val steps = mutableListOf<Step>()
            var ready: Instant? = null
            // When the walk you're on could have you at the stop: it may not be time to set off yet.
            var soonest: Instant? = null
            val atHand = plan.legs.indices.firstOrNull { it >= current && plan.legs[it].mode.isTransit }
            for ((index, leg) in plan.legs.withIndex()) {
                val step: Step
                if (leg.mode.isTransit) {
                    // Walking to it with a fix: counted from the walk's end plus the platform time, as
                    // the will-you-make-it check counts it, so the two never disagree about a train.
                    val platform = if (walkLeft != null && index == current + 1 && !plan.legs[current].mode.isTransit) Connection.platformTime(leg.mode) else null
                    step = ride(plan, index, log, current, now, ready, soonest, if (index == current) liveArrival else null, leg.id in held, board, platform,
                        ways.takeIf { index == atHand }, aim.takeIf { index == atHand })
                    // Still aboard after it was due: the rest waits on it.
                    ready = if (index == current && log.boardings[index] != null && log.ended[index] == null) maxOf(step.arrival, now) else step.arrival
                } else {
                    val start = ready ?: if (index == current) maxOf(leg.departure, log.began) else leg.departure
                    var end = log.ended[index] ?: start.plusSeconds(leg.duration)
                    // A fix showing more walking left than the plan allows moves it on. With no fix it keeps its planned time.
                    if (log.ended[index] == null && index == current && walkLeft != null) end = maxOf(end, now.plusSeconds(walkLeft))
                    step = Step(minOf(start, end), end)
                    ready = end
                    soonest = if (index == current) minOf(end, now.plusSeconds(walkLeft ?: leg.duration)) else null
                }
                steps += step
            }
            // A leg already done can't have ended after the ride that followed it left: it ended by then.
            for (index in 1 until steps.size) {
                if (index - 1 < current && steps[index - 1].arrival > steps[index].departure) {
                    val before = steps[index - 1]
                    steps[index - 1] = before.copy(arrival = steps[index].departure, departure = minOf(before.departure, steps[index].departure))
                }
            }
            val legs = plan.legs.mapIndexed { i, leg -> leg.copy(departure = steps[i].departure, arrival = steps[i].arrival) }
            val journey = if (steps.isEmpty()) plan.copy(legs = legs) else plan.copy(legs = legs, departure = steps.first().departure, arrival = steps.last().arrival)
            return TripTimeline(journey, steps)
        }

        private fun ride(
            plan: Journey,
            index: Int,
            log: TripLog,
            current: Int,
            now: Instant,
            ready: Instant?,
            arrive: Instant?,
            liveArrival: Instant?,
            held: Boolean,
            board: (Leg) -> DepartureBoard?,
            platform: Double? = null,
            ways: Ways? = null,
            aim: BusReach.Stop? = null,
        ): Step {
            val leg = plan.legs[index]
            val ended = log.ended[index]
            // On it: from the departure you got on, or the moment you did.
            log.boardings[index]?.let { boarding ->
                val departure = boarding.departure?.expected ?: boarding.at
                val arrival = ended ?: liveArrival ?: boarding.departure?.arrivalThere ?: departure.plusSeconds(leg.duration)
                return Step(departure, arrival, boarding.departure)
            }

            val known = board(leg)
            val running = known?.departures?.filter { !it.isCancelled } ?: emptyList()
            val planned = known?.planned?.takeUnless { it.isCancelled }
            val timed = { d: Departure -> Step(d.expected, d.arrivalThere ?: d.expected.plusSeconds(leg.duration), d) }
            val asPlanned = planned?.let(timed) ?: Step(leg.departure, leg.arrival)
            // One from another stop is a longer walk than to where the walk there is timed to, or a shorter
            // one. At the stop, it's how far that is from you.
            val isChange = plan.legs.take(index).any { it.mode.isTransit }
            val further = { departure: Departure? ->
                val stop = departure?.stop
                when {
                    stop == null -> 0.0
                    ways == null -> plan.walkOn(stop, index) - (aim?.let { plan.walkOn(it, index) } ?: 0.0)
                    index == current -> ways.left(stop)
                    else -> ways.left(stop) - ((aim ?: leg.stop)?.let(ways::left) ?: 0.0)
                }
            }
            // When you're at its stop, being where the walk is timed to at [time].
            val at = { time: Instant, departure: Departure? -> time.plusSeconds(further(departure)) }
            // Whatever leaves from `from` and gets there first.
            val first = { departures: List<Departure> ->
                departures.minWithOrNull(compareBy<Departure>({ it.arrivalThere ?: it.expected.plusSeconds(leg.duration) }, { it.expected }))?.let(timed)
            }
            val soonest = { from: Instant -> first(running.filter { it.expected >= at(from, it) }) }
            // Nothing known leaves late enough: at least as late as the board reaches. A guess, so to
            // the next whole minute: it moves once a minute while you wait with no board, not with
            // every look at the clock (each one a new notification).
            val beyond = { from: Instant ->
                val boardEnds = if (known == null || known.isOnlyYours) from else leg.departure.plusSeconds((DepartureProvider.BOARD_SPAN_SECONDS - DepartureProvider.BOARD_LEAD_SECONDS).toDouble())
                val departure = nextMinute(maxOf(from, boardEnds))
                Step(departure, departure.plusSeconds(leg.duration), isEstimate = true)
            }
            val plannedCancelled = known?.plannedId != null && planned == null
            // Its departures are listed past the plan's time and none of them is the plan's: that time is
            // the plan's word alone, so one that is listed comes before it, and without one it's a guess.
            val unlisted = known != null && known.plannedId == null && known.lists(leg.departure, now)
            val offPlan = plannedCancelled || unlisted
            val unsure = { asPlanned.copy(isEstimate = true) }
            val isGone = now > asPlanned.departure.plusSeconds(catchGrace)

            var step: Step
            if (index < current) {
                // Passed without a word: as planned.
                step = asPlanned
            } else if (index == current) {
                // The ride you're at and not on (no tap, not seen riding): the planned one until it has
                // gone, then the next you can still catch. Never one that has left: Go doesn't know
                // you're on it, so it can't promise the arrival it gives.
                // Known to be at one stop or between two, it's from where you are. Else, off the ride before,
                // one from the next stop along is as far a walk as it was before you got here.
                val canMake = { departure: Departure ->
                    if (ways != null) departure.expected >= at(now, departure).plusSeconds(-PlannedTrip.HURRY_SECONDS)
                    else !isChange || ready == null || departure.expected >= ready.plusSeconds(further(departure) - PlannedTrip.HURRY_SECONDS)
                }
                val isTooFar = planned != null && if (ways != null) planned.expected < BusReach.kept(at(now, planned)) else !canMake(planned)
                // Yours has gone from one stop: another stop's is a walk from there, since it left.
                val follows = { departure: Departure ->
                    ways != null || !isGone || isTooFar || planned == null ||
                        departure.expected >= planned.expected.plusSeconds(departure.extraWalk(planned) - PlannedTrip.HURRY_SECONDS)
                }
                step = if (offPlan || isGone || isTooFar) {
                    first(running.filter { it.expected >= now.plusSeconds(-catchGrace) && canMake(it) && follows(it) }) ?: if (unlisted && !isGone) unsure() else beyond(now)
                } else asPlanned
            } else if (index == current + 1 && current == 0 && !plan.legs[current].mode.isTransit) {
                // Walking to it from the start, setting off when you like: the planned one until it has
                // gone, then the next you'll reach. You get on an earlier one by saying so.
                val reach = maxOf(now, ready?.plusSeconds(platform ?: 0.0) ?: now)
                // One you've been going for is worth a run, at twice a walking pace; one that leaves before
                // you could be there however you hurry is no use to anybody.
                val there = maxOf(now, arrive ?: reach)
                val atStop = at(there, planned)
                val run = if (held || known?.isInsisted == true) PlannedTrip.run(atStop since now) else 0.0
                val isTooFar = planned != null && planned.expected < BusReach.kept(atStop, run)
                step = if (offPlan || isTooFar || isGone) {
                    val from = if (isTooFar) there.plusSeconds(platform ?: 0.0) else reach
                    soonest(from) ?: if (unlisted && !isGone) unsure() else beyond(from)
                } else asPlanned
            } else {
                // A later ride: when you'd reach it against when the plan did.
                val before = ready ?: leg.departure
                val plannedAt = if (index > 0) plan.legs[index - 1].arrival else leg.departure
                val margin = platform ?: min(changeMargin, max(0.0, leg.departure since plannedAt))
                val from = before.plusSeconds(margin)
                // The walk on to its stop, where it's another one.
                val walkOn = further(planned)
                val shift = before since plannedAt
                // On the walk to it now, and that could be a run.
                val isOnFoot = index == current + 1 && arrive != null
                val there = at(if (arrive != null && isOnFoot) minOf(before, arrive) else before, planned)
                val run = if (isOnFoot) PlannedTrip.run(there since now) else 0.0
                // As tight as the plan had it is fine; running early, it can go before you're there.
                val leaves = minOf(from, leg.departure).plusSeconds(walkOn - 30)
                step = when {
                    unlisted -> soonest(from) ?: if (asPlanned.departure >= leaves) unsure() else beyond(from)
                    abs(shift) < onPlan && !plannedCancelled && asPlanned.departure >= leaves -> asPlanned
                    // The one you chose, even if you'd have to hurry for it.
                    known?.isInsisted == true && !plannedCancelled && asPlanned.departure >= BusReach.kept(there, run) -> asPlanned
                    // Early: whatever you can now make that gets there first.
                    shift < 0 -> soonest(from) ?: if (plannedCancelled || asPlanned.departure < leaves) beyond(from) else asPlanned
                    asPlanned.departure >= from.plusSeconds(walkOn) && !plannedCancelled -> asPlanned
                    else -> soonest(from) ?: beyond(from)
                }
            }
            if (ended != null) step = step.copy(arrival = ended, departure = minOf(step.departure, ended))
            return step
        }
    }
}
