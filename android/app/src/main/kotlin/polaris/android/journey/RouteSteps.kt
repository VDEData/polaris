package polaris.android.journey

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import polaris.android.R
import polaris.android.results.OpenIn
import polaris.android.ui.Clock
import polaris.android.ui.Dimens
import polaris.android.ui.FractalStar
import polaris.android.ui.LinePill
import polaris.android.ui.Symbol
import polaris.android.ui.lineColor
import polaris.android.ui.polaris
import polaris.android.ui.spokenList
import polaris.android.ui.surface
import polaris.engine.BusSnapshot
import polaris.engine.Departure
import polaris.engine.DepartureBoard
import polaris.engine.Journey
import polaris.engine.JourneyQuery
import polaris.engine.Leg
import polaris.engine.Loadable
import polaris.engine.NetworkStatus
import polaris.engine.RideStatus
import polaris.engine.ServiceAlert
import polaris.engine.ServiceNotice
import polaris.engine.StopName
import polaris.engine.otherStop
import java.time.Instant

// One line down the page: place, walk, stop, ride, stop, walk, place. The rail is the line's own
// colour along a ride and dots along a walk; every name and time stands in the one column beside it.

/** From the page's edge to the middle of the rail, and to the words beside it. */
private val RAIL = Dimens.page + 11.dp
private val WORDS = Dimens.page + 36.dp
/** Above a step's first line. */
private val ABOVE = 8.dp

/** What the steps can do. */
internal class RouteActions(
    /** Shows this part on the map. */
    val show: (Leg) -> Unit,
    val pick: (Departure, Leg) -> Unit,
    /** Every departure of a ride. */
    val all: (Leg) -> Unit,
    /** Picks a bus out on the map, by its registration. */
    val showBus: (String) -> Unit,
)

/** A step behind you: further back than the ones to come, and still dark enough to read. */
internal const val DONE_ALPHA = 0.6f

/** The route's steps and where it ends, with what [timed], the route as its times are now, adds up to. [boards] says how loading each ride's departures is going. */
internal fun LazyListScope.routeSteps(steps: List<RouteStep>, timed: Journey, query: JourneyQuery, boards: Map<String, Loadable<DepartureBoard>>, now: Instant, actions: RouteActions) {
    steps.forEach { step ->
        item(key = "step-${step.leg.id}", contentType = if (step.leg.mode.isTransit) "ride" else "walk") {
            Column(Modifier.fillMaxWidth().alpha(if (step.isDone) DONE_ALPHA else 1f).rail(step.previous, step.leg)) {
                if (step.leg.mode.isTransit) Ride(step, boards[step.leg.id], now, actions) else Walk(step, actions)
            }
        }
    }
    item(key = "end") { RouteEnd(query.destination.name, steps.lastOrNull(), timed) }
}

// The rail

/**
 * A step's length of the line, behind its words: the end of the step before running into the stop,
 * the stop, and the step's own colour running down to the next.
 */
@Composable
private fun Modifier.rail(above: Leg?, below: Leg?): Modifier {
    val c = polaris
    val night = c.isNight
    val line = MaterialTheme.typography.titleMedium.lineHeight
    val walk = c.ink.copy(alpha = 0.4f)
    val ring = listOfNotNull(below, above).firstOrNull { it.mode.isTransit }?.let { lineColor(it.lineColor, night) } ?: c.inkSoft
    return drawBehind {
        val x = if (layoutDirection == LayoutDirection.Rtl) size.width - RAIL.toPx() else RAIL.toPx()
        val middle = ABOVE.toPx() + line.toPx() / 2
        fun piece(leg: Leg?, from: Float, to: Float) {
            if (leg == null) return
            if (leg.mode.isTransit) drawLine(lineColor(leg.lineColor, night), Offset(x, from), Offset(x, to), 5.dp.toPx())
            else drawLine(walk, Offset(x, from), Offset(x, to), 3.dp.toPx(), StrokeCap.Round, PathEffect.dashPathEffect(floatArrayOf(0.5f, 6.5.dp.toPx())))
        }
        piece(above, 0f, middle)
        piece(below, middle, size.height)
        when {
            // The destination is the star, drawn with its words.
            below == null -> drawCircle(c.paper, 11.dp.toPx(), Offset(x, middle))
            above == null && !below.mode.isTransit -> {
                drawCircle(Color.White, 9.dp.toPx(), Offset(x, middle))
                drawCircle(c.here, 6.dp.toPx(), Offset(x, middle))
                if (!night) drawCircle(c.ink.copy(alpha = 0.2f), 9.dp.toPx(), Offset(x, middle), style = Stroke(1.dp.toPx()))
            }
            else -> {
                drawCircle(c.paper, 8.5.dp.toPx(), Offset(x, middle))
                drawCircle(ring, 6.5.dp.toPx(), Offset(x, middle), style = Stroke(4.dp.toPx()))
            }
        }
    }
}

