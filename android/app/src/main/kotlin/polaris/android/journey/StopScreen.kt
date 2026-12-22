package polaris.android.journey

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import kotlinx.coroutines.delay
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import polaris.android.R
import polaris.android.app.AppGraph
import polaris.android.shell.BusStopPage
import polaris.android.shell.LocalWindowLayout
import polaris.android.shell.MapScene
import polaris.android.shell.SceneEffect
import polaris.android.shell.SheetPage
import polaris.android.ui.Clock
import polaris.android.ui.LinePill
import polaris.android.ui.SEPARATOR
import polaris.android.ui.AskAgain
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.android.ui.surface
import polaris.engine.BusStop
import polaris.engine.BusStopStore
import polaris.engine.BusStopWatch
import polaris.engine.Coordinate
import polaris.engine.Journey
import polaris.engine.JourneyMap
import polaris.engine.LegMode
import polaris.engine.BusReach
import polaris.engine.LiveBusStore
import polaris.engine.Loadable
import polaris.engine.RGB
import polaris.engine.TfLBusStops
import polaris.engine.TfLBuses
import polaris.engine.distance
import java.time.Instant

private val TFL_BUS_RED = RGB(0.863, 0.141, 0.122)

/**
 * Pressed bus stop screen (iOS's `StopSheet`): live approaching buses from TfL with route filter
 * chips, tap-to-focus bus banner, opposite/nearby stand switcher, and Transitous fallback outside
 * London. Adapts cleanly across phones, unfolded wide foldables, open-tall foldables, short
 * landscape windows, and large text.
 */
