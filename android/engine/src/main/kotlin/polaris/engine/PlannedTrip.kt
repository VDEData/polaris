package polaris.engine

import java.time.Instant
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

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
    /** The departures you tapped and won't be on, by ride. */
    val lost: Map<String, Lost> = emptyMap(),
    /** When you can be at each ride's stop at the soonest. */
    val ready: Map<String, Instant> = emptyMap(),
    /** How much sooner than that a run would have you there, in seconds. Not for a change: the ride before has to get in first. */
    val runs: Map<String, Double> = emptyMap(),
    /**
     * What each of a ride's other departures would do to when you get there, in minutes as the clock
     * times show them: the whole route's arrival, so a later bus that still meets the same train
     * costs nothing. By ride, then departure.
     */
    val differences: Map<String, Map<String, Int>> = emptyMap(),
    /** The planned departure has gone, or won't run, and nothing says what follows: the times are the plan's. */
    val hasPassed: Boolean = false,
    /**
     * A ride's planned departure, cancelled with nothing to take its place: the first ride's, or a
     * change's, whose times from there on are the plan's and no promise.
     */
    val cancelled: Departure? = null,
    /** The first ride's planned departure, which leaves before you can be there, with none listed after it. */
    val missed: Departure? = null,
) {
    /** One you tapped that the route has had to let go of. */
    data class Lost(val pick: DeparturePick, val reason: Reason) {
        @Suppress("EnumEntryName")
        enum class Reason {
            gone,
            cancelled,
            /** TfL no longer lists it, or it's off the board. */
            notComing,
            /** You can't be at the stop in time, hurry or not. */
            tooFar,
        }
    }

    val journey: Journey get() = timeline.journey

    /** Go has to find another way: a ride on it has nothing you can catch. */
    val needsAnother: Boolean get() = hasPassed || cancelled != null

    /** When you get there rests on a ride past what its departures cover. */
    val isGuess: Boolean get() = timeline.steps.any { it.isEstimate }

    /** Whether Share can send the arrival: one off a departure you'd have to run for is a guess. */
    val isArrivalCertain: Boolean
        get() {
            if (hasPassed || isGuess) return false
            val first = journey.legs.indexOfFirst { it.mode.isTransit }.takeIf { it >= 0 } ?: return true
            val ride = journey.legs[first]
            val there = ready[ride.id]?.plusSeconds(service(ride)?.extraWalk(ride) ?: 0.0) ?: return true
            return timeline.steps[first].departure >= there
        }

    fun board(ride: Leg): DepartureBoard? = boards[ride.id]

    /** Which of a ride's departures you could still catch; null until it's known when you'd be there. */
    fun reach(ride: Leg, now: Instant): BusReach? = ready[ride.id]?.let { BusReach.of(it, runs[ride.id] ?: 0.0, now) }

    /** The departure a ride is going for. */
    fun service(ride: Leg): Departure? = boards[ride.id]?.planned

    companion object {
        /** Aim to be at the stop this long before a live bus, whose time still moves. */
        const val BOARDING_MARGIN_SECONDS = 60.0

        /** Late by no more than this and you may still make it. */
        const val HURRY_SECONDS = 60.0

        /** Nobody runs for a bus for longer than this. */
        const val LONGEST_RUN_SECONDS = 5 * 60.0

        /** What running a walk of these seconds saves, at twice a walking pace. */
        fun run(walk: Double): Double = min(max(0.0, walk) / 2, LONGEST_RUN_SECONDS)

        /**
         * Another bus has to get you there this much sooner to take the place of the one you've been
         * told about, so the page doesn't change its mind as TfL's times shift.
         */
        const val WORTH_CHANGING_SECONDS = 3 * 60.0

        /** As many of a ride's other departures as are worked out: more than any screen shows at once. */
        internal const val COMPARED = 24

        /** How many are weighed up to go for: the first few you can make. */
        private const val SOONEST_WEIGHED = 6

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
            val ride = plan.legs[first]
            val reach = Reach.forRide(first, plan, leaving).let { if (walkLeft == null) it else it.copy(leadIn = walkLeft) }
            val ready = reach.earliest(now)
            // Never setting off before the time you asked to leave at, though a planner may have.
            val start = maxOf(now, reach.notBefore ?: now)

            val boards = mutableMapOf<String, DepartureBoard>()
            val picks = mutableMapOf<String, DeparturePick>()
            val lost = mutableMapOf<String, Lost>()
            for (leg in plan.transitLegs) {
                val known = board(leg)?.asOf(now)
                if (known != null) boards[leg.id] = known
                val pick = held[leg.id]?.takeIf { it.byYou } ?: continue
                var kept = known ?: DepartureBoard(leg.fromName, emptyList())
                val yours = when (val standing = pick.standing(kept, now)) {
                    is DeparturePick.Standing.On -> DeparturePick(standing.departure, byYou = true, seen = now)
                    // Nothing says it isn't coming, so it stays yours, by the last time it had.
                    DeparturePick.Standing.Unseen -> pick.also { kept = kept.keeping(it, now) ?: kept }
                    is DeparturePick.Standing.Lost -> null.also { lost[leg.id] = Lost(pick, standing.reason) }
                } ?: continue
                // Running wouldn't do it: it has gone before you're there. Kept a minute longer than it's
                // offered (BusReach), so one you've just taken isn't dropped as its time shifts.
                val extra = yours.departure.extraWalk(ride)
                if (leg.id == ride.id && yours.time < ready.plusSeconds(extra - run(reach.leadIn + extra) - HURRY_SECONDS)) {
                    lost[leg.id] = Lost(pick, Lost.Reason.tooFar)
                    continue
                }
                boards[leg.id] = kept.copy(plannedId = yours.id, isInsisted = true)
                picks[leg.id] = yours
            }
            /** The route by these [boards], with [departure] taken from the first ride's and, for [other], one of a ride's others in its place. */
            fun timed(boards: Map<String, DepartureBoard>, departure: Departure?, other: Pair<String, Departure>? = null): TripTimeline =
                TripTimeline.make(plan.leaving(departure, first, walkLeft, notBefore = start), TripLog(began = now), current = 0, now = now) { leg ->
                    val known = boards[leg.id]
                    when {
                        leg.id == other?.first -> known?.copy(plannedId = other.second.id, isInsisted = true)
                        leg.id == ride.id && departure != null -> known?.copy(plannedId = departure.id)
                        else -> known
                    }
                }

            var chosen: Departure? = null
            var cancelled: Departure? = null
            boards[ride.id]?.let { known ->
                chosen = if (known.isInsisted) known.planned
                else pick(known, ride, held[ride.id], ready, (leaving as? TimeMode.ArriveBy)?.at, now) { timed(boards, it).arrival }
                // One that's cancelled with nothing after it stays on show as that.
                if (chosen == null) cancelled = known.planned?.takeIf { it.isCancelled }
                boards[ride.id] = known.copy(plannedId = (chosen ?: cancelled)?.id)
            }

            var timeline = timed(boards, chosen)
            // Everything listed has gone, or goes before you can be there.
            val noneLeft = chosen == null && boards[ride.id]?.departures?.isNotEmpty() == true
            val passed = timeline.steps[first].isEstimate || noneLeft || (chosen == null && plan.departure.plusSeconds(TripTimeline.catchGrace) < now)
            val missed = if (passed && cancelled == null) board(ride)?.asOf(now)?.planned?.takeUnless { it.isCancelled } else null
            chosen?.let { if (ride.id !in picks) picks[ride.id] = DeparturePick(it) }
            // As the boards came: what each ride would go for if another before it changed.
            val asked = boards.toMap()
            if (passed) timeline = TripTimeline.plan(plan)
            else for ((index, leg) in plan.legs.withIndex()) {
                if (index == first || leg.id !in boards) continue
                val service = timeline.steps[index].service
                boards[leg.id] = boards.getValue(leg.id).copy(plannedId = service?.id)
                // The ride before gets in too late for the one you chose.
                val mine = picks[leg.id]
                if (mine != null && mine.id != service?.id) {
                    picks -= leg.id
                    lost[leg.id] = Lost(mine, Lost.Reason.tooFar)
                }
                // Cancelled, with nothing after it to take: nobody knows when you'd get there. The plan's
                // times stand from here on, as a guess, and the page says which one isn't running.
                val planned = asked[leg.id]?.planned
                if (cancelled == null && timeline.steps[index].isEstimate && planned != null && planned.isCancelled) {
                    cancelled = planned
                    boards[leg.id] = boards.getValue(leg.id).copy(plannedId = planned.id)
                    timeline = timeline.asPlanned(plan, index)
                }
            }

            val atStop = mutableMapOf(ride.id to ready)
            for ((index, leg) in plan.legs.withIndex()) if (index > first && leg.mode.isTransit) atStop[leg.id] = timeline.steps[index - 1].arrival
            // With no saying when yours gets there, there's no saying what another would change.
            val isGuess = timeline.steps.any { it.isEstimate }
            val differences = if (!comparing || passed || cancelled != null) emptyMap() else plan.transitLegs.mapNotNull { leg ->
                val known = boards[leg.id] ?: return@mapNotNull null
                if (isGuess) return@mapNotNull leg.id to emptyMap()
                val from = atStop.getValue(leg.id)
                val index = plan.legs.indexOfFirst { it.id == leg.id }
                // A later ride's departures are still to come in: what an earlier one could meet there isn't known.
                val isWaiting = plan.legs.drop(index + 1).any { it.mode.isTransit && it.id !in boards }
                val run = if (index == first) run(reach.leadIn) else 0.0
                val open = known.departures.filter { !it.isCancelled && it.id != known.plannedId && !it.isTooSoon(leg, from, run) }
                leg.id to open.take(COMPARED).mapNotNull { departure ->
                    val other = timed(asked, if (leg.id == ride.id) departure else chosen, leg.id to departure)
                    // Past what a later ride's departures cover it would be a guess.
                    if (other.steps.any { it.isEstimate } || (isWaiting && departure.expected < timeline.steps[index].departure)) null
                    else departure.id to Strip.shownMinutes(timeline.arrival, other.arrival)
                }.toMap()
            }.toMap()
            return PlannedTrip(timeline, boards, picks, lost, atStop, mapOf(ride.id to run(reach.leadIn)), differences, passed, cancelled, missed)
        }

        /**
         * The first ride's departure when you haven't tapped one. A train, or a bus only the timetable
         * knows, is the planned one until you can't make it. Live buses rarely keep to the plan, so
         * among them it's the one that gets you all the way there first of those you can be at the
         * stop for; to be there by a time ([deadline]), the one nearest the plan that still is.
         */
        private fun pick(
            board: DepartureBoard, ride: Leg, held: DeparturePick?, ready: Instant, deadline: Instant?, now: Instant,
            arrival: (Departure) -> Instant,
        ): Departure? {
            val running = board.departures.filter { !it.isCancelled && !it.hasGone(now) }
            val planned = running.firstOrNull { it.id == board.plannedId }
            // One of your lines may leave from the next stop along: that walk counts too.
            fun Departure.canBeMade(margin: Double) = expected >= ready.plusSeconds(extraWalk(ride) + margin)
            fun isInTime(departure: Departure) = deadline == null || Strip.shownMinutes(deadline, arrival(departure)) <= 0
            // Rather one you may have to hurry for than none.
            val hurried = running.filter { it.canBeMade(-HURRY_SECONDS) }
            val open = running.filter { it.canBeMade(if (it.isTracked) BOARDING_MARGIN_SECONDS else 0.0) }.ifEmpty { hurried }
            fun best(): Departure? {
                if (deadline != null) {
                    fun gap(departure: Departure) = abs(departure.expected since ride.departure)
                    // Hurrying for one that's in time comes before being late.
                    return listOf(open, hurried).firstNotNullOfOrNull { some ->
                        some.filter { it.expected <= deadline }.sortedBy(::gap).firstOrNull(::isInTime)
                    } ?: open.minByOrNull(::gap)
                }
                // Same arrival (they meet the same train): the one nearest the plan.
                val target = board.planned?.expected ?: ride.departure
                return open.take(SOONEST_WEIGHED).minWithOrNull(compareBy({ Math.round(arrival(it).seconds / 60) }, { abs(it.expected since target) }))
            }
            if (running.none { it.isTracked }) return planned?.takeIf { it.canBeMade(-HURRY_SECONDS) && isInTime(it) } ?: best()
            val kept = held?.find(board)?.takeIf { found -> running.any { it.id == found.id } && found.canBeMade(-HURRY_SECONDS / 2) }
                ?: return best()
            if (deadline != null) return if (isInTime(kept)) kept else best() ?: kept
            return best()?.takeIf { it.id != kept.id && (arrival(kept) since arrival(it)) >= WORTH_CHANGING_SECONDS } ?: kept
        }
    }
}

