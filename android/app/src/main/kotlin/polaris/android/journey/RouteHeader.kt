package polaris.android.journey

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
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
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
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
import polaris.engine.Strip
import polaris.engine.TripTimeline
import polaris.engine.hasGone
import java.time.Instant

/** What a route's heading says, before it's put into words. */
internal data class RouteHeading(
    val kind: Kind,
    /** The route as it's timed now. */
    val journey: Journey,
    /** Go is following it already. */
    val isUnderWay: Boolean = false,
    /** Go has to find another way: a ride on it has nothing you can catch. */
    val needsAnother: Boolean = false,
    /** Past what a later ride's departures cover: it's about then. */
    val isGuess: Boolean = false,
) {
    sealed interface Kind {
        /** No service on a ride of it, for TfL's [reason]: nothing to follow, so no Go. */
        data class NotRunning(val reason: String) : Kind
        /** A departure on it is off with nothing after it: no arrival is promised. */
        data class Cancelled(val at: Instant) : Kind
        /** Its departure at [at] [hasGone], or goes before you can be there, with nothing listed after it. */
        data class Missed(val at: Instant, val hasGone: Boolean) : Kind
        /** When to leave; [hasPassed] once it's too late, with no departure to name. */
        data class Leave(val leave: LeaveState, val hasPassed: Boolean) : Kind
        /** On the way: when you'll be there. */
        data object Arrive : Kind
    }

    val hasGo: Boolean get() = kind !is Kind.NotRunning
    /** Inside the last two minutes, or never coming: in the warning colour. */
    val isUrgent: Boolean get() = when (kind) {
        is Kind.NotRunning, is Kind.Cancelled -> true
        is Kind.Leave -> kind.leave.urgent && !kind.hasPassed
        is Kind.Missed, Kind.Arrive -> false
    }

    companion object {
        fun of(journey: Journey, plan: PlannedTrip?, trip: LiveTrip?, notRunning: String?, now: Instant): RouteHeading {
            val timed = trip?.timeline?.journey ?: plan?.journey ?: journey
            val leave = Kind.Leave(leaveState(now, timed.departure, isWalk = timed.isWalkOnly), hasPassed = plan?.hasPassed ?: false)
            val kind = when {
                trip != null -> if (trip.isUpcoming) leave else Kind.Arrive
                notRunning != null -> Kind.NotRunning(notRunning)
                plan?.cancelled != null -> Kind.Cancelled(plan.cancelled!!.scheduled)
                plan?.missed != null -> plan.missed!!.let { Kind.Missed(it.expected, it.hasGone(now)) }
                else -> leave
            }
            return RouteHeading(
                kind, timed, isUnderWay = trip != null,
                needsAnother = trip == null && plan?.needsAnother == true, isGuess = trip == null && plan?.isGuess == true,
            )
        }
    }
}

/** "Leave in 4 min", "Leave tomorrow at 09:45", "Arrive 09:44". */
@Composable
internal fun RouteHeading.title(now: Instant): String = when (kind) {
    is RouteHeading.Kind.NotRunning -> stringResource(R.string.journey_not_running)
    is RouteHeading.Kind.Cancelled -> stringResource(R.string.journey_time_cancelled, Clock.of(kind.at))
    is RouteHeading.Kind.Missed -> stringResource(if (kind.hasGone) R.string.journey_has_gone else R.string.journey_too_late, Clock.of(kind.at))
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
    if (kind !is RouteHeading.Kind.Leave || needsAnother) return title
    return stringResource(if (isGuess) R.string.journey_bar_about else R.string.journey_bar, title, Clock.of(journey.arrival))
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
    val isStacked = LocalDensity.current.fontScale >= STACKED
    val words: @Composable (Modifier) -> Unit = { m ->
        Column(m.semantics(mergeDescendants = true) {}) {
            Text(
                heading.title(now), style = MaterialTheme.typography.titleLarge.tabular, fontWeight = FontWeight.Bold,
                color = if (heading.isUrgent) c.warning else if (heading.needsAnother) c.inkSoft else c.ink,
            )
            if (isStacked) Arrival(heading) else Facts(heading)
        }
    }
    val hint = stringResource(R.string.go_hint)
    val go: @Composable (Modifier) -> Unit = { m ->
        PrimaryButton(onClick = onGo, modifier = m.semantics { onClick(label = hint) { onGo(); true } }) {
            ButtonIcon(R.drawable.go_arrow)
            Text(stringResource(if (heading.isUnderWay) R.string.go_back_to_trip else R.string.go_start), maxLines = 1)
        }
    }
    if (isStacked) {
        // Go before the detail: when to leave, when you're there and the button are what the first screenful is for.
        Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            words(Modifier.fillMaxWidth())
            if (heading.hasGo) go(Modifier.fillMaxWidth())
            if (insteadOfFacts(heading) == null) FilledText(facts(heading).first(), MaterialTheme.typography.bodyMedium.tabular, c.inkSoft, Modifier.fillMaxWidth())
        }
    } else {
        Row(modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            words(Modifier.weight(1f))
            if (heading.hasGo) go(Modifier)
        }
    }
}

