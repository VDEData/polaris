package polaris.android

import polaris.android.results.NoRoute
import polaris.android.results.ResultsViewModel
import polaris.android.results.missed
import polaris.android.results.summary
import polaris.engine.Coordinate
import polaris.engine.Journey
import polaris.engine.JourneyQuery
import polaris.engine.JourneyRanker
import polaris.engine.Leg
import polaris.engine.LegMode
import polaris.engine.Place
import polaris.engine.ProviderID
import polaris.engine.ProviderID.google
import polaris.engine.ProviderID.tfl
import polaris.engine.ProviderID.transitous
import polaris.engine.ProviderStatus
import polaris.engine.ProviderStatus.Done
import polaris.engine.ProviderStatus.Loading
import polaris.engine.ProviderStatus.Off
import polaris.engine.SearchModel
import polaris.engine.ServiceNotice
import polaris.engine.SourceFailure
import polaris.engine.SourceTag
import polaris.engine.TimeMode
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** What the routes page says around its cards: the banner, the search's progress and why there is nothing. */
class RoutesPageTest {
    private val nine = Instant.parse("2026-11-24T09:00:00Z")

    private fun bus(line: String, words: String): Journey {
        val ride = Leg(
            mode = LegMode.bus, line = line, fromName = "King's Cross", toName = "Newington Green", departure = nine, arrival = nine.plusSeconds(1200),
            reports = listOf(Leg.Report("Planned work on the $line", words, isLine = true)),
        )
        return SearchModel.noticed(Journey(departure = nine, arrival = nine.plusSeconds(1200), legs = listOf(ride), sources = listOf(SourceTag(ProviderID.tfl, "Fastest"))), null, linesChecked = true)
    }

    /** What came with one ride is about that route alone: its card and page say it. The banner is for the network. */
    @Test fun theBannerLeavesARidesOwnWordsToTheCard() {
        val words = "ESSEX ROAD: Closed for gas main works. Route 73 is on diversion and misses four stops."
        val journey = bus("73", words)
        val delays = ServiceNotice("Minor delays on the Jubilee", "Signal failure.", ServiceNotice.Severity.delays, ProviderID.tfl, journey.legs[0].id)
        assertEquals("Planned work on the 73", journey.worstNotice?.title)
        assertEquals(emptyList(), ResultsViewModel.notices(JourneyRanker.rank(listOf(journey, bus("476", words)), arriveBy = false)))
        assertEquals(listOf(delays), ResultsViewModel.notices(JourneyRanker.rank(listOf(journey.copy(notices = journey.notices + delays)), arriveBy = false)))
    }

    private fun says(routes: Int, vararg statuses: Pair<ProviderID, ProviderStatus>, checking: Boolean = false, waiting: Boolean = false) =
        summary(routes, mapOf(*statuses), checkingNetwork = checking, waiting = waiting).replace('\u00A0', ' ')

    private val timedOut = ProviderStatus.Failed(SourceFailure.Unreachable("Timed out"))
    private val noRoutes = ProviderStatus.Failed(SourceFailure.NoRoutes)
    private val offline = ProviderStatus.Failed(SourceFailure.Offline)

    @Test fun whileAskingItSaysWhoIsStillAsked() {
        assertEquals("Asking TfL and Transitous", says(0, tfl to Loading, transitous to Loading))
        assertEquals("3 routes so far · asking Transitous", says(3, tfl to Done(3), transitous to Loading))
        assertEquals("1 route so far · asking Transitous", says(1, tfl to Done(1), transitous to Loading))
        assertEquals("Finding where you are…", says(3, tfl to Done(3), waiting = true))
    }

