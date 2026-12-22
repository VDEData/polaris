package polaris.android.journey

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import polaris.android.R
import polaris.android.go.GoWords
import polaris.android.ui.ButtonIcon
import polaris.android.ui.Clock
import polaris.android.ui.PrimaryButton
import polaris.android.ui.SEPARATOR
import polaris.android.ui.polaris
import polaris.android.ui.shortLineName
import polaris.android.ui.spokenList
import polaris.engine.Journey
import polaris.engine.JourneyQuery
import polaris.engine.LiveTrip
import polaris.engine.PlannedTrip
import polaris.engine.TripTimeline
import java.time.Instant

/** What a route's heading says, before it's put into words. */
internal data class RouteHeading(
    val kind: Kind,
    /** The route as it's timed now. */
    val journey: Journey,
    /** Go is following it already. */
    val isUnderWay: Boolean = false,
) {
    sealed interface Kind {
        /** No service on a ride of it, for TfL's [reason]: nothing to follow, so no Go. */
        data class NotRunning(val reason: String) : Kind
        /** Its first departure is off with nothing after it: no arrival is promised. */
        data class Cancelled(val at: Instant) : Kind
        /** When to leave; [hasPassed] once it's too late, when Go finds the next one. */
        data class Leave(val leave: LeaveState, val hasPassed: Boolean) : Kind
        /** On the way: when you'll be there. */
        data object Arrive : Kind
    }

    val hasGo: Boolean get() = kind !is Kind.NotRunning
    /** Inside the last two minutes, or never coming: in the warning colour. */
    val isUrgent: Boolean get() = when (kind) {
        is Kind.NotRunning, is Kind.Cancelled -> true
        is Kind.Leave -> kind.leave.urgent && !kind.hasPassed
        Kind.Arrive -> false
    }

    companion object {
        fun of(journey: Journey, plan: PlannedTrip?, trip: LiveTrip?, notRunning: String?, now: Instant): RouteHeading {
            val timed = trip?.timeline?.journey ?: plan?.journey ?: journey
            val leave = Kind.Leave(leaveState(now, timed.departure, isWalk = timed.isWalkOnly), hasPassed = plan?.hasPassed ?: false)
            val kind = when {
                trip != null -> if (trip.isUpcoming) leave else Kind.Arrive
                notRunning != null -> Kind.NotRunning(notRunning)
                plan?.cancelled != null -> Kind.Cancelled(plan.cancelled!!.scheduled)
                else -> leave
            }
            return RouteHeading(kind, timed, isUnderWay = trip != null)
        }
    }
}

/** "Leave in 4 min", "Leave tomorrow at 09:45", "Arrive 09:44". */
@Composable
internal fun RouteHeading.title(now: Instant): String = when (kind) {
    is RouteHeading.Kind.NotRunning -> stringResource(R.string.journey_not_running)
    is RouteHeading.Kind.Cancelled -> stringResource(R.string.journey_time_cancelled, Clock.of(kind.at))
    RouteHeading.Kind.Arrive -> stringResource(R.string.journey_arrive, Clock.of(journey.arrival))
    is RouteHeading.Kind.Leave -> when (kind.leave.kind) {
        LeaveKind.at -> dayInside(journey.departure, now)?.let { stringResource(R.string.journey_leave_day_at, it, Clock.of(journey.departure)) }
            ?: stringResource(R.string.journey_leave_at, Clock.of(journey.departure))
        LeaveKind.inMinutes -> stringResource(R.string.journey_leave_in, kind.leave.minutes)
        LeaveKind.now -> stringResource(R.string.journey_leave_now)
        LeaveKind.wasDue -> stringResource(R.string.journey_was_due, Clock.of(journey.departure))
        LeaveKind.whenReady -> stringResource(R.string.journey_leave_ready)
    }
}

/** The same on the page's one-row bar, with when you're there: "Leave in 6 min · arrive 09:44". */
@Composable
internal fun RouteHeading.bar(now: Instant): String {
    val title = title(now)
    return if (kind is RouteHeading.Kind.Leave && !kind.hasPassed) stringResource(R.string.journey_bar, title, Clock.of(journey.arrival)) else title
}