/** Room for the rail, then the words. */
private fun Modifier.words() = padding(start = WORDS, end = Dimens.page)

/** A place and its time, in the one column: stacked at large text. */
@Composable
private fun PlaceAndTime(place: String, time: Instant, isLate: Boolean, modifier: Modifier = Modifier) {
    val c = polaris
    val name: @Composable (Modifier) -> Unit = { m -> Text(place, m, style = MaterialTheme.typography.titleMedium, color = c.ink) }
    val clock: @Composable (Modifier) -> Unit = { m -> Text(Clock.of(time), m, style = MaterialTheme.typography.titleMedium.tabular, color = if (isLate) c.warning else c.ink, maxLines = 1, softWrap = false) }
    if (LocalDensity.current.fontScale >= STACKED) Column(modifier) { name(Modifier); clock(Modifier) }
    else Row(modifier, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        name(Modifier.weight(1f).alignByBaseline())
        clock(Modifier.alignByBaseline())
    }
}

/** A row that opens in place: what it says, and a chevron that turns, at the far side of a row that [fills] its group. */
@Composable
private fun Disclosure(text: String, open: Boolean, hint: String, style: androidx.compose.ui.text.TextStyle, modifier: Modifier, fills: Boolean = false, toggle: () -> Unit) {
    val c = polaris
    val turned by animateFloatAsState(if (open) 180f else 0f, label = "chevron")
    Row(
        Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = hint, onClick = toggle).heightIn(min = Dimens.control).then(modifier).padding(vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(text, Modifier.weight(1f, fill = fills), style = style, color = if (fills) c.ink else c.inkSoft)
        Symbol(R.drawable.sym_keyboard_arrow_down, null, Modifier.size(if (fills) 20.dp else 18.dp).graphicsLayer { rotationZ = turned }, tint = c.inkSoft)
    }
}

// Walks

@Composable
private fun Walk(step: RouteStep, actions: RouteActions) {
    val c = polaris
    val leg = step.leg
    step.place?.let { place ->
        PlaceAndTime(
            place.ifEmpty { stringResource(R.string.journey_start) }, step.departure, isLate = false,
            Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = stringResource(R.string.journey_show_on_map)) { actions.show(leg) }
                .heightIn(min = Dimens.control).words().padding(top = ABOVE, bottom = 4.dp),
        )
    }
    val walk = step.walk ?: RouteStep.walkLeft(leg)
    val duration = durationText(walk.seconds)
    val distance = walk.metres?.let { distanceText(it) }
    val text = when {
        walk.isThere -> stringResource(if (walk.toStop) R.string.journey_at_stop else R.string.journey_at_station)
        distance == null -> stringResource(if (step.isChange) R.string.journey_change else R.string.journey_walk, duration)
        else -> stringResource(if (step.isChange) R.string.journey_change_distance else R.string.journey_walk_distance, duration, distance)
    }
    val start = leg.start
    val end = leg.end
    val context = LocalContext.current
    // Polaris has no walking router here, so the walk's turns are the maps app's to give.
    val directions = if (start == null || end == null || leg.duration < 60 || walk.isThere) null
    else "https://www.google.com/maps/dir/?api=1&travelmode=walking&origin=${start.pair}&destination=${end.pair}"
    val hint = stringResource(R.string.journey_directions_label)
    Row(
        Modifier.fillMaxWidth()
            .then(if (directions != null) Modifier.clickable(role = Role.Button, onClickLabel = hint) { launch(context, directions) } else Modifier)
            // Its words sit up by the place they start from; the room to tap them is below.
            .heightIn(min = Dimens.control).words().padding(top = 2.dp, bottom = 4.dp),
        verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        // Each sits by the first line, however large the text is.
        val style = MaterialTheme.typography.bodyMedium
        val line = with(LocalDensity.current) { style.lineHeight.toDp() }
        Symbol(R.drawable.sym_directions_walk, null, Modifier.padding(top = ((line - 18.dp) / 2).coerceAtLeast(0.dp)).size(18.dp), tint = c.inkSoft)
        Text(text, Modifier.weight(1f, fill = false), style = style, color = c.inkSoft)
        if (directions != null) Symbol(R.drawable.sym_open_in_new, null, Modifier.padding(top = ((line - 16.dp) / 2).coerceAtLeast(0.dp)).size(16.dp), tint = c.inkSoft)
    }
}