/**
 * This ride on [service], which may be another of its lines or leave from the next stop along: the
 * line, stop and direction you'd look for. The planned line stays, as one you could take instead.
 */
fun Leg.taking(service: Departure): Leg {
    var leg = this
    val isOther = line != null && Journey.normalise(line) != Journey.normalise(service.line)
    if (isOther && line != null && service.line.isNotEmpty()) {
        leg = leg.copy(
            line = service.line,
            lineColor = service.lineColor ?: LineColors.color(service.line, service.mode),
            headsign = service.headsign.ifEmpty { headsign },
            alternativeLines = listOf(Leg.AlternativeLine(line, lineColor, headsign, fromName, start, end)) +
                alternativeLines.filter { Journey.normalise(it.line) != Journey.normalise(service.line) },
        )
    }
    val isElsewhere = service.otherStop(this) != null
    if (isElsewhere && service.stopName.isNotEmpty()) leg = leg.copy(fromName = service.stopName)
    return leg.copy(platform = if (isOther || isElsewhere) service.platform else service.platform ?: platform)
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
 * it as planned (three minutes at most), and setting off no earlier than [notBefore]. [walk] is the
 * walking still to do, when some of it is behind you.
 */
internal fun Journey.leaving(service: Departure?, first: Int, walk: Double?, notBefore: Instant): Journey {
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
    val slack = (legs[first].departure since journey.legs[first - 1].arrival).coerceIn(0.0, 3 * 60.0)
    // It may leave from the next stop along: that much further to walk.
    val extra = service?.extraWalk(legs[first]) ?: 0.0
    if (extra > 0) journey = journey.copy(legs = journey.legs.mapIndexed { index, leg -> if (index == first - 1) leg.copy(arrival = leg.arrival.plusSeconds(extra)) else leg })
    val arrives = journey.legs[first - 1].arrival
    val meets = service?.let { it.expected.plusSeconds(-slack) since arrives } ?: 0.0
    val late = notBefore since journey.legs[0].departure.plusSeconds(meets)
    return journey.moved(meets + maxOf(0.0, late), 0 until first)
}
