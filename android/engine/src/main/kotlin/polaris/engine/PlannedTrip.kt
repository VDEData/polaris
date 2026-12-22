package polaris.engine

import java.time.Instant
import kotlin.math.abs

/**
 * A route before you press Go, as it stands this minute: each ride with the departure you'd take,
 * and every time after it following from that. A route's page, its map, its departures, what Share
 * sends and Go all start from this, so none of them can name a different bus from another.
 * Ported from Polaris/Engine/PlannedTrip.swift. Everything here is by leg id.
 */
data class PlannedTrip(
    /** The route re-timed ([TripTimeline]), legs and ids as planned. */
    val timeline: TripTimeline,
    /** Each ride's departures, with the one it's going for as the planned one. */
    val boards: Map<String, DepartureBoard> = emptyMap(),
    /** The departure held for each ride: the first ride's, and any you tapped. */
    val picks: Map<String, DeparturePick> = emptyMap(),
    /** The ride whose departure you tapped, once that has gone or been cancelled. */
    val lost: Map<String, DeparturePick> = emptyMap(),
    /** When you can be at each ride's stop at the soonest. */
    val ready: Map<String, Instant> = emptyMap(),
    /**
     * What each of a ride's other departures would do to when you get there, in seconds: the whole
     * route's arrival, so a later bus that still meets the same train costs nothing. By ride, then
     * departure.
     */
    val differences: Map<String, Map<String, Double>> = emptyMap(),
    /** The planned departure has gone and nothing says what follows: the times are the plan's. */
    val hasPassed: Boolean = false,
) {
    val journey: Journey get() = timeline.journey

    /** What Share can send as the arrival. One off a departure you'd have to run for is a guess. */
    val isArrivalCertain: Boolean
        get() {
            if (hasPassed || timeline.steps.any { it.isEstimate }) return false
            val first = journey.legs.indexOfFirst { it.mode.isTransit }.takeIf { it >= 0 } ?: return true
            return ready[journey.legs[first].id]?.let { timeline.steps[first].departure >= it } ?: true
        }

    fun board(ride: Leg): DepartureBoard? = boards[ride.id]

    /** The departure a ride is going for. */
    fun service(ride: Leg): Departure? = boards[ride.id]?.planned

    companion object {
        /** Aim to be at the stop this long before a live bus, whose time still moves. */
        const val BOARDING_MARGIN_SECONDS = 60.0

        /** Late by no more than this and you may still make it. */
        const val HURRY_SECONDS = 60.0

        /**
         * Another bus has to get you there this much sooner to take the place of the one you've been
         * told about, so the page doesn't change its mind as TfL's times shift.
         */
        const val WORTH_CHANGING_SECONDS = 3 * 60.0

        /** As many of a ride's other departures as are worked out: more than any screen shows at once. */
        private const val COMPARED = 12

        /**
         * @param leaving what the search asked for.
         * @param held the departures picked so far, by ride.
         * @param walkLeft seconds of walking still to do to the first ride's stop, when you've been seen on the way.
         * @param comparing work out what the other departures would do too, where they're on show.
         * @param board a ride's departures as they stand (live and timetable merged), null until loaded.
         */
        fun make(
            plan: Journey, leaving: TimeMode, held: Map<String, DeparturePick> = emptyMap(), now: Instant,
            walkLeft: Double? = null, comparing: Boolean = false, board: (Leg) -> DepartureBoard?,
        ): PlannedTrip {
            val first = plan.legs.indexOfFirst { it.mode.isTransit }
            if (first < 0) {
                // A walk all the way starts when you do.
                return PlannedTrip(TripTimeline.plan(plan.moved(maxOf(0.0, now since plan.departure), plan.legs.indices)))
            }
            val boards = mutableMapOf<String, DepartureBoard>()
            val lost = mutableMapOf<String, DeparturePick>()
            for (leg in plan.transitLegs) {
                var known = board(leg)?.asOf(now) ?: continue
                val pick = held[leg.id]
                if (pick != null && pick.byYou) {
                    val found = pick.find(known)
                    if (found != null && !found.isCancelled && !found.hasGone(now)) known = known.copy(plannedId = found.id, isInsisted = true)
                    else if (found != null || pick.time.plusSeconds(StaleResults.GRACE_SECONDS) < now) lost[leg.id] = pick
                }
                boards[leg.id] = known
            }

            val ride = plan.legs[first]
            val reach = Reach.forRide(first, plan, leaving).let { if (walkLeft == null) it else it.copy(leadIn = walkLeft) }
            val ready = reach.earliest(now)
            /** The route with [ride]'s departure and, for [other], one of a ride's others in its place. */
            fun timed(departure: Departure?, other: Pair<String, Departure>? = null): TripTimeline {
                val start = plan.leaving(departure, first, walkLeft, now)
                return TripTimeline.make(start, TripLog(began = now), current = 0, now = now) { leg ->
                    val known = boards[leg.id]
                    when {
                        leg.id == other?.first -> known?.copy(plannedId = other.second.id, isInsisted = true)
                        leg.id == ride.id && departure != null -> known?.copy(plannedId = departure.id)
                        else -> known
                    }
                }
            }

            var chosen: Departure? = null
            boards[ride.id]?.let { known ->
                chosen = if (known.isInsisted) known.planned
                else pick(known, ride, held[ride.id], ready, leaving.isArriveBy, now) { timed(it).arrival }
                boards[ride.id] = known.copy(plannedId = chosen?.id)
            }

            var timeline = timed(chosen)
            val passed = timeline.steps[first].isEstimate || (chosen == null && plan.departure.plusSeconds(StaleResults.GRACE_SECONDS) < now)
            if (passed) timeline = TripTimeline.plan(plan)
            else for ((index, leg) in plan.legs.withIndex()) {
                if (index != first) boards.computeIfPresent(leg.id) { _, known -> known.copy(plannedId = timeline.steps[index].service?.id) }
            }

            val picks = mutableMapOf<String, DeparturePick>()
            chosen?.let { picks[ride.id] = DeparturePick(it, byYou = boards[ride.id]?.isInsisted == true) }
            val atStop = mutableMapOf(ride.id to ready)
            for ((index, leg) in plan.legs.withIndex()) {
                if (index <= first || !leg.mode.isTransit) continue
                if (boards[leg.id]?.isInsisted == true) held[leg.id]?.let { picks[leg.id] = it }
                atStop[leg.id] = timeline.steps[index - 1].arrival
            }
            val differences = if (!comparing || passed) emptyMap() else plan.transitLegs.mapNotNull { leg ->
                val known = boards[leg.id] ?: return@mapNotNull null
                val from = atStop.getValue(leg.id).plusSeconds(-HURRY_SECONDS)
                val open = known.departures.filter { !it.isCancelled && it.id != known.plannedId && it.expected >= from }
                leg.id to open.take(COMPARED).mapNotNull { departure ->
                    val other = timed(if (leg.id == ride.id) departure else chosen, leg.id to departure)
                    // Past what a later ride's departures cover it would be a guess.
                    if (other.steps.any { it.isEstimate }) null else departure.id to (other.arrival since timeline.arrival)
                }.toMap()
            }.toMap()
            return PlannedTrip(timeline, boards, picks, lost, atStop, differences, passed)
        }

        /**
         * The first ride's departure when you haven't tapped one. A train, or a bus only the timetable
         * knows, is the planned one until you can't make it. Live buses rarely keep to the plan, so
         * among them it's the one that gets you all the way there first of those you can be at the
         * stop for; arriving by a time, the one nearest the plan.
         */
        private fun pick(
            board: DepartureBoard, ride: Leg, held: DeparturePick?, ready: Instant, byArrival: Boolean, now: Instant,
            arrival: (Departure) -> Instant,
        ): Departure? {
            val running = board.departures.filter { !it.isCancelled && !it.hasGone(now) }
            val planned = running.firstOrNull { it.id == board.plannedId }
            // One of your lines may leave from the next stop along: that walk counts too.
            fun Departure.canBeMade(margin: Double) = expected >= ready.plusSeconds(extraWalk(ride) + margin)
            // Rather one you may have to hurry for than none.
            val candidates = running.filter { it.canBeMade(if (it.isTracked) BOARDING_MARGIN_SECONDS else 0.0) }
                .ifEmpty { running.filter { it.canBeMade(-HURRY_SECONDS) } }.take(6)
            val target = board.planned?.expected ?: ride.departure
            fun gap(departure: Departure) = abs(departure.expected since target)
            // Same arrival (they meet the same train): the one nearest the plan.
            fun best() = if (byArrival) candidates.minByOrNull(::gap)
            else candidates.minWithOrNull(compareBy({ Math.round(arrival(it).seconds / 60) }, ::gap))
            if (running.none { it.isTracked }) return planned?.takeIf { it.canBeMade(-HURRY_SECONDS) } ?: best() ?: planned
            val kept = held?.find(board)?.takeIf { found -> running.any { it.id == found.id } && found.canBeMade(-HURRY_SECONDS / 2) }
                ?: return best() ?: planned
            val other = if (byArrival) null else best()?.takeIf { it.id != kept.id }
            return if (other != null && (arrival(kept) since arrival(other)) >= WORTH_CHANGING_SECONDS) other else kept
        }
    }
}