// Rides

@Composable
private fun Ride(step: RouteStep, loading: Loadable<DepartureBoard>?, now: Instant, actions: RouteActions) {
    val leg = step.leg
    Column(
        Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = stringResource(R.string.journey_show_on_map)) { actions.show(leg) }
            .words().padding(top = ABOVE, bottom = 8.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        val place = step.place
        if (place != null) {
            PlaceAndTime(place.ifEmpty { stringResource(R.string.journey_start) }, step.departure, step.isLate, Modifier.fillMaxWidth())
            Service(step, Modifier.fillMaxWidth())
        } else {
            // The change before it has named the station: its line stands at the stop itself.
            val clock: @Composable () -> Unit = {
                Text(Clock.of(step.departure), style = MaterialTheme.typography.titleMedium.tabular, color = if (step.isLate) polaris.warning else polaris.ink, maxLines = 1, softWrap = false)
            }
            if (LocalDensity.current.fontScale >= STACKED) {
                Service(step, Modifier.fillMaxWidth())
                clock()
            } else Row(verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Service(step, Modifier.weight(1f))
                clock()
            }
        }
    }
    step.notices.forEach { n -> AlertLine(ServiceAlert(n.title, n.detail.ifEmpty { null }), Modifier.words(), minor = n.severity == ServiceNotice.Severity.minor) }
    if (!step.isDone && !step.isAboard) Times(step, loading, now, actions)
    Stops(step)
}

/** Where to stand: the platform, or the stop's letter, and how far that is from the ride's own when it's another. "Stop E" is never broken. */
@Composable
private fun Standing(step: RouteStep) {
    val leg = step.leg
    val flag = step.platform?.let { flagText(leg.mode, it) }
    val service = step.service
    val further = service?.otherStop(leg)
    val text = if (service == null || further == null) flag else {
        val name = StopName.short(service.stopName)
        val other = flag ?: if (NetworkStatus.stationKey(name) == NetworkStatus.stationKey(leg.fromName)) stringResource(R.string.journey_another_stop) else name
        stringResource(if (step.isNearer) R.string.journey_stop_nearer else R.string.journey_stop_further, other, distanceText(further))
    }
    text?.let { Text(it, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium, color = polaris.ink, softWrap = further != null) }
}

