package polaris.android.journey

import androidx.compose.runtime.Composable
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.TextStyle
import polaris.android.R
import polaris.android.ui.Clock
import polaris.engine.Departure
import polaris.engine.DepartureChoices
import polaris.engine.Journey
import polaris.engine.LegMode
import polaris.engine.PlannedTrip
import polaris.engine.RideStatus
import polaris.engine.Strip
import polaris.engine.TripTimeline
import polaris.engine.hasGone
import java.time.Instant
import java.time.ZoneId

// What a route's page and its departures say, put into words from the engine's kinds.

/** Figures of one width, so times line up and don't jiggle as they change. */
internal val TextStyle.tabular: TextStyle get() = copy(fontFeatureSettings = "tnum")

/** Under a departure's time: how long until yours goes, or what another does to when you get there. */
@Composable
internal fun captionText(caption: DepartureChoices.Caption): String = when (caption) {
    DepartureChoices.Caption.NotRunning -> stringResource(R.string.strip_not_running)
    DepartureChoices.Caption.Cancelled -> stringResource(R.string.strip_cancelled)
    DepartureChoices.Caption.MayNotRun -> stringResource(R.string.strip_may_not_run)
    is DepartureChoices.Caption.In -> if (caption.minutes < 1) stringResource(R.string.strip_now) else stringResource(R.string.strip_wait, caption.minutes)
    DepartureChoices.Caption.Yours -> stringResource(R.string.strip_yours)
    DepartureChoices.Caption.Later -> stringResource(R.string.strip_wait_long)
    DepartureChoices.Caption.TooSoon -> stringResource(R.string.strip_too_soon)
    DepartureChoices.Caption.Same -> stringResource(R.string.strip_same)
    is DepartureChoices.Caption.Change -> signedText(caption.minutes)
}

/** Under one on the control: its caption, or that it has gone since. */
@Composable
internal fun choiceText(choice: DepartureChoices.Choice, state: ChoiceState): String =
    if (state == ChoiceState.gone) stringResource(R.string.strip_gone) else captionText(choice.caption)

/** The same beside the figure of somebody running, which takes the room "in" had: "12 min", on one line in the narrowest cell. */
@Composable
internal fun runText(choice: DepartureChoices.Choice, state: ChoiceState): String {
    val minutes = (choice.caption as? DepartureChoices.Caption.In)?.minutes ?: 0
    return if (minutes > 0) stringResource(R.string.strip_wait_run, minutes) else choiceText(choice, state)
}

/** The same departure for TalkBack, with its [line] where the ride has more than one: "08:47, 476, gets you there 3 min later, live"; one to run for says so. */
@Composable
internal fun spokenChoice(choice: DepartureChoices.Choice, state: ChoiceState, line: String?): String {
    val caption = choice.caption
    val means = if (state == ChoiceState.gone) choiceText(choice, state) else when (caption) {
        DepartureChoices.Caption.TooSoon -> stringResource(R.string.picker_spoken_too_soon)
        is DepartureChoices.Caption.In ->
            if (caption.minutes < 1) stringResource(R.string.picker_spoken_now) else stringResource(R.string.picker_spoken_in, spokenMinutes(caption.minutes))
        DepartureChoices.Caption.Same, is DepartureChoices.Caption.Change -> spokenChange(caption)
        else -> captionText(caption)
    }
    val run = if (choice.isRun(state)) stringResource(R.string.picker_if_you_run) else null
    val live = if (choice.departure.isRealtime && state.canBeTaken) stringResource(R.string.picker_spoken_live) else null
    return listOfNotNull(Clock.of(choice.departure.expected), line?.ifEmpty { null }, means, run, live).joinToString(", ")
}

/** What a departure does to when you get there, in words: "gets you there 10 minutes later". */
@Composable
internal fun spokenChange(caption: DepartureChoices.Caption): String {
    val minutes = (caption as? DepartureChoices.Caption.Change)?.minutes ?: return stringResource(R.string.picker_spoken_same)
    return stringResource(if (minutes > 0) R.string.picker_spoken_later else R.string.picker_spoken_sooner, spokenMinutes(kotlin.math.abs(minutes)))
}

/** "10 minutes", "1 hour 5 minutes": a sign and "min" aren't words. */
@Composable
private fun spokenMinutes(minutes: Int): String = listOfNotNull(
    (minutes / 60).takeIf { it > 0 }?.let { pluralStringResource(R.plurals.picker_spoken_hours, it, it) },
    (minutes % 60).takeIf { it > 0 || minutes == 0 }?.let { pluralStringResource(R.plurals.picker_spoken_minutes, it, it) },
).joinToString(" ")

