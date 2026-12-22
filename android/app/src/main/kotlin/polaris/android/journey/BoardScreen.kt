package polaris.android.journey

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import polaris.android.ui.QuietButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import polaris.android.R
import polaris.android.home.RefreshNearby
import polaris.android.home.canRefreshNearby
import polaris.android.home.headsignText
import polaris.android.app.AppGraph
import polaris.android.shell.BoardPage
import polaris.android.shell.LinePage
import polaris.android.shell.MapScene
import polaris.android.shell.SceneEffect
import polaris.android.shell.SheetPage
import polaris.android.shell.ShellViewModel
import polaris.android.shell.factory
import polaris.android.ui.AskAgain
import polaris.android.ui.Clock
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.android.ui.surface
import polaris.engine.BusSnapshot
import polaris.engine.BusWatch
import polaris.engine.Coordinate
import polaris.engine.JourneyMap
import polaris.engine.LiveBusStore
import polaris.engine.NearbyLine
import polaris.engine.NearbyLines
import polaris.engine.StopName

/**
 * Every departure for one ride of a route, as a page ([RideBoard]): opened from its page's
 * departures on a phone, and back to it with the one you tap.
 */
@Composable
fun BoardScreen(key: BoardPage, graph: AppGraph, onBack: () -> Unit) {
    // The journey page's model for the same route: the board it already holds, and one request at most if not.
    val model: JourneyViewModel = viewModel(factory = factory { JourneyViewModel(graph, key.searchId, key.journeyId, onlyLeg = key.legId) })
    val ui by model.ui.collectAsStateWithLifecycle()
    val journey = ui.journey
    val query = ui.query
    val leg = journey?.legs?.firstOrNull { it.id == key.legId }
    val night = polaris.isNight
    val now = clockTicking(graph.clock)
    val tripVersion by graph.trips.version.collectAsStateWithLifecycle()
    val trip = remember(tripVersion, journey?.id) { journey?.let { graph.trips.following(it.id) } }
    val plan = rememberPlan(graph, journey, query, now, enabled = trip == null)
    FollowRoute(graph, journey, query, showing = leg, enabled = trip == null)
    // The route stays drawn; the map frames the stop, close enough in for each bus to say its line.
    val busRide = journey?.let { RouteStep.busRide(it, opened = key.legId, focused = null, now) }
    val watch = busRide?.let(graph.planner::watch)
    val yours = busRide?.let { if (trip != null) trip.board(it)?.planned else plan?.service(it) }?.let { BusSnapshot.vehicle(it.id) }
    val busReach = busRide?.let { if (trip != null) trip.busReach(it) else plan?.reach(it, now) }
    val isAboard = trip?.isOnBus == true && trip.leg.id == busRide?.id
    val content = remember(journey, leg, night, watch, busRide?.id, yours, busReach, isAboard) {
        val drawing = journey?.let { JourneyMap.drawing(it, night, query?.origin?.takeUnless { p -> p.isCurrentLocation }?.coordinate, query?.destination?.takeUnless { p -> p.isCurrentLocation }?.coordinate) }
        MapScene.Content(drawing, frame = leg?.start?.let { JourneyMap.around(it) } ?: drawing?.bounds, busWatch = watch, busMarks = LiveBusStore.Marks(yours, reach = busReach, isAboard = isAboard), holdsBus = busRide?.id == key.legId)
    }
    SceneEffect(key, content)
    val title = leg?.let { StopName.short(it.fromName) } ?: stringResource(R.string.board_title)
    SheetPage(key, bar = { PageBar(title, onBack) }) {
        if (journey == null || query == null || leg == null) Column {
            PageBar(title, onBack)
            if (!ui.loading) Text(stringResource(R.string.journey_gone_body), Modifier.padding(20.dp), style = MaterialTheme.typography.bodyMedium, color = polaris.inkSoft)
        } else RideBoard(
            graph, journey, query, leg, ui.boards[leg.id], leg.id in ui.refreshing, refresh = { model.refresh(leg) },
            onTaken = onBack, modifier = Modifier.fillMaxSize(), back = onBack,
        )
    }
}

