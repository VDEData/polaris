package polaris.engine

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.time.Instant
import kotlin.math.max
import kotlin.math.min

/**
 * A journey being travelled: which leg you're on, whether you'll make the next departure, and the
 * whole trip re-timed from what you actually do ([timeline]). Ported from
 * Polaris/Engine/LiveTrip.swift.
 *
 * Confined to one thread: every call, and every coroutine it starts on [scope], runs on the same
 * one (the app's main thread; a test's own dispatcher). The clock, fixes, boards, search and alerts
 * are passed in, so tests drive it by hand.
 *
 * Differences from iOS, on purpose:
 * - No walking router on Android, so a walk is the source's own path, without turn-by-turn.
 * - Live vehicle data comes through [LiveRides]; with none, a bus ride is timed from the timetable
 *   board, as iOS does when TfL has nothing.
 * - Boards are found by the plan's own leg (by id), because Android's board store keys a board by
 *   the leg's planned time and the timeline's legs are re-timed.
 * - A gap of more than [GAP_SECONDS] between looks (Android stopped the app's ticks in the
 *   background) is caught up as a relaunch is, so a ride the clock finished ends when it got in.
 */
class LiveTrip(
    journey: Journey,
    query: JourneyQuery,
    private val scope: CoroutineScope,
    private val clock: () -> Instant,
    private val fixSource: () -> Fix?,
    private val timetable: (Leg) -> DepartureBoard?,
    private val loadBoard: suspend (Leg) -> Unit,
    private val alerts: TripAlertScheduling = TripAlertScheduling.None,
    private val search: (suspend (JourneyQuery, Replan.Watch) -> ReplanAnswer)? = null,
    private val isOnline: () -> Boolean = { true },
    private val presenter: TripPresenter = TripPresenter.None,
    /** Where the trip is kept for a relaunch; null keeps it in memory only (tests). */
    private val store: TripStore? = null,
    saved: SavedTrip? = null,
    /** What live vehicle data says about the rides. */
    private val live: LiveRides = LiveRides.None,
    /** Whether Go may see where you are at all: without it, "I'm here" is always on offer at the end. */
    private val locationAllowed: () -> Boolean = { true },
    /** The departure each ride is going for, as the route's page had it when you pressed Go ([PlannedTrip.picks]). */
    picks: Map<String, DeparturePick> = emptyMap(),
    /** The journey by the times on that page: with a later bus to go for, you're still to set off. */
    startingFrom: Journey? = null,
) {
    /** A location fix, when it was taken (on the trip's own clock), and where known the speed then in m/s, its accuracy in metres and the way you were heading in degrees from north. */
    data class Fix(val coordinate: Coordinate, val at: Instant, val speed: Double? = null, val accuracy: Double? = null, val course: Double? = null)

    /** Re-planning, as a satnav does: looking for a faster way, offering one, or saying why not. */
    sealed interface ReplanState {
        data object Idle : ReplanState
        data class Looking(val origin: Replan.Origin) : ReplanState
        data class Offered(val offer: Replan.Offer, val reason: Replan.Reason) : ReplanState
        data class Said(val message: ReplanMessage) : ReplanState
    }

    /** What the one-tap step button does now. */
    sealed interface Step {
        data class Boarded(val ride: Leg) : Step
        data class GotOff(val ride: Leg) : Step
        /** On the last walk: you're at the destination. */
        data object Here : Step
    }

    /** What Undo would take back, for its label. */
    sealed interface Change {
        data class Boarded(val line: String) : Change
        data class GotOff(val line: String) : Change
        /** Go's own reading of your fixes, not a tap. */
        data class GotOffEarly(val line: String) : Change
        data class Missed(val departure: Instant) : Change
        data object Arrived : Change
        data object Switched : Change
        data object Jumped : Change
    }

    /** How the ride you're on is going. */
    data class RideProgress(
        val stopsLeft: Int?,
        val nextStop: String?,
        /** Your stop is the next one, or as good as. */
        val approaching: Boolean,
        /** Shown by the vehicle itself or a good fix, never by the clock. */
        val approachingIsLive: Boolean,
        /** [stopsLeft] is worked out from how far along the ride is, not told by the vehicle. */
        val isEstimated: Boolean,
        /** And how far along it is only by the clock: no fix, or one nowhere near the line. */
        val byTimetable: Boolean = false,
    )

    /** The plan, as found, or as switched to mid-trip. */
    var journey: Journey = saved?.journey ?: journey
        private set
    val query: JourneyQuery = saved?.query ?: query
    var legIndex: Int
        private set
    /** The walk you're on: the source's path. */
    var walk: WalkRoute? = null
        private set
    var walkProgress: PathProgress? = null
        private set
    var now: Instant
        private set
    var log: TripLog
        private set
    var timeline: TripTimeline
        private set
    /** When the ride you're on gets in and the seconds of walking left, as the timeline was last worked out from. */
    private var arrivalTimed: Instant? = null
    private var walkLeftTimed: Double? = null
    /** How far each stop of the ride at hand is, first the one that walking is to. */
    private var waysTimed: TripTimeline.Ways? = null
    var replan: ReplanState = ReplanState.Idle
        private set
    var replanWatch = Replan.Watch()
        private set

    /**
     * The departure you were at the stop for that left with no sign you're on it (no tap, not seen
     * riding). Go asks whether you got on rather than guess either way: it never says "get off" to
     * someone on the platform, nor drops a train you may well be on underground.
     */
    var gone: Waited? = saved?.gone
        private set
    /** The departure the timeline has you waiting for, to notice when it goes. */
    private var waitingFor: Waited? = saved?.waitingFor
    /** The one you said you missed. */
    var missedSaid: Waited? = saved?.missedSaid
        private set
    /** The one you were seen still at the stop for, remembered so walking off later doesn't bring the question back. */
    var missedSeenFor: Waited? = saved?.missedSeen
        private set
    /** Seen to reach your stop and carry on past it. */
    var overshot = false
        private set
    /** Picked up after the app was stopped, not started afresh. */
    val isResumed: Boolean
    /** How many times the trip has been written; tests check it isn't every tick. */
    var saveCount = 0
        private set

    private val _version = MutableStateFlow(0)
    /** Bumped at every look and every tap. */
    val version: StateFlow<Int> = _version.asStateFlow()
    private val _shown = MutableStateFlow(0)
    /** Bumped when something a page shows has changed, for the app to read again. */
    val shown: StateFlow<Int> = _shown.asStateFlow()

    private var checkedWaits: Set<String> = emptySet()
    private var lastReplanEvent: List<String>? = null
    private var replanJob: Job? = null
    private var sentAlerts: List<TripAlert>? = null
    private val detector = BoardingDetector()
    private val alighting = AlightingDetector()
    private val stillAboard = StillAboardDetector()
    private val dwell = ArrivalDwellDetector()
    private var dwelt = false
    /** The rides already told "get off next" by where you are, and "passed your stop". */
    private val nudged = mutableSetOf<Int>()
    private val toldPassed = mutableSetOf<Int>()
    /** The rides where getting off early was a wrong guess: not guessed again. */
    private val staysAboard = mutableSetOf<Int>()
    private var undoable: Before? = null
    /** From an early exit Go read out of your fixes: what to put back if you turn out to be aboard after all. */
    private var offEarly: Before? = null
    /** Arrived by where you were seen, not a tap: a fix well away takes it back. */
    private var arrivedBySight = false
    /** Until when a trip just started may still be placed by its first good fix. */
    private var placeBy: Instant? = null
    /** Each ride's departures the timeline has had you on lately: a live board drops one the moment it leaves. */
    private val lately = HashMap<Int, List<Departure>>()
    /** The arrival held back by where a late ride really is, and its leg. */
    private var lateArrival: Pair<Int, Instant>? = null
    /**
     * What each ride is going for: as the page had it, so Go sets off for the same bus, then the live
     * bus you're heading for, so two about as near the timetable's time don't take turns being it.
     */
    private var picks: Map<String, DeparturePick> = saved?.picks ?: picks
    /** Another line's bus you were last seen on, not yet taken as the one you got on. */
    private var seenOn: Pair<String, Instant>? = null
    /** From this leg on the trip is a way found on the go, and who found it. */
    private var splicedFrom: Int? = null
    private var splicedSource: ProviderID? = null
    /** The notification is up and Go follows you: not before a trip set for later comes near. */
    private var following = false
    private var lastSaved: SavedTrip? = null
    private var catchingUp = false
    private var awaitingFix: Instant? = null
    private var lookedForFix = false
    private var quietSince: Instant? = null
    private var alertsMayBePending = false
    private var lastShowing: List<Any?>? = null
    private var quietLegs: Set<String> = emptySet()
    private var savedOfferKey: String? = null
    private var started = false
    private var stopped = false
    /** When Go last looked, to tell a tick from a long gap. */
    private var lastLook: Instant? = null

    init {
        val start = clock()
        now = start
        if (saved != null) {
            isResumed = true
            log = saved.log
            legIndex = min(max(0, saved.legIndex), saved.journey.legs.size - 1)
            replanWatch = saved.replanWatch
            checkedWaits = saved.checkedWaits
            lastSaved = saved
            quietSince = start
            alertsMayBePending = true
            quietLegs = saved.journey.legs.drop(saved.legIndex).filter { it.mode.isTransit }.map { it.id }.toSet()
            savedOfferKey = saved.offerKey
            nudged += saved.nudged
            // Running late when last seen, it still is: by its planned time alone it would have ended. On
            // the last ride the trip's own arrival says as much.
            lateArrival = saved.log.boardings[legIndex]?.takeIf { leg.mode.isTransit }?.let { boarding ->
                val due = boarding.departure?.arrivalThere ?: (boarding.departure?.expected ?: boarding.at).plusSeconds(leg.duration)
                (saved.rideArrival ?: saved.arrival.takeIf { isLastLeg })?.takeIf { (it since due) >= 60 }?.let { legIndex to it }
            }
        } else {
            isResumed = false
            log = TripLog(began = start)
            legIndex = TripProgress.initialLeg(startingFrom ?: journey, start)
            placeBy = start.plusSeconds(PLACE_SECONDS)
        }
        timeline = TripTimeline.plan(this.journey)
        if (!leg.mode.isTransit) walk = WalkRoute.fallback(leg)
        retime()
        aimWalk()
    }

    val leg: Leg get() = journey.legs[legIndex]
    val isLastLeg: Boolean get() = legIndex == journey.legs.size - 1
    /** Your latest fix, however old: the map's dot. */
    val position: Coordinate? get() = fixSource()?.coordinate
    /** You're on the ride you're at: seen moving along it, or you said so. */
    val boarded: Boolean get() = log.boardings[legIndex] != null
    /** When you'll get there, as the trip is going. */
    val eta: Instant get() = timeline.arrival
    val isRunning: Boolean get() = started && !stopped

    /** When you got there, once you have: seen at the end, or you said so. */
    val arrivedAt: Instant? get() = log.ended[journey.legs.size - 1]
    val arrived: Boolean get() = arrivedAt != null

    /** The first ride is more than an hour off and nothing has happened yet: Go says when to leave, and doesn't follow you till then. */
    val isUpcoming: Boolean
        get() {
            if (arrived || log.boardings.isNotEmpty() || log.ended.isNotEmpty()) return false
            val first = journey.legs.indexOfFirst { it.mode.isTransit }
            if (first < 0 || legIndex > first) return false
            return (timeline.steps[first].departure since now) > TripAlerts.FOLLOW_LEAD
        }

    /** Where you are as far as the leg you're on goes ([trustedFix]). */
    val trustedPosition: Coordinate? get() = trustedFix?.coordinate

    /**
     * Your latest fix, while it still says where you are on this leg: not one from before you got on
     * or off, and not an old one. A ride leaves its last fix behind sooner than a walk does, so the
     * one from the platform never holds a train underground at the station.
     */
    val trustedFix: Fix?
        get() {
            val fix = fixSource() ?: return null
            val age = now since fix.at
            if (leg.mode.isTransit) {
                if (age > RIDE_FIX_SECONDS) return null
                val since = log.boardings[legIndex]?.at ?: return fix
                return fix.takeIf { it.at >= since }
            }
            if (age > WALK_FIX_SECONDS) return null
            val since = if (legIndex > 0) log.ended[legIndex - 1] else null
            return fix.takeIf { since == null || it.at >= since.plusSeconds(-30.0) }
        }

    /** [trustedFix], unless it's too vague to say which street you're on. */
    private val goodFix: Fix? get() = trustedFix?.takeIf { (it.accuracy ?: 0.0) <= TripProgress.usableAccuracy }

    /** On a ride with no fix to go on (underground): where it has got to by the clock, drawn as an estimate. */
    val estimatedPosition: Coordinate?
        get() {
            if (!isRiding || leg.path.size < 2 || trustedPosition != null) return null
            val step = timeline.steps.getOrNull(legIndex) ?: return null
            val span = step.arrival since step.departure
            if (span <= 0) return null
            val fraction = min(1.0, max(0.0, (now since step.departure) / span))
            return PathProgress.point(fraction * PathProgress.length(leg.path), leg.path)
        }

    /** The ride this walk leads to, if any. */
    val nextRide: Leg?
        get() {
            if (leg.mode.isTransit || legIndex + 1 >= journey.legs.size) return null
            return journey.legs[legIndex + 1].takeIf { it.mode.isTransit }
        }

    val board: DepartureBoard? get() = nextRide?.let(::board)

    data class Ahead(val ride: Leg, val board: DepartureBoard)

    /** The bus ride you're walking to or waiting for, with departures to choose from: the thing to decide on the way there. */
    val departuresAhead: Ahead?
        get() {
            val ride = (nextRide ?: leg.takeIf { isWaiting })?.takeIf { BusWatch.fromLeg(it) != null } ?: return null
            if (isUpcoming || arrived) return null
            return board(ride)?.asOf(now)?.takeIf { it.departures.isNotEmpty() }?.let { Ahead(ride, it) }
        }

    /** A ride's departures, with the one the timeline has you on (or catching) as its planned one. */
    fun board(ride: Leg): DepartureBoard? {
        val board = knownBoard(ride) ?: return null
        val index = journey.legs.indexOfFirst { it.id == ride.id }
        if (index >= legIndex && index >= 0) timeline.steps.getOrNull(index)?.let { return board.copy(plannedId = it.service?.id) }
        return board
    }

    /** A ride's departures; with none to be had (picked up again offline), the one you were going for. */
    private fun rawBoard(ride: Leg): DepartureBoard? {
        knownBoard(ride)?.let { return it }
        val pick = picks[ride.id]?.takeIf { !it.departure.hasGone(now) } ?: return null
        val yours = pick.departure.copy(isRealtime = false)
        return DepartureBoard(yours.stopName, listOf(yours), plannedId = yours.id, isInsisted = pick.byYou, isOnlyYours = true)
    }

    /**
     * A ride's board as loaded, found by the plan's own leg (the store keys boards by planned time),
     * with live times where there are any, for the departure you're going for.
     */
    private fun knownBoard(ride: Leg): DepartureBoard? {
        val planned = journey.legs.firstOrNull { it.id == ride.id } ?: ride
        val pick = picks[ride.id]
        val board = live.board(planned, timetable(planned), now)?.going(pick) ?: return null
        // The one you chose stays through an answer that misses it out, as on the route's page.
        return pick?.let { board.keeping(it, now) } ?: board
    }

    /**
     * When you can be at the stop of a ride still ahead, at the soonest: its own, or the one your walk
     * goes to where the bus you're taking leaves from another.
     */
    fun ready(ride: Leg): Instant? = places(ride).firstOrNull()?.ready

    /** When you can be at the soonest at the stop the departure you're taking leaves from. */
    fun standBy(ride: Leg): Instant? {
        val places = places(ride)
        val stop = timeline.steps.getOrNull(journey.legs.indexOfFirst { it.id == ride.id })?.service?.stop ?: return places.firstOrNull()?.ready
        return places.minOfOrNull { it.ready.plusSeconds(it.stop?.walk(stop) ?: 0.0) }
    }

    /** Which departures of a ride still ahead you could be there for. */
    fun reach(ride: Leg): BusReach? = places(ride).map { BusReach.of(it.ready, it.run, now, at = it.stop) }.reduceOrNull(BusReach::or)

    /** A stop a ride could be caught from, when you could be there at a walk, and the seconds a run would save. */
    private data class Standing(val stop: BusReach.Stop?, val ready: Instant, val run: Double = 0.0)

    /** The stop you're at or on your way to first; then the others its departures leave from. */
    private fun places(ride: Leg): List<Standing> {
        val index = journey.legs.indexOfFirst { it.id == ride.id }
        if (index < legIndex || index < 0) return emptyList()
        val planned = Reach.forRide(index, timeline.journey, query.time, underWay = true).earliest(now)
        val own = ride.stop
        if (index == legIndex) {
            return waysTimed?.to?.map { (stop, left) -> Standing(stop, planned.plusSeconds(left)) }?.sortedBy { it.ready } ?: listOf(Standing(own, planned))
        }
        val isOnFoot = index == legIndex + 1 && !leg.mode.isTransit
        // On the walk there: by the walking that's left, as you may have set off before the plan did.
        val left = walkLeftTimed.takeIf { isOnFoot }
        if (own == null) {
            if (!isOnFoot) return listOf(Standing(null, planned))
            return listOf(Standing(null, minOf(maxOf(now, planned), now.plusSeconds(left ?: leg.duration)), run(ride)))
        }
        if (left != null) return waysTimed?.to.orEmpty().map { (stop, left) -> Standing(stop, now.plusSeconds(left), saved(left, left * pace)) }
        // The plan's walk to a first ride is timed to the stop its departure leaves from.
        val ways = journey.ways(index, rawBoard(ride)?.departures.orEmpty()) ?: return listOf(Standing(own, planned))
        val isFirst = journey.legs.take(index).none { it.mode.isTransit }
        val aimed = timeline.steps.getOrNull(index)?.service?.stop?.takeIf { isFirst } ?: own
        return ways.to.map { (stop, seconds) ->
            val there = maxOf(now, planned.plusSeconds(seconds - ways.left(aimed)))
            if (isOnFoot) Standing(stop, minOf(there, now.plusSeconds(seconds)), PlannedTrip.run(seconds)) else Standing(stop, there)
        }
    }

    /** Waiting for a bus: the stops you may be at that aren't the ride's own. The one you walked to, and the one the bus you're taking leaves from. */
    private val otherStops: List<BusReach.Stop>
        get() {
            if (!isWaiting || leg.mode != LegMode.bus) return emptyList()
            val taking = timeline.steps.getOrNull(legIndex)?.service?.takeIf { it.otherStop(leg) != null }?.stop
            return listOfNotNull(walkedTo, taking).distinct()
        }

    /**
     * How far each stop of the ride at hand is from you. On the way there with no fix yet, by the plan's
     * walk. Waiting, only where you may be at another stop than its own: a fix can be that far out.
     */
    private fun ways(): TripTimeline.Ways? {
        if (leg.mode.isTransit) {
            val own = leg.stop ?: return null
            val others = otherStops.ifEmpty { return null }
            val here = trustedPosition ?: return walkedTo?.let { TripTimeline.Ways(listOf(it to 0.0)) }
            return TripTimeline.Ways((listOf(own) + others).map { stop ->
                val metres = here.distance(stop.at)
                stop to if (metres > AT_STOP_METRES) metres * ALONG_STREETS / pace else 0.0
            })
        }
        val ride = nextRide ?: return null
        val own = ride.stop ?: return null
        val departures = rawBoard(ride)?.departures.orEmpty()
        val left = walkLeftTimed ?: return journey.ways(legIndex + 1, departures)
        val aim = walkGoesTo?.stop ?: own
        val others = (listOf(own) + departures.stops(own)).filter { it.walk(aim) > 0 }
        return TripTimeline.Ways(listOf(aim to left) + others.mapNotNull { stop -> metresTo(stop)?.let { stop to it / pace } })
    }

    /** Metres on foot to a [stop] the walk isn't drawn to: along it for as long as you're on it and the stop's ahead, never nearer than in a straight line. */
    private fun metresTo(stop: BusReach.Stop): Double? {
        val here = lastSeen ?: return null
        val straight = here.distance(stop.at)
        val along = listOfNotNull(leg.path, walk?.path).filter { it.size > 1 }.firstNotNullOfOrNull { path ->
            val from = PathProgress.locate(here, path)?.takeIf { it.distanceFromPath <= OFF_WALK_METRES } ?: return@firstNotNullOfOrNull null
            val to = PathProgress.locate(stop.at, path) ?: return@firstNotNullOfOrNull null
            (to.distanceAlong - from.distanceAlong).takeIf { it >= 0 }?.let { it + to.distanceFromPath * ALONG_STREETS }
        }
        if (along != null) return max(along, straight)
        val all = leg.distanceMeters?.let { it + (nextRide?.stop?.at?.distance(stop.at) ?: 0.0) }
        return offWalk(straight, all)
    }

    /** With no path to measure along: the walk's own length while that's likely, from how far off its end is. */
    private fun offWalk(straight: Double, all: Double?): Double = min(max(all ?: Double.MAX_VALUE, straight), straight * ALONG_STREETS)

    /** Where you are, or were when the phone last knew: walking on with no fix, you're no nearer than that for certain. */
    private val lastSeen: Coordinate? get() = trustedPosition ?: seenOnWalk
    private var seenOnWalk: Coordinate? = null

    /** How far off the walk's end is in a straight line: the least there is left to do before a ride. Null with no fix to go by. */
    private val straightToEnd: Double?
        get() {
            if (nextRide == null) return null
            val end = walkGoesTo?.stop?.at ?: walk?.path?.lastOrNull() ?: leg.end ?: return null
            return lastSeen?.distance(end)
        }

    /** How many seconds sooner than [ready] a run would have you at the stop you're walking to. Less when you're going at more than a walk already. */
    fun run(ride: Leg): Double {
        if (leg.mode.isTransit || journey.legs.indexOfFirst { it.id == ride.id } != legIndex + 1) return 0.0
        val metres = metresToWalk?.takeIf { walkProgress != null || lastSeen != null } ?: return PlannedTrip.run(leg.duration)
        return saved(walkLeftTimed ?: (metres / pace), metres)
    }

    /** What running [metres] would save on [left] seconds, at twice an ordinary walk. */
    private fun saved(left: Double, metres: Double): Double = min(max(0.0, left - metres / (2 * Connection.walkingSpeed)), PlannedTrip.LONGEST_RUN_SECONDS)

    /** Which buses you could still catch, while you're on the way to one; null once you're on it. */
    val busReach: BusReach?
        get() {
            val ride = (if (leg.mode == LegMode.bus) leg else nextRide)?.takeIf { it.mode == LegMode.bus }
            return ride?.let(::busReach)
        }

    /** The same for any ride still ahead, for its stop's own view. */
    fun busReach(ride: Leg): BusReach? = if (ride.id == leg.id && boarded) null else reach(ride)

    /** You'd miss the next ride at this pace but not at a run: a bus by what marks it above and on the map, a train by its platform too. */
    val isARun: Boolean
        get() {
            val ride = nextRide ?: return false
            val departure = nextRideDeparture ?: return false
            // Nobody's told to run for one that may not be coming.
            if (timeline.steps.getOrNull(legIndex + 1)?.service?.reportedClosed != null) return false
            val connection = connection?.takeIf { it.verdict == Connection.Verdict.missing } ?: return false
            return if (ride.mode == LegMode.bus) busReach(ride)?.needsRun(departure, stopAhead(ride)) == true else departure >= connection.ready.plusSeconds(-run(ride))
        }

    /** The stop the next ride's departure leaves from. */
    private fun stopAhead(ride: Leg): BusReach.Stop? = timeline.steps.getOrNull(legIndex + 1)?.service?.stop ?: ride.stop

    /** Aboard a bus: the others on its road are no use to you now. */
    val isOnBus: Boolean get() = leg.mode == LegMode.bus && boarded

    /** What [differences] was worked out from. */
    private data class Compared(val timeline: TripTimeline, val boards: List<DepartureBoard?>, val leg: Int, val minute: Long)
    private val compared = mutableMapOf<String, Pair<Compared, Map<String, Int>>>()

    /**
     * What taking each other departure of a ride still ahead would do to when you get there, in
     * minutes, through every change after it, as on the route's page before Go. By departure; one
     * whose later rides are past what their boards cover is left out.
     */
    fun differences(ride: Leg): Map<String, Int> {
        val index = journey.legs.indexOfFirst { it.id == ride.id }
        if (index < 0 || index < legIndex || (index == legIndex && boarded)) return emptyMap()
        val yours = timeline.steps.getOrNull(index)?.service?.id ?: return emptyMap()
        // With no saying when yours gets there, there's no saying what another would change.
        if (timeline.steps.any { it.isEstimate }) return emptyMap()
        val boards = journey.legs.map { if (it.mode.isTransit) rawBoard(it) else null }
        val from = Compared(timeline, boards, legIndex, Math.floorDiv(now.epochSecond, 60L))
        compared[ride.id]?.let { (known, differences) -> if (known == from) return differences }
        val reach = reach(ride) ?: BusReach.of(now, now = now, at = ride.stop)
        val open = boards[index]?.departures.orEmpty().filter { !it.isCancelled && it.id != yours && !it.isTooSoon(reach) }
        // A later ride's departures are still to come in: what an earlier one could meet there isn't known.
        val isWaiting = journey.legs.indices.drop(index + 1).any { journey.legs[it].mode.isTransit && boards[it] == null }
        val differences = open.take(PlannedTrip.COMPARED).mapNotNull { departure ->
            val other = timed { leg ->
                val at = journey.legs.indexOfFirst { it.id == leg.id }
                boards.getOrNull(at)?.let { if (at == index) it.copy(plannedId = departure.id, isInsisted = true) else it }
            }
            if (other.steps.any { it.isEstimate } || (isWaiting && departure.expected < timeline.steps[index].departure)) null
            else departure.id to Strip.shownMinutes(timeline.arrival, other.arrival)
        }.toMap()
        compared[ride.id] = from to differences
        return differences
    }

    /** Takes another departure for a ride still to come, as you do on the route's page before Go. */
    fun pick(departure: Departure, ride: Leg) {
        if (stopped || arrived || journey.legs.none { it.id == ride.id } || (leg.id == ride.id && boarded)) return
        tapped()
        picks = picks + (ride.id to DeparturePick(departure, byYou = true, seen = now))
        // Waiting for that one now: the one before it leaving is nothing you missed, or might be on.
        if (leg.id == ride.id) {
            waitingFor = null
            gone = null
            missedSaid = null
            missedSeenFor = null
        }
        retime()
        aimWalk()
        publish()
    }

    /** The bus the map picks out: the one you're on, or the live one you're going for. */
    val markedBus: String?
        get() {
            val on = if (boarded) live.aboard(leg, yourDeparture, now) ?: yourDeparture else upcomingRide?.let { timeline.steps.getOrNull(it)?.service }
            return on?.let { BusSnapshot.vehicle(it.id) }
        }

    /** The bus you were last going for, which stays yours when its live times drop out. */
    val heldBus: String? get() = upcomingRide?.let { picks[journey.legs[it].id] }?.let { BusSnapshot.vehicle(it.id) }

    /**
     * A leg as it's really being travelled: another acceptable line's name, colour and direction when
     * the departure you're on or catching is one of its. The plan's own leg in every other way.
     */
    fun activeLeg(index: Int): Leg {
        val leg = journey.legs[index]
        val service = timeline.steps.getOrNull(index)?.service ?: return leg
        if (!leg.mode.isTransit) return leg
        // Another stop's own name; the plan's keeps the plan's, however the feed spells it.
        val shown = if (service.otherStop(leg) == null || service.stopName.isEmpty()) leg else leg.copy(fromName = service.stopName, platform = service.platform)
        if (service.line.isEmpty() || Journey.normalise(leg.line ?: service.line) == Journey.normalise(service.line)) return shown
        return shown.copy(line = service.line, lineColor = service.lineColor, headsign = service.headsign.ifEmpty { leg.headsign })
    }

    /** A departure's line, where it isn't the one you're heading for: its time needs its own number. As the source spells it. */
    fun otherLine(departure: Departure): String? {
        val heading = Replan.ride(activeLeg(if (nextRide == null) legIndex else legIndex + 1))
        return departure.line.takeIf { it.isNotEmpty() && Journey.normalise(it) != Journey.normalise(heading) }
    }

    /** One leaving before yours that you could still be there for, and how many minutes sooner it gets there. */
    data class Earlier(val departure: Departure, val minutes: Int, val isRun: Boolean)

    /** On the walk to a ride, an earlier one that gets there sooner: one you'd make at a walk, or [Earlier.isRun] only at a run. */
    fun earlier(connection: Connection): Earlier? {
        val ride = nextRide ?: return null
        val board = board ?: return null
        val reach = reach(ride) ?: BusReach.of(connection.ready, now = now, at = ride.stop)
        fun after(time: Instant, isRun: Boolean): Earlier? {
            // One that may not be coming is nothing to hurry for.
            val departure = board.earlierThanPlanned(time) { it.reportedClosed == null && !it.isTooSoon(reach) && (isRun || !it.needsRun(reach)) } ?: return null
            return board.arrivalMinutes(departure)?.takeIf { it < 0 }?.let { Earlier(departure, -it, isRun) }
        }
        // A bus by what marks it on the map; a train by its platform too.
        return after(if (ride.mode == LegMode.bus) now else connection.ready, isRun = false) ?: after(now, isRun = true)
    }

    /** A bus to take before yours, and how many minutes sooner it gets there. */
    data class Sooner(val bus: Departure, val minutes: Int)

    /**
     * At the stop, a bus that comes before the one Go counts down to and gets there sooner: another
     * line's, or an earlier one of yours you were too far off for when yours was picked (not by you:
     * then you know). A word, not a switch: letting it go isn't missing yours. One of yours only when
     * it's seen coming, as the timetable's may be the bus you're for, and not for a minute: two that
     * run together are as good as each other. Only with a fix there, as the clock alone can put you at
     * a stop you're still walking to; the last one will do, however old.
     */
    val soonerBus: Sooner?
        get() {
            if (arrived || !isWaiting || isUpcoming || leg.mode != LegMode.bus) return null
            val start = leg.start ?: return null
            val fix = fixSource()?.takeIf { (it.accuracy ?: 0.0) <= TripProgress.usableAccuracy && (it.speed ?: 0.0) < 3 } ?: return null
            if (fix.at < (log.ended[legIndex - 1] ?: log.began).plusSeconds(-30.0)) return null
            if (fix.coordinate.distance(start) >= TripProgress.atStartDistance(leg)) return null
            val board = board(leg) ?: return null
            val bus = board.earlierThanPlanned(now) ?: return null
            val gain = board.arrivalDifference(bus)?.takeIf { it < -30 } ?: return null
            if (otherLine(bus) == null && (!bus.isRealtime || picks[leg.id]?.byYou == true || gain > -90)) return null
            if (bus.otherStop(leg) != null && now.plusSeconds(fix.coordinate.distance(bus.stopCoordinate) / Connection.walkingSpeed) >= bus.expected) return null
            return Sooner(bus, Math.round(-gain / 60).toInt())
        }

    /** The line of the one that left, which may not be the next one's. */
    fun lineOf(gone: Waited): String = gone.service?.line?.ifEmpty { null } ?: Replan.ride(journey.legs[gone.leg])

    /** Whether the one that left needs its line said: another line's is next, or would do. */
    fun namesLine(gone: Waited): Boolean {
        val leg = journey.legs[gone.leg]
        val left = Journey.normalise(lineOf(gone))
        return left != Journey.normalise(Replan.ride(activeLeg(gone.leg))) || leg.allLines.size > 1 ||
            board(leg)?.departures.orEmpty().any { it.line.isNotEmpty() && Journey.normalise(it.line) != left }
    }

    /** A walk to another stop than the ride's own: the walk, that stop, and the last of it in metres, which no path is drawn for. */
    private data class Aim(val walk: Leg, val stop: BusReach.Stop, val stretch: Double)

    /** Where the walk you're on really goes: the departure you're taking may leave from the next stop along. Off the way to the ride's own where that comes nearest. */
    private val aim: Aim?
        get() {
            val ride = nextRide ?: return null
            val service = timeline.steps.getOrNull(legIndex + 1)?.service ?: return null
            val further = service.otherStop(ride) ?: return null
            val stop = service.stop ?: return null
            val off = if (leg.path.size > 1) PathProgress.locate(stop.at, leg.path) else null
            if (off == null) return Aim(leg.copy(path = leg.path + stop.at, distanceMeters = leg.distanceMeters?.let { it + further }), stop, further)
            val share = off.distanceAlong / max(1.0, off.distanceAlong + off.remaining)
            val walk = leg.copy(path = PathProgress.upTo(off.distanceAlong, leg.path) + stop.at, distanceMeters = leg.distanceMeters?.let { it * share + off.distanceFromPath })
            return Aim(walk, stop, off.distanceFromPath)
        }

    /** The journey with the walk you're on ending there. */
    private val onFoot: Journey
        get() = aim?.let { aim -> journey.copy(legs = journey.legs.mapIndexed { index, leg -> if (index == legIndex) aim.walk else leg }) } ?: journey

    /** Points the walk at the stop your bus leaves from, and times it to there. */
    private fun aimWalk() {
        if (leg.mode.isTransit) return
        val aim = aim
        val aimed = WalkRoute.fallback(aim?.walk ?: leg)
        if (walk?.path == aimed?.path && walkGoesTo == aim) return
        walk = aimed
        walkGoesTo = aim
        walkProgress = null
        placeOnWalk()
        retime()
    }

    /** Where the walk you're on goes, where that isn't the ride's own stop; and the one you walked to, where you still are once that bus has gone. */
    private var walkGoesTo: Aim? = null
    private var walkedTo: BusReach.Stop? = null

    /**
     * How far along the walk you are. A fix far from it isn't on it (a step made by hand before the fix
     * caught up): its nearest point could be the end. iOS walks a fresh route from there; Android has no
     * walking router, so the walk counts as not begun.
     */
    private fun placeOnWalk() {
        val here = trustedPosition ?: return
        seenOnWalk = here
        val walk = walk ?: return
        walkProgress = PathProgress.locate(here, walk.path)?.takeIf { it.distanceFromPath <= OFF_WALK_METRES }
    }

    /**
     * The ride you're taking from another stop than its own, and where that is: on foot along its road
     * until then, however fast.
     */
    private val otherStopAhead: Pair<Int, Coordinate>?
        get() {
            val ride = upcomingRide ?: return null
            val service = timeline.steps.getOrNull(ride)?.service?.takeIf { it.otherStop(journey.legs[ride]) != null } ?: return null
            return ride to service.stopCoordinate
        }

    /** A walk between two rides that never leaves the station. */
    fun isChange(index: Int): Boolean {
        val spliced = splicedFrom?.let { index >= it } ?: false
        return GoGuide.isChange(journey, index, if (spliced) splicedSource else journey.sources.firstOrNull()?.provider)
    }

    /** When the ride you're walking to leaves: the departure the timeline has you catching. */
    val nextRideDeparture: Instant? get() = if (nextRide == null) null else timeline.steps.getOrNull(legIndex + 1)?.departure

    /** When the ride you're at leaves: the one you got on, or the one you'll catch. */
    val rideDeparture: Instant get() = timeline.steps.getOrNull(legIndex)?.departure ?: leg.departure

    /** At the stop, or as far as Go knows: not on the ride till you say so or are seen riding, however late it is. */
    val isWaiting: Boolean get() = leg.mode.isTransit && !boarded && !arrived
    val isRiding: Boolean get() = leg.mode.isTransit && boarded && !arrived

    private val upcomingRide: Int?
        get() = if (nextRide != null) legIndex + 1 else if (isWaiting) legIndex else null

    /** When the ride you're on gets you there. */
    val rideArrival: Instant get() = timeline.steps.getOrNull(legIndex)?.arrival ?: leg.arrival

    /** The live board's entry for the departure you're on, if the board has it. */
    private val yourLiveDeparture: Departure?
        get() = yourDeparture?.let { mine -> board(leg)?.departures?.firstOrNull { it.id == mine.id } }

    /**
     * The ride you're at or on, as the boards have it: which departure, and when it gets in. Its
     * change is news of the trip (a train held, the next one after a miss). Null on a walk, and past
     * what the boards know: there the timeline only drifts with the clock. While Go is asking about
     * the one that left, it stays that one: trains going by a phone nobody answers aren't news.
     */
    val serviceNews: Pair<String?, Instant?>?
        get() {
            if (!leg.mode.isTransit) return null
            asking?.let { return it.service?.id to it.departure }
            val boarding = log.boardings[legIndex]
            if (boarding != null) {
                val mine = boarding.departure ?: return null to boarding.at.plusSeconds(leg.duration)
                val live = yourLiveDeparture
                return mine.id to (live?.arrivalThere ?: live?.expected?.plusSeconds(leg.duration) ?: mine.arrivalThere)
            }
            val step = timeline.steps.getOrNull(legIndex)?.takeIf { !it.isEstimate } ?: return null
            return step.service?.id to step.arrival
        }

    /**
     * The arrival with the ride you're on as late as its live board says (the timeline keeps the
     * departure you boarded): the rest of the trip moves with it. Null when the board doesn't say.
     */
    val liveEta: Instant?
        get() {
            if (!leg.mode.isTransit) return null
            val live = yourLiveDeparture ?: return null
            val there = live.arrivalThere ?: live.expected.plusSeconds(leg.duration)
            val step = timeline.steps.getOrNull(legIndex) ?: return null
            return eta.plus(java.time.Duration.between(step.arrival, there)).takeIf { there > step.arrival } ?: eta
        }

    /** The departure you're on, once Go knows which. */
    val yourDeparture: Departure? get() = log.boardings[legIndex]?.departure

    /** What missing that ride does to your arrival, through every later change. */
    val ifMissed: IfMissed? get() = upcomingRide?.let { IfMissed.make(timeline.journey, it) { leg -> board(leg) } }

    /** What to do next on the walk, and how far ahead it is. */
    val guidance: Pair<String?, Double>?
        get() {
            val walk = walk ?: return null
            if (leg.mode.isTransit) return null
            val next = walk.guidance(walkProgress?.distanceAlong ?: 0.0)
            // With no turn left it's the rest of the walk, and there's one figure for that: a source's
            // own length for the walk isn't always its path's.
            return if (next.first == null) next.copy(second = remainingWalk ?: next.second) else next
        }

    /**
     * On the way to a ride never less than it is in a straight line, and off the walk by how far that is.
     * Off the last walk it's all of it. (Stepped on by hand, the fix may only be behind.)
     */
    val remainingWalk: Double?
        get() {
            if (leg.mode.isTransit) return null
            val straight = straightToEnd
            walkProgress?.let { return max(it.remaining, straight ?: 0.0) }
            val all = walk?.distance ?: (walkGoesTo?.walk ?: leg).distanceMeters
            return if (straight == null) all else offWalk(straight, all)
        }

    /** The same as it takes to walk: on to a stop there's no path drawn to, it's further along the streets than the line there. */
    private val metresToWalk: Double?
        get() {
            val left = remainingWalk ?: return null
            val streets = left + min(left, walkGoesTo?.stretch ?: 0.0) * (ALONG_STREETS - 1)
            return if (walkProgress != null) streets else min(streets, max(left, (straightToEnd ?: Double.MAX_VALUE) * ALONG_STREETS))
        }

    /** Your pace on foot while moving. */
    private val speed: Double? get() = Connection.pace(trustedFix?.speed)
    private val pace: Double get() = speed ?: Connection.walkingSpeed

    val connection: Connection?
        get() {
            val ride = nextRide ?: return null
            val departure = nextRideDeparture ?: return null
            val remaining = metresToWalk ?: return null
            if (trustedPosition == null) return null
            val connection = Connection.make(remaining, speed, now, departure, ride.mode)
            // The half minute at the pole is no reason to call it missed, or a run, where the map and the departures don't.
            val isAWalk = connection.verdict == Connection.Verdict.missing && ride.mode == LegMode.bus &&
                busReach(ride)?.let { it.canCatch(departure, stopAhead(ride)) && !it.needsRun(departure, stopAhead(ride)) } == true
            return if (isAWalk) connection.copy(spare = 0.0) else connection
        }

    /**
     * When you could be on the platform for the next ride: now, at its stop; the pace check's time
     * while walking to it (with no trusted fix, the walk's timetabled end plus the platform time);
     * null on a ride. Nothing leaving before it can be offered as one to catch.
     */
    val reachableBy: Instant?
        get() = when {
            isWaiting -> now
            // With no trusted fix (none yet, or approximate location only): the walk's timetabled end plus the platform time.
            !leg.mode.isTransit && nextRide != null -> connection?.ready
                ?: timeline.steps.getOrNull(legIndex)?.arrival?.plusSeconds(Connection.platformTime(nextRide!!.mode))
            else -> null
        }

    /** You said you missed the one that left. */
    val saidMissed: Boolean get() = gone != null && missedSaid == gone

    /** Seen standing at the stop since the one you were at left, past the minute it could still be caught in. */
    val missedSeen: Boolean
        get() {
            val left = gone?.takeIf { it.leg == legIndex && !boarded } ?: return false
            val fix = fixSource()?.takeIf { (it.accuracy ?: 0.0) <= TripProgress.usableAccuracy } ?: return false
            if (fix.at <= left.departure.plusSeconds(TripTimeline.catchGrace)) return false
            return TripProgress.missed(leg, now, fix.coordinate, left.departure, fix.speed)
        }

    /** Missed the departure you were at the stop for: seen still there after it left, or you said so. One answer for the card, the step, the notification and re-planning. */
    val missedRide: Boolean
        get() = isWaiting && gone?.leg == legIndex && (saidMissed || missedSeenFor == gone || missedSeen)

    /** The one that left with no word of you: Go is asking whether you got on it. */
    val asking: Waited? get() = gone?.takeIf { it.leg == legIndex && isWaiting && !missedRide }

    /** What the one-tap step button does now, if anything. */
    val manualStep: Step?
        get() {
            if (arrived || isUpcoming) return null
            nextRide?.let { return Step.Boarded(it) }
            if (leg.mode.isTransit) {
                // Past your stop on the last ride, being off it isn't being there: the way from here is the step.
                if (boarded) return if (overshot && isLastLeg) null else Step.GotOff(leg)
                // The one you were at has left: the question has its own answers.
                return if (asking != null) null else Step.Boarded(leg)
            }
            if (!isLastLeg) return null
            // Near the end, where a fix won't settle on the pin; or once you'd be there, with no fix to see it by.
            val here = trustedPosition ?: return if (!locationAllowed() || now >= timeline.arrival.plusSeconds(-60.0)) Step.Here else null
            return if (minOf(leg.end?.distance(here) ?: Double.MAX_VALUE, query.destination.coordinate.distance(here)) < HERE_METRES) Step.Here else null
        }

    /** How the ride you're on is going: from the vehicle where it says, else a good fix, else the clock. */
    val rideProgress: RideProgress?
        get() {
            if (!isRiding) return null
            val fix = goodFix
            val near = fix != null && (leg.end?.let { fix.coordinate.distance(it) } ?: Double.MAX_VALUE) < (if (leg.mode.isOnRoad) 250 else 450)
            live.stops(leg, yourDeparture, now)?.let { stops ->
                val next = stops.left <= 1 || near
                return RideProgress(stops.left, stops.next, next, next, isEstimated = false)
            }
            val step = timeline.steps[legIndex]
            val along = fix?.takeIf { leg.path.size > 1 }?.let { PathProgress.locate(it.coordinate, leg.path) }
                ?.takeIf { it.distanceFromPath <= TripProgress.onLineDistance(leg.mode) }
            val done = if (along != null) {
                val whole = along.distanceAlong + along.remaining
                if (whole > 0) along.distanceAlong / whole else 0.0
            } else {
                val whole = step.arrival since step.departure
                if (whole > 0) (now since step.departure) / whole else 0.0
            }
            val stops = max(leg.stopCount ?: 0, if (leg.intermediateStops.isEmpty()) 0 else leg.intermediateStops.size + 1)
            val left = if (stops > 0) stops - min(stops, max(0, (done * stops).toInt())) else null
            // With a good fix, only being near the stop counts, never the clock: a late bus a mile off isn't at the next stop.
            if (along != null) return RideProgress(left, null, near, near, isEstimated = true)
            val due = (rideArrival since now) <= TripAlerts.lead(leg.duration)
            return RideProgress(left, null, left == 0 || due, approachingIsLive = false, isEstimated = true, byTimetable = true)
        }

    /** The platform of the train Go has you catching, once a board has it, otherwise the plan's. */
    fun platform(ride: Leg): String? {
        val index = journey.legs.indexOfFirst { it.id == ride.id }
        if (index < 0) return ride.platform
        return timeline.steps.getOrNull(index)?.service?.platform ?: ride.platform
    }

    /** You did something: from here the trip is where you say it is, not where a guess would put it. */
    private fun tapped() {
        now = clock()
        lastLook = now
        placeBy = null
        offEarly = null
    }

    fun take(step: Step) {
        if (stopped || arrived) return
        tapped()
        when (step) {
            is Step.Boarded -> {
                val index = journey.legs.indexOfFirst { it.id == step.ride.id }
                if (index < 0) return
                keep(Change.Boarded(Replan.ride(activeLeg(index))))
                val left = gone?.takeIf { it.leg == index }
                val asked = left != null && asking == left
                val said = left != null && saidMissed
                if (index != legIndex) moveTo(index)
                when {
                    // "Did you get on the 06:41?" Yes: that one, when it left.
                    left != null && asked -> recordBoarding(index, left)
                    // Not the one you said you missed.
                    left != null && said -> recordBoarding(index, notBefore = left.departure.plusSeconds(TripTimeline.catchGrace))
                    // Seen at the stop after it left (or nothing has): the one nearest the tap, which may be that one, held at the platform.
                    else -> recordBoarding(index)
                }
                // The one it turned out to be, which may be another line's that was at the stop.
                undoable = undoable?.copy(change = Change.Boarded(Replan.ride(activeLeg(index))))
            }
            is Step.GotOff -> {
                keep(Change.GotOff(Replan.ride(activeLeg(legIndex))))
                if (isLastLeg) return arrive(bySight = false)
                moveTo(legIndex + 1)
            }
            Step.Here -> {
                keep(Change.Arrived)
                return arrive(bySight = false)
            }
        }
        retime()
        publish()
    }

    /** "I missed it": the one that left went without you. The timeline has the next one already; saying so is an event for a re-plan. */
    fun missedIt() {
        val left = asking ?: return
        if (stopped) return
        tapped()
        keep(Change.Missed(left.departure))
        missedSaid = left
        retime()
        publish()
    }

    // Undo

    /** The trip as it stood before a change, to go back to. */
    private data class Before(
        val change: Change, val at: Instant,
        val journey: Journey, val legIndex: Int, val log: TripLog,
        val gone: Waited?, val waitingFor: Waited?, val missedSaid: Waited?, val missedSeenFor: Waited?,
        val replan: ReplanState, val replanWatch: Replan.Watch, val checkedWaits: Set<String>,
        val overshot: Boolean, val splicedFrom: Int?, val splicedSource: ProviderID?, val picks: Map<String, DeparturePick>,
        val walkedTo: BusReach.Stop?,
    )

    private fun before(change: Change) = Before(
        change, now, journey, legIndex, log, gone, waitingFor, missedSaid, missedSeenFor,
        replan, replanWatch, checkedWaits, overshot, splicedFrom, splicedSource, picks, walkedTo,
    )

    private fun keep(change: Change) {
        undoable = before(change)
    }

    /** What Undo would take back, for ten seconds after it happened. */
    val undo: Change? get() = undoable?.takeIf { (clock() since it.at) in 0.0..UNDO_SECONDS && !stopped }?.change

    /** Takes back the last change while it still can be. The searches sent since stay counted. */
    fun undoLast() {
        val before = undoable?.takeIf { undo != null }
        undoable = null
        if (before == null) return bump()
        tapped()
        restore(before)
        publish()
    }

    private fun restore(before: Before) {
        val watch = replanWatch
        journey = before.journey
        legIndex = before.legIndex
        log = before.log
        gone = before.gone
        waitingFor = before.waitingFor
        missedSaid = before.missedSaid
        missedSeenFor = before.missedSeenFor
        // A search that was out has been answered since, or its answer is for a trip that's gone.
        replan = if (before.replan is ReplanState.Looking) ReplanState.Idle else before.replan
        replanWatch = before.replanWatch.counting(watch)
        checkedWaits = before.checkedWaits
        overshot = before.overshot
        splicedFrom = before.splicedFrom
        splicedSource = before.splicedSource
        picks = before.picks
        if (before.change is Change.GotOffEarly) staysAboard += before.legIndex
        offEarly = null
        arrivedBySight = false
        sentAlerts = null
        freshLeg()
        walkedTo = before.walkedTo
        placeOnWalk()
        retime()
        aimWalk()
        alerts.offer((replan as? ReplanState.Offered)?.let { Replan.message(it.offer, it.reason, timeline) })
    }

    /** Nothing read out of earlier fixes counts on the leg you're now at. */
    private fun freshLeg() {
        detector.reset()
        alighting.reset()
        stillAboard.reset()
        dwell.reset()
        dwelt = false
        lateArrival = null
        walkProgress = null
        walk = if (!leg.mode.isTransit) WalkRoute.fallback(leg) else null
        walkGoesTo = null
        walkedTo = null
        seenOnWalk = null
        seenOn = null
    }

    fun start() {
        if (started || stopped) return
        started = true
        now = clock()
        if (isResumed) catchUp()
        retime()
        // A faster way on show when the app was stopped wasn't kept: its notification's Switch would do nothing.
        if (isResumed) alerts.offer(null)
        lastLook = now
        follow()
        publish()
        // Later changes' boards say what missing a ride costs and re-time the trip. Fetch any not
        // held, once (only the next ride's refreshes after).
        val later = journey.legs.drop(legIndex).filter { it.mode.isTransit && timetable(it) == null }
        if (later.isNotEmpty()) scope.launch { for (ride in later) loadBoard(ride) }
    }

    /** The trip's notification, once Go follows you: not all day for a trip tonight, but from an hour before its first ride. */
    private fun follow() {
        if (!started || following || isUpcoming) return
        following = true
        presenter.start(query.destination.name, card(), adopt = isResumed)
    }

    private fun present() {
        if (following) presenter.update(card())
    }

    /** End: nothing more is shown, scheduled or kept. */
    fun stop() {
        if (stopped) return
        stopped = true
        presenter.end()
        alerts.cancel()
        alerts.offer(null)
        sentAlerts = null
        replanJob?.cancel()
        replanJob = null
        // Ended: nothing to pick up next launch.
        store?.clear()
        lastSaved = null
        bump()
    }

    /**
     * Picked up after the app was stopped: one look at the clock and where you are, as a tick takes,
     * for the time it was stopped. A ride the clock finished ends when it got in, not now; nothing
     * that happened meanwhile sets off a re-plan.
     */
    fun catchUp() {
        catchingUp = true
        // By the clock first: a ride due in has ended, when it was due.
        look()
        val hadFix = !arrived && jumpToFix()
        catchingUp = false
        // With a fix off the walk counted again, now that it's known not to be past it.
        if (!arrived) retime()
        lastReplanEvent = replanEvent
        if (!hadFix && awaitingFix == null && !lookedForFix) awaitingFix = now
        lookedForFix = true
    }

    /** A fix good enough to place a trip picked up again: fresh for the leg it was left on, and not a vague one. */
    private val placingFix: Fix?
        get() {
            val oldest = if (leg.mode.isTransit && boarded) RIDE_FIX_SECONDS else WALK_FIX_SECONDS
            return fixSource()?.takeIf { (now since it.at) <= oldest && (it.accuracy ?: 0.0) <= TripProgress.usableAccuracy }
        }

    /**
     * A fix at the end of a leg further on says you got that far while the app was stopped: walks end
     * only where you're seen, and no tick saw you. Not at the end of a ride you're running through at
     * speed, not a leg the plan doesn't reach for ten minutes yet, and not a later stop that happens
     * to be back by where this leg began.
     */
    private fun jumpToFix(): Boolean {
        val fix = placingFix ?: return false
        val from = leg.start
        val reached = journey.legs.indices.drop(legIndex).lastOrNull { index ->
            val later = journey.legs[index]
            if (later.mode.isTransit && fix.speed != null && fix.speed > TripProgress.cruisingSpeed(later.mode)) return@lastOrNull false
            val near = if (later.mode.isTransit) TripProgress.alightedDistance(later.mode) else TripProgress.arrivedDistance
            val end = later.end ?: return@lastOrNull false
            if (fix.coordinate.distance(end) >= near) return@lastOrNull false
            if (minOf(later.departure, timeline.steps[index].departure).plusSeconds(-EARLY_SECONDS) > now) return@lastOrNull false
            !(index > legIndex && from != null && from.distance(end) < CIRCULAR_METRES && now < later.arrival)
        }
        if (reached != null && min(reached + 1, journey.legs.size - 1) > legIndex) {
            walkProgress = null
            retime()
            moveTo(min(reached + 1, journey.legs.size - 1))
            look()
        }
        return true
    }

    /** Jump to a leg by hand; automatic progress carries on from there. */
    fun select(index: Int) {
        if (stopped || arrived || index !in journey.legs.indices || index == legIndex) return
        tapped()
        keep(Change.Jumped)
        moveTo(index)
        publish()
    }

    /** One look at the clock and where you are. Go does this every two seconds. */
    fun refresh() {
        if (stopped) return
        val at = clock()
        val gap = lastLook?.let { at since it }
        lastLook = at
        // Back after a long gap (the app's ticks stopped in the background): caught up as a relaunch is.
        if (gap != null && gap > GAP_SECONDS && !catchingUp) {
            now = at
            // Unlike a relaunch, the trip was running all along: what changed meanwhile is an
            // event (arriving at the change to a long wait, say), so it is looked at as one.
            val before = lastReplanEvent
            catchUp()
            lastReplanEvent = before
            publish()
            return
        }
        look()
    }

    private fun look() {
        now = clock()
        if (arrived) return stayArrived()
        // Resumed before any fix: the first fresh one catches the trip up as the launch would have.
        val since = awaitingFix
        if (since != null && !catchingUp) {
            if ((now since since) > 120) {
                awaitingFix = null
            } else {
                if (placingFix != null) {
                    awaitingFix = null
                    catchUp()
                    publish()
                    return
                }
            }
        }
        placeByFirstFix()
        // Already aboard (an earlier bus, one crawling in traffic, or Go started on it): catch up to that ride.
        val latest = fixSource()?.takeIf { (now since it.at) <= RIDE_FIX_SECONDS }
        if (latest != null && mayBeOnALaterRide) {
            val from = if (boarded) legIndex + 1 else legIndex
            val beside = listOf(legIndex, legIndex + 1).firstOrNull { it >= from && it < journey.legs.size && journey.legs[it].mode.isTransit && live.movesWithYou(journey.legs[it], latest, now) }
            detector.ride(journey, from, null, latest, beside, otherStopAhead, live::roads)?.let { ride ->
                // Not the one you said you missed.
                val refused = missedSaid?.takeIf { it.leg == ride && ride == legIndex }?.departure?.plusSeconds(TripTimeline.catchGrace)
                offEarly = null
                if (ride != legIndex) moveTo(ride)
                recordBoarding(ride, boardedBefore(ride), refused)
            }
        }
        if (latest != null) backAboard(latest)
        if (boarded) goodFix?.let(::watchForTheStop)
        if (boarded) seeWhichBus()
        holdYourBus()
        // By where you are now, not where you were at the last look, which may be a while ago.
        if (!leg.mode.isTransit) placeOnWalk()
        retime()
        aimWalk()
        watchDeparture()
        val fix = trustedFix
        // Set for later, being at the stop already isn't setting off.
        val advanced = if (isUpcoming) legIndex else TripProgress.advance(
            onFoot, legIndex, now, fix?.coordinate,
            rideArrival = if (leg.mode.isTransit) rideArrival else null,
            arrivals = timeline.steps.map { it.arrival },
            // Carried past the stop, the clock has nothing more to say about when you're off.
            boarded = boarded && !overshot,
            speed = fix?.speed, accuracy = fix?.accuracy,
        )
        if (advanced != legIndex) moveTo(advanced)
        jumpAhead()

        if (!leg.mode.isTransit) {
            placeOnWalk()
            if (isLastLeg) trustedFix?.let { if (dwell.update(it, nearestEnd(it.coordinate))) dwelt = true }
        }
        if (reachedEnd) return arrive(bySight = true)
        // The buses of the ride you're on or making for, for as long as either lasts.
        if (started && !catchingUp && !isUpcoming) (nextRide ?: leg.takeIf { it.mode.isTransit })?.let { ride -> scope.launch { live.follow(ride, now) } }
        // Keep the next ride's board live until it has gone (the store asks at most once a minute).
        val ride = nextRide ?: if (isWaiting) leg else null
        if (ride != null) {
            val index = journey.legs.indexOfFirst { it.id == ride.id }
            if (index >= 0) {
                val leaves = timeline.steps[index].departure
                if ((leaves since now) < 45 * 60 && now < leaves.plusSeconds(5 * 60.0)) scope.launch { loadBoard(ride) }
            }
        } else if (leg.mode.isTransit) {
            // Aboard (or the ride has gone with you on it): its board stays live for as long as
            // you're on this ride, so a train held on the way is seen as it happens (`serviceNews`,
            // `liveEta`) rather than left as it stood when you got on. A board that never came
            // (no network on the platform) is asked for too, but not in the same moment as the
            // trip's own first asking for it: at most every [ABOARD_SECONDS] here, and the
            // store and the loader hold it to a minute and back off after failures.
            val riding = leg
            val has = knownBoard(riding) != null
            val last = aboardAsked[riding.id]
            if (!has && last == null) aboardAsked[riding.id] = now
            if (has || (last != null && (now since last) >= ABOARD_SECONDS)) {
                aboardAsked[riding.id] = now
                scope.launch { loadBoard(riding) }
            }
        }
        retime()
        aimWalk()
        watchDeparture()
        publish()
    }

    /**
     * The live bus you're going for is yours while it's still coming: once it's the one, a timetable
     * a minute nearer another doesn't change it. One you tapped stays yours as its times move;
     * whatever takes its place was picked for you.
     */
    private fun holdYourBus() {
        val ride = nextRide ?: leg.takeIf { isWaiting } ?: return
        val planned = knownBoard(ride)?.planned?.takeIf { it.isLive } ?: return
        val held = picks[ride.id]
        // Not one Go has found you can't be there for: with nothing picked, it's the timeline that picks.
        if (held == null && timeline.steps.getOrNull(journey.legs.indexOfFirst { it.id == ride.id })?.service?.id != planned.id) return
        // Kept through an answer that missed it out, it isn't live and was last seen when it was.
        val seen = if (planned.isRealtime) now else held?.seen
        picks = picks + (ride.id to DeparturePick(planned, byYou = held?.byYou == true && (held.id == planned.id || !held.departure.isLive), seen = seen))
    }

    /**
     * On a road several lines share, the live buses may show you on another one than was taken down
     * when you got on. Seen on it at two looks running, that's the one you're on, by its own name and times.
     */
    private fun seeWhichBus() {
        val boarding = log.boardings[legIndex] ?: return
        val mine = boarding.departure
        val on = live.aboard(leg, mine, now)?.takeIf { Journey.normalise(it.line) != Journey.normalise(mine?.line ?: leg.line ?: "") }
        val was = seenOn
        if (on == null || was?.first != on.id) {
            seenOn = on?.let { it.id to now }
            return
        }
        if (was.second == now) return
        seenOn = null
        val left = mine?.expected ?: boarding.at
        log = log.copy(boardings = log.boardings + (legIndex to boarding.copy(departure = on.copy(scheduled = left, expected = left))))
    }

    /**
     * Started late, the clock alone would have you at the stop already. The first good fix settles
     * it: still on the walk there (and not at the stop, nor on the ride's own road), that's where you are.
     */
    private fun placeByFirstFix() {
        val by = placeBy ?: return
        if (now > by || log.boardings.isNotEmpty() || log.ended.isNotEmpty()) {
            placeBy = null
            return
        }
        val here = goodFix?.coordinate ?: return
        placeBy = null
        val before = journey.legs.getOrNull(legIndex - 1) ?: return
        if (!leg.mode.isTransit || before.mode.isTransit) return
        val start = leg.start ?: return
        if (here.distance(start) < TripProgress.atStartDistance(leg)) return
        val road = PathProgress.locate(here, leg.path)
        if (road != null && road.distanceAlong > 0 && road.distanceFromPath <= BoardingDetector.onLineDistance(leg.mode)) return
        val offWalk = PathProgress.locate(here, before.path)?.distanceFromPath ?: return
        if (offWalk <= OFF_WALK_METRES) moveTo(legIndex - 1)
    }

    /** On the ride, what a good fix says about your stop: that you got off before it, or were carried past it. */
    private fun watchForTheStop(fix: Fix) {
        when (alighting.update(leg, fix, road(leg))) {
            AlightingDetector.Event.alightedEarly -> {
                if (legIndex in staysAboard || isLastLeg) return
                val was = before(Change.GotOffEarly(Replan.ride(activeLeg(legIndex))))
                undoable = was
                moveTo(legIndex + 1)
                offEarly = was
            }
            AlightingDetector.Event.overshot -> {
                overshot = true
                if (toldPassed.add(legIndex)) alerts.notifyNow(TripAlert("overshot.$legIndex", now, TripAlert.Kind.Passed(leg.toName), ends = "getoff.$legIndex"))
            }
            null -> {}
        }
    }

    /**
     * A bus crawling round a diversion looks just like someone walking off from it, till it gets
     * going again. For a few minutes after Go took you for off, a vehicle's pace puts you back on
     * the ride, with its alert to get off.
     */
    private fun backAboard(fix: Fix) {
        val was = offEarly ?: return
        if ((now since was.at) > BACK_ABOARD_SECONDS || legIndex != was.legIndex + 1) {
            offEarly = null
            return
        }
        if (!stillAboard.update(fix)) return
        if (undoable === was) undoable = null
        restore(was)
    }

    /** The road the ride you're on takes, where it isn't the plan's (another acceptable line). */
    private fun road(ride: Leg): List<Coordinate>? {
        val line = yourDeparture?.line ?: return null
        if (Journey.normalise(line) == Journey.normalise(ride.line ?: "")) return null
        return live.roads(ride).firstOrNull { Journey.normalise(it.id) == Journey.normalise(line) }?.path
    }

    /**
     * Notices when the departure you were at the stop for leaves with no sign you're on it. The same
     * one running late isn't gone: not when it keeps its service, not when a live feed takes over its
     * time from the timetable, and not when its board only now comes in. Nor is one that's cancelled.
     */
    private fun watchDeparture() {
        remember()
        val step = timeline.steps.getOrNull(legIndex)
        if (!isWaiting || step == null) {
            waitingFor = null
            return
        }
        val current = Waited(legIndex, step.departure, step.service)
        val was = waitingFor
        if (was != null && was.leg == legIndex && was != current && !isSame(was, current) && !isCancelled(was)) {
            val left = now > was.departure.plusSeconds(TripTimeline.catchGrace)
            val movedOn = current.departure > was.departure && (was.service == null || was.service.id != current.service?.id)
            // Off its live board as it pulls out, or the live times stopped coming: held till its own minute is up.
            if (!left && (movedOn || was.service?.isLive == true && current.service?.isLive != true)) return
            if (left && movedOn && gone != was && (gone?.leg != legIndex || missedRide)) {
                gone = was
                missedSeenFor = null
            }
        }
        waitingFor = current
        // Remembered, so walking away later doesn't bring back the question.
        if (missedSeen) missedSeenFor = gone
    }

    /** The one being waited for, timed by something else now: its own board come in, or a live feed that has it a few minutes late. */
    private fun isSame(was: Waited, current: Waited): Boolean {
        val service = current.service ?: return false
        if (was.service == null && service.id == knownBoard(leg)?.plannedId) return true
        if (!service.isLive || was.service?.isLive == true) return false
        val line = Journey.normalise(was.service?.line ?: leg.line ?: "")
        return Journey.normalise(service.line) == line && (current.departure since was.departure) in 0.0..SAME_BUS_SECONDS
    }

    private fun isCancelled(was: Waited): Boolean = was.service?.let { service -> rawBoard(leg)?.departures?.firstOrNull { it.id == service.id }?.isCancelled } ?: false

    /** The departure the timeline has for the ride ahead, kept a few minutes past its time for a tap that comes after it. */
    private fun remember() {
        val index = if (isWaiting) legIndex else if (nextRide != null) legIndex + 1 else return
        // Any live one counts, not only the one you're going for; one the feed drops before its time isn't coming.
        val coming = knownBoard(journey.legs[index])?.departures.orEmpty().filter { it.isLive && !it.isCancelled }
        val seen = (listOfNotNull(timeline.steps.getOrNull(index)?.service) + coming).distinctBy { it.id }
        val kept = (lately[index] ?: emptyList()).filter { was ->
            seen.none { it.id == was.id } && (now since was.expected) <= TripLog.snapWindow && (!was.isLive || was.expected <= now)
        }
        lately[index] = kept + seen
    }

    /**
     * Seen at the end of a leg further on with nothing seen between (underground, and no taps): you
     * got that far. Not while you're on a ride (its own end decides), not from the stop of the ride
     * you're at, not by a noisy fix, and not to a leg the plan doesn't reach yet (a walk that passes
     * a later station on the way).
     */
    private fun jumpAhead() {
        if (boarded) return
        val fix = fixSource()?.takeIf { (now since it.at) < RIDE_FIX_SECONDS && (it.accuracy ?: 0.0) <= SHARP_METRES } ?: return
        val from = leg.start
        if (leg.mode.isTransit && from != null && fix.coordinate.distance(from) < TripProgress.atStartDistance(leg)) return
        val early = if (legIndex > 0) EARLY_SECONDS else 0.0
        val reached = journey.legs.indices.drop(legIndex + 1).lastOrNull { index ->
            val later = journey.legs[index]
            val end = later.end ?: return@lastOrNull false
            if (minOf(later.departure, timeline.steps[index].departure).plusSeconds(-early) > now) return@lastOrNull false
            // A later stop back by where this leg began could be a route coming round, not you there.
            if (early > 0 && from != null && from.distance(end) < CIRCULAR_METRES) return@lastOrNull false
            fix.coordinate.distance(end) < if (later.mode.isTransit) TripProgress.alightedDistance(later.mode) else TripProgress.arrivedDistance
        } ?: return
        moveTo(min(reached + 1, journey.legs.size - 1))
    }

    // Arriving

    /** The end of the last leg or the destination itself, whichever you're nearer. */
    private fun nearestEnd(here: Coordinate): Coordinate {
        val end = leg.end ?: return query.destination.coordinate
        return if (here.distance(end) <= here.distance(query.destination.coordinate)) end else query.destination.coordinate
    }

    /**
     * At the end of the last leg: on foot, a good fix at walking pace on it, or half a minute staying
     * put close by; on a ride that ends the trip, its stop off, as any ride's.
     */
    private val reachedEnd: Boolean
        get() {
            if (!isLastLeg || arrived) return false
            if (leg.mode.isTransit) {
                val fix = trustedFix
                return TripProgress.finished(leg, now, fix?.coordinate, rideArrival, boarded && !overshot, speed = fix?.speed, accuracy = fix?.accuracy)
            }
            if (dwelt) return true
            val fix = trustedFix ?: return false
            if ((fix.accuracy ?: 0.0) > SHARP_METRES || (fix.speed ?: 0.0) >= 4.5) return false
            if (fix.coordinate.distance(nearestEnd(fix.coordinate)) < TripProgress.arrivedDistance) return true
            // Where the walk's end sits off the pin (a road's end), its last few metres count too.
            return walkProgress?.let { it.remaining < 25 && it.distanceFromPath < 40 } ?: false
        }

    /** There: nothing more is alerted or kept for a relaunch. Who runs the trip ends it a little later (or you do), so a wrong tap or one stray fix can be taken back. */
    private fun arrive(bySight: Boolean) {
        val last = journey.legs.size - 1
        if (legIndex < last) moveTo(last)
        val at = if (catchingUp) minOf(now, timeline.steps.last().arrival) else now
        log = log.copy(ended = log.ended + (last to at))
        arrivedBySight = bySight
        overshot = false
        offEarly = null
        waitingFor = null
        replanJob?.cancel()
        replanJob = null
        replan = ReplanState.Idle
        alerts.offer(null)
        alerts.cancel()
        sentAlerts = emptyList()
        retime()
        store?.clear()
        lastSaved = null
        if (!catchingUp) present()
        bump()
    }

    /** One fix at the end and then a good one well away wasn't being there: the trip goes on. Your own "I'm here" stays. */
    private fun stayArrived() {
        val at = arrivedAt ?: return
        val fix = fixSource()
        if (arrivedBySight && fix != null && fix.at > at && (fix.accuracy ?: 0.0) <= SHARP_METRES && fix.coordinate.distance(nearestEnd(fix.coordinate)) > AWAY_METRES) {
            log = log.copy(ended = log.ended - (journey.legs.size - 1))
            arrivedBySight = false
            dwell.reset()
            dwelt = false
            sentAlerts = null
            retime()
            publish()
        } else {
            bump()
        }
    }

    /**
     * Whether to look for you on a later ride. On one already, only near its stop off, well off its
     * line, or, with no good fix, when it's nearly due: a late bus still on its road must never be
     * taken for the later bus that shares it.
     */
    private val mayBeOnALaterRide: Boolean
        get() {
            if (!boarded) return true
            val here = trustedFix?.takeIf { (it.accuracy ?: 0.0) <= TripProgress.usableAccuracy }?.coordinate
                ?: return now >= rideArrival.plusSeconds(-60.0)
            if (leg.end?.let { here.distance(it) < 250 } == true) return true
            return leg.path.size > 1 && (PathProgress.locate(here, leg.path)?.distanceFromPath ?: 0.0) > 150
        }

    /** When each ride's board was last asked for from aboard (the first look only notes the time: the trip's start has just asked). */
    private val aboardAsked = HashMap<String, Instant>()

    /**
     * When a late ride really gets in, once the clock has it nearly there: a good fix that shows
     * clearly more of the ride left than time left moves its arrival on, so nothing says "get off"
     * a mile short. Only ever later, and to the whole minute, so it doesn't change with every look.
     * With the fix gone it stays as last seen.
     */
    private fun arrivalByFix(): Instant? {
        val boarding = log.boardings[legIndex] ?: return null
        val held = lateArrival?.takeIf { it.first == legIndex }?.second
        val left = boarding.departure?.expected ?: boarding.at
        val due = boarding.departure?.arrivalThere ?: left.plusSeconds(leg.duration)
        val path = road(leg) ?: leg.path
        val fix = goodFix
        if (fix == null || path.size < 2 || log.ended[legIndex] != null) return held
        if (now < due.plusSeconds(-(TripAlerts.lead(due since left) + 60)) || !TripProgress.stillOnTheWay(leg, fix.coordinate, path)) return held
        val along = PathProgress.locate(fix.coordinate, path) ?: return held
        val there = now.plusSeconds(along.remaining / max(1.0, along.distanceAlong + along.remaining) * (due since left))
        val later = if ((there since due) >= 60) TripTimeline.nextMinute(there) else null
        lateArrival = later?.let { legIndex to it }
        return later
    }

    /** Works the timeline out again from what's happened, where you are and the boards. */
    private fun retime() {
        // The train you're on, held or late since you got on: when its board now has it getting in.
        log.boardings[legIndex]?.takeIf { log.ended[legIndex] == null }?.let { boarding ->
            val mine = boarding.departure ?: return@let
            val gets = knownBoard(leg)?.departures?.firstOrNull { it.id == mine.id }?.arrivalThere
            if (gets != null && gets != mine.arrivalThere) {
                log = log.copy(boardings = log.boardings + (legIndex to boarding.copy(departure = mine.copy(arrivalThere = gets))))
            }
        }
        // Where the vehicle says when it gets in, that; else where you are, if that says later than its board.
        val arrival = if (boarded) live.arrival(leg, yourDeparture, now) ?: arrivalByFix() else null
        // With a fix, the walk left at your pace, as the will-you-make-it check counts it: off the walk
        // (a step made by hand before the fix caught up), all of it. Catching up, a fix off the walk may
        // be past it, and jumping to the fix comes next, so it keeps its planned time, as with no fix.
        val isSeen = walkProgress != null || (!catchingUp && lastSeen != null)
        val metresLeft = if (isSeen) metresToWalk else null
        arrivalTimed = arrival
        walkLeftTimed = if (!leg.mode.isTransit) metresLeft?.let { it / pace } else null
        waysTimed = ways()
        timeline = timed { rawBoard(it) }
    }

    private fun timed(board: (Leg) -> DepartureBoard?): TripTimeline {
        val first = journey.legs.indexOfFirst { it.mode.isTransit }
        /** With the walk timed to [aim], or to the ride's own stop. */
        fun make(journey: Journey, aim: BusReach.Stop?, boards: (Leg) -> DepartureBoard?): TripTimeline {
            val end = aim ?: nextRide?.stop
            return TripTimeline.make(
                journey, log, legIndex, now, arrivalTimed, walkLeftTimed?.let { left -> end?.let { waysTimed?.left(it) } ?: left }, waysTimed, aim, held = picks.keys, board = boards,
            )
        }
        val timeline = make(journey, walkGoesTo?.stop?.takeIf { legIndex > first && walkLeftTimed != null }, board)
        // Not at the first ride yet: the walk there is for the departure you're going for, which may not
        // be the plan's, nor leave from its stop. When to leave, and the alert that says so, go by it.
        val service = timeline.steps.getOrNull(first)?.service
        if (legIndex >= first || service == null) return timeline
        val asked = Reach.forRide(first, journey, query.time).notBefore
        val on = service.stop?.let { journey.walkOn(it, first) } ?: 0.0
        return make(journey.leaving(service, first, walk = null, on, notBefore = maxOf(log.began, asked ?: log.began)), service.stop) { leg ->
            // It's the one the walk is for now, whichever the board had.
            board(leg)?.let { if (leg.id == journey.legs[first].id) it.copy(plannedId = service.id) else it }
        }
    }

    /** The card and the alerts follow the timeline, and Go looks for a reason to re-plan. */
    private fun publish() {
        if (catchingUp || stopped || arrived) return
        considerReplan()
        follow()
        present()
        // Seen near your stop, whatever the timetable makes of it: said once, in place of the timed one.
        if (rideProgress?.approachingIsLive == true && nudged.add(legIndex)) {
            val kind = TripAlert.Kind.GetOff(leg.toName, TripAlerts.then(timeline, legIndex, query.destination.name))
            alerts.notifyNow(TripAlert("getoff.now.$legIndex", now, kind, replaces = "getoff.$legIndex"))
        }
        var pending = (sentAlerts ?: emptyList()).map { it.id }.toSet()
        if (alertsMayBePending) {
            alertsMayBePending = false
            pending = (listOf("leave", "follow") + journey.legs.indices.map { "getoff.$it" }).toSet()
        }
        val planned = TripAlerts.plan(timeline, legIndex, log, query.destination.name, now, pending)
            .filter { it.id != "getoff.$legIndex" || legIndex !in nudged }
        if (sentAlerts?.let { TripAlerts.differ(it, planned) } != false) {
            sentAlerts = planned
            alerts.schedule(planned)
        }
        persist()
        bump()
    }

    private fun bump() {
        _version.value += 1
        val showing = showing()
        if (showing == lastShowing) return
        lastShowing = showing
        _shown.value += 1
    }

    /**
     * What a page shows of the trip, as finely as it shows it: minutes, tens of metres, whole answers.
     * A look that leaves all of it as it was is no reason to draw the page again.
     */
    private fun showing(): List<Any?> {
        fun minute(at: Instant?) = at?.let { Math.floorDiv(it.epochSecond, 60L) }
        fun tens(metres: Double?) = metres?.let { Math.round(it / 10) }
        val place = if (stopped) null else estimatedPosition
        val connection = connection
        return listOf(
            stopped, journey, legIndex, card(), minute(now), minute(eta), log.boardings, log.ended.keys,
            timeline.steps.map { listOf(minute(it.departure), minute(it.arrival), it.service?.id, it.isEstimate) },
            replan, replanStatus, offerMessage, isSearching, canFindFaster,
            gone, missedRide, overshot, undo, manualStep, rideProgress,
            guidance?.let { it.first to tens(it.second) }, tens(remainingWalk),
            connection?.let { listOf(it.verdict, Strip.roundAway(kotlin.math.abs(it.spare) / 60), Math.floorDiv(it.ready.epochSecond, 10L)) },
            // Waiting, it's simply now: what matters is which departures are still to come.
            if (isWaiting) board(leg)?.departures?.count { it.expected > now } else reachableBy?.let { Math.floorDiv(it.epochSecond, 10L) },
            // The last two minutes count down in seconds, which the page starts by itself.
            isWaiting && (rideDeparture since now) < SECONDS_FROM,
            // Which buses are offered, and which at a run, as you go from one stop to another.
            busReach, isARun,
            place?.let { Math.round(it.latitude * 10_000) to Math.round(it.longitude * 10_000) }, position == null, locationAllowed(),
            board, if (leg.mode.isTransit) board(leg) else null,
        )
    }

    /** The trip as it would be saved now. */
    val saved: SavedTrip
        get() {
            val key = (replan as? ReplanState.Offered)?.reason?.key
            return SavedTrip(
                journey = journey, query = query, legIndex = legIndex, log = log, replanWatch = replanWatch,
                checkedWaits = checkedWaits, arrival = eta, offerKey = key ?: savedOfferKey,
                gone = gone, missedSaid = missedSaid, missedSeen = missedSeenFor, waitingFor = waitingFor,
                rideArrival = lateArrival?.takeIf { it.first == legIndex }?.second, picks = picksToKeep, nudged = nudged.toSet(),
            )
        }

    /**
     * The departures to go by should Polaris be picked up again with no signal. One cancelled since it
     * was picked (or planned) gives way to the one Go moved to, or stays as cancelled where there's
     * none: nothing else would say so then.
     */
    private val picksToKeep: Map<String, DeparturePick>
        get() = picks + journey.legs.withIndex().drop(legIndex).filter { (index, leg) -> leg.mode.isTransit && log.boardings[index] == null }.mapNotNull { (index, ride) ->
            val planned = knownBoard(ride)?.planned?.takeIf { it.isCancelled } ?: return@mapNotNull null
            ride.id to DeparturePick(timeline.steps.getOrNull(index)?.service ?: planned)
        }

    /** Keeps the trip for a relaunch when something worth keeping has changed (not a walk's seconds). */
    private fun persist() {
        val store = store ?: return
        if (catchingUp || stopped || arrived) return
        val snapshot = saved
        if (lastSaved?.sameAs(snapshot) == true) return
        lastSaved = snapshot
        saveCount += 1
        store.save(snapshot)
    }

    /** Stamps which departure you got on, once: the one nearest [moment], or now (a tap), and never one gone before [notBefore]. */
    private fun recordBoarding(index: Int, moment: Instant? = null, notBefore: Instant? = null) {
        if (log.boardings[index] != null || index !in journey.legs.indices) return
        val at = moment ?: now
        val ride = journey.legs[index]
        val known = rawBoard(ride)?.departures ?: emptyList()
        // One that has just left may be off its board already.
        val left = (lately[index] ?: emptyList()).filter { mine -> known.none { it.id == mine.id } && at >= mine.expected }
        val yours = yourPick(ride, at, notBefore)?.let { mine -> (known + left).firstOrNull { it.id == mine.id } ?: mine }
        board(index, at, yours ?: TripLog.departure(at, known + left, notBefore, ride.line))
    }

    /** The departure you chose yourself, where you got on about when it left: that one, whatever else was at the stop. */
    private fun yourPick(ride: Leg, at: Instant, notBefore: Instant?): Departure? {
        val pick = picks[ride.id]?.takeIf { it.byYou } ?: return null
        val yours = rawBoard(ride)?.let(pick::find) ?: pick.departure
        return yours.takeIf {
            !it.isCancelled && (notBefore == null || it.expected >= notBefore) &&
                at >= it.expected.plusSeconds(-BOARDS_BEFORE_SECONDS) && at <= it.expected.plusSeconds(TripLog.snapWindow)
        }
    }

    /** You were on the one Go asked about: that one, when it left, whatever the board shows by now. */
    private fun recordBoarding(index: Int, asked: Waited) {
        if (log.boardings[index] != null) return
        val known = rawBoard(journey.legs[index])?.departures ?: emptyList()
        val departure = known.firstOrNull { it.id == asked.service?.id } ?: asked.service
            ?: known.firstOrNull { !it.isCancelled && kotlin.math.abs(it.expected since asked.departure) < 60 }
        board(index, asked.departure, departure)
    }

    private fun board(index: Int, at: Instant, departure: Departure?) {
        log = log.copy(boardings = log.boardings + (index to TripLog.Boarding(at, departure)))
        retime()
    }

    /** Go sees you riding some way along: you got on about that much of the ride ago. */
    private fun boardedBefore(index: Int): Instant {
        val ride = journey.legs[index]
        val here = position ?: return now
        val (road, progress) = (listOf(ride.path) + live.roads(ride).map { it.path })
            .mapNotNull { road -> PathProgress.locate(here, road)?.let { road to it } }.minByOrNull { it.second.distanceFromPath } ?: return now
        val length = PathProgress.length(road)
        if (length <= 0) return now
        return now.plusSeconds(-min(1.0, progress.distanceAlong / length) * ride.duration)
    }

    private fun moveTo(index: Int) {
        if (index > legIndex) {
            // Moving on finishes the legs between, now; catching up, when the timeline had them end, if that's passed.
            val ended = log.ended.toMutableMap()
            for (passed in legIndex until index) {
                if (ended[passed] == null) {
                    ended[passed] = if (catchingUp) minOf(now, timeline.steps.getOrNull(passed)?.arrival ?: now) else now
                }
            }
            log = log.copy(ended = ended)
        } else {
            log = log.rewound(index)
        }
        val walked = walkGoesTo?.stop?.takeIf { index == legIndex + 1 }
        legIndex = index
        overshot = false
        if (replan is ReplanState.Said) replan = ReplanState.Idle
        freshLeg()
        walkedTo = walked
        retime()
    }

    // Re-planning

    /** The boards as loaded, whose planned departure is the plan's (not the timeline's pick). */
    private fun loadedBoard(leg: Leg): DepartureBoard? = rawBoard(leg)

    /** What the timeline has already done that's worth a line: an earlier or later ride, or a long wait. */
    val replanStatus: ReplanMessage?
        get() {
            val status = Replan.status(journey, timeline, log, legIndex, ::loadedBoard) ?: return null
            val checked = status is Replan.Status.LongWait && "wait.${status.leg}" in checkedWaits
            return Replan.message(status, timeline, checked)
        }

    /**
     * The offer on screen, as facts. Not while a bus coming to your stop does as well by the last ride
     * there is: that's the way to go, and let go, the offer is back.
     */
    val offerMessage: ReplanMessage.Faster?
        get() {
            val offered = replan as? ReplanState.Offered ?: return null
            val bus = soonerBus
            if (bus != null && journey.legs.drop(legIndex + 1).none { it.mode.isTransit } &&
                eta.plusSeconds(-60.0 * bus.minutes) <= offered.offer.journey.arrival.plusSeconds(60.0)
            ) return null
            return Replan.message(offered.offer, offered.reason, timeline)
        }

    val offer: Replan.Offer? get() = (replan as? ReplanState.Offered)?.offer

    /** A search is on its way. */
    val isSearching: Boolean get() = replanJob?.isActive == true

    /** "Find a faster way" can go now: a stop ahead to ask from, nothing running or offered, and the trip's cap and spacing allow it. */
    val canFindFaster: Boolean
        get() {
            if (search == null || isSearching || offer != null || stopped || arrived || isUpcoming) return false
            return Replan.origin(timeline, legIndex, boarded, now) != null && replanWatch.mayAsk(Replan.Reason.Asked, now)
        }

    /** "Find a faster way", tapped. */
    fun findFaster() {
        if (stopped) return
        now = clock()
        lastLook = now
        ask(Replan.Reason.Asked)
        bump()
    }

    /** "Find a way from here", tapped after riding past the stop: from where you are now, even on the last ride. */
    fun findWayFromHere() {
        if (stopped || search == null) return
        now = clock()
        lastLook = now
        val reason = Replan.Reason.Overshot(legIndex)
        val here = trustedPosition ?: position
        when {
            isSearching -> if (replan !is ReplanState.Looking) replan = ReplanState.Said(ReplanMessage.StillLooking)
            !replanWatch.mayAsk(reason, now) -> replan = ReplanState.Said(ReplanMessage.NoMoreSearches(replanWatch.sends >= Replan.searchesPerTrip))
            here == null -> ask(Replan.Reason.Asked)
            else -> send(reason, Replan.Origin(legIndex, Replan.HERE, here, now))
        }
        present()
        bump()
    }

    /** Only on an event, never on the clock: the rides ahead changed, you boarded, missed one, or a leg ended. */
    private fun considerReplan() {
        withdrawStaleOffer()
        // Set for later: nothing is happening yet to re-plan for.
        if (isUpcoming) return
        val event = replanEvent
        quietSince?.let { since ->
            // What the restored boards change is the restore's doing, not an event.
            val boardsIn = journey.legs.filter { it.id in quietLegs }.all { timetable(it) != null }
            val gone = now since since
            if (boardsIn || (gone >= 0 && gone <= 60)) {
                if (boardsIn) quietSince = null
                lastReplanEvent = event
                return
            }
            // A board never came: the quiet is over, and this event is looked at as any other.
            quietSince = null
        }
        if (event == lastReplanEvent) return
        lastReplanEvent = event
        // Asking whether you got on the one that left: the answer is the event, not the guess.
        if (asking != null) return
        if (search == null || isSearching || offer != null) return
        val reason = Replan.reason(journey, timeline, log, legIndex, missedRide, ::loadedBoard) ?: return
        ask(reason)
    }

    private val replanEvent: List<String>
        get() = Replan.fingerprint(timeline, legIndex) + listOf("leg $legIndex", "on ${log.boardings.size}", "off ${log.ended.size}", "missed $missedRide")

    private fun ask(reason: Replan.Reason) {
        if (isSearching) return
        val origin = Replan.origin(timeline, legIndex, boarded, now) ?: return
        if (replanWatch.mayAsk(reason, now)) send(reason, origin)
    }

    private fun send(reason: Replan.Reason, origin: Replan.Origin) {
        val search = search ?: return
        // No way to the internet (underground): send nothing; the next stop is the next event.
        if (!isOnline()) {
            if (reason.isManual) replan = ReplanState.Said(ReplanMessage.NoSignal(origin.name))
            return
        }
        if (reason.isManual) replan = ReplanState.Looking(origin)
        val query = origin.query(this.query.destination)
        val watch = replanWatch
        replanJob = scope.launch {
            val answer = try {
                search(query, watch)
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                ReplanAnswer(emptyList(), answered = false, usedGoogle = false)
            }
            finish(reason, origin, answer)
        }
    }

    private fun finish(reason: Replan.Reason, origin: Replan.Origin, answer: ReplanAnswer) {
        replanJob = null
        if (stopped) return
        now = clock()
        replanWatch = replanWatch.asked(reason, now, answer.usedGoogle, answer.answered)
        if (!answer.answered) {
            replan = if (reason.isManual) ReplanState.Said(ReplanMessage.NoSignal(origin.name)) else ReplanState.Idle
        } else {
            val found = when {
                legIndex > origin.resumeAt -> null
                // The way on from past your stop takes the place of the ride you're still on.
                reason is Replan.Reason.Overshot -> Replan.recoveryOffer(timeline, origin, answer.journeys)
                // Judged against the trip as it is now, from that stop, if you haven't got on the ride there since.
                log.boardings[origin.resumeAt] == null -> Replan.offer(timeline, origin, answer.journeys)
                else -> null
            }
            if (found != null) {
                val offer = found.copy(statusChecked = answer.statusChecked)
                replan = ReplanState.Offered(offer, reason)
                savedOfferKey = null
                alerts.offer(Replan.message(offer, reason, timeline))
            } else {
                if (reason is Replan.Reason.LongWait) checkedWaits = checkedWaits + reason.key
                replan = when (reason) {
                    Replan.Reason.Asked -> ReplanState.Said(ReplanMessage.NothingBetter(origin.name, timeline.arrival))
                    is Replan.Reason.Overshot -> ReplanState.Said(ReplanMessage.NoWayFromHere)
                    else -> ReplanState.Idle
                }
            }
        }
        present()
        // What was asked counts against the trip's cap after a relaunch too.
        persist()
        bump()
    }

    /**
     * Still takeable: you haven't passed its stop or got on the ride it would replace, its first ride
     * hasn't left and won't have before you get there, and it still gets you there sooner. The way on
     * from past your stop only has to be catchable.
     */
    private fun stillGood(offered: ReplanState.Offered): Boolean {
        val offer = offered.offer
        val at = offer.origin.resumeAt
        val leaves = (offer.journey.transitLegs.firstOrNull()?.departure ?: offer.journey.departure).plusSeconds(30.0)
        if (legIndex > at || now > leaves) return false
        if (offered.reason is Replan.Reason.Overshot) return true
        if (log.boardings[at] != null) return false
        val there = if (at > legIndex) timeline.steps.getOrNull(at - 1)?.arrival else null
        return (there == null || there <= leaves) && offer.journey.arrival < timeline.arrival
    }

    private fun withdrawStaleOffer() {
        val offered = replan as? ReplanState.Offered ?: return
        if (stillGood(offered)) return
        replan = ReplanState.Idle
        alerts.offer(null)
    }

    /** Switch: carry on by the new way from its stop. The legs done stay, with the log. */
    fun acceptOffer() {
        if (stopped) return
        val offered = replan as? ReplanState.Offered
        if (offered == null) {
            // Tapped on the notification of an offer from before the app was stopped: it wasn't kept.
            if (savedOfferKey != null) {
                savedOfferKey = null
                replan = ReplanState.Said(ReplanMessage.OfferGone)
                present()
                persist()
                bump()
            }
            return
        }
        now = clock()
        if (!stillGood(offered)) {
            alerts.offer(null)
            replan = ReplanState.Said(ReplanMessage.OfferGone)
            present()
            bump()
            return
        }
        val offer = offered.offer
        val from = offer.origin.resumeAt
        tapped()
        keep(Change.Switched)
        if (from <= legIndex) {
            // In place of the ride you're at or on: nothing that happened to that one is about the new one.
            log = log.rewound(from)
            gone = null
            waitingFor = null
            missedSaid = null
            missedSeenFor = null
            overshot = false
        }
        lately.clear()
        nudged.removeAll { it >= from }
        toldPassed.removeAll { it >= from }
        staysAboard.removeAll { it >= from }
        journey = Replan.splice(timeline, journey, offer)
        picks = picks.filterKeys { id -> journey.legs.any { it.id == id } }
        splicedFrom = from
        splicedSource = offer.journey.sources.firstOrNull()?.provider
        replanWatch = replanWatch.forget(from)
        replan = ReplanState.Idle
        alerts.offer(null)
        checkedWaits = emptySet()
        val stands = walkedTo?.takeIf { legIndex < from }
        legIndex = min(min(legIndex, from), journey.legs.size - 1)
        freshLeg()
        walkedTo = stands
        placeOnWalk()
        // The new rides' boards, once each (only the next ride's refreshes after).
        val later = journey.legs.drop(from).filter { it.mode.isTransit && timetable(it) == null }
        if (later.isNotEmpty()) scope.launch { for (ride in later) loadBoard(ride) }
        retime()
        aimWalk()
        publish()
    }

    /** Keep my route: the offer goes, and that reason isn't asked again this trip. */
    fun keepRoute() {
        if (stopped) return
        val offered = replan as? ReplanState.Offered
        if (offered == null) {
            // Tapped on the notification of an offer from before the app was stopped: decline its reason.
            savedOfferKey?.let { key ->
                savedOfferKey = null
                replanWatch = replanWatch.declined(key)
                persist()
                bump()
            }
            return
        }
        replanWatch = replanWatch.declined(offered.reason)
        replan = ReplanState.Idle
        alerts.offer(null)
        present()
        persist()
        bump()
    }

    // The trip at a glance

    fun card(): TripCard {
        val leg = activeLeg(legIndex)
        // To the minute, so a walk's moving estimate doesn't push an update every tick.
        val arrival = Instant.ofEpochSecond(Math.floorDiv(eta.epochSecond, 60L) * 60)
        arrivedAt?.let { at ->
            return TripCard(
                step = TripCard.Step.There(query.destination.name), mode = leg.mode, line = null, lineColor = null,
                countdown = TripCard.Countdown.arrive, countdownTo = at, arrival = at, stepNumber = journey.legs.size, stepCount = journey.legs.size,
            )
        }
        var card = TripCard(
            step = TripCard.Step.WalkToEnd(query.destination.name, null, leg.duration), mode = leg.mode, line = null, lineColor = null,
            countdown = TripCard.Countdown.arrive, countdownTo = arrival, arrival = arrival,
            stepNumber = legIndex + 1, stepCount = journey.legs.size,
        )
        val ride = nextRide?.let { activeLeg(legIndex + 1) }
        if (leg.mode.isTransit) {
            card = card.copy(line = Replan.ride(leg), lineColor = leg.lineColor)
            if (isWaiting) {
                val waited = gone?.takeIf { it.leg == legIndex }
                val left = waited?.departure
                card = card.copy(
                    step = TripCard.Step.Waiting(leg.fromName, leg.headsign, platform(leg), leg.mode == LegMode.bus || leg.mode == LegMode.coach,
                        gone = left.takeIf { asking != null }, missed = left.takeIf { missedRide },
                        leftLine = waited?.takeIf(::namesLine)?.let(::lineOf), sooner = soonerBus?.let(::carded)),
                    miss = miss(ifMissed, leg),
                )
                // Past what the boards know, nobody knows when it leaves: the arrival is the time to count to.
                if (!timeline.steps[legIndex].isEstimate) {
                    card = card.copy(countdown = if (left != null) TripCard.Countdown.next else TripCard.Countdown.leaves, countdownTo = rideDeparture)
                }
            } else {
                val going = rideProgress
                card = card.copy(
                    step = TripCard.Step.Riding(
                        leg.toName, yourDeparture?.expected, going?.stopsLeft, going?.isEstimated ?: false,
                        next = !overshot && going?.approachingIsLive == true, passed = overshot,
                    ),
                )
                // Past your stop there's no getting off left to count to.
                if (!overshot) card = card.copy(countdown = TripCard.Countdown.getOff, countdownTo = rideArrival)
            }
        } else if (ride != null) {
            card = card.copy(
                step = TripCard.Step.WalkToRide(ride.fromName, platform(ride), ride.headsign ?: ride.toName, ride.mode == LegMode.bus || ride.mode == LegMode.coach,
                    change = isChange(legIndex)),
                line = Replan.ride(ride), lineColor = ride.lineColor, miss = miss(ifMissed, ride),
            )
            if (!timeline.steps[legIndex + 1].isEstimate) {
                card = card.copy(countdown = TripCard.Countdown.leaves, countdownTo = nextRideDeparture ?: ride.departure)
            }
        } else {
            // To the distance as shown (10 m under a kilometre, 100 m above), so a walk's every step doesn't post a new card.
            val shown = remainingWalk?.let { m -> if (m < 1000) Math.round(m / 10) * 10.0 else Math.round(m / 100) * 100.0 }
            card = card.copy(step = TripCard.Step.WalkToEnd(query.destination.name, shown, leg.duration))
        }
        // A faster way, or a long wait for the next ride, says so in place of the detail.
        val offerWords = offerMessage
        if (offerWords != null) {
            card = card.copy(replan = offerWords)
        } else {
            val status = Replan.status(journey, timeline, log, legIndex, ::loadedBoard)
            if (status is Replan.Status.LongWait && status.leg == upcomingRide) card = card.copy(replan = replanStatus)
        }
        return card
    }

    private fun carded(sooner: Sooner): TripCard.Sooner {
        val bus = sooner.bus
        val isElsewhere = bus.otherStop(leg) != null
        return TripCard.Sooner(
            bus.line, isEarlier = otherLine(bus) == null, at = Instant.ofEpochSecond(Math.floorDiv(bus.expected.epochSecond, 60L) * 60), sooner.minutes,
            platform = bus.platform?.takeIf { isElsewhere }, stop = bus.stopName.takeIf { isElsewhere },
        )
    }

    private fun miss(ifMissed: IfMissed?, ride: Leg): TripCard.Miss? {
        ifMissed ?: return null
        val line = ifMissed.next.line
        return TripCard.Miss(
            nextDeparture = ifMissed.next.expected,
            nextLine = if (Journey.normalise(line) == Journey.normalise(ride.line ?: "")) null else line,
            cost = ifMissed.cost,
            costIsFloor = ifMissed.costIsFloor,
            connection = ifMissed.connection?.let { it.departure to Replan.ride(it) },
            losesConnection = ifMissed.losesConnection,
        )
    }

    companion object {
        /** Longer than this between two looks, the trip is caught up as after a relaunch. */
        const val GAP_SECONDS = 60.0
        /** A ride leaving sooner than this is counted down in seconds. */
        const val SECONDS_FROM = 125.0
        /** On before it goes, by this much at most: at the stop while people get on, or ahead of its time. */
        private const val BOARDS_BEFORE_SECONDS = 2 * 60.0
        /** How long a change can be taken back. */
        const val UNDO_SECONDS = 10.0
        /** How long after Go took you for off the bus early a vehicle's pace puts you back on it. */
        const val BACK_ABOARD_SECONDS = 300.0
        /** How long after Go starts its first good fix may still say you haven't left yet. */
        const val PLACE_SECONDS = 120.0
        /** A live bus this much later than the timetable's is that bus, running late. */
        const val SAME_BUS_SECONDS = 360.0
        /** Within this of the end, "I'm here" is on offer. */
        const val HERE_METRES = 220.0
        /** Further than this from the end, you aren't there after all. */
        const val AWAY_METRES = 150.0
        /** A fix this sharp or sharper can say you've arrived somewhere. */
        const val SHARP_METRES = 55.0
        /** Aboard with no board for the ride: how often it is asked for again. */
        const val ABOARD_SECONDS = 30.0
        /** On a ride, a fix older than this no longer says where you are: a train is two stations on by then. */
        const val RIDE_FIX_SECONDS = 45.0
        /** On foot, a fix older than this no longer does. */
        const val WALK_FIX_SECONDS = 90.0
        /** How long before a leg's time you may already be at its end. */
        const val EARLY_SECONDS = 600.0
        /** A later stop this near where a leg began could be a route coming back round, not you having got there. */
        const val CIRCULAR_METRES = 250.0
        /** Further than this from a walk's path, a fix isn't placed on the walk. */
        const val OFF_WALK_METRES = 150.0

        /** Within this of a bus stop, you're at it. */
        private const val AT_STOP_METRES = 60.0
    }
}
