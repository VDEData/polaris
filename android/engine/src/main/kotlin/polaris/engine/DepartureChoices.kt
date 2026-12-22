package polaris.engine

import java.time.Instant

// Ported from Polaris/Engine/DepartureChoices.swift. What each says is a kind and its numbers here;
// the words are the app's.

/** The few departures a ride's row offers, around yours, and what each would mean. */
data class DepartureChoices(
    val choices: List<Choice> = emptyList(),
    /** How many more there are on the full list. */
    val more: Int = 0,
) {
    data class Choice(
        val departure: Departure,
        /** The one the route is going for. */
        val isYours: Boolean,
        /** Under the time: how long until yours goes, or what another does to when you get there. */
        val caption: Caption,
        /** The caption is the time until it leaves, where nothing says what it would do to the trip. */
        val isWait: Boolean = false,
        /** Its line, where it isn't the ride's. */
        val line: String? = null,
        /** Walking wouldn't get you there in time for it; running would. */
        val needsRun: Boolean = false,
    ) {
        /** You can't be at the stop by then, even at a run. */
        val isTooSoon: Boolean get() = caption == Caption.TooSoon

        /** Struck through: cancelled, or on a line with no service. */
        val isOff: Boolean get() = departure.isCancelled || departure.notRunning != null

        /** The line to say with it: another's always, the ride's own only where more than one serves it ([isShared]), so each says whose it is. */
        fun lineSaid(ride: Leg, isShared: Boolean = false): String? = line ?: ride.line.takeIf { isShared }
    }

    sealed interface Caption {
        /** No service on its line, by TfL. */
        data object NotRunning : Caption
        data object Cancelled : Caption
        /** TfL said a while ago that it couldn't run. */
        data object MayNotRun : Caption
        /** Yours, or one that can't be compared, in this many minutes: none is now. */
        data class In(val minutes: Int) : Caption
        /** Yours, an hour or more away: the time above says enough. */
        data object Yours : Caption
        /** One that can't be compared, an hour or more away. */
        data object Later : Caption
        data object TooSoon : Caption
        /** Gets you there when yours does. */
        data object Same : Caption
        /** Gets you there this many minutes later, or sooner below zero. */
        data class Change(val minutes: Int) : Caption
    }

    companion object {
        /**
         * @param ready when you can be at the stop at the soonest.
         * @param run how many seconds sooner than that a run would have you there.
         * @param differences what each would do to when you get there, where the route has worked it
         *   out; one it leaves out is past what the later rides' departures cover.
         * @param room how many fit.
         */
        fun make(
            board: DepartureBoard?, ride: Leg, ready: Instant, now: Instant, differences: Map<String, Int>? = null, room: Int, run: Double = 0.0,
        ): DepartureChoices {
            // Gone ones are no choice; yours stays until the route moves on from it.
            val open = board?.departures.orEmpty().filter { !it.hasGone(now) || it.id == board?.plannedId }
            if (board == null || open.isEmpty() || room <= 0) return DepartureChoices()
            // From the one before the first you can make, so there's one to run for. It doesn't move
            // when you tap: what you tapped stays under your finger.
            val first = open.indexOfFirst { !it.isCancelled && !it.isTooSoon(ride, ready) }
                .let { if (it < 0) open.lastIndex else it }
            var start = maxOf(0, first - 1)
            val yours = open.indexOfFirst { it.id == board.plannedId }
            if (yours >= 0) {
                if (yours < start) start = yours
                // With one after it, to see what missing it costs.
                if (yours > start + room - 1) start = yours - room + (if (yours < open.lastIndex && room > 1) 2 else 1)
            }
            start = maxOf(0, minOf(start, open.size - room))
            val shown = open.subList(start, minOf(open.size, start + room))
            return DepartureChoices(shown.map { choice(it, board, ride, ready, run, now, differences?.get(it.id), isWholeRoute = differences != null) }, open.size - shown.size)
        }

        private fun choice(
            departure: Departure, board: DepartureBoard, ride: Leg, ready: Instant, run: Double, now: Instant, difference: Int?, isWholeRoute: Boolean,
        ): Choice {
            val yours = departure.id == board.plannedId
            val tooSoon = !yours && departure.isTooSoon(ride, ready, run)
            val isWait = yours || (isWholeRoute && difference == null)
            val caption = when {
                departure.notRunning != null -> Caption.NotRunning
                departure.isCancelled -> Caption.Cancelled
                departure.reportedClosed != null -> Caption.MayNotRun
                tooSoon -> Caption.TooSoon
                // Yours; or past what the later rides' boards cover: when it leaves, not a comparison of another kind.
                isWait -> minutesUntil(departure.expected, now)?.let(Caption::In) ?: if (yours) Caption.Yours else Caption.Later
                else -> change(difference ?: board.arrivalMinutes(departure) ?: Strip.shownMinutes(ride.departure, departure.expected))
            }
            val isOtherLine = ride.line != null && Journey.normalise(ride.line) != Journey.normalise(departure.line)
            return Choice(departure, yours, caption, isWait, departure.line.takeIf { isOtherLine }, needsRun = !tooSoon && departure.needsRun(ride, ready, now))
        }

        /** In whole minutes; null past an hour, when the time itself says enough. */
        private fun minutesUntil(date: Instant, now: Instant): Int? {
            val minutes = Strip.minutesLeft(now, date)
            return if (minutes < 60) maxOf(0, minutes) else null
        }

        /** What another departure does to when you get there. */
        fun change(minutes: Int): Caption = if (minutes == 0) Caption.Same else Caption.Change(minutes)
    }
}