    /** Every planner has answered and only TfL's line status is out: not finished yet, and said so. */
    @Test fun whileOnlyTheLineStatusIsOut() {
        assertEquals("7 routes so far · checking line status", says(7, tfl to Done(4), transitous to Done(5), checking = true))
        assertEquals("7 routes from TfL and Transitous", says(7, tfl to Done(4), transitous to Done(5)))
        assertEquals("Checking line status", says(0, tfl to noRoutes, checking = true))
        val trip = JourneyQuery(Place(name = "King's Cross", coordinate = Coordinate(51.53, -0.12)), Place(name = "Bank", coordinate = Coordinate(51.51, -0.09)), TimeMode.LeaveNow)
        assertTrue(ResultsViewModel.Ui(trip, statuses = mapOf(tfl to Done(4)), checkingNetwork = true).isSearching, "the star stays until it's in")
        assertFalse(ResultsViewModel.Ui(trip, statuses = mapOf(tfl to Done(4))).isSearching)
    }

    @Test fun whoAnsweredAndWhoDidnt() {
        assertEquals("4 routes from TfL · Transitous didn't answer", says(4, tfl to Done(4), transitous to timedOut))
        // It answered: it has none. That isn't "didn't answer".
        assertEquals("4 routes from TfL", says(4, tfl to Done(4), transitous to noRoutes))
        assertEquals("TfL has no routes for this trip · Transitous didn't answer", says(0, tfl to noRoutes, transitous to timedOut))
        assertEquals("TfL and Transitous have no routes for this trip", says(0, tfl to noRoutes, transitous to noRoutes))
        assertEquals("No source answered", says(0, tfl to Off("Turned off")))
    }

    @Test fun noSignalNoAnswerAndNoRoutesAreToldApart() {
        assertEquals(NoRoute.Offline, NoRoute.of(mapOf(google to offline, tfl to offline, transitous to offline)))
        // Apple only estimates: what became of it says nothing about the planners.
        assertEquals(NoRoute.Offline, NoRoute.of(mapOf(google to Off("Add a key in Settings"), tfl to offline, transitous to offline, ProviderID.apple to Done(1))))
        assertEquals(NoRoute.Unreachable(listOf(tfl, transitous)), NoRoute.of(mapOf(tfl to offline, transitous to timedOut)))
        assertEquals(NoRoute.Unreachable(listOf(tfl)), NoRoute.of(mapOf(tfl to ProviderStatus.Failed("HTTP 500"), transitous to Off("Turned off"))))
        assertEquals(NoRoute.NotFound, NoRoute.of(mapOf(tfl to noRoutes, transitous to timedOut)), "one was answered")
        assertEquals(NoRoute.NotFound, NoRoute.of(mapOf(tfl to Off("Turned off"), transitous to Off("Turned off"), ProviderID.apple to offline)), "nobody was asked")
    }

    /** The mark beside Options: a planner that should have answered and didn't. */
    @Test fun theMarkIsForAPlannerThatDidntAnswer() {
        assertEquals(listOf(transitous), missed(mapOf(tfl to Done(4), transitous to timedOut)))
        assertEquals(emptyList(), missed(mapOf(tfl to Done(4), transitous to noRoutes, ProviderID.apple to offline)))
        assertEquals(emptyList(), missed(mapOf(tfl to Loading, google to Off("Turned off"))))
    }

    /** Nothing is said to be missing while it may still come, or where the page already says why. */
    @Test fun whyThereIsNoRouteWaitsForTheSearchToEnd() {
        val trip = JourneyQuery(Place(name = "King's Cross", coordinate = Coordinate(51.53, -0.12)), Place(name = "Bank", coordinate = Coordinate(51.51, -0.09)), TimeMode.LeaveNow)
        val over = ResultsViewModel.Ui(trip, statuses = mapOf(tfl to offline, transitous to offline))
        assertEquals(NoRoute.Offline, over.nothing)
        assertNull(over.copy(statuses = over.statuses + (tfl to Loading)).nothing)
        assertNull(over.copy(checkingNetwork = true).nothing)
        assertNull(over.copy(noFix = true).nothing)
        assertNull(ResultsViewModel.Ui(trip).nothing, "not asked yet")
        val found = bus("73", "")
        assertNull(over.copy(journeys = listOf(found)).nothing)
        val shut = found.copy(notices = listOf(ServiceNotice("Closed", "No service.", ServiceNotice.Severity.closed, tfl, found.legs[0].id)))
        assertEquals(NoRoute.NoneRunning, over.copy(journeys = listOf(shut)).nothing)
    }
}