/**
 * Where to stand, read first straight after the stop's name; then the lines you can take, the one
 * you're going for filled and first, and where it's heading. On one line where they fit; where they
 * don't, the lines drop to their own, whole, and so does where it's heading.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Service(step: RouteStep, modifier: Modifier) {
    val leg = step.leg
    val lines = step.lines
    val spoken = spokenList(lines.map { it.first }, stringResource(R.string.list_or), stringResource(R.string.list_separator))
    FlowRow(modifier, horizontalArrangement = Arrangement.spacedBy(7.dp), verticalArrangement = Arrangement.spacedBy(4.dp), itemVerticalAlignment = Alignment.CenterVertically) {
        if (!step.isDone) Standing(step)
        FlowRow(
            Modifier.then(if (lines.isEmpty()) Modifier else Modifier.clearAndSetSemantics { contentDescription = spoken }),
            horizontalArrangement = Arrangement.spacedBy(4.dp), verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            if (lines.isEmpty()) LinePill(leg)
            lines.forEachIndexed { index, (line, color) -> LinePill(leg.mode, line, color, showsMode = index == 0, outlined = index > 0) }
        }
        step.headsign?.let {
            Text(if (it.startsWith("via", ignoreCase = true)) it else stringResource(R.string.journey_to, it), style = MaterialTheme.typography.bodyMedium, color = polaris.inkSoft)
        }
    }
}

/** Earlier and later ones, one line about yours, and what the stop's own feed warns of. */
@Composable
private fun Times(step: RouteStep, loading: Loadable<DepartureBoard>?, now: Instant, actions: RouteActions) {
    val c = polaris
    val leg = step.leg
    val board = step.board
    when {
        board != null && board.departures.isNotEmpty() ->
            DeparturePicker(board, leg, step.reach, now, step.differences, onPick = { actions.pick(it, leg) }, onAll = { actions.all(leg) }, Modifier.words(), step.isShared)
        loading is Loadable.Failed -> Text(reasonText(loading.reason), Modifier.words(), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
        loading is Loadable.Loaded -> Text(stringResource(R.string.strip_none), Modifier.words(), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
        else -> PickerPlaceholder(Modifier.words(), step.isShared)
    }
    step.status?.let { status ->
        val vehicle = step.service?.let { BusSnapshot.vehicle(it.id) }?.takeIf { status is RideStatus.Coming }
        StatusLine(status, Modifier.words(), show = vehicle?.let { { actions.showBus(it) } })
    }
    board?.alert(step.notices, step.service?.line ?: leg.line)?.let { AlertLine(it, Modifier.words()) }
}

/** Where your bus is, whether your train is on time, or why it isn't the one you chose. A bus on the road is shown on the map by a tap ([show]). */
@Composable
internal fun StatusLine(status: RideStatus, modifier: Modifier = Modifier, show: (() -> Unit)? = null) {
    val c = polaris
    val tone = status.tone
    val isWarning = tone == StatusTone.warning || (status as? RideStatus.Coming)?.short != null
    Row(
        Modifier.fillMaxWidth()
            .then(if (show != null) Modifier.clickable(role = Role.Button, onClickLabel = stringResource(R.string.bus_stop_focus_bus), onClick = show).heightIn(min = Dimens.control) else Modifier.heightIn(min = 32.dp))
            .then(modifier).padding(vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        if (tone == StatusTone.live || tone == StatusTone.good) LiveDot()
        Text(
            statusText(status), Modifier.weight(1f, fill = false), style = MaterialTheme.typography.bodyMedium,
            fontWeight = if (isWarning || tone == StatusTone.good) FontWeight.Medium else FontWeight.Normal,
            color = if (isWarning) c.warning else if (tone == StatusTone.good) c.live else if (tone == StatusTone.live) c.ink else c.inkSoft,
        )
        if (show != null) Symbol(R.drawable.sym_map, null, Modifier.size(18.dp), tint = c.inkSoft)
    }
}

/** How far it is, opening to the stops passed: each a small stop on the line beside it. */
@Composable
private fun Stops(step: RouteStep) {
    val c = polaris
    val leg = step.leg
    val time = durationText((step.arrival.toEpochMilli() - step.departure.toEpochMilli()) / 1000.0)
    val text = leg.stopCount?.let { stringResource(R.string.journey_stops_duration, pluralStringResource(R.plurals.journey_stops, it, it), time) } ?: time
    val style = MaterialTheme.typography.bodyMedium
    if (leg.intermediateStops.isEmpty()) {
        Text(text, Modifier.words().padding(top = 6.dp, bottom = 12.dp), style = style, color = c.inkSoft)
        return
    }
    var open by rememberSaveable(leg.id) { mutableStateOf(false) }
    Disclosure(text, open, stringResource(if (open) R.string.journey_hide_stops else R.string.journey_show_stops), style, Modifier.words()) { open = !open }
    val color = lineColor(leg.lineColor, c.isNight)
    AnimatedVisibility(open) {
        Column(Modifier.fillMaxWidth().padding(bottom = 8.dp)) {
            leg.intermediateStops.forEach { stop ->
                Text(
                    StopName.short(stop),
                    Modifier.fillMaxWidth().drawBehind {
                        val at = Offset(if (layoutDirection == LayoutDirection.Rtl) size.width - RAIL.toPx() else RAIL.toPx(), 4.dp.toPx() + style.lineHeight.toPx() / 2)
                        drawCircle(c.paper, 4.5.dp.toPx(), at)
                        drawCircle(color, 3.5.dp.toPx(), at, style = Stroke(2.dp.toPx()))
                    }.words().padding(vertical = 4.dp),
                    style = style, color = c.inkSoft,
                )
            }
        }
    }
}

// The end

/** Where the line ends: the destination and when you're there, then what it all adds up to. */
@Composable
private fun RouteEnd(name: String, last: RouteStep?, journey: Journey) {
    val c = polaris
    val arrival = last?.arrival ?: journey.arrival
    val spoken = stringResource(R.string.journey_end_spoken, name, Clock.of(arrival), totalsText(journey))
    Box(Modifier.fillMaxWidth().rail(last?.leg, null).clearAndSetSemantics { contentDescription = spoken }) {
        val line = with(LocalDensity.current) { MaterialTheme.typography.titleMedium.lineHeight.toDp() }
        FractalStar(24.dp, Modifier.offset(x = RAIL - 12.dp, y = ABOVE + line / 2 - 12.dp), color = c.goldInk)
        Column(Modifier.fillMaxWidth().words().padding(top = ABOVE, bottom = 20.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            PlaceAndTime(name, arrival, isLate = false, Modifier.fillMaxWidth())
            Text(totalsText(journey), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
        }
    }
}

/** Under the route: the same trip in another app, and who found it. */
@Composable
internal fun RouteFoot(journey: Journey, query: JourneyQuery, modifier: Modifier = Modifier) {
    val c = polaris
    val context = LocalContext.current
    var menu by rememberSaveable { mutableStateOf(false) }
    Column(modifier.fillMaxWidth().padding(horizontal = Dimens.page).surface(c)) {
        Box {
            Row(
                Modifier.fillMaxWidth().clickable(role = Role.DropdownList) { menu = true }.heightIn(min = 52.dp).padding(horizontal = 16.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(stringResource(R.string.journey_open_elsewhere), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge, color = c.ink)
                Symbol(R.drawable.sym_open_in_new, null, Modifier.size(20.dp), tint = c.tint)
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                OpenIn.entries.forEach { app ->
                    DropdownMenuItem(text = { Text(app.label) }, onClick = { menu = false; launch(context, app.url(query)) })
                }
            }
        }
        HorizontalDivider(Modifier.padding(start = 16.dp), color = c.hairline)
        var open by rememberSaveable { mutableStateOf(false) }
        val names = spokenList(journey.providers.map { it.displayName }, stringResource(R.string.list_and), stringResource(R.string.list_separator))
        Disclosure(
            stringResource(R.string.journey_found_by, names), open, stringResource(if (open) R.string.journey_hide_sources else R.string.journey_show_sources),
            MaterialTheme.typography.bodyMedium, Modifier.padding(horizontal = 16.dp), fills = true,
        ) { open = !open }
        AnimatedVisibility(open) {
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                journey.providers.forEach { provider ->
                    Column(Modifier.semantics(mergeDescendants = true) {}) {
                        Text(provider.displayName, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium, color = c.ink)
                        Text(journey.sources.filter { it.provider == provider }.joinToString(", ") { it.variant }, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
                    }
                }
            }
        }
    }
}
