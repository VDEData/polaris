package polaris.android.results

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import polaris.android.app.AppGraph
import polaris.android.journey.DeparturePicker
import polaris.android.journey.PickerPlaceholder
import polaris.android.journey.RouteStep
import polaris.android.shell.Rest
import polaris.android.shell.WindowLayout
import polaris.engine.BusReach
import polaris.engine.DepartureBoard
import polaris.engine.Journey
import polaris.engine.Leg
import polaris.engine.Loadable
import polaris.engine.PlannedTrip
import polaris.engine.TimeMode
import polaris.engine.stop
import java.time.Instant

/** What the best route's card has under it: its first ride's departures, their place while they're asked for, or nothing. */
internal sealed interface LeadBoard {
    data class Departures(val ride: Leg, val board: DepartureBoard) : LeadBoard
    data class Asking(val ride: Leg) : LeadBoard
    data object None : LeadBoard

    companion object {
        /**
         * Unfolded and held tall with the sheet up, there is room for the best route to show what else is
         * leaving, which on a phone takes a tap into the route. The best route only: one more board to ask for.
         */
        fun hasRoom(layout: WindowLayout, rest: Rest?): Boolean = layout.isOpenTall && rest == Rest.Full

        fun of(planned: Journey, plan: PlannedTrip, state: (Leg) -> Loadable<DepartureBoard>?): LeadBoard {
            val ride = planned.transitLegs.firstOrNull() ?: return None
            if (planned.isBlocked) return None
            val board = plan.board(ride)
            if (board != null && board.departures.isNotEmpty()) return Departures(ride, board)
            return when (state(ride)) {
                null, is Loadable.Loading -> Asking(ride)
                else -> None
            }
        }
    }
}

/**
 * The control the route's own page has, on its card: a tap takes another departure, and the card's
 * times go with it. [planned] is the route as it was found, which its page works from too.
 */
@Composable
internal fun LeadDepartures(graph: AppGraph, planned: Journey, leaving: TimeMode, now: Instant, onAll: (Leg) -> Unit, modifier: Modifier = Modifier) {
    val planner = graph.planner
    val picked by planner.state.collectAsStateWithLifecycle()
    val boards by graph.departures.version.collectAsStateWithLifecycle()
    val buses by planner.rides.version.collectAsStateWithLifecycle()
    val plan = remember(planned, leaving, now, picked, boards, buses) { planner.plan(planned, leaving, graph.clock(), comparing = true) }
    // The rides after it too: what another departure does to when you get there is up to them.
    val lifecycle = LocalLifecycleOwner.current
    LaunchedEffect(planned.id, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) { planner.loadDepartures(planned) }
    }
    when (val lead = LeadBoard.of(planned, plan) { graph.departures.board(it) }) {
        is LeadBoard.Departures -> DeparturePicker(
            lead.board, lead.ride, plan.reach(lead.ride, now) ?: BusReach.of(now, now = now, at = lead.ride.stop), graph.clock(), plan.differences[lead.ride.id],
            onPick = { planner.take(it, lead.ride, planned, leaving) }, onAll = { onAll(lead.ride) }, modifier,
            isShared = RouteStep.isShared(lead.ride, lead.board),
        )
        is LeadBoard.Asking -> PickerPlaceholder(modifier, isShared = RouteStep.isShared(lead.ride, null))
        LeadBoard.None -> {}
    }
}
