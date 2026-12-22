package polaris.engine

import java.time.Instant
import kotlin.math.max
import kotlin.math.min

// Ported from Polaris/Engine/PathProgress.swift: what Go reads out of a run of fixes. Getting on a
// ride, getting off it early or riding past the stop, and lingering at the destination. Each looks at
// a fix once, by the time it was taken, so one reading repeated for a minute never counts as moving.

/** A bus, coach or tram: on the road, with its stops on the pavement. */
val LegMode.isOnRoad: Boolean get() = this == LegMode.bus || this == LegMode.coach || this == LegMode.tram

/**
 * Notices you're already on a ride (an earlier bus or train than planned, a bus crawling in traffic,
 * or Go started once aboard) while ruling out someone walking alongside, a drifting fix, and
 * movement the other way. Underground there's no fix, so the buttons take over.
 */
class BoardingDetector {
    /** Another road a bus of an acceptable line takes between the same stops. */
    data class RoadPath(val id: String, val path: List<Coordinate>)

    private data class Sample(val at: Instant, val leg: Int, val path: String, val along: Double)
    private val samples = mutableListOf<Sample>()
    private var lastFixAt: Instant? = null

    /** A bare position, taken now. */
    fun ride(journey: Journey, first: Int, location: Coordinate?, now: Instant): Int? =
        location?.let { ride(journey, first, null, LiveTrip.Fix(it, now)) }

    /**
     * The ride you're on, among the rides from [first] to [last] (or the end), once you've shown it.
     * [corroborated] is the leg whose live bus just left your stop and is moving along with you;
     * [otherPaths] are the roads acceptable other lines take on a leg. [boardingAt] is the stop you're
     * taking a ride from, by its leg, where that isn't its own: along its road as far as there you may
     * only be running for it.
     */
    fun ride(
        journey: Journey,
        first: Int,
        last: Int?,
        fix: LiveTrip.Fix?,
        corroborated: Int? = null,
        boardingAt: Pair<Int, Coordinate>? = null,
        otherPaths: (Leg) -> List<RoadPath> = { emptyList() },
    ): Int? {
        fix ?: return null
        samples.removeAll { fix.at since it.at > 120 }
        if (first >= journey.legs.size) return null
        lastFixAt?.let { if (fix.at <= it) return null }
        lastFixAt = fix.at

        val upper = min(last ?: (journey.legs.size - 1), journey.legs.size - 1)
        for (index in first..upper) {
            val leg = journey.legs[index]
            if (!leg.mode.isTransit) continue
            if (fix.accuracy != null && fix.accuracy > maxAccuracy(leg.mode)) continue
            val roads = (listOf(RoadPath("primary", leg.path)) + otherPaths(leg)).filter { it.path.size > 1 }
            val (road, progress) = roads.mapNotNull { road ->
                val progress = PathProgress.locate(fix.coordinate, road.path) ?: return@mapNotNull null
                val length = PathProgress.length(road.path)
                val stop = boardingAt?.takeIf { it.first == index }?.let { PathProgress.locate(it.second, road.path) }?.takeIf { it.distanceFromPath <= onLineDistance(leg.mode) }
                val start = pastStart(leg.mode, length) + min(stop?.distanceAlong ?: 0.0, length / 2)
                val onIt = progress.distanceFromPath <= onLineDistance(leg.mode) && progress.distanceAlong >= start && progress.remaining > 30
                if (onIt) road to progress else null
            }.minByOrNull { it.second.distanceFromPath } ?: continue

            // A steady course the other way isn't this ride.
            if (fix.course != null && fix.course >= 0 && (fix.speed ?: 0.0) >= 1.5) {
                val ahead = PathProgress.bearing(progress.distanceAlong, road.path)
                if (ahead != null && PathProgress.angleDifference(fix.course, ahead) > 85) continue
            }

            val prior = samples.filter { it.leg == index && it.path == road.id }
            samples += Sample(fix.at, index, road.id, progress.distanceAlong)
            val moved = { seconds: Double, metres: Double, pace: Double ->
                prior.any { sample ->
                    val took = fix.at since sample.at
                    val gained = progress.distanceAlong - sample.along
                    took >= seconds && gained >= metres && gained / took >= pace
                }
            }
            // At a pace nobody walks (or runs for it).
            if ((fix.speed == null || fix.speed >= 2.2) && moved(6.0, minimumProgress, ridingSpeed)) return index
            if (leg.mode.isOnRoad) {
                // Crawling, but a live bus left your stop and is right beside you.
                if (corroborated == index && prior.size >= 2 && progress.distanceAlong >= 90 && moved(12.0, 85.0, 1.75)) return index
                // Crawling in traffic for long enough, and faster than a brisk walk.
                if (prior.size >= 3 && progress.distanceAlong >= 240 && moved(25.0, 200.0, 2.2)) return index
            }
        }
        return null
    }

    fun reset() {
        samples.clear()
        lastFixAt = null
    }

    companion object {
        /** Average speed along the line that walking (or running for it) doesn't reach. */
        const val ridingSpeed = 3.5
        const val minimumProgress = 50.0

        /** How far off its line still counts as on it: buses keep to streets, a rail line's drawn path cuts its curves. */
        fun onLineDistance(mode: LegMode): Double = when {
            mode.isOnRoad -> 65.0
            mode.isTrain -> 140.0
            else -> 80.0
        }

        /** How far along you must be, so standing at the stop never counts. */
        fun pastStart(mode: LegMode, length: Double): Double {
            val base = if (mode.isOnRoad) 60.0 else 100.0
            return if (length > 0) max(40.0, min(base, length * 0.3)) else base
        }

        /** A fix vaguer than this says nothing about which street you're on. */
        fun maxAccuracy(mode: LegMode): Double = if (mode.isOnRoad) 55.0 else 75.0
    }
}

