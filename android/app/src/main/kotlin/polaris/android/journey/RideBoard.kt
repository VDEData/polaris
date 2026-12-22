package polaris.android.journey

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.launch
import polaris.android.R
import polaris.android.app.AppGraph
import polaris.android.ui.Clock
import polaris.android.ui.Dimens
import polaris.android.ui.LinePill
import polaris.android.ui.SEPARATOR
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.android.ui.shortLineName
import polaris.android.ui.spokenList
import polaris.android.ui.surface
import polaris.engine.Departure
import polaris.engine.DepartureBoard
import polaris.engine.DepartureChoices
import polaris.engine.DepartureList
import polaris.engine.Journey
import polaris.engine.JourneyQuery
import polaris.engine.Leg
import polaris.engine.LegMode
import polaris.engine.LiveTrip
import polaris.engine.Loadable
import polaris.engine.PlannedTrip
import polaris.engine.StopName
import polaris.engine.isTooSoon
import polaris.engine.isTracked
import polaris.engine.needsRun
import java.time.Instant

/** Every departure of a ride as its list shows them: worked out here, laid out below. */
internal data class RideDepartures(val board: DepartureBoard?, val list: DepartureList, val rows: List<Row>) {
    data class Row(
        val departure: Departure,
        val state: ChoiceState,
        /** When the whole route gets there on it; null where that isn't known. */
        val arrives: Instant?,
        /** When it reaches where this ride gets off, only where the route's own arrival isn't worked out. */
        val stopOff: Instant?,
        /** The same for one whose arrival can't be told while the others' can: said with the stop's name, so it isn't read as theirs. */
        val named: Instant?,
        /** What it does to when you get there, in minutes; null for yours, and where it isn't known. */
        val change: Int?,
        /** Walking, you'd be there after it; at a run you'd have it. */
        val needsRun: Boolean = false,
    ) {
        /** Never one that's off or has gone: it isn't a choice any more. */
        val isYours: Boolean get() = state == ChoiceState.yours
        val isGone: Boolean get() = state == ChoiceState.gone
        val isTooSoon: Boolean get() = state == ChoiceState.tooSoon
        /** It can be taken: not gone, cancelled or on a line with no service. */
        val isOpen: Boolean get() = state.canBeTaken
        /** Gone, or before you can be there however you go: further back than the ones to take. */
        val isOut: Boolean get() = isGone || isTooSoon
        /** Its time is a live one and still matters: the dot beside it, which the list's last line explains. */
        val isLive: Boolean get() = departure.isRealtime && !isOut && state != ChoiceState.off
    }

    companion object {
        /**
         * @param ready when you can be at the stop at the soonest.
         * @param differences what each would do to when the whole route gets there, in minutes.
         * @param arrival when it gets there now; null where it isn't worked out.
         * @param isLastRide no ride comes after it, so sooner at the stop off is sooner there.
         * @param run how many seconds sooner than [ready] a run would have you there.
         */
        fun of(
            board: DepartureBoard?, ride: Leg, ready: Instant?, differences: Map<String, Int>, arrival: Instant?, now: Instant, isLastRide: Boolean = true, run: Double = 0.0,
        ): RideDepartures {
            val list = DepartureList.of(board, now)
            return RideDepartures(board, list, list.departures.map { departure ->
                val state = choiceState(departure, isYours = departure.id == board?.plannedId, isTooSoon = ready != null && departure.isTooSoon(ride, ready, run), now)
                val isYours = state == ChoiceState.yours
                val difference = differences[departure.id]
                val arrives = arrival?.let { if (isYours) it else difference?.let { minutes -> it.plusSeconds(minutes * 60L) } }
                Row(
                    departure, state, arrives,
                    stopOff = if (arrival == null) departure.arrivalThere else null,
                    named = if (arrival != null && arrives == null && state == ChoiceState.open) departure.arrivalThere else null,
                    // Of the whole route, as the arrival beside it is; at the stop off where that's all there is.
                    change = if (isYours) null else difference ?: if (arrival == null && isLastRide) board?.arrivalMinutes(departure) else null,
                    needsRun = state == ChoiceState.open && ready != null && departure.needsRun(ride, ready, now),
                )
            })
        }

        /** As the route's page has it, before Go. */
        fun of(plan: PlannedTrip, ride: Leg, now: Instant): RideDepartures {
            val differences = plan.differences[ride.id].orEmpty()
            return of(plan.board(ride), ride, plan.ready[ride.id], differences, plan.journey.arrival.takeUnless { plan.needsAnother || differences.isEmpty() }, now, plan.journey.isLastRide(ride), plan.runs[ride.id] ?: 0.0)
        }

        /** During Go. */
        fun of(trip: LiveTrip, ride: Leg, now: Instant): RideDepartures {
            val differences = trip.differences(ride)
            return of(trip.board(ride)?.asOf(now), ride, trip.ready(ride), differences, trip.timeline.arrival.takeIf { differences.isNotEmpty() }, now, trip.journey.isLastRide(ride), trip.run(ride))
        }

        private fun Journey.isLastRide(ride: Leg): Boolean = transitLegs.lastOrNull()?.id == ride.id
    }
}