/** The one line under a ride's departures. */
@Composable
internal fun statusText(status: RideStatus): String = when (status) {
    is RideStatus.Coming -> {
        // Counted to yours, less the stop it's named at: "1 stop away, at British Library".
        val away = when {
            status.stopsAway < 1 -> stringResource(R.string.ride_due)
            status.stopsAway == 1 -> stringResource(R.string.ride_next)
            else -> pluralStringResource(R.plurals.ride_stops_away, status.stopsAway - 1, status.stopsAway - 1, status.nextStopName)
        }
        when (status.short) {
            RideStatus.Short.run -> stringResource(R.string.ride_run_live, away)
            RideStatus.Short.hurry -> stringResource(R.string.ride_tight_live, away)
            null -> away
        }
    }
    RideStatus.OnTime -> stringResource(R.string.ride_on_time)
    is RideStatus.Late -> stringResource(R.string.ride_late, status.minutes)
    is RideStatus.NotRunning -> stringResource(R.string.ride_not_running, Clock.of(status.at), status.reason)
    is RideStatus.MayNotRun -> stringResource(R.string.ride_may_not_run, Clock.of(status.checked), Clock.of(status.at))
    is RideStatus.Cancelled -> stringResource(R.string.ride_cancelled, Clock.of(status.at))
    is RideStatus.Lost -> {
        val went = stringResource(
            when (status.reason) {
                PlannedTrip.Lost.Reason.gone -> R.string.ride_gone
                PlannedTrip.Lost.Reason.cancelled -> R.string.ride_cancelled
                PlannedTrip.Lost.Reason.notComing -> R.string.ride_not_coming
                PlannedTrip.Lost.Reason.tooFar -> R.string.ride_too_far
            },
            Clock.of(status.at),
        )
        status.next?.let { stringResource(R.string.ride_instead, went, Clock.of(it)) } ?: went
    }
    is RideStatus.Tight -> stringResource(if (status.short == RideStatus.Short.run) R.string.ride_run else R.string.ride_tight)
    RideStatus.Looking -> stringResource(R.string.ride_looking)
    RideStatus.Unavailable -> stringResource(R.string.ride_unavailable)
    RideStatus.TimetableOnly -> stringResource(R.string.ride_timetable_only)
}

/** How a [RideStatus] reads at a glance. */
internal enum class StatusTone { live, good, warning, quiet }

internal val RideStatus.tone: StatusTone
    get() = when (this) {
        is RideStatus.Coming -> StatusTone.live
        RideStatus.OnTime -> StatusTone.good
        RideStatus.Looking, RideStatus.Unavailable, RideStatus.TimetableOnly -> StatusTone.quiet
        else -> StatusTone.warning
    }

/** "Stop E", "Platform 3". */
@Composable
internal fun flagText(mode: LegMode, platform: String): String =
    stringResource(if (mode == LegMode.bus || mode == LegMode.coach) R.string.journey_stop_letter else R.string.journey_platform, platform)

// When to leave

internal enum class LeaveKind { at, inMinutes, now, wasDue, whenReady }
internal data class LeaveState(val kind: LeaveKind, val minutes: Int, val urgent: Boolean)

/**
 * When to leave, in the minutes that are left, as every wait on the page and the bus on the map count
 * them: at the stop for the bus "in 2 min" it's never "Leave in 3 min". A walk all the way ([isWalk])
 * has nothing to catch, so it never runs late.
 */
internal fun leaveState(now: Instant, departure: Instant, isWalk: Boolean = false): LeaveState {
    val seconds = departure.epochSecond - now.epochSecond
    val minutes = Strip.minutesLeft(now, departure)
    val kind = when {
        minutes >= 60 -> LeaveKind.at
        minutes >= 1 -> LeaveKind.inMinutes
        isWalk -> LeaveKind.whenReady
        minutes >= -1 -> LeaveKind.now
        else -> LeaveKind.wasDue
    }
    return LeaveState(kind, minutes, !isWalk && seconds in -599..119)
}

// Share

/** What Share sends about a route, before it's put into words. */
internal data class ShareFacts(
    /** The lines you're taking, which may not be the ones the plan had. Empty when it's a walk. */
    val lines: List<String>,
    /** When it leaves, for a trip that isn't soon. */
    val leaves: Instant?,
    /** When you get there; null where that would be a guess. */
    val arrives: Instant?,
    /** The arrival is on another day than the one already said. */
    val arrivesAnotherDay: Boolean,
) {
    companion object {
        private const val SOON_SECONDS = 60 * 60L

        fun of(timeline: TripTimeline, isArrivalCertain: Boolean, now: Instant, zone: ZoneId = ZoneId.systemDefault()): ShareFacts {
            val journey = timeline.journey
            val lines = journey.legs.mapIndexedNotNull { index, leg ->
                if (!leg.mode.isTransit) null else timeline.steps.getOrNull(index)?.service?.line?.ifEmpty { null } ?: leg.line
            }
            val leaves = journey.departure.takeIf { it >= now.plusSeconds(SOON_SECONDS) }
            val said = leaves ?: now
            return ShareFacts(
                lines, leaves, journey.arrival.takeIf { isArrivalCertain },
                arrivesAnotherDay = journey.arrival.atZone(zone).toLocalDate() != said.atZone(zone).toLocalDate(),
            )
        }
    }
}

/** "1 change", "Direct", and the walking in all: what the line down the page adds up to. */
@Composable
internal fun totalsText(journey: Journey): String {
    val changes = if (journey.changes == 0) stringResource(R.string.journey_direct) else pluralStringResource(R.plurals.journey_changes, journey.changes, journey.changes)
    val walk = Strip.roundAway(journey.walkingTime / 60).takeIf { it > 0 }?.let { stringResource(R.string.journey_walk_minutes, it) } ?: return changes
    return stringResource(R.string.journey_summary, changes, walk)
}

/** What a departure on the list says about itself: how long until it goes, or why it can't be taken. */
@Composable
internal fun waitText(departure: Departure, now: Instant): String = when {
    departure.notRunning != null -> stringResource(R.string.board_not_running)
    departure.isCancelled -> stringResource(R.string.board_cancelled)
    departure.reportedClosed != null -> stringResource(R.string.board_may_not_run)
    // In its last minute it can still be caught, so it says "Now" and can be taken.
    departure.hasGone(now) -> stringResource(R.string.board_gone)
    else -> {
        val minutes = Strip.minutesLeft(now, departure.expected)
        if (minutes < 1) stringResource(R.string.board_now) else if (minutes < 60) stringResource(R.string.board_minutes, minutes) else Clock.of(departure.expected)
    }
}
