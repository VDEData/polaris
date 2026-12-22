package polaris.android

import androidx.lifecycle.SavedStateHandle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import polaris.android.app.AppGraph
import polaris.android.app.MemorySearchArchive
import polaris.android.results.LastLeads
import polaris.android.results.ResultsViewModel
import polaris.android.results.RouteCards
import polaris.engine.AppSettings
import polaris.engine.BuildDefaults
import polaris.engine.Coordinate
import polaris.engine.GoogleUsage
import polaris.engine.HttpRequest
import polaris.engine.HttpResponse
import polaris.engine.HttpTransport
import polaris.engine.InMemoryKeyValueStore
import polaris.engine.JourneyQuery
import polaris.engine.NetworkStatusCache
import polaris.engine.Place
import polaris.engine.PlaceStore
import polaris.engine.SortOrder
import polaris.engine.TimeMode
import java.time.Instant
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The results page's cards: one for buses that do the same job, moving on as each one leaves. */
@OptIn(ExperimentalCoroutinesApi::class)
class RouteCardsTest {
    private val dispatcher = StandardTestDispatcher()
    private val home = Place(id = "h", name = "Home", coordinate = Coordinate(51.4900, 0.0600))
    private val shop = Place(id = "s", name = "Shop", coordinate = Coordinate(51.4915, 0.0860))
    private val trip = JourneyQuery(home, shop, TimeMode.LeaveNow)
    private var clock = Instant.parse("2026-12-16T08:00:00Z")

    @BeforeTest fun setUp() = Dispatchers.setMain(dispatcher)
    @AfterTest fun tearDown() = Dispatchers.resetMain()

    /** TfL with the 244 at 08:06 and the 380 at 08:12, from the same stop to the same stop. */
    private class TwoBuses : HttpTransport {
        var sent = 0

        private fun bus(line: String, leaves: String, arrives: String) = """
            {"startDateTime":"2026-12-16T$leaves:00","arrivalDateTime":"2026-12-16T$arrives:00","legs":[
              {"departureTime":"2026-12-16T$leaves:00","arrivalTime":"2026-12-16T$arrives:00",
               "departurePoint":{"commonName":"Stop A"},"arrivalPoint":{"commonName":"Stop B"},"mode":{"id":"bus"},
               "path":{"lineString":"[[51.491,0.065],[51.491,0.085]]"},
               "routeOptions":[{"name":"$line","directions":["Abbey Wood"],"lineIdentifier":{"id":"$line","name":"$line"}}]}]}"""

        override suspend fun send(request: HttpRequest): HttpResponse {
            sent++
            if ("/Journey/JourneyResults/" !in request.url) return HttpResponse(404, ByteArray(0))
            return HttpResponse(200, """{"journeys":[${bus("244", "08:06", "08:18")},${bus("380", "08:12", "08:24")}]}""".encodeToByteArray())
        }
    }

    private class Rig {
        val transport = TwoBuses()
        val archive = MemorySearchArchive()
        private val kv = InMemoryKeyValueStore()
        val graph = AppGraph(
            AppSettings(build = BuildDefaults(contact = "https://example.org/polaris"), preferences = kv), GoogleUsage(kv), PlaceStore(kv),
            transport, archive, FakeLocator(), networkCache = NetworkStatusCache(),
        )
    }

    private fun TestScope.results(rig: Rig, handle: SavedStateHandle = SavedStateHandle(), id: String = "page") =
        ResultsViewModel(handle, rig.graph, id, trip, io = dispatcher, now = { clock }).also { advanceUntilIdle() }

    private fun ResultsViewModel.cards(at: String) = RouteCards.at(Instant.parse("2026-12-16T$at:00Z"), ui.value.ranked, ui.value.journeys)

    @Test fun aCardMovesOnToItsNextBusAndStaysTheSameCard() = runTest(dispatcher) {
        val page = results(Rig())
        val first = page.cards("08:00").top.single()
        assertEquals(listOf("244", "380"), first.option.journey.transitLegs[0].allLines)
        assertEquals(listOf(Instant.parse("2026-12-16T08:12:00Z")), first.option.otherDepartures)

        page.select(first.id)
        val cards = page.cards("08:08")
        val later = cards.top.single()
        assertEquals(listOf("380", "244"), later.option.journey.transitLegs[0].allLines, "the 380 leads, and another 244 would still do")
        assertTrue(later.option.otherDepartures.isEmpty())
        assertNotEquals(first.option.id, later.option.id)
        assertEquals(first.id, later.id)
        assertEquals(later, cards.best)
        assertEquals(later, cards.shown(page.ui.value.selectedId), "still the one picked")
    }

    @Test fun theRouteOpenedIsTheOneTheCardShows() = runTest(dispatcher) {
        val rig = Rig()
        val handle = SavedStateHandle()
        val page = results(rig, handle)
        val sent = rig.transport.sent
        val found = clock

        clock = found.plusSeconds(8 * 60)
        val card = page.cards("08:08").top.single()
        page.open(card)
        advanceUntilIdle()
        val kept = assertNotNull(rig.archive.load("page"))
        assertEquals(listOf("380", "244"), kept.journeys.first { it.id == card.option.id }.transitLegs[0].allLines)
        assertEquals(page.ui.value.journeys.map { it.id }, kept.journeys.map { it.id })
        assertEquals(card.id, page.ui.value.selectedId)
        assertEquals(found, kept.savedAt, "opening a route doesn't make the search any newer")
        assertEquals(sent, rig.transport.sent)

        // Android stops the app: the page brought back has the same card, still as old as its search.
        clock = found.plusSeconds(11 * 60)
        val again = results(rig, SavedStateHandle(handle.keys().associateWith { handle.get<Any>(it) }))
        assertEquals(card.id, again.cards("08:08").shown(again.ui.value.selectedId)?.id)
        assertTrue(again.isOld(again.ui.value))
        assertEquals(sent, rig.transport.sent)
    }

    @Test fun theNextSearchKeepsWhatLedTheLastOne() = runTest(dispatcher) {
        val rig = Rig()
        val first = results(rig)
        assertNull(first.ui.value.keeping)
        val lead = first.ui.value.best!!.journey.routeSignature
        clock = clock.plusSeconds(5 * 60)
        val next = results(rig, id = "page-2")
        assertEquals(lead, next.ui.value.keeping)
        next.setSort(SortOrder.fewestChanges)
        assertNull(next.ui.value.keeping, "another order has a lead of its own")
        next.setSort(SortOrder.best)
        assertEquals(lead, next.ui.value.keeping)
    }

    @Test fun aTripsLeadIsRememberedForAFewMinutes() {
        val leads = LastLeads()
        leads.remember("rail:jubilee", trip, SortOrder.best, clock)
        val soon = clock.plusSeconds(5 * 60)
        assertEquals("rail:jubilee", leads.of(trip, SortOrder.best, soon))
        assertNull(leads.of(trip, SortOrder.fastest, soon))
        assertNull(leads.of(trip, SortOrder.best, clock.plusSeconds(16 * 60)))
        assertNull(leads.of(trip.copy(time = TimeMode.DepartAt(soon)), SortOrder.best, soon))
        val moved = shop.copy(coordinate = shop.coordinate.copy(latitude = shop.coordinate.latitude + 0.01))
        assertNull(leads.of(trip.copy(destination = moved), SortOrder.best, soon))
    }
}