@Composable
fun StopScreen(
    key: BusStopPage,
    graph: AppGraph,
    onBack: () -> Unit,
    onSwitchStop: (BusStop, String?) -> Unit,
    onFocusCoordinate: (Coordinate) -> Unit,
    onRefreshNearby: () -> Unit = {},
    /** What's near the person is being asked for, and whether asking again would do anything yet. */
    nearbyAsking: Boolean = false,
    nearbyReady: Boolean = true,
) {
    val c = polaris
    val layout = LocalWindowLayout.current
    val stop = remember(key) { key.stop }

    if (stop == null) {
        SheetPage(key, bar = { PageBar(stringResource(R.string.bus_stops_show), onBack) }) {
            Column {
                PageBar(stringResource(R.string.bus_stops_show), onBack)
                Text(
                    stringResource(R.string.bus_stop_gone),
                    Modifier.padding(20.dp),
                    style = MaterialTheme.typography.bodyMedium,
                    color = c.inkSoft,
                )
            }
        }
        return
    }

    var selectedLine by rememberSaveable(stop.id) { mutableStateOf(key.initialLine) }
    val sheetState by graph.liveBuses.sheet.collectAsStateWithLifecycle()
    val stopVersion by graph.busStops.version.collectAsStateWithLifecycle()
    val nearbyVersion by graph.departures.version.collectAsStateWithLifecycle()

    val nearby = remember(nearbyVersion) { graph.departures.nearby }
    val fallbackNearby = remember(nearbyVersion) { nearby?.value.orEmpty() }
    val fallbackStops = remember(nearbyVersion) { graph.departures.nearbyBusStops }
    val alternatives = remember(stopVersion, nearbyVersion, stop) {
        graph.busStops.nearbyAlternatives(stop, fallbackNearby, fallbackStops.map { it.stop })
    }

    // Keep street zoom when opening a stop (compact ~500 m box avoids zooming out from street level).
    val content = remember(stop, selectedLine) {
        MapScene.Content(
            frame = JourneyMap.Bounds(
                south = stop.latitude - 0.0022,
                west = stop.longitude - 0.0035,
                north = stop.latitude + 0.0022,
                east = stop.longitude + 0.0035,
            ),
            busStopWatch = if (stop.isTfL) BusStopWatch(stop, lineFilter = selectedLine) else null,
            selectedStop = stop,
            allowsBusStopLayer = false,
            allowJourneyStopTap = false,
        )
    }
    SceneEffect(key, content)

    // Non-TfL stops don't run LiveBusStore, so tick locally every 15 s to keep countdowns live.
    val nonLondonTick by produceState(initialValue = graph.clock(), stop.id, stop.isTfL) {
        value = graph.clock()
        if (!stop.isTfL) {
            while (true) {
                delay(15_000L)
                value = graph.clock()
            }
        }
    }
    val now = if (stop.isTfL) remember(sheetState.countdownTick) { graph.clock() } else nonLondonTick
    val fallbackStopRecord = remember(fallbackStops, stop.id) { fallbackStops.firstOrNull { it.stop.id == stop.id } }
    val rawFallbackDeps = remember(fallbackStopRecord, fallbackNearby, stop.id) {
        fallbackStopRecord?.departures ?: fallbackNearby
            .filter { (it.mode == LegMode.bus || it.mode == LegMode.coach) && BusStop.nearbyStopID(it.stopName, it.stopCoordinate) == stop.id }
            .flatMap { it.departures }
    }
    val activeFallbackDeps = remember(rawFallbackDeps, now) {
        rawFallbackDeps.filter { it.expected > now.minusSeconds(30) }
            .sortedBy { it.expected }
            .take(12)
    }
    LaunchedEffect(stop.id, stop.isTfL, rawFallbackDeps.isNotEmpty(), activeFallbackDeps.isEmpty()) {
        if (!stop.isTfL && rawFallbackDeps.isNotEmpty() && activeFallbackDeps.isEmpty()) {
            onRefreshNearby()
        }
    }
    val usableArrivals = remember(sheetState, now, stop.id) {
        if (sheetState.stopID == stop.id) sheetState.usableArrivals(now) else emptyList()
    }
    val allLiveLineIDs = remember(sheetState, now, stop.id) {
        if (sheetState.stopID != stop.id) emptySet()
        else sheetState.stopArrivals
            .filter { (it.expected.epochSecond - now.epochSecond) >= -LiveBusStore.ARRIVAL_GRACE_SECONDS }
            .map { it.lineID }
            .toSet()
    }
    val availableLines = remember(sheetState, now, stop) {
        if (sheetState.stopID == stop.id) sheetState.availableLines(stop, now) else stop.lines
    }

    val selectedBus = sheetState.selectedBus?.takeIf { sheetState.stopID == stop.id }
    var lastAutoFocusedBusID by remember(stop.id) { mutableStateOf<String?>(null) }
    LaunchedEffect(selectedBus?.id) {
        val bus = selectedBus ?: run {
            lastAutoFocusedBusID = null
            return@LaunchedEffect
        }
        if (bus.id != lastAutoFocusedBusID) {
            lastAutoFocusedBusID = bus.id
            onFocusCoordinate(bus.coordinate)
        }
    }

    // Low-rest bar: stop name + soonest live bus subtitle; extra toolbar icons hidden so map leads.
    val nextSummary = usableArrivals.firstOrNull()?.let { first ->
        stringResource(R.string.bus_stop_bar_next, first.lineName, formatEta(first.expected, now))
    } ?: stop.subtitleDirectionText ?: stop.barTitle

    val compactHeader = layout.short || layout.foldBottomPx != null
    val largeText = LocalDensity.current.fontScale >= 1.5f

    SheetPage(
        key = key,
        bar = {
            Row(
                Modifier.fillMaxWidth().padding(start = 4.dp, end = 12.dp, bottom = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                IconButton(onClick = onBack) { Symbol(R.drawable.sym_arrow_back, stringResource(R.string.common_back), tint = c.ink) }
                Column(Modifier.weight(1f)) {
                    Text(
                        stop.name,
                        Modifier.semantics { heading() },
                        style = MaterialTheme.typography.titleMedium,
                        color = c.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        nextSummary,
                        style = MaterialTheme.typography.bodySmall,
                        color = c.inkSoft,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        },
    ) {
        val listState = rememberLazyListState()
        LazyColumn(
            Modifier.fillMaxSize(),
            state = listState,
            contentPadding = PaddingValues(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(if (compactHeader) 8.dp else 12.dp),
        ) {
            item(key = "header") {
                StopHeader(
                    stop = stop,
                    compact = compactHeader,
                    wide = layout.wide,
                    alternatives = alternatives,
                    selectedLine = selectedLine,
                    onBack = onBack,
                    onSwitchStop = { target ->
                        val normSelected = TfLBuses.lineID(selectedLine)
                        val preserved = if (normSelected != null && target.lines.any { TfLBuses.lineID(it) == normSelected }) {
                            selectedLine
                        } else null
                        onSwitchStop(target, preserved)
                    },
                )
            }

            if (stop.isTfL && availableLines.size > 1) {
                item(key = "chips") {
                    RouteFilterChips(
                        lines = availableLines,
                        selectedLine = selectedLine,
                        liveLineIDs = allLiveLineIDs,
                        onSelect = { line ->
                            selectedLine = line
                        },
                    )
                }
            }

            if (selectedBus != null) {
                item(key = "selected") {
                    SelectedBusBanner(
                        bus = selectedBus,
                        now = now,
                        largeText = largeText,
                        onClear = { graph.liveBuses.selectBus(null) },
                        modifier = Modifier.padding(horizontal = 16.dp),
                    )
                }
            }

            if (stop.isTfL) {
                val loading = sheetState.stopID != stop.id || (sheetState.isLoading && usableArrivals.isEmpty())
                val problem = sheetState.problem?.takeIf { sheetState.stopID == stop.id }

                when {
                    loading -> item(key = "loading") {
                        Row(
                            Modifier.fillMaxWidth().heightIn(min = 104.dp).padding(horizontal = 16.dp),
                            horizontalArrangement = Arrangement.Center,
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                            Spacer(Modifier.width(12.dp))
                            Text(
                                stringResource(R.string.bus_stop_finding),
                                style = MaterialTheme.typography.bodyMedium,
                                color = c.inkSoft,
                            )
                        }
                    }

                    usableArrivals.isEmpty() && problem == LiveBusStore.PROBLEM_UNREACHABLE -> item(key = "error") {
                        Column(Modifier.padding(horizontal = 16.dp).fillMaxWidth().surface(c)) {
                            AskAgain(
                                localizedProblem(problem), stringResource(R.string.nearby_try_again), asking = false, ready = true,
                                askingLabel = stringResource(R.string.bus_stop_finding), onAsk = graph.liveBuses::askAgain,
                            )
                        }
                    }

                    usableArrivals.isEmpty() && problem != null -> item(key = "error") {
                        StatusNote(
                            icon = if (problem == LiveBusStore.PROBLEM_RATE_LIMITED) R.drawable.sym_schedule else R.drawable.sym_wifi_off,
                            text = localizedProblem(problem),
                            modifier = Modifier.padding(horizontal = 16.dp),
                        )
                    }

                    usableArrivals.isEmpty() -> item(key = "empty") {
                        val msg = selectedLine?.let { stringResource(R.string.bus_stop_none_line, it) }
                            ?: stringResource(R.string.bus_stop_none)
                        StatusNote(
                            icon = R.drawable.sym_directions_bus,
                            text = msg,
                            modifier = Modifier.padding(horizontal = 16.dp),
                        )
                    }

                    else -> {
                        if (problem != null) {
                            item(key = "inline-problem") {
                                StatusNote(
                                    icon = if (problem == LiveBusStore.PROBLEM_RATE_LIMITED) R.drawable.sym_schedule else R.drawable.sym_wifi_off,
                                    text = localizedProblem(problem),
                                    modifier = Modifier.padding(horizontal = 16.dp),
                                )
                            }
                        }

                        val shown = usableArrivals.take(12)
                        item(key = "arrivals") {
                            Column(Modifier.padding(horizontal = 16.dp).fillMaxWidth().surface(c)) {
                                shown.forEachIndexed { idx, arrival ->
                                    if (idx > 0) HorizontalDivider(Modifier.padding(start = 16.dp), color = c.hairline)
                                    val isSelected = sheetState.selectedBusID == arrival.vehicleID
                                    ArrivalRow(
                                        arrival = arrival,
                                        now = now,
                                        isSelected = isSelected,
                                        largeText = largeText,
                                        onClick = {
                                            val drawn = graph.liveBuses.rendered.value.buses.firstOrNull { it.id == arrival.vehicleID }
                                            if (drawn != null) {
                                                graph.liveBuses.selectBus(arrival.vehicleID)
                                                onFocusCoordinate(drawn.coordinate)
                                            } else {
                                                // Untracked arrival under "All": switch to its route while pinning selection.
                                                graph.liveBuses.focusVehicleOnRouteSwitch(arrival.vehicleID)
                                                selectedLine = arrival.lineName
                                            }
                                        },
                                    )
                                }
                            }
                        }

                        item(key = "footer") {
                            Text(
                                stringResource(R.string.bus_stop_footer),
                                Modifier.padding(horizontal = 20.dp),
                                style = MaterialTheme.typography.bodySmall,
                                color = c.inkSoft,
                            )
                        }
                    }
                }
            } else {
                // Non-London fallback: uses exact per-stop parsed departures (never merges opposing
                // stands even with blank headsigns), refreshing once all departures have expired.
                if (activeFallbackDeps.isEmpty() && (nearby is Loadable.Failed || nearby == Loadable.Loading || rawFallbackDeps.isNotEmpty())) {
                    // Not that there are none: the list couldn't be had, is on its way, or has run out.
                    item(key = "fallback-ask") {
                        Column(Modifier.padding(horizontal = 16.dp).fillMaxWidth().surface(c)) {
                            AskAgain(
                                when (nearby) {
                                    is Loadable.Failed -> reasonText(nearby.reason)
                                    Loadable.Loading -> stringResource(R.string.nearby_finding)
                                    else -> stringResource(R.string.nearby_all_gone)
                                },
                                stringResource(if (nearby is Loadable.Failed) R.string.nearby_try_again else R.string.nearby_ask_again),
                                asking = nearbyAsking || nearby == Loadable.Loading, ready = nearbyReady,
                                askingLabel = stringResource(R.string.nearby_finding), onAsk = onRefreshNearby,
                            )
                        }
                    }
                } else if (activeFallbackDeps.isEmpty()) {
                    item(key = "fallback-empty") {
                        StatusNote(
                            icon = R.drawable.sym_directions_bus,
                            text = stringResource(R.string.bus_stop_none),
                            modifier = Modifier.padding(horizontal = 16.dp),
                        )
                    }
                } else {
                    item(key = "fallback-list") {
                        Column(Modifier.padding(horizontal = 16.dp).fillMaxWidth().surface(c)) {
                            activeFallbackDeps.forEachIndexed { idx, dep ->
                                if (idx > 0) HorizontalDivider(Modifier.padding(start = 16.dp), color = c.hairline)
                                FallbackDepartureRow(dep.mode, dep.line, dep.lineColor, dep.headsign, dep.expected, dep.isRealtime, now, largeText)
                            }
                        }
                    }
                }
                item(key = "fallback-footer") {
                    Text(
                        stringResource(R.string.bus_stop_non_london_footer),
                        Modifier.padding(horizontal = 20.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = c.inkSoft,
                    )
                }
            }
        }
    }
}

@Composable
private fun StopHeader(
    stop: BusStop,
    compact: Boolean,
    wide: Boolean,
    alternatives: BusStopStore.StopAlternatives,
    selectedLine: String?,
    onBack: () -> Unit,
    onSwitchStop: (BusStop) -> Unit,
) {
    val c = polaris
    var menuOpen by rememberSaveable(stop.id) { mutableStateOf(false) }

    Column(Modifier.fillMaxWidth()) {
        Row(
            Modifier.fillMaxWidth().padding(start = 4.dp, end = 4.dp, top = if (compact) 0.dp else 2.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconButton(onClick = onBack) {
                Symbol(R.drawable.sym_arrow_back, stringResource(R.string.common_back), tint = c.ink)
            }
            Column(Modifier.weight(1f).padding(end = 4.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    stop.letter?.let { flag ->
                        Text(
                            flag,
                            Modifier
                                .background(Color(0xFFDC241F), CircleShape)
                                .padding(horizontal = 7.dp, vertical = 2.dp),
                            style = MaterialTheme.typography.labelMedium,
                            fontWeight = FontWeight.Bold,
                            color = Color.White,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                    Text(
                        stop.name,
                        Modifier.semantics { heading() },
                        style = if (compact || wide) MaterialTheme.typography.titleMedium else MaterialTheme.typography.titleLarge,
                        color = c.ink,
                        maxLines = if (compact) 1 else 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                val sub = stop.subtitleDirectionText
                if (sub != null) {
                    Text(
                        sub,
                        style = MaterialTheme.typography.bodySmall,
                        color = c.inkSoft,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            if (!alternatives.isEmpty) {
                val direct = alternatives.opposite
                if (direct != null) {
                    val label = stringResource(R.string.bus_stop_switch_opposite)
                    IconButton(onClick = { onSwitchStop(direct) }) {
                        Symbol(R.drawable.sym_swap_vert, label, tint = c.tint)
                    }
                } else {
                    val label = stringResource(R.string.bus_stop_switch_nearby)
                    Box {
                        IconButton(onClick = { menuOpen = !menuOpen }) {
                            Symbol(R.drawable.sym_swap_vert, label, tint = c.tint)
                        }
                        // On phones/narrow sheets, show a DropdownMenu; wide foldable cards expand inline below
                        // the header so the stand list never crosses the vertical hinge.
                        if (!wide) {
                            DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                                alternatives.all.forEach { other ->
                                    val (headingText, subText) = standOptionLabels(stop, other)
                                    DropdownMenuItem(
                                        text = {
                                            Column {
                                                Text(headingText, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold, color = c.ink)
                                                Text(subText, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
                                            }
                                        },
                                        onClick = {
                                            menuOpen = false
                                            onSwitchStop(other)
                                        },
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        if (wide && menuOpen && !alternatives.isEmpty && alternatives.opposite == null) {
            Column(
                Modifier
                    .padding(horizontal = 16.dp, vertical = 6.dp)
                    .fillMaxWidth()
                    .surface(c),
            ) {
                alternatives.all.forEachIndexed { idx, other ->
                    if (idx > 0) HorizontalDivider(Modifier.padding(start = 14.dp), color = c.hairline)
                    val (headingText, subText) = standOptionLabels(stop, other)
                    Column(
                        Modifier
                            .fillMaxWidth()
                            .heightIn(min = 48.dp)
                            .clickable(role = Role.Button) {
                                menuOpen = false
                                onSwitchStop(other)
                            }
                            .padding(horizontal = 14.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        Text(headingText, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold, color = c.ink)
                        Text(subText, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
                    }
                }
            }
        }
    }
}

@Composable
private fun standOptionLabels(stop: BusStop, other: BusStop): Pair<String, String> {
    val dist = roundedMetres(stop.coordinate.distance(other.coordinate))
    val isOpp = BusStopStore.isOpposite(stop, other)
    val flagText = other.letter?.let { stringResource(R.string.bus_stop_flag, it) }
    val headingText = buildString {
        if (flagText != null) append(flagText)
        if (!other.name.equals(stop.name, ignoreCase = true)) {
            if (isNotEmpty()) append(" · ")
            append(other.name)
        }
        if (isEmpty()) append(other.name)
    }
    val subText = buildList {
        if (isOpp) add(stringResource(R.string.bus_stop_opposite_badge))
        other.subtitleDirectionText?.let { add(it) }
        add(stringResource(R.string.bus_stop_distance_metres, dist.toString()))
    }.joinToString(" · ")
    return headingText to subText
}

@Composable
private fun localizedProblem(problem: String): String = when (problem) {
    LiveBusStore.PROBLEM_RATE_LIMITED -> stringResource(R.string.bus_stop_problem_rate_limited)
    LiveBusStore.PROBLEM_UNREACHABLE -> stringResource(R.string.bus_stop_problem_unreachable)
    LiveBusStore.PROBLEM_NO_TIMES -> stringResource(R.string.bus_stop_problem_no_times)
    else -> problem
}

@Composable
private fun RouteFilterChips(
    lines: List<String>,
    selectedLine: String?,
    liveLineIDs: Set<String>,
    onSelect: (String?) -> Unit,
) {
    val c = polaris
    val listState = rememberLazyListState()
    val normSelected = TfLBuses.lineID(selectedLine)

    LaunchedEffect(normSelected, lines) {
        val idx = if (normSelected == null) 0 else lines.indexOfFirst { TfLBuses.lineID(it) == normSelected } + 1
        if (idx >= 0) listState.animateScrollToItem(maxOf(0, idx - 1))
    }

    LazyRow(
        state = listState,
        contentPadding = PaddingValues(horizontal = 16.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        item(key = "all") {
            val isSel = normSelected == null
            RouteChip(
                label = stringResource(R.string.bus_stop_all_routes),
                isSelected = isSel,
                hasLive = liveLineIDs.isNotEmpty(),
                stateDesc = null,
                onClick = { onSelect(null) },
            )
        }
        items(lines, key = { it }) { line ->
            val id = TfLBuses.lineID(line) ?: line.lowercase()
            val isSel = normSelected == id
            val hasLive = id in liveLineIDs
            val liveDesc = stringResource(if (hasLive) R.string.bus_stop_route_live else R.string.bus_stop_route_none)
            RouteChip(
                label = line,
                isSelected = isSel,
                hasLive = hasLive,
                stateDesc = liveDesc,
                onClick = { onSelect(if (isSel) null else line) },
            )
        }
    }
}

@Composable
private fun RouteChip(
    label: String,
    isSelected: Boolean,
    hasLive: Boolean,
    stateDesc: String?,
    onClick: () -> Unit,
) {
    val c = polaris
    val pillShape = CircleShape
    val fill = if (isSelected) c.tint else c.surface
    val fg = if (isSelected) (if (c.isNight) c.navy else Color.White) else c.ink

    // 48×48 dp minimum touch target wrapping a crisp visual pill.
    Box(
        Modifier
            .heightIn(min = 48.dp)
            .widthIn(min = 48.dp)
            .clip(pillShape)
            .clickable(role = Role.Tab, onClick = onClick)
            .semantics(mergeDescendants = true) {
                selected = isSelected
                stateDesc?.let { stateDescription = it }
            },
        contentAlignment = Alignment.Center,
    ) {
        Row(
            Modifier
                .background(fill, pillShape)
                .then(if (!isSelected) Modifier.border(1.dp, c.hairline, pillShape) else Modifier)
                .padding(horizontal = 14.dp, vertical = 7.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            if (isSelected) {
                Symbol(R.drawable.go_check, null, Modifier.size(14.dp), tint = fg)
            } else if (hasLive) {
                Box(Modifier.size(6.dp).background(c.live, CircleShape))
            }
            Text(
                label,
                style = MaterialTheme.typography.labelLarge,
                fontWeight = FontWeight.SemiBold,
                color = fg,
                maxLines = 1,
                softWrap = false,
            )
        }
    }
}

@Composable
private fun SelectedBusBanner(
    bus: LiveBusStore.DrawnBus,
    now: Instant,
    largeText: Boolean,
    onClear: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val c = polaris
    val shape = RoundedCornerShape(16.dp)
    val stopsAway = bus.stopsAway
    val stopsText = when {
        bus.waiting -> stringResource(R.string.bus_stop_waiting)
        stopsAway != null && stopsAway > 0 -> pluralStringResource(R.plurals.bus_stops_away, stopsAway, stopsAway)
        else -> null
    }
    val etaText = bus.dueAtBoarding?.let { formatEta(it, now) }

    Row(
        modifier
            .fillMaxWidth()
            .background(c.surface, shape)
            .border(1.5.dp, c.tint, shape)
            .padding(start = 14.dp, top = 10.dp, bottom = 10.dp, end = 4.dp)
            .semantics { liveRegion = LiveRegionMode.Polite },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                LinePill(LegMode.bus, bus.lineName, TFL_BUS_RED)
                if (!largeText && bus.destination.isNotEmpty()) {
                    Text(
                        bus.destination,
                        Modifier.weight(1f),
                        style = MaterialTheme.typography.titleSmall,
                        color = c.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (largeText && bus.destination.isNotEmpty()) {
                Text(
                    bus.destination,
                    style = MaterialTheme.typography.titleSmall,
                    color = c.ink,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            val meta = listOfNotNull(etaText, stopsText).joinToString(" · ")
            if (meta.isNotEmpty()) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    LiveDot()
                    Text(meta, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium, color = c.inkSoft)
                }
            }
        }
        IconButton(onClick = onClear) {
            Symbol(R.drawable.sym_close, stringResource(R.string.bus_stop_clear_bus), tint = c.inkSoft)
        }
    }
}

@Composable
private fun ArrivalRow(
    arrival: TfLBusStops.StopArrival,
    now: Instant,
    isSelected: Boolean,
    largeText: Boolean,
    onClick: () -> Unit,
) {
    val c = polaris
    val eta = formatEta(arrival.expected, now)
    val clickLabel = stringResource(R.string.bus_stop_focus_bus)
    val rowBg = if (isSelected) c.tint.copy(alpha = 0.10f) else Color.Transparent

    if (largeText) {
        Column(
            Modifier
                .fillMaxWidth()
                .background(rowBg)
                .clickable(role = Role.Button, onClickLabel = clickLabel, onClick = onClick)
                .padding(horizontal = 14.dp, vertical = 12.dp)
                .semantics(mergeDescendants = true) { selected = isSelected },
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                LinePill(LegMode.bus, arrival.lineName, TFL_BUS_RED)
                Spacer(Modifier.weight(1f))
                LiveDot()
                Spacer(Modifier.width(6.dp))
                Text(
                    eta,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.Bold,
                    color = c.ink,
                    maxLines = 1,
                    softWrap = false,
                )
            }
            Text(
                arrival.destination.ifEmpty { arrival.towards.orEmpty() },
                style = MaterialTheme.typography.bodyMedium,
                color = c.ink,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
    } else {
        Row(
            Modifier
                .fillMaxWidth()
                .heightIn(min = 54.dp)
                .background(rowBg)
                .clickable(role = Role.Button, onClickLabel = clickLabel, onClick = onClick)
                .padding(horizontal = 14.dp, vertical = 10.dp)
                .semantics(mergeDescendants = true) { selected = isSelected },
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            LinePill(LegMode.bus, arrival.lineName, TFL_BUS_RED)
            Text(
                arrival.destination.ifEmpty { arrival.towards.orEmpty() },
                Modifier.weight(1f),
                style = MaterialTheme.typography.bodyMedium,
                color = c.ink,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                LiveDot()
                Text(
                    eta,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.Bold,
                    color = c.ink,
                    maxLines = 1,
                    softWrap = false,
                )
            }
        }
    }
}

@Composable
private fun FallbackDepartureRow(
    mode: LegMode,
    line: String,
    lineColor: RGB?,
    headsign: String,
    expected: Instant,
    isRealtime: Boolean,
    now: Instant,
    largeText: Boolean,
) {
    val c = polaris
    val eta = formatEta(expected, now)
    if (largeText) {
        Column(
            Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp).semantics(mergeDescendants = true) {},
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                LinePill(mode, line, lineColor ?: TFL_BUS_RED)
                Spacer(Modifier.weight(1f))
                if (isRealtime) {
                    LiveDot()
                    Spacer(Modifier.width(6.dp))
                }
                Text(eta, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, color = c.ink, maxLines = 1, softWrap = false)
            }
            Text(headsign, style = MaterialTheme.typography.bodyMedium, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
    } else {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 14.dp, vertical = 10.dp).semantics(mergeDescendants = true) {},
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            LinePill(mode, line, lineColor ?: TFL_BUS_RED)
            Text(headsign, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (isRealtime) LiveDot()
            Text(Clock.of(expected), style = MaterialTheme.typography.bodySmall, color = c.inkSoft, maxLines = 1, softWrap = false)
            Text(eta, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, color = c.ink, maxLines = 1, softWrap = false)
        }
    }
}

@Composable
private fun StatusNote(icon: Int, text: String, modifier: Modifier = Modifier) {
    val c = polaris
    Row(
        modifier.fillMaxWidth().surface(c).padding(14.dp).semantics(mergeDescendants = true) {},
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Symbol(icon, null, Modifier.size(20.dp), tint = c.inkSoft)
        Text(text, style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
    }
}

/**
 * Shared live bus summary card used inside JourneyScreen ("Where are the buses?") and LineScreen.
 * Where more than one bus would do, each row leads with its line, and says so when it leaves from
 * another stop.
 */
@Composable
fun LiveBusesCard(
    approaching: List<LiveBusStore.ApproachingSummary>,
    isLoading: Boolean,
    problem: String?,
    now: Instant,
    onTapBus: (String) -> Unit,
    modifier: Modifier = Modifier,
    /** The line planned for: a row for any other names its own, however few rows there are. */
    line: String? = null,
    /** Which of them you could still catch, as on the map: one that will have gone before you could run there isn't shown, and one you'd run for says so. */
    reach: BusReach? = null,
    /** The walk still to do, for those. */
    walkMinutes: Int? = null,
) {
    val c = polaris
    val largeText = LocalDensity.current.fontScale >= 1.5f
    val shown = approaching.filter { reach?.canCatch(it.due, it.extraWalk) ?: true }
    val lines = (listOfNotNull(line) + shown.map { it.lineName }).distinctBy(Journey::normalise)
    Column(modifier.fillMaxWidth().surface(c).padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Symbol(R.drawable.sym_directions_bus, null, Modifier.size(16.dp), tint = c.tint)
            Text(
                stringResource(R.string.bus_where_are_buses),
                Modifier.semantics { heading() },
                style = MaterialTheme.typography.labelLarge,
                color = c.tint,
            )
            Spacer(Modifier.weight(1f))
            if (isLoading && approaching.isEmpty()) {
                CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 1.8.dp)
            }
        }
        when {
            approaching.isEmpty() && problem != null -> {
                Text(localizedProblem(problem), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
            }
            approaching.isEmpty() && !isLoading -> {
                Text(stringResource(R.string.bus_stop_none), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
            }
            shown.isEmpty() && approaching.isNotEmpty() -> {
                Text(stringResource(R.string.bus_approaching_gone), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
            }
            else -> {
                shown.take(4).forEachIndexed { index, item ->
                    if (index > 0) HorizontalDivider(color = c.hairline)
                    val eta = formatEta(item.due, now)
                    val stopsText = item.stopsAway?.takeIf { it > 0 }?.let {
                        pluralStringResource(R.plurals.bus_stops_away, it, it)
                    }
                    val otherStop = item.otherStop?.let { stop ->
                        stop.letter?.takeIf { it.isNotEmpty() }?.let { stringResource(R.string.bus_stop_flag, it) } ?: stop.name.ifEmpty { null }
                    }
                    val detail = listOfNotNull(stopsText, otherStop?.let { stringResource(R.string.bus_approaching_from, it) }).joinToString(SEPARATOR)
                    Row(
                        Modifier
                            .fillMaxWidth()
                            .heightIn(min = 48.dp)
                            .clickable(role = Role.Button, onClickLabel = stringResource(R.string.bus_stop_focus_bus)) {
                                onTapBus(item.vehicleID)
                            }
                            .padding(vertical = 6.dp)
                            .semantics(mergeDescendants = true) {},
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        // Beside the words, or above them where large text needs the width. The card's
                        // heading says they are buses, so the pill keeps to the line.
                        val pill: @Composable () -> Unit = {
                            if (lines.size > 1) LinePill(LegMode.bus, item.lineName, item.lineColor ?: TFL_BUS_RED, showsMode = false)
                        }
                        if (!largeText) pill()
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            if (largeText) pill()
                            // "Yours" goes under a destination that needs the whole line, so neither is cut.
                            androidx.compose.foundation.layout.FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(2.dp),
                                itemVerticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text(
                                    item.destination.ifEmpty { item.lineName },
                                    style = MaterialTheme.typography.bodyMedium,
                                    fontWeight = if (item.isYours) FontWeight.SemiBold else FontWeight.Normal,
                                    color = c.ink,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                if (item.isYours) {
                                    Text(
                                        stringResource(R.string.bus_approaching_yours),
                                        Modifier.background(c.tint.copy(alpha = 0.14f), CircleShape).padding(horizontal = 6.dp, vertical = 1.dp),
                                        style = MaterialTheme.typography.labelSmall,
                                        fontWeight = FontWeight.SemiBold,
                                        color = c.tint,
                                        maxLines = 1,
                                        softWrap = false,
                                    )
                                }
                            }
                            if (detail.isNotEmpty()) {
                                Text(detail, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
                            }
                            if (reach?.needsRun(item.due, item.extraWalk) == true) {
                                RunLabel(
                                    walkMinutes?.let { stringResource(R.string.bus_approaching_run, it) } ?: stringResource(R.string.bus_approaching_run_only),
                                    MaterialTheme.typography.bodySmall.copy(fontWeight = FontWeight.SemiBold),
                                )
                            }
                        }
                        LiveDot()
                        Text(
                            eta,
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.Bold,
                            color = c.ink,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                }
            }
        }
    }
}

/** Whole minutes left, as the map's buses and a route's page count them. */
@Composable
private fun formatEta(expected: Instant, now: Instant): String {
    val mins = Math.floorDiv(expected.epochSecond - now.epochSecond, 60L).toInt()
    return if (mins <= 0) stringResource(R.string.bus_stop_due) else stringResource(R.string.bus_stop_minutes, mins)
}