/** The day inside a sentence ("tomorrow", "Thu"), null today: in Go's words. */
@Composable
private fun dayInside(at: Instant, now: Instant): String? {
    LocalConfiguration.current
    return GoWords(LocalContext.current.resources).dayInside(at, now)
}

/**
 * When to leave, when you're there, and Go: the page's one filled button. A route with no service
 * says why instead, and has nothing to follow.
 */
@Composable
internal fun RouteHeader(heading: RouteHeading, now: Instant, onGo: () -> Unit, modifier: Modifier = Modifier) {
    val c = polaris
    val kind = heading.kind
    val words: @Composable (Modifier) -> Unit = { m ->
        Column(m.semantics(mergeDescendants = true) {}) {
            Text(
                heading.title(now), style = MaterialTheme.typography.titleLarge.tabular, fontWeight = FontWeight.Bold,
                color = if (heading.isUrgent) c.warning else if (kind is RouteHeading.Kind.Leave && kind.hasPassed) c.inkSoft else c.ink,
            )
            Text(facts(heading), style = MaterialTheme.typography.bodyMedium.tabular, color = c.inkSoft)
        }
    }
    val hint = stringResource(R.string.go_hint)
    val go: @Composable (Modifier) -> Unit = { m ->
        PrimaryButton(onClick = onGo, modifier = m.semantics { onClick(label = hint) { onGo(); true } }) {
            ButtonIcon(R.drawable.go_arrow)
            Text(stringResource(if (heading.isUnderWay) R.string.go_back_to_trip else R.string.go_start), maxLines = 1)
        }
    }
    if (LocalDensity.current.fontScale >= STACKED) {
        Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            words(Modifier.fillMaxWidth())
            if (heading.hasGo) go(Modifier.fillMaxWidth())
        }
    } else {
        Row(modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            words(Modifier.weight(1f))
            if (heading.hasGo) go(Modifier)
        }
    }
}

/** "Arrive 08:47 · 27 min · £3.10", the arrival first in ink. For one that has gone, what Go does about it. */
@Composable
private fun facts(heading: RouteHeading) = buildAnnotatedString {
    val journey = heading.journey
    val rest = listOfNotNull(durationText(journey.duration), journey.fare).joinToString(SEPARATOR)
    val kind = heading.kind
    when {
        kind is RouteHeading.Kind.NotRunning -> append(kind.reason)
        kind is RouteHeading.Kind.Cancelled || (kind is RouteHeading.Kind.Leave && kind.hasPassed) -> append(stringResource(R.string.journey_go_finds_next))
        kind is RouteHeading.Kind.Arrive -> append(rest)
        else -> {
            withStyle(SpanStyle(color = polaris.ink, fontWeight = FontWeight.SemiBold)) { append(stringResource(R.string.journey_arrive, Clock.of(journey.arrival))) }
            append(SEPARATOR)
            append(rest)
        }
    }
}

/** What Share sends: the line you're taking, which may not be the one the plan had, and when you're there. */
@Composable
internal fun shareText(query: JourneyQuery, timeline: TripTimeline, isArrivalCertain: Boolean, now: Instant): String {
    val facts = ShareFacts.of(timeline, isArrivalCertain, now)
    val to = query.destination.name
    val lines = spokenList(facts.lines.map(::shortLineName), stringResource(R.string.list_and), stringResource(R.string.list_separator))
    val leaves = facts.leaves?.let { at ->
        dayInside(at, now)?.let { stringResource(R.string.journey_share_day_at, it, Clock.of(at)) } ?: stringResource(R.string.journey_share_at, Clock.of(at))
    }
    val going = when {
        leaves == null -> if (lines.isEmpty()) stringResource(R.string.journey_share_walking, to) else stringResource(R.string.journey_share_taking, to, lines)
        lines.isEmpty() -> stringResource(R.string.journey_share_later_walking, to, leaves)
        else -> stringResource(R.string.journey_share_later_taking, to, leaves, lines)
    }
    val arrives = facts.arrives ?: return going
    val day = if (facts.arrivesAnotherDay) dayInside(arrives, now) else null
    return if (day != null) stringResource(R.string.journey_share_arriving_day, going, day, Clock.of(arrives))
    else stringResource(R.string.journey_share_arriving, going, Clock.of(arrives))
}