/** The page's bar: up and the title. */
@Composable
internal fun PageBar(title: String, onBack: () -> Unit, trailing: @Composable () -> Unit = {}) {
    Row(Modifier.fillMaxWidth().padding(start = 4.dp, end = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = onBack) { Symbol(R.drawable.sym_arrow_back, stringResource(R.string.common_back)) }
        Text(title, Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.titleMedium, color = polaris.ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
        trailing()
    }
}

/**
 * A line leaving a stop near you (iOS's `LineSheet`): live moving buses on the map for London TfL
 * routes plus its next departures from the one nearby request.
 */
@Composable
fun LineScreen(
    key: LinePage,
    graph: AppGraph,
    shell: ShellViewModel,
    onBack: () -> Unit,
    onFocusCoordinate: (Coordinate) -> Unit = {},
) {
    val c = polaris
    val version by graph.departures.version.collectAsStateWithLifecycle()
    // As it was opened, for once the list has moved on without it (you've walked, or asked again elsewhere).
    val opened = remember(key) { java.util.concurrent.atomic.AtomicReference<NearbyLine?>() }
    val line = remember(version, key) { NearbyLines.latest(key.lineId, key.stopName, opened.get(), graph.departures.nearby?.value)?.also(opened::set) }
    val busWatch = remember(line) { line?.let(BusWatch::fromNearby) }
    val liveBusSheet by graph.liveBuses.sheet.collectAsStateWithLifecycle()
    val content = remember(line, busWatch) {
        line?.stopCoordinate?.let { s ->
            MapScene.Content(
                frame = JourneyMap.Bounds(s.latitude - 0.004, s.longitude - 0.006, s.latitude + 0.004, s.longitude + 0.006),
                busWatch = busWatch,
            )
        } ?: MapScene.Content()
    }
    SceneEffect(key, content)
    // The line: the stop's name is in the header below, where a long one has room.
    val title = line?.let { lineTitle(NearbyLines.title(it, stopLetter = null)) } ?: StopName.short(key.stopName)
    val refreshing by shell.nearbyLoading.collectAsStateWithLifecycle()
    SheetPage(key, bar = { PageBar(title, onBack) }) {
        val now = ticking(30)
        LazyColumn(
            Modifier.fillMaxSize(),
            contentPadding = PaddingValues(start = 16.dp, end = 16.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            item(key = "bar") {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = onBack) { Symbol(R.drawable.sym_arrow_back, stringResource(R.string.common_back)) }
                    Text(title, Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.titleMedium, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    if (refreshing) CircularProgressIndicator(Modifier.padding(12.dp).size(20.dp), strokeWidth = 2.dp)
                    else RefreshNearby(shell, stringResource(R.string.board_refresh))
                }
            }
            if (line == null) {
                item(key = "gone") {
                    Column(Modifier.fillMaxWidth().surface(c).padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(stringResource(R.string.line_gone), style = MaterialTheme.typography.titleSmall, color = c.ink)
                        Text(stringResource(R.string.line_gone_body), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
                        QuietButton(onClick = shell::refreshNearby, enabled = canRefreshNearby(shell)) { Text(stringResource(R.string.board_refresh)) }
                    }
                }
            } else {
                item(key = "header") {
                    Column(Modifier.padding(horizontal = 4.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        androidx.compose.foundation.layout.FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp), itemVerticalAlignment = Alignment.CenterVertically) {
                            DeparturePill(line.mode, line.line, line.lineColor)
                            Text(
                                headsignText(line.line, line.headsign),
                                style = MaterialTheme.typography.titleMedium, color = c.ink,
                            )
                        }
                        Text(stringResource(R.string.line_stop_away, StopName.short(line.stopName), roundedMetres(line.distance)), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
                    }
                }
                if (busWatch != null) {
                    item(key = "live-buses") {
                        LiveBusesCard(
                            approaching = liveBusSheet.approaching,
                            isLoading = liveBusSheet.isLoading,
                            problem = liveBusSheet.problem,
                            now = remember(liveBusSheet.countdownTick) { graph.clock() },
                            onTapBus = { vehicleID ->
                                graph.liveBuses.selectBus(vehicleID)
                                graph.liveBuses.rendered.value.buses.firstOrNull { it.id == vehicleID }
                                    ?.let { onFocusCoordinate(it.coordinate) }
                            },
                        )
                    }
                }
                val live = NearbyLines.stillToCome(line.departures, now)
                if (live.isEmpty()) item(key = "all-gone") {
                    Column(Modifier.fillMaxWidth().surface(c)) {
                        AskAgain(
                            stringResource(R.string.nearby_all_gone), stringResource(R.string.nearby_ask_again), asking = refreshing, ready = canRefreshNearby(shell),
                            askingLabel = stringResource(R.string.nearby_finding), onAsk = shell::refreshNearby,
                        )
                    }
                } else item(key = "times") {
                    Column(Modifier.fillMaxWidth().surface(c).padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(stringResource(R.string.line_leaving), Modifier.semantics { heading() }, style = MaterialTheme.typography.labelLarge, color = c.inkSoft)
                        live.forEach { d ->
                            Row(Modifier.fillMaxWidth().heightIn(min = 32.dp).semantics(mergeDescendants = true) {}, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text(Clock.of(d.expected), style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.SemiBold, color = c.ink)
                                if (d.isRealtime) LiveDot()
                                androidx.compose.foundation.layout.Spacer(Modifier.weight(1f))
                                val minutes = ((d.expected.epochSecond - now.epochSecond) / 60).toInt()
                                Text(if (minutes < 1) stringResource(R.string.board_now) else stringResource(R.string.board_minutes, minutes), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
                            }
                        }
                    }
                }
                item(key = "source") { Text(stringResource(R.string.line_source), Modifier.padding(horizontal = 4.dp), style = MaterialTheme.typography.bodySmall, color = c.inkSoft) }
            }
        }
    }
}

@Composable
private fun lineTitle(title: NearbyLines.Title): String = when (title) {
    is NearbyLines.Title.Stop -> stringResource(R.string.line_title_stop, title.letter)
    is NearbyLines.Title.Bus -> stringResource(R.string.line_title_bus, title.line)
    is NearbyLines.Title.Coach -> stringResource(R.string.line_title_coach, title.line)
    is NearbyLines.Title.Line -> stringResource(R.string.line_title_line, title.line)
    is NearbyLines.Title.Name -> title.line
}

/** To the nearest 10 m, as iOS shows it. */
fun roundedMetres(metres: Double): Int = (Math.round(metres / 10) * 10).toInt()