/** On rails, with stations rather than stops. */
val LegMode.isTrain: Boolean
    get() = this == LegMode.tube || this == LegMode.rail || this == LegMode.overground || this == LegMode.elizabeth || this == LegMode.dlr

/**
 * Watches the fixes while you ride for two things: getting off a stop or two early and walking away
 * from the route, and staying on past your stop.
 */
class AlightingDetector {
    enum class Event { alightedEarly, overshot }

    private data class Away(val at: Instant, val coordinate: Coordinate, val fromPath: Double)
    private var legId: String? = null
    private var lastFixAt: Instant? = null
    private var maxAlong = 0.0
    private var nearEndAt: Instant? = null
    private val away = mutableListOf<Away>()

    fun reset() {
        legId = null
        lastFixAt = null
        maxAlong = 0.0
        nearEndAt = null
        away.clear()
    }

    /** What this fix shows, once it shows it. [path] is the road the bus you're on takes, where known. */
    fun update(leg: Leg, fix: LiveTrip.Fix, path: List<Coordinate>? = null): Event? {
        val road = path?.takeIf { it.size > 1 } ?: leg.path
        val start = leg.start
        val end = leg.end
        if (!leg.mode.isTransit || road.size < 2 || start == null || end == null) return null
        if (fix.accuracy != null && fix.accuracy > 50) return null
        if (legId != leg.id) {
            reset()
            legId = leg.id
        }
        lastFixAt?.let { if (fix.at <= it) return null }
        lastFixAt = fix.at
        val progress = PathProgress.locate(fix.coordinate, road) ?: return null
        if (progress.distanceFromPath <= 85) maxAlong = max(maxAlong, progress.distanceAlong)

        val toEnd = fix.coordinate.distance(end)
        if (toEnd <= max(TripProgress.alightedDistance(leg.mode), 100.0)) {
            nearEndAt = nearEndAt ?: fix.at
            away.clear()
            return null
        }

        // Right by the stop, then carried on past it at a vehicle's pace.
        nearEndAt?.let { near ->
            val since = fix.at since near
            if (since <= 120 && toEnd > 200 && ((fix.speed ?: 0.0) >= 4 || (toEnd > 260 && since <= 60))) return Event.overshot
        }

        // Off early, on the road only: a rail line's drawn path cuts its curves too widely to judge by.
        val walking = fix.speed == null || fix.speed in 0.4..2.6
        if (leg.mode.isOnRoad && maxAlong >= 150 && fix.coordinate.distance(start) >= 150 && progress.distanceFromPath > 90 && walking) {
            away.removeAll { fix.at since it.at > 90 }
            away += Away(fix.at, fix.coordinate, progress.distanceFromPath)
            val first = away.first()
            val took = fix.at since first.at
            if (away.size >= 3 && took >= 18) {
                val moved = first.coordinate.distance(fix.coordinate)
                val pace = moved / max(took, 1.0)
                if (moved >= 25 && pace in 0.5..2.6 && progress.distanceFromPath >= first.fromPath + 15) return Event.alightedEarly
            }
        } else if (progress.distanceFromPath <= 60 || (fix.speed ?: 0.0) > 2.6) {
            away.clear()
        }
        return null
    }
}

/**
 * After Go took a slow wander off the road for getting off early: whether you turn out to be on the
 * bus after all. Nobody on foot keeps up a vehicle's pace.
 */
class StillAboardDetector {
    private data class Seen(val at: Instant, val coordinate: Coordinate)
    private val seen = mutableListOf<Seen>()

    fun reset() = seen.clear()

    fun update(fix: LiveTrip.Fix): Boolean {
        if (fix.accuracy != null && fix.accuracy > 50) return false
        seen.lastOrNull()?.let { if (fix.at <= it.at) return false }
        if (fix.speed != null && fix.speed < BoardingDetector.ridingSpeed) {
            seen.clear()
            return false
        }
        seen.removeAll { fix.at since it.at > 60 }
        seen += Seen(fix.at, fix.coordinate)
        val first = seen.first()
        val took = fix.at since first.at
        return seen.size >= 3 && took >= 10 && first.coordinate.distance(fix.coordinate) / took >= BoardingDetector.ridingSpeed
    }
}

/**
 * Confirms arriving at a large building or somewhere indoors, where the pin sits well inside the
 * entrance: staying put near the destination for half a minute is being there.
 */
class ArrivalDwellDetector {
    private data class Anchor(val at: Instant, val coordinate: Coordinate)
    private var anchor: Anchor? = null
    private var samples = 0
    private var lastFixAt: Instant? = null

    fun reset() {
        anchor = null
        samples = 0
        lastFixAt = null
    }

    fun update(fix: LiveTrip.Fix, target: Coordinate): Boolean {
        if (fix.accuracy != null && fix.accuracy > 55) return false
        lastFixAt?.let { if (fix.at <= it) return false }
        lastFixAt = fix.at
        if (fix.coordinate.distance(target) > RADIUS) {
            anchor = null
            samples = 0
            return false
        }
        val held = anchor
        if (held == null || (fix.speed ?: 0.0) >= 0.9 || held.coordinate.distance(fix.coordinate) > MAX_DRIFT) {
            anchor = Anchor(fix.at, fix.coordinate)
            samples = 1
            return false
        }
        samples += 1
        return (fix.at since held.at) >= SECONDS
    }

    companion object {
        const val RADIUS = 90.0
        const val SECONDS = 30.0
        const val MAX_DRIFT = 22.0
    }
}
