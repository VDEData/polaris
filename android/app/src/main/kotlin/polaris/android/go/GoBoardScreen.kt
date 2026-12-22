package polaris.android.go

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.launch
import polaris.android.app.AppGraph
import polaris.android.journey.JourneyViewModel
import polaris.android.journey.PageBar
import polaris.android.journey.RideBoard
import polaris.android.shell.GoBoardPage
import polaris.android.shell.SheetPage
import polaris.engine.StopName

/**
 * Every departure for one of the trip's rides, opened from Go: in the sheet, or in the card beside the
 * map when wide. The map and its instruction stay Go's, still showing the way.
 */
@Composable
fun GoBoardScreen(key: GoBoardPage, graph: AppGraph, onBack: () -> Unit) {
    val version by graph.trips.version.collectAsStateWithLifecycle()
    val live by graph.trips.trip.collectAsStateWithLifecycle()
    @Suppress("UNUSED_EXPRESSION") version
    val boards by graph.departures.version.collectAsStateWithLifecycle()
    @Suppress("UNUSED_EXPRESSION") boards
    val trip = live
    val leg = trip?.journey?.legs?.firstOrNull { it.id == key.legId }
    if (trip == null || leg == null) {
        // Ended, or switched to a route without this ride.
        LaunchedEffect(Unit) { onBack() }
        SheetPage(key, bar = {}) {}
        return
    }
    OnTheMap(key, graph, trip, GoWords(LocalContext.current.resources), trip.now)
    val scope = rememberCoroutineScope()
    var refreshing by remember(leg.id) { mutableStateOf(false) }
    SheetPage(key, bar = { PageBar(StopName.short(leg.fromName), onBack) }) {
        RideBoard(
            graph, trip.journey, trip.query, leg, graph.departures.board(leg), refreshing,
            refresh = {
                if (!refreshing) scope.launch {
                    refreshing = true
                    try { JourneyViewModel.askAgain(graph, leg) } finally { refreshing = false }
                }
            },
            onTaken = onBack, modifier = Modifier.fillMaxSize(), back = onBack,
        )
    }
}