/**
 * Every departure for one ride: everything that also stops where the journey gets off, earlier and
 * later, yours marked and scrolled to. A tap takes one ([onTaken]: back to the route, where the
 * times have moved to suit). A page on a phone, a card on the map half wide open ([close]).
 * Refresh is a button: pulling down inside the sheet moves the sheet.
 */
@Composable
internal fun RideBoard(
    graph: AppGraph, journey: Journey, query: JourneyQuery, leg: Leg,
    loading: Loadable<DepartureBoard>?, refreshing: Boolean, refresh: () -> Unit,
    onTaken: () -> Unit, modifier: Modifier = Modifier, back: (() -> Unit)? = null, close: (() -> Unit)? = null,
) {
    val c = polaris
    val now = clockTicking(graph.clock)
    val tripVersion by graph.trips.version.collectAsStateWithLifecycle()
    val trip = tripVersion.let { graph.trips.following(journey.id) }
    val plan = rememberPlan(graph, journey, query, now, enabled = trip == null)
    val shown = trip?.let { RideDepartures.of(it, leg, now) } ?: plan?.let { RideDepartures.of(it, leg, now) } ?: RideDepartures(null, DepartureList(emptyList()), emptyList())
    val scope = rememberCoroutineScope()
    val again: () -> Unit = {
        refresh()
        if (trip == null) scope.launch { graph.planner.rides.refresh(graph.planner.watches(journey, graph.clock()), graph.settings.tflKey, graph.clock()) }
    }
    val take: (RideDepartures.Row) -> Unit = { row ->
        if (!row.isYours) {
            if (trip != null) trip.pick(row.departure, leg) else graph.planner.take(row.departure, leg, journey, query.time)
        }
        onTaken()
    }
    val list = rememberLazyListState()
    // Scrolled to yours once, when the departures first come in, with one or two above it.
    var scrolled by rememberSaveable(leg.id) { mutableStateOf(false) }
    val alerts = shown.board?.alerts.orEmpty()
    LaunchedEffect(shown.rows.isEmpty()) {
        val yours = shown.rows.indexOfFirst { it.isYours }
        if (scrolled || yours < 0) return@LaunchedEffect
        scrolled = true
        if (yours > 2) list.scrollToItem(alerts.size + yours - 2)
    }
    Column(modifier) {
        BoardBar(shown, leg, refreshing, again, back, close)
        // A line once there's something above it: the rows pass under the title, not behind it.
        HorizontalDivider(color = if (list.canScrollBackward) c.hairline else androidx.compose.ui.graphics.Color.Transparent)
        LazyColumn(
            Modifier.fillMaxWidth().weight(1f, fill = close == null), state = list,
            contentPadding = PaddingValues(start = Dimens.page, end = Dimens.page, top = 4.dp, bottom = 16.dp),
        ) {
            if (shown.rows.isEmpty()) item(key = "none") {
                val none = when (loading) {
                    is Loadable.Failed -> reasonText(loading.reason)
                    is Loadable.Loaded -> stringResource(R.string.board_nothing, StopName.short(leg.toName), Clock.of(leg.departure))
                    else -> null
                }
                if (none != null) Text(none, Modifier.fillMaxWidth().surface(c).padding(14.dp), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
                else Box(Modifier.fillMaxWidth().heightIn(min = 120.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(Modifier.size(28.dp)) }
                return@item
            }
            alerts.forEachIndexed { i, alert -> item(key = "alert-$i") { AlertLine(alert, Modifier.padding(horizontal = 4.dp)) } }
            itemsIndexed(shown.rows, key = { _, row -> row.departure.id }) { index, row ->
                // One surface around the rows, drawn row by row so the list stays lazy.
                val top = if (index == 0) 18.dp else 0.dp
                val bottom = if (index == shown.rows.lastIndex) 18.dp else 0.dp
                val shape = RoundedCornerShape(topStart = top, topEnd = top, bottomStart = bottom, bottomEnd = bottom)
                Column(Modifier.fillMaxWidth().clip(shape).background(c.surface)) {
                    if (index > 0) HorizontalDivider(Modifier.padding(start = 12.dp), color = c.hairline)
                    BoardRow(row, shown.list.shared, leg, now) { take(row) }
                }
            }
            item(key = "source") {
                Text(
                    stringResource(
                        when {
                            shown.rows.any { it.departure.isTracked } -> R.string.board_source_buses
                            shown.rows.any { it.isLive } -> R.string.board_source
                            else -> R.string.board_source_timetable
                        },
                    ), Modifier.padding(horizontal = 4.dp, vertical = 12.dp),
                    style = MaterialTheme.typography.bodySmall, color = c.inkSoft,
                )
            }
        }
    }
}

/** The stop by name, what stops there for this ride, Refresh, and Close on the docked card. */
@Composable
private fun BoardBar(shown: RideDepartures, leg: Leg, refreshing: Boolean, refresh: () -> Unit, back: (() -> Unit)?, close: (() -> Unit)?) {
    val c = polaris
    val shared = shown.list.shared
    val heading = shared.headsign?.let {
        val lines = spokenList(shared.lines.map(::shortLineName), stringResource(R.string.list_or), stringResource(R.string.list_separator))
        stringResource(R.string.board_heading, lines, StopName.short(it))
    } ?: stringResource(R.string.board_calling, StopName.short(leg.toName))
    val large = LocalDensity.current.fontScale >= STACKED
    Row(
        Modifier.fillMaxWidth().padding(start = if (back != null) 4.dp else 20.dp, end = 4.dp, top = if (close != null) 8.dp else 0.dp, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (back != null) IconButton(onClick = back) { Symbol(R.drawable.sym_arrow_back, stringResource(R.string.common_back)) }
        Column(Modifier.weight(1f)) {
            Text(
                StopName.short(shown.board?.stopName?.ifEmpty { null } ?: leg.fromName), Modifier.semantics { heading() },
                style = MaterialTheme.typography.titleMedium, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis,
            )
            Text(heading, style = MaterialTheme.typography.bodySmall, color = c.inkSoft, maxLines = if (large) 3 else 2, overflow = TextOverflow.Ellipsis)
        }
        if (refreshing) Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp) }
        else IconButton(onClick = refresh) { Symbol(R.drawable.sym_refresh, stringResource(R.string.board_refresh), tint = c.inkSoft) }
        if (close != null) IconButton(onClick = close) { Symbol(R.drawable.sym_close, stringResource(R.string.board_close), tint = c.inkSoft) }
    }
}

/** One departure: when it goes, what it is, when you'd be there, and how long until it does. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun BoardRow(row: RideDepartures.Row, shared: DepartureList.Shared, leg: Leg, now: Instant, onTake: () -> Unit) {
    val c = polaris
    val departure = row.departure
    val stacked = LocalDensity.current.fontScale >= STACKED
    val takes = stringResource(R.string.picker_take)
    val arrival = when {
        row.arrives != null -> stringResource(R.string.journey_arrive, Clock.of(row.arrives))
        row.stopOff != null -> stringResource(R.string.board_arrives, Clock.of(row.stopOff))
        row.named != null -> stringResource(R.string.board_there, StopName.short(leg.toName), Clock.of(row.named))
        else -> null
    }
    val platform = departure.platform?.takeUnless { shared.isOnePlatform }
        ?.let { stringResource(if (departure.mode == LegMode.bus || departure.mode == LegMode.coach) R.string.board_stop else R.string.board_platform, it) }
    val detail = listOfNotNull(arrival, platform).joinToString(SEPARATOR)
    val headsign: @Composable (Modifier) -> Unit = { m ->
        Text(departure.headsign.ifEmpty { null }?.let(StopName::short) ?: departure.line, m, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium, color = if (row.isOut) c.inkFaint else c.ink)
    }
    val quiet = if (row.isOut) c.inkFaint else c.inkSoft
    val words: @Composable (Modifier) -> Unit = { m ->
        Column(m, verticalArrangement = Arrangement.spacedBy(3.dp)) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(3.dp), itemVerticalAlignment = Alignment.CenterVertically) {
                if (shared.headsign == null) {
                    LinePill(departure.mode, departure.line, departure.lineColor)
                    headsign(Modifier)
                } else {
                    if (!shared.isOneLine) Box {
                        // As wide as the widest, so what's after them lines up.
                        shared.lines.forEach { LinePill(departure.mode, it, null, Modifier.alpha(0f).clearAndSetSemantics {}) }
                        LinePill(departure.mode, departure.line, departure.lineColor)
                    }
                    if (detail.isNotEmpty()) Text(detail, style = MaterialTheme.typography.bodyMedium.tabular, color = quiet)
                }
            }
            if (shared.headsign == null && detail.isNotEmpty()) Text(detail, style = MaterialTheme.typography.bodySmall.tabular, color = quiet)
        }
    }
    val base = Modifier.fillMaxWidth()
        .background(if (row.isYours) c.chosenRow else androidx.compose.ui.graphics.Color.Transparent)
        .clickable(enabled = row.isOpen, role = Role.Button, onClickLabel = if (row.isYours) null else takes, onClick = onTake)
        .semantics(mergeDescendants = true) { selected = row.isYours }
        .heightIn(min = if (shared.headsign == null) 60.dp else 52.dp)
        .padding(horizontal = 12.dp, vertical = 8.dp)
    if (stacked) Column(base, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            Leaves(row)
            Wait(row, now, Alignment.Start)
        }
        // A row with nothing to add to its time has no line for it.
        if (shared.headsign == null || !shared.isOneLine || detail.isNotEmpty()) words(Modifier.fillMaxWidth())
    } else Row(base, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Box(Modifier.widthIn(min = 48.dp)) { Leaves(row) }
        words(Modifier.weight(1f))
        Wait(row, now, Alignment.End)
    }
}

/** When it goes, with the timetable's own time struck through under it when it's late. */
@Composable
private fun Leaves(row: RideDepartures.Row) {
    val c = polaris
    val departure = row.departure
    Column {
        Text(
            Clock.of(departure.expected), style = MaterialTheme.typography.bodyLarge.tabular, fontWeight = if (row.isOut) FontWeight.Normal else FontWeight.SemiBold,
            textDecoration = if (row.state == ChoiceState.off) TextDecoration.LineThrough else null,
            color = c.time(row.state, departure.isLate), maxLines = 1, softWrap = false,
        )
        // A bus TfL is following has only the time it's coming, so nothing it's late against.
        if (departure.isLate && !departure.isTracked) {
            val scheduled = Clock.of(departure.scheduled)
            val said = stringResource(R.string.board_was, scheduled)
            Text(scheduled, Modifier.semantics { contentDescription = said }, style = MaterialTheme.typography.bodySmall.tabular, textDecoration = TextDecoration.LineThrough, color = if (row.isOut) c.inkFaint else c.inkSoft, maxLines = 1, softWrap = false)
        }
    }
}

/** How long until it goes, and "Yours" or what it does to when you get there. */
@Composable
private fun Wait(row: RideDepartures.Row, now: Instant, side: Alignment.Horizontal) {
    val c = polaris
    val departure = row.departure
    val isOff = row.state == ChoiceState.off
    Column(horizontalAlignment = side) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            if (row.isLive) LiveDot()
            Text(
                waitText(departure, now), style = MaterialTheme.typography.bodyMedium.tabular,
                fontWeight = if (row.isYours) FontWeight.Bold else if (row.isOut) FontWeight.Normal else FontWeight.Medium,
                color = if (isOff) c.warning else if (row.isOut) c.inkFaint else c.ink,
            )
        }
        val change = row.change?.takeIf { row.state == ChoiceState.open }?.let(DepartureChoices::change)
        val means = when (row.state) {
            ChoiceState.yours -> stringResource(R.string.board_yours)
            ChoiceState.tooSoon -> stringResource(R.string.board_too_soon)
            else -> change?.let { captionText(it) }
        }
        val said = listOfNotNull(change?.let { spokenChange(it) }, if (row.needsRun) stringResource(R.string.picker_if_you_run) else null)
            .joinToString(", ").ifEmpty { null }
        val spoken = if (said != null) Modifier.semantics { contentDescription = said } else Modifier
        val style = MaterialTheme.typography.labelMedium.tabular.copy(fontWeight = if (row.isYours) FontWeight.SemiBold else FontWeight.Medium)
        if (row.needsRun) RunLabel(means ?: stringResource(R.string.board_run), style, spoken)
        else means?.let { Text(it, spoken, style = style, color = c.words(row.state)) }
    }
}