/** The same journey with these legs moved in time (and its own ends with them). */
private fun Journey.moved(seconds: Double, indices: IntRange): Journey {
    if (seconds == 0.0) return this
    val legs = legs.mapIndexed { index, leg ->
        if (index in indices) leg.copy(departure = leg.departure.plusSeconds(seconds), arrival = leg.arrival.plusSeconds(seconds)) else leg
    }
    return copy(legs = legs, departure = legs.firstOrNull()?.departure ?: departure, arrival = legs.lastOrNull()?.arrival ?: arrival)
}

/**
 * With the way to the first ride (at [first]) moved to meet [service], getting there as long before
 * it as planned (three minutes at most), and setting off no earlier than now. [walk] is the walking
 * still to do, when some of it is behind you.
 */
private fun Journey.leaving(service: Departure?, first: Int, walk: Double?, now: Instant): Journey {
    if (first == 0) return this
    var journey = this
    if (walk != null) {
        // What's left of it, shared out over the legs before the ride.
        val planned = legs.take(first).sumOf { it.duration }
        val share = if (planned > 0) minOf(1.0, walk / planned) else 1.0
        val left = legs.toMutableList()
        var at = legs[first - 1].arrival
        for (index in first - 1 downTo 0) {
            val starts = at.plusSeconds(-legs[index].duration * share)
            left[index] = legs[index].copy(departure = starts, arrival = at)
            at = starts
        }
        journey = copy(legs = left)
    }
    val arrives = journey.legs[first - 1].arrival
    val slack = (legs[first].departure since arrives).coerceIn(0.0, 3 * 60.0)
    val meets = service?.let { it.expected.plusSeconds(-slack) since arrives } ?: 0.0
    val late = now since journey.legs[0].departure.plusSeconds(meets)
    return journey.moved(meets + maxOf(0.0, late), 0 until first)
}