/**
 * One line about the departure a ride is going for: where the bus is, whether the train is on time,
 * or why it isn't the one you chose.
 */
sealed interface RideStatus {
    /** Yours is on the road, and [short] says whether you'd have to hurry to be there for it. */
    data class Coming(val stopsAway: Int, val nextStopName: String, val short: Short? = null) : RideStatus
    /** A train with live times that keeps to its timetable. */
    data object OnTime : RideStatus
    data class Late(val minutes: Int) : RideStatus
    /** The one at [at] isn't running, for TfL's [reason]. */
    data class NotRunning(val at: Instant, val reason: String) : RideStatus
    /** TfL said at [checked] that the one at [at] wasn't running. */
    data class MayNotRun(val at: Instant, val checked: Instant) : RideStatus
    data class Cancelled(val at: Instant) : RideStatus
    /** The one you tapped, at [at], isn't yours any more: this is the one at [next], where there is one. */
    data class Lost(val at: Instant, val reason: PlannedTrip.Lost.Reason, val next: Instant?) : RideStatus
    /** You'd have to hurry, or run. */
    data class Tight(val short: Short) : RideStatus
    /** Asking TfL, with nothing yet. */
    data object Looking : RideStatus
    data object Unavailable : RideStatus
    /** Due inside the half hour TfL looks ahead, and it isn't following one: worth knowing. */
    data object TimetableOnly : RideStatus

    /** It leaves before you could walk there: by a minute at most, or by more. */
    @Suppress("EnumEntryName")
    enum class Short { hurry, run }

    companion object {
        /**
         * @param bus yours, on the road.
         * @param lost the one you tapped, let go of since.
         * @param state what TfL can say about a bus ride's buses.
         * @param notRunningShown the page has already said why the ride has no service.
         */
        fun make(
            service: Departure?, bus: BusSnapshot.Approach?, lost: PlannedTrip.Lost?, state: RideTimes.State?,
            ready: Instant, now: Instant, notRunningShown: Boolean = false,
        ): RideStatus? {
            if (service != null) {
                service.notRunning?.let { return if (notRunningShown) null else NotRunning(service.scheduled, it) }
                service.reportedClosed?.let { return MayNotRun(service.scheduled, it) }
                if (service.isCancelled) return Cancelled(service.scheduled)
            }
            if (lost != null) {
                // Its time past, it has gone, whatever let go of it first.
                val reason = if (lost.pick.time < now && lost.reason != PlannedTrip.Lost.Reason.cancelled) PlannedTrip.Lost.Reason.gone
                else lost.reason.takeIf { it != PlannedTrip.Lost.Reason.gone } ?: PlannedTrip.Lost.Reason.notComing
                return Lost(lost.pick.time, reason, next = service?.expected)
            }
            if (service == null) return null
            // Leaving before you can walk there: worth hurrying for, or a run. At the stop already it's neither.
            val seconds = if (ready > now.plusSeconds(BusReach.AT_STOP_SECONDS)) ready since service.expected else 0.0
            val short = if (seconds > PlannedTrip.HURRY_SECONDS) Short.run else if (seconds > 0) Short.hurry else null
            if (bus != null) return Coming(bus.stopsAway, bus.nextStopName, short)
            if (short != null) return Tight(short)
            if (service.isLate) return Late(Strip.roundAway(service.delay / 60))
            val isInTfLsView = service.expected < now.plusSeconds(LIVE_COVER_SECONDS)
            return when {
                state == RideTimes.State.loading -> Looking
                state == RideTimes.State.unavailable -> Unavailable
                isInTfLsView && state == RideTimes.State.noBuses -> TimetableOnly
                isInTfLsView && state == RideTimes.State.live && !service.isTracked && service.mode == LegMode.bus -> TimetableOnly
                service.isRealtime && !service.isTracked && service.mode != LegMode.bus -> OnTime
                else -> null
            }
        }
    }
}
