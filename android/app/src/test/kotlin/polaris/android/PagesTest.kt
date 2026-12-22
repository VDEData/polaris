package polaris.android

import androidx.navigation3.runtime.NavKey
import polaris.android.shell.BoardPage
import polaris.android.shell.GoBoardPage
import polaris.android.shell.GoPage
import polaris.android.shell.HomePage
import polaris.android.shell.JourneyPage
import polaris.android.shell.OpenDepartures
import polaris.android.shell.ResultsPage
import kotlin.test.Test
import kotlin.test.assertEquals

/** A ride's open departures stay open when the phone is folded, unfolded or turned. */
class PagesTest {
    private val routes: List<NavKey> = listOf(HomePage, ResultsPage("query", "search"))
    private val route = JourneyPage("search", "journey")
    private val board = BoardPage("search", "journey", "bus")

    @Test fun turnedWideThePageOfDeparturesIsTheCardBesideItsRoute() {
        val tall = OpenDepartures(routes + route + board, docked = null)
        assertEquals(tall, tall.placed(docks = false))
        val wide = tall.placed(docks = true)
        assertEquals(OpenDepartures(routes + route, docked = board), wide)
        assertEquals(wide, wide.placed(docks = true))
        assertEquals(tall, wide.placed(docks = false))
    }

    @Test fun nothingOpensThatWasNot() {
        val route = OpenDepartures(routes + route, docked = null)
        assertEquals(route, route.placed(docks = true))
        assertEquals(route, route.placed(docks = false))
        // Another page over the route is left on top, with the card there behind it.
        val covered = OpenDepartures(route.pages + HomePage, docked = board)
        assertEquals(covered, covered.placed(docks = false))
    }

    /** During Go the map half has the way to go, so the list stays in the pane. */
    @Test fun duringGoTheyStayAPage() {
        val going = OpenDepartures(routes + route + GoPage + GoBoardPage("bus"), docked = null)
        assertEquals(going, going.placed(docks = true))
        assertEquals(going, going.placed(docks = false))
    }

    @Test fun aRouteThatHasClosedTakesItsCardWithIt() {
        assertEquals(OpenDepartures(routes, docked = null), OpenDepartures(routes, docked = board).placed(docks = true))
        assertEquals(OpenDepartures(routes, docked = null), OpenDepartures(routes, docked = board).placed(docks = false))
    }
}
