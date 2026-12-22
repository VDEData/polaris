package polaris.android.journey

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay
import polaris.android.app.AppGraph
import polaris.engine.Journey
import polaris.engine.JourneyQuery
import polaris.engine.Leg
import polaris.engine.PlannedTrip
import java.time.Instant

// A route kept to time, for its page and its list of departures alike: the same plan on both.

/** The app's clock, moving on every few seconds: often enough that a minute never reads late. */
@Composable
internal fun clockTicking(clock: () -> Instant): Instant {
    val now by produceState(clock()) {
        while (true) {
            delay(LOOK_MS)
            value = clock()
        }
    }
    return now
}

private const val LOOK_MS = 5_000L

/** The route as it's timed now, by the departures picked so far. Null until the journey is in, or with [enabled] false (Go has it). */
@Composable
internal fun rememberPlan(graph: AppGraph, journey: Journey?, query: JourneyQuery?, now: Instant, enabled: Boolean = true): PlannedTrip? {
    val planner = graph.planner
    val picked by planner.state.collectAsStateWithLifecycle()
    val boards by graph.departures.version.collectAsStateWithLifecycle()
    val buses by planner.rides.version.collectAsStateWithLifecycle()
    val plan = remember(journey, query, enabled, now, picked, boards, buses) {
        if (journey == null || query == null || !enabled) null else planner.plan(journey, query.time, now, comparing = true)
    }
    LaunchedEffect(plan?.picks, plan?.lost) { plan?.let(planner::settle) }
    return plan
}

/** Keeps the route's departures and live buses coming while its page is in front; [showing] is the ride whose list is open. */
@Composable
internal fun FollowRoute(graph: AppGraph, journey: Journey?, query: JourneyQuery?, showing: Leg?, enabled: Boolean) {
    val lifecycle = LocalLifecycleOwner.current
    LaunchedEffect(journey?.id, query?.time, showing?.id, enabled, lifecycle) {
        if (journey == null || query == null || !enabled) return@LaunchedEffect
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            graph.planner.follow(journey, query.time, showing) { graph.settings.tflKey }
        }
    }
}