/** For a route that can't be taken: why, or what Go does about it. */
@Composable
private fun insteadOfFacts(heading: RouteHeading): String? = when {
    heading.kind is RouteHeading.Kind.NotRunning -> heading.kind.reason
    heading.needsAnother -> stringResource(R.string.journey_go_finds_another)
    else -> null
}

/** "Arrive 08:47"; null on the way, where the heading says it. */
@Composable
private fun arriveText(heading: RouteHeading): String? = if (heading.kind == RouteHeading.Kind.Arrive) null
else stringResource(if (heading.isGuess) R.string.journey_arrive_about else R.string.journey_arrive, Clock.of(heading.journey.arrival))

/** What comes after the arrival, the fullest first ([headerFacts]). */
@Composable
private fun facts(heading: RouteHeading): List<List<String>> {
    val (changes, walking) = headerCounts(heading.journey)
    return headerFacts(
        durationText(heading.journey.duration), if (changes > 0) pluralStringResource(R.plurals.journey_changes, changes, changes) else null,
        if (walking > 0) stringResource(R.string.journey_walk_minutes, walking) else null, heading.journey.fare,
    )
}

/** At the largest text, over Go: when you're there, or why it can't be taken. */
@Composable
private fun Arrival(heading: RouteHeading) {
    val style = MaterialTheme.typography.bodyMedium.tabular
    insteadOfFacts(heading)?.let { return Text(it, style = style, color = polaris.inkSoft) }
    arriveText(heading)?.let { Text(it, style = style, fontWeight = FontWeight.SemiBold, color = polaris.ink) }
}

/**
 * "Arrive 08:47 · 27 min · £3.10", the arrival first in ink, with the changes and the walking where
 * the line has room for them. For one that can't be taken, what Go does about it.
 */
@Composable
private fun Facts(heading: RouteHeading) {
    val c = polaris
    val style = MaterialTheme.typography.bodyMedium.tabular
    insteadOfFacts(heading)?.let { return Text(it, style = style, color = c.inkSoft) }
    val arrive = arriveText(heading)
    val measurer = rememberTextMeasurer()
    fun width(text: AnnotatedString) = measurer.measure(text, style, maxLines = 1, softWrap = false).size.width
    val whole = facts(heading).map { rest ->
        buildAnnotatedString {
            if (arrive != null) {
                withStyle(SpanStyle(color = c.ink, fontWeight = FontWeight.SemiBold)) { append(arrive) }
                append(SEPARATOR)
            }
            append(rest.joinToString(SEPARATOR))
        }
    }
    BoxWithConstraints {
        Text(whole.firstOrNull { width(it) <= constraints.maxWidth } ?: whole.last(), style = style, color = c.inkSoft)
    }
}

/** [parts] with dots between them, broken between parts where they need more than a line. */
@Composable
internal fun FilledText(parts: List<String>, style: TextStyle, color: Color, modifier: Modifier = Modifier) {
    val measurer = rememberTextMeasurer()
    BoxWithConstraints(modifier) {
        val lines = filled(parts) { measurer.measure(it, style, maxLines = 1, softWrap = false).size.width <= constraints.maxWidth }
        Text(lines.joinToString("\n"), style = style, color = color)
    }
}

/** [parts] on as few lines as they [fit], broken between parts, so no line starts or ends with a dot. */
internal fun filled(parts: List<String>, fit: (String) -> Boolean): List<String> = parts.fold(emptyList()) { lines, part ->
    val longer = lines.lastOrNull()?.let { it + SEPARATOR + part }
    if (longer != null && fit(longer)) lines.dropLast(1) + longer else lines + part
}

/** After the arrival, the fullest first: the walking gives way before the changes, and both before anything is cut. */
internal fun headerFacts(duration: String, changes: String?, walking: String?, fare: String?): List<List<String>> =
    listOf(listOfNotNull(duration, changes, walking, fare), listOfNotNull(duration, changes, fare), listOfNotNull(duration, fare)).distinct()

/** How many changes, and the minutes on foot in all; none for a walk all the way, which its own length says. */
internal fun headerCounts(journey: Journey): Pair<Int, Int> =
    journey.changes to if (journey.isWalkOnly || journey.walkingTime < 60) 0 else Strip.roundAway(journey.walkingTime / 60)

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
