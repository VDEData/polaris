package polaris.engine

import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.time.Instant

/**
 * The route being looked at before Go: which departure each ride is going for, and when that gets you
 * there. The route's page, its map, its departures, Share and Go all ask here, so none of them can
 * name a different bus from another. Ported from Polaris/Services/TripPlanner.swift.
 *
 * Rides are always the plan's own legs: [DepartureStore] keeps a board by its planned time, so a
 * re-timed leg would ask Transitous for another each time a bus slips.
 */
class TripPlanner(
    private val departures: DepartureStore,
    /** Live times for the rides on show. */
    val rides: RideTimes,
    private val clock: () -> Instant = Instant::now,
    private val isOnline: () -> Boolean = { true },
    /** Where you are, if that's known just now. */
    private val whereYouAre: () -> Coordinate? = { null },
    private val sleeper: suspend (Long) -> Unit = { delay(it) },
) {
    data class State(
        /** The departure each ride is going for: picked for you, or tapped. */
        val picks: Map<String, DeparturePick> = emptyMap(),
        /** One you tapped that the route has had to let go of, until you tap another. */
        val lost: Map<String, PlannedTrip.Lost> = emptyMap(),
        /** Seconds of walking still to do to a journey's first ride, once you're seen on the way to it. */
        val walkLeft: Map<String, Double> = emptyMap(),
    )

    private val _state = MutableStateFlow(State())
    val state: StateFlow<State> = _state.asStateFlow()

    /** The boards asked for by themselves: a source that is down is asked less and less often. */
    private val loads = BoardLoads(departures, clock, isOnline)

    // Asking

    /**
     * The route as it stands at [now]. Reads only: [settle] keeps what it picked. [comparing], with
     * what its other departures would do, where they're on show.
     */
    fun plan(journey: Journey, leaving: TimeMode, now: Instant, comparing: Boolean = false): PlannedTrip {
        val state = _state.value
        return PlannedTrip.make(journey, leaving, state.picks, now, state.walkLeft[journey.id], comparing) { board(it, now) }
    }

    /** A ride's departures: TfL's live buses with the timetable after them, or the timetable. */
    fun board(ride: Leg, now: Instant): DepartureBoard? {
        val timetable = departures.board(ride)?.value
        return if (isSoon(ride, now)) rides.board(ride, timetable, now) else timetable
    }

    private fun live(ride: Leg, now: Instant): BusSnapshot? =
        if (!isSoon(ride, now)) null else BusWatch.fromLeg(ride)?.let(rides::snapshot)?.takeIf { it.isFresh(now) }

    /** The bus a ride is going for, on the road, where TfL is following it. */
    fun bus(service: Departure?, ride: Leg, now: Instant): BusSnapshot.Approach? =
        service?.takeIf { it.isTracked }?.let { live(ride, now)?.approach(it.id, now) }

    /** What TfL can say about a ride's buses, or null where it isn't one TfL would be following now. */
    fun liveState(ride: Leg, now: Instant): RideTimes.State? {
        if (ride.mode != LegMode.bus || !isSoon(ride, now)) return null
        // Outside London no line has a TfL route: nothing is missing, so nothing is said.
        return BusWatch.fromLeg(ride)?.let { rides.state(it, now) }
    }

    // In the list of routes

    /**
     * A route on the list as its own page will say: when to leave and when it gets there by TfL's
     * live buses, by any departures already had for it, and by the ones you chose. Null with none of
     * those, and the search's times stand.
     */
    fun live(journey: Journey, leaving: TimeMode, now: Instant): Journey? {
        val first = journey.transitLegs.firstOrNull() ?: return null
        val picks = _state.value.picks
        val isKnown = liveState(first, now) == RideTimes.State.live || departures.board(first)?.value?.departures?.isNotEmpty() == true ||
            journey.transitLegs.any { picks[it.id]?.byYou == true }
        if (journey.isBlocked || !isKnown) return null
        val plan = plan(journey, leaving, now)
        if (plan.needsAnother || plan.service(first) == null) return null
        return plan.journey.copy(legs = plan.journey.legs.map { leg ->
            val service = if (leg.mode.isTransit) plan.service(leg) else null
            if (service == null) leg else leg.taking(service).let { if (service.isRealtime) it.copy(isRealtime = true) else it }
        })
    }

    /** A route's departures, every ride of it, where they haven't been asked for yet. */
    suspend fun loadDepartures(journey: Journey) = coroutineScope {
        for (ride in journey.transitLegs) if (departures.board(ride) == null) launch { loads.load(ride) }
        Unit
    }

    /** Keeps the first buses of the routes on the list up to date, in one request each half minute. */
    suspend fun followFirstBuses(journeys: List<Journey>, appKey: () -> String?) = keepLive(appKey) { firstBuses(journeys, it) }

    /**
     * Every line you could take on the best route, as its page will ask for; on the others the
     * planned line alone, as each new line takes two more requests to find its stops.
     */
    fun firstBuses(journeys: List<Journey>, now: Instant): List<BusWatch> {
        val watches = mutableListOf<BusWatch>()
        for ((index, journey) in journeys.withIndex()) {
            val ride = journey.transitLegs.firstOrNull()?.takeIf { isSoon(it, now) } ?: continue
            val watch = watch(ride)?.let { if (index > 0) it.copy(alternatives = emptyList()) else it } ?: continue
            if (watches.none { it.lineID == watch.lineID && it.boarding == watch.boarding && it.alighting == watch.alighting }) watches += watch
        }
        return watches
    }

    // Picking

    /**
     * Takes the departure you tapped. Tapping the one it would have picked anyway hands the picking
     * back.
     */
    fun take(departure: Departure, ride: Leg, journey: Journey, leaving: TimeMode) {
        _state.update { it.copy(picks = it.picks - ride.id, lost = it.lost - ride.id) }
        val now = clock()
        val own = plan(journey, leaving, now).service(ride)
        _state.update { it.copy(picks = it.picks + (ride.id to DeparturePick(departure, byYou = own?.id != departure.id, seen = now))) }
    }

    /** Keeps what a plan picked, so the next one doesn't change its mind over a few seconds. */
    fun settle(plan: PlannedTrip) = _state.update { before ->
        val picks = before.picks.toMutableMap()
        for ((ride, pick) in plan.picks) if (picks[ride]?.isSettled(pick) != true) picks[ride] = pick
        for (ride in plan.lost.keys) if (plan.picks[ride] == null) picks -= ride
        before.copy(picks = picks, lost = before.lost + plan.lost)
    }

    // Keeping up

    /**
     * Keeps a route's times right while its page is in front, until cancelled: every ride's departures
     * as it opens, the next ride's again each minute, TfL's live buses each half minute, and how much
     * of the walk to the stop is left. [showing] is the ride whose departures are open, kept up
     * instead of the next one's.
     */
    suspend fun follow(journey: Journey, leaving: TimeMode, showing: Leg? = null, appKey: () -> String?) = coroutineScope {
        launch { keepBoards(journey, leaving, showing) }
        launch { keepLive(appKey) { watches(journey, it) } }
        launch { keepWalk(journey) }
        Unit
    }

    /** Asked for: whatever is due to be asked for again, now. */
    suspend fun refresh(journey: Journey, appKey: String?) = coroutineScope {
        for (ride in journey.transitLegs) launch { departures.load(ride, force = true) }
        launch { rides.refresh(watches(journey, clock()), appKey, clock()) }
        Unit
    }

    private suspend fun keepBoards(journey: Journey, leaving: TimeMode, showing: Leg?) {
        coroutineScope { for (ride in journey.transitLegs) launch { loads.load(ride) } }
        val next = showing ?: journey.transitLegs.firstOrNull() ?: return
        while (currentCoroutineContext().isActive) {
            sleeper(BOARD_LOOK_MS)
            // Any that didn't come: when you'd get there rests on every one of them.
            coroutineScope {
                for (ride in journey.transitLegs) if (departures.board(ride)?.value == null && !departures.isJustAsked(ride)) launch { loads.load(ride) }
            }
            // Only the next ride's, and only once it's near: the store asks at most once a minute.
            val now = clock()
            val leaves = plan(journey, leaving, now).journey.legs.firstOrNull { it.id == next.id }?.departure ?: next.departure
            if ((leaves since now) < NEAR_SECONDS) loads.load(next)
        }
    }

    private suspend fun keepLive(appKey: () -> String?, watching: (Instant) -> List<BusWatch>) {
        var asked = emptyList<BusWatch>()
        var due = Instant.MIN
        while (currentCoroutineContext().isActive) {
            val now = clock()
            val watches = watching(now)
            // Again when TfL's answer is half a minute old, as the map does, so the page's minutes and
            // the bus's change together; or as soon as the departures name another line you could take.
            if (watches.isNotEmpty() && (watches != asked || due <= now)) {
                asked = watches
                rides.refresh(watches, appKey(), now)
                due = clock().plusSeconds(rides.waitSeconds(watches))
            }
            sleeper(LIVE_LOOK_MS)
        }
    }

    /** The bus rides leaving soon, with every line you could take for each. */
    fun watches(journey: Journey, now: Instant): List<BusWatch> = journey.transitLegs.filter { isSoon(it, now) }.mapNotNull(::watch)

    fun watch(ride: Leg): BusWatch? = BusWatch.fromLeg(ride, extraLines = departures.board(ride)?.value?.alternativeBusLines(ride).orEmpty())

    private suspend fun keepWalk(journey: Journey) {
        while (currentCoroutineContext().isActive) {
            // Half a minute's walk is as fine as it matters.
            val left = whereYouAre()?.let { walkLeft(journey, it) }?.let { Math.round(it / 30) * 30.0 }
            if (_state.value.walkLeft[journey.id] != left) {
                _state.update { it.copy(walkLeft = if (left == null) it.walkLeft - journey.id else it.walkLeft + (journey.id to left)) }
            }
            sleeper(WALK_LOOK_MS)
        }
    }

    companion object {
        /** Within this of leaving, a ride's departures are asked for again each minute. */
        const val NEAR_SECONDS = 45 * 60.0
        private const val BOARD_LOOK_MS = 15_000L
        private const val LIVE_LOOK_MS = 1_500L
        private const val WALK_LOOK_MS = 10_000L

        /**
         * Leaving soon enough for the buses on the road now to be the ones you'd take. A route for this
         * evening keeps its timetable, whatever is going past the stop at lunchtime.
         */
        fun isSoon(ride: Leg, now: Instant): Boolean = ride.departure < now.plusSeconds(RideTimes.AHEAD_SECONDS)

        /**
         * How many seconds of the walk to the first ride are left from [here]: the plan's walk, cut
         * down by how much nearer the stop you are than where it starts. Null when you aren't on it.
         */
        fun walkLeft(journey: Journey, here: Coordinate): Double? {
            val first = journey.legs.indexOfFirst { it.mode.isTransit }
            if (first <= 0) return null
            val start = journey.legs[0].start ?: return null
            val stop = journey.legs[first].start ?: return null
            val whole = start.distance(stop)
            val left = here.distance(stop)
            // Between the two, near enough: not somewhere else, looking at a trip from home.
            if (whole <= 100 || left >= whole || here.distance(start) >= whole + 100) return null
            return journey.legs.take(first).sumOf { it.duration } * left / whole
        }
    }
}
