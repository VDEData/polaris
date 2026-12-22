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
import polaris.engine.Journey
import polaris.engine.JourneyQuery
import polaris.engine.Leg
import polaris.engine.LegMode
import polaris.engine.NetworkStatusCache
import polaris.engine.Place
import polaris.engine.PlaceStore
import polaris.engine.ProviderID
import polaris.engine.RouteOption
import polaris.engine.ServiceNotice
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

    /** [journey] running [minutes] later, as TfL's buses would have it. */
    private fun late(journey: Journey, minutes: Long, seconds: Long = 0): Journey = journey.copy(
        legs = journey.legs.map { it.copy(departure = it.departure.plusSeconds(minutes * 60 + seconds), arrival = it.arrival.plusSeconds(minutes * 60 + seconds)) },
        departure = journey.departure.plusSeconds(minutes * 60 + seconds), arrival = journey.arrival.plusSeconds(minutes * 60 + seconds),
    )

    /** A card shows its live bus's times and opens the route as it was found, which its page times the same way. */
    @Test fun aCardGoesByItsLiveBusAndOpensTheRouteAsPlanned() = runTest(dispatcher) {
        val rig = Rig()
        val page = results(rig)
        val found = page.ui.value.ranked.top.single().journey
        val at = Instant.parse("2026-12-16T08:00:00Z")
        fun cards(live: (Journey) -> Journey?) = RouteCards.at(at, page.ui.value.ranked, page.ui.value.journeys, live)
        assertEquals(found, cards { null }.top.single().option.journey, "nothing live: the search's own times")

        val card = cards { late(it, 3) }.top.single()
        assertEquals(found.departure.plusSeconds(180) to found.arrival.plusSeconds(180), card.option.journey.departure to card.option.journey.arrival)
        assertEquals(listOf(Instant.parse("2026-12-16T08:12:00Z")), card.option.otherDepartures)
        assertTrue(cards { late(it, 9) }.top.single().option.otherDepartures.isEmpty(), "one it would leave after isn't another way to go")
        assertEquals(found, card.planned)
        page.open(card)
        advanceUntilIdle()
        assertEquals(found, assertNotNull(rig.archive.load("page")).journeys.first { it.id == card.planned.id })
    }

    /** Its own bus gone, the card's next is timed by its live bus too. */
    @Test fun theNextBusOnACardIsLiveToo() = runTest(dispatcher) {
        val page = results(Rig())
        val own = page.ui.value.ranked.top.single().journey.id
        val card = RouteCards.at(Instant.parse("2026-12-16T08:08:00Z"), page.ui.value.ranked, page.ui.value.journeys) { if (it.id == own) null else late(it, 2) }.top.single()
        assertEquals("380", card.planned.transitLegs[0].line)
        assertEquals(Instant.parse("2026-12-16T08:12:00Z"), card.planned.departure)
        assertEquals(Instant.parse("2026-12-16T08:14:00Z"), card.option.journey.departure)
        assertEquals(own, card.id)
    }

    /** "+N min" is the difference between the times on the cards, not between the seconds under them. */
    @Test fun aCardsDifferenceIsBetweenTheTimesShown() = runTest(dispatcher) {
        val journey = results(Rig()).ui.value.ranked.top.single().journey
        assertEquals(0, RouteCards.minutesBehind(late(journey, 0, seconds = 50), journey.arrival, arriveBy = false), "08:18 and 08:18")
        assertEquals(1, RouteCards.minutesBehind(late(journey, 1), journey.arrival.plusSeconds(50), arriveBy = false), "08:19 and 08:18")
        assertEquals(3, RouteCards.minutesBehind(journey, journey.departure.plusSeconds(180), arriveBy = true))
    }

    /** A bus that sets off and gets there at these minutes from the clock. */
    private fun card(leaves: Int, arrives: Int, isBlocked: Boolean = false): RouteCards.Card {
        fun at(minutes: Int) = clock.plusSeconds(minutes * 60L)
        val ride = Leg("bus", LegMode.bus, "244", fromName = "Stop A", toName = "Stop B", departure = at(leaves), arrival = at(arrives), path = listOf(home.coordinate, shop.coordinate))
        val notices = if (isBlocked) listOf(ServiceNotice("No service", "", ServiceNotice.Severity.closed, ProviderID.tfl, "x")) else emptyList()
        return RouteCards.Card("$leaves", RouteOption(Journey("$leaves", ride.departure, ride.arrival, listOf(ride), emptyList(), notices = notices)))
    }

    /** What each card says, in minutes, against the routes you can still take. */
    private fun RouteCards.later(arriveBy: Boolean = false): List<Int> {
        val reference = reference(arriveBy, clock) ?: return emptyList()
        return (top + more).map { RouteCards.minutesLater(it.option.journey, reference, arriveBy, clock) }
    }

    @Test fun aRouteThatHasGoneIsNothingToBeLaterThan() {
        assertEquals(listOf(0, 0, 5), RouteCards(listOf(card(4, 28), card(-4, 15), card(6, 33)), emptyList()).later())
        assertEquals(listOf(0, 0, 5), RouteCards(listOf(card(4, 28), card(3, 15, isBlocked = true), card(6, 33)), emptyList()).later(), "nor one with no service")
        assertEquals(listOf(5, 0), RouteCards(listOf(card(6, 33)), listOf(card(4, 28))).later(), "the soonest may be under the others")
        assertEquals(listOf(0, 0, 8), RouteCards(listOf(card(12, 28), card(20, 30, isBlocked = true), card(4, 20)), emptyList()).later(arriveBy = true))
        assertNull(RouteCards(listOf(card(-4, 15)), emptyList()).reference(arriveBy = false, clock), "all gone")
    }

    /** Three at most, in the list's order, and none that another departure couldn't help. */
    @Test fun routesThatHaveGoneAreTheOnesToAskAgainFor() {
        val cards = RouteCards(
            listOf(card(4, 28), card(-4, 15), card(-3, 16, isBlocked = true), card(-5, 14), card(-6, 13), card(-7, 12)), listOf(card(-8, 11)),
        )
        assertEquals(listOf("-4", "-5", "-6"), cards.gone(clock).map { it.id })
        assertTrue(RouteCards(listOf(card(0, 28)), emptyList()).gone(clock.plusSeconds(60)).isEmpty(), "a minute's grace")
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
