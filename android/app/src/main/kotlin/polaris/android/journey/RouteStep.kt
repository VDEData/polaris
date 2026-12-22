package polaris.android.journey

import polaris.engine.BusReach
import polaris.engine.BusSnapshot
import polaris.engine.BusWatch
import polaris.engine.Departure
import polaris.engine.DepartureBoard
import polaris.engine.Journey
import polaris.engine.JourneyQuery
import polaris.engine.Leg
import polaris.engine.LegMode
import polaris.engine.LiveTrip
import polaris.engine.NetworkStatus
import polaris.engine.PlannedTrip
import polaris.engine.RGB
import polaris.engine.RideStatus
import polaris.engine.ServiceNotice
import polaris.engine.StopName
import polaris.engine.TripPlanner
import polaris.engine.isTracked
import polaris.engine.stop
import polaris.engine.walkOn
import java.time.Duration
import java.time.Instant

/**
 * One leg of a route as its page shows it: the place it starts from, then the walk or the ride
 * (iOS's `RouteStep.Step`). Worked out here, so the page only lays it out.
 */
internal data class RouteStep(
    /** The plan's own leg: departures are kept by its planned time. */
    val leg: Leg,
    val previous: Leg?,
    /** The name of the place it starts from; null where the step before has said it, empty where no source named it. */
    val place: String?,
    val departure: Instant,
    val arrival: Instant,
    /** A walk from one ride to the next inside a station. */
    val isChange: Boolean = false,
    val notices: List<ServiceNotice> = emptyList(),
    val board: DepartureBoard? = null,
    /** Which of its departures you could be there for. */
    val reach: BusReach = BusReach.of(departure, now = departure),
    /** What each other departure would do to when you get there, in minutes. */
    val differences: Map<String, Int>? = null,
    val platform: String? = null,
    /** The stop its departure leaves from comes before the ride's own on the walk there. */
    val isNearer: Boolean = false,
    val status: RideStatus? = null,
    /** The bus it's going for, on the road. */
    val bus: BusSnapshot.Approach? = null,
    /** During Go: behind you. */
    val isDone: Boolean = false,
    /** During Go, on this ride now: its departures would only say your own has gone. */
    val isAboard: Boolean = false,
    /** For a walk, what's left of it. */
    val walk: WalkLeft? = null,
) {
    /**
     * What a walk says it takes: the seconds and the metres left, no metres where no source has them
     * or they'd make no sense beside the minutes. [isThere] at the stop, or the station, already.
     */
    data class WalkLeft(val seconds: Double, val metres: Double?, val isThere: Boolean = false, val toStop: Boolean = false)

    /** The departure it's going for. */
    val service: Departure? get() = board?.planned

    /** A bus TfL is following has only the time it's coming, so nothing to be late against. */
    val isLate: Boolean get() = service?.let { it.isLate && !it.isTracked } ?: false

    /** Where the ride's going, by the departure it's going for. */
    val headsign: String? get() = (service?.headsign?.ifEmpty { null } ?: leg.headsign)?.let(StopName::short)

    /** The lines you can take, the one you're going for first. */
    val lines: List<Pair<String, RGB?>> get() = lines(leg, board)

    /** More than one line would do, so each of its departures says whose it is. */
    val isShared: Boolean get() = isShared(leg, board)

    companion object {
        private const val MOST_LINES = 4

        private fun lines(leg: Leg, board: DepartureBoard?): List<Pair<String, RGB?>> {
            val own = listOfNotNull(board?.planned?.let { it.line to (it.lineColor ?: leg.lineColor) }, leg.line?.let { it to leg.lineColor })
            val others = leg.alternativeLines + board?.alternativeBusLines(leg).orEmpty()
            return (own + others.map { it.line to (it.lineColor ?: leg.lineColor) })
                .filter { it.first.isNotEmpty() }.distinctBy { Journey.normalise(it.first) }.take(MOST_LINES)
        }

        fun isShared(leg: Leg, board: DepartureBoard?): Boolean = lines(leg, board).size > 1

        /**
         * The ride whose buses the map follows: the one whose departures are [opened], or the step picked
         * out ([focused]), else the first soon enough for TfL to have any. A train's departures leave the
         * buses you're waiting for on the map.
         */
        fun busRide(journey: Journey, opened: String?, focused: String?, now: Instant): Leg? {
            val rides = journey.legs.filter { BusWatch.fromLeg(it) != null && TripPlanner.isSoon(it, now) }
            return rides.firstOrNull { it.id == opened } ?: rides.firstOrNull { it.id == focused } ?: rides.firstOrNull()
        }

        /**
         * How a walk is worded: before you go, only [left] of the one to the first ride ([to]), like the
         * times either side of it. All of it with no [left].
         */
        fun walkLeft(leg: Leg, left: Double? = null, to: LegMode? = null): WalkLeft {
            var seconds = leg.duration
            var metres = leg.distanceMeters?.takeIf { it > 0 }
            if (left != null && left < leg.duration - 45) {
                if (left < 30) return WalkLeft(0.0, null, isThere = true, toStop = to == LegMode.bus || to == LegMode.coach || to == LegMode.tram)
                metres = metres?.let { it * left / leg.duration }
                seconds = left
            }
            // TfL counts the way down to the platform in the minutes and not in the metres: "7 min, 80 m".
            return WalkLeft(seconds, metres?.takeIf { it >= seconds * 0.5 })
        }

        /**
         * The steps of [journey] by [plan], or by [trip] while Go follows it.
         *
         * @param notRunningShown the page's heading already says why a ride has no service.
         */
        fun all(
            journey: Journey, query: JourneyQuery, plan: PlannedTrip?, trip: LiveTrip?, planner: TripPlanner, now: Instant, notRunningShown: Boolean,
        ): List<RouteStep> {
            val timed = trip?.timeline?.journey ?: plan?.journey ?: journey
            val lost = planner.state.value.lost
            val firstRide = journey.legs.indexOfFirst { it.mode.isTransit }
            return journey.steps.map { index ->
                val leg = journey.legs[index]
                val previous = before(index, journey)
                val isDone = trip != null && !trip.isUpcoming && (trip.arrived || index < trip.legIndex)
                val step = RouteStep(
                    leg = leg, previous = previous, place = place(index, journey, query.origin.name),
                    departure = if (isDone) timed.legs[index].departure else starts(index, timed), arrival = timed.legs[index].arrival,
                    isChange = isInside(leg) && previous != null && index < journey.legs.lastIndex,
                    notices = journey.notices.filter { it.leg == leg.id }, isDone = isDone,
                )
                if (!leg.mode.isTransit) {
                    val left = if (trip == null && index < firstRide) Duration.between(step.departure, step.arrival).toMillis() / 1000.0 else null
                    return@map step.copy(walk = walkLeft(leg, left, to = journey.legs.getOrNull(firstRide)?.mode))
                }
                val board = if (trip != null) trip.board(leg)?.asOf(now) else plan?.board(leg)
                val service = board?.planned
                val reach = (if (trip != null) trip.reach(leg) else plan?.reach(leg, now)) ?: BusReach.of(now, now = now, at = leg.stop)
                val bus = planner.bus(service, leg, now)
                step.copy(
                    board = board, reach = reach, bus = bus,
                    differences = if (trip != null) trip.differences(leg) else plan?.differences?.get(leg.id),
                    platform = if (trip != null) trip.platform(leg) else service?.platform ?: leg.platform,
                    isNearer = service?.stop?.let { journey.walkOn(it, index) < 0 } == true,
                    isAboard = trip != null && trip.legIndex == index && trip.boarded,
                    status = RideStatus.make(
                        service, bus, lost = if (trip == null) lost[leg.id] else null, state = if (trip == null) planner.liveState(leg, now) else null,
                        // Where it leaves from, which may be the next stop along.
                        ready = (if (trip != null) trip.standBy(leg) else plan?.standBy(leg)) ?: now, now = now, notRunningShown = notRunningShown,
                    ),
                )
            }
        }

        /** When a step sets off. Going for an earlier bus than the plan's, the walk to it sets off earlier too. */
        fun starts(index: Int, timed: Journey): Instant {
            val leg = timed.legs[index]
            val ride = timed.legs.getOrNull(index + 1)?.takeIf { it.mode.isTransit && !leg.mode.isTransit && it.departure < leg.arrival } ?: return leg.departure
            return minOf(leg.departure, ride.departure.minusMillis((leg.duration * 1000).toLong()))
        }

        /**
         * The name over a step, each place once: a change inside one station has it over the walk
         * between platforms, not again over the train.
         */
        fun place(index: Int, journey: Journey, origin: String): String? {
            val leg = journey.legs[index]
            if (index == 0 && !leg.mode.isTransit) return origin
            val before = before(index, journey)
            if (before != null && leg.mode.isTransit && isInside(before) && NetworkStatus.stationKey(before.fromName) == NetworkStatus.stationKey(leg.fromName)) return null
            return StopName.short(leg.fromName)
        }

        private fun before(index: Int, journey: Journey): Leg? = journey.steps.lastOrNull { it < index }?.let(journey.legs::get)

        /** A walk that ends at the station it starts from: a change of platforms. */
        fun isInside(leg: Leg): Boolean =
            !leg.mode.isTransit && leg.fromName.isNotEmpty() && NetworkStatus.stationKey(leg.fromName) == NetworkStatus.stationKey(leg.toName)

        /**
         * TfL's reason a ride on the route has no service: from the route's own check, or from a
         * ride's departures as they read now. The heading, Go and the departures then all say the same.
         */
        fun notRunning(journey: Journey, boards: List<DepartureBoard?>, now: Instant): String? =
            journey.notRunning?.reason(firstSentence = true) ?: boards.firstNotNullOfOrNull { it?.asOf(now)?.planned?.notRunning }
    }
}
