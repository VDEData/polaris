package polaris.engine

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import java.io.IOException
import java.net.SocketTimeoutException
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertTrue

/** A search as its answers come in: nothing here asks the network. */
@OptIn(ExperimentalCoroutinesApi::class)
class SearchModelTest {
    /** Holds each answer back until the test lets it through. */
    private class Gate {
        private val doors = mutableMapOf<String, CompletableDeferred<Unit>>()
        private fun door(name: String) = doors.getOrPut(name) { CompletableDeferred() }
        suspend fun pass(name: String) = door(name).await()
        fun release(name: String) { door(name).complete(Unit) }
    }

    /** One way of asking a source: answered with [journeys], or failing with [error], when its gate opens. */
    private class Way(val name: String, val journeys: List<Journey> = emptyList(), val error: Exception? = null)

    private class FakeProvider(override val id: ProviderID, private val gate: Gate, private vararg val ways: Way) : JourneyProvider {
        override suspend fun journeys(query: JourneyQuery, deep: Boolean, onAnswer: suspend (List<Journey>) -> Unit): List<Journey> =
            fanOut(ways.toList(), onAnswer) { way ->
                gate.pass(way.name)
                way.error?.let { throw it }
                way.journeys
            }
    }

    private val nine = Instant.parse("2026-11-24T09:00:00Z")
    private val query = JourneyQuery(
        Place(id = "a", name = "Old Street", coordinate = Coordinate(51.5258, -0.0876)),
        Place(id = "b", name = "Waterloo", coordinate = Coordinate(51.5033, -0.1147)), TimeMode.DepartAt(nine),
    )

    /** A route on one line, [minutes] after nine. */
    private fun route(line: String, minutes: Long = 0, provider: ProviderID = ProviderID.tfl, way: String = "Fastest"): Journey {
        val start = nine.plusSeconds(minutes * 60)
        val end = start.plusSeconds(20 * 60)
        return Journey(
            departure = start, arrival = end, sources = listOf(SourceTag(provider, way)),
            legs = listOf(Leg(mode = LegMode.tube, line = line, fromName = "Old Street", toName = "Waterloo", departure = start, arrival = end)),
        )
    }

    private fun settings(vararg on: ProviderID) = AppSettings(build = BuildDefaults()).apply { disabledProviders = ProviderID.entries.toSet() - on.toSet() }

    /** TfL's status can't be had, so only what the planners say is here. */
    private fun model(vararg providers: JourneyProvider, settling: Long = 500) = SearchModel(
        HTTP({ HttpResponse(500, ByteArray(0)) }, "test"), GoogleUsage(InMemoryKeyValueStore()), NetworkStatusCache(),
        settlingMillis = settling, planners = { _, _, _ -> providers.toList() },
    )

    private fun TestScope.searching(model: SearchModel, vararg on: ProviderID) = launch { model.search(query, settings(*on)) }.also { runCurrent() }

    @Test fun eachWayShowsAsItAnswers() = runTest {
        val gate = Gate()
        val model = model(FakeProvider(ProviderID.tfl, gate, Way("fastest", listOf(route("Northern"))), Way("walking", listOf(route("Jubilee", 10)))))
        val search = searching(model, ProviderID.tfl)
        gate.release("fastest"); runCurrent()
        assertEquals(1, model.state.value.journeys.size, "the quick answer isn't held for the slow one")
        assertEquals(ProviderStatus.Loading, model.state.value.statuses[ProviderID.tfl], "TfL is still being asked")
        assertTrue(model.state.value.isSearching)
        gate.release("walking"); runCurrent()
        // The last answer shows at once, with nothing left to gather, and none of them twice.
        assertEquals(ProviderStatus.Done(2), model.state.value.statuses[ProviderID.tfl])
        assertEquals(2, model.state.value.journeys.size)
        assertTrue(!model.state.value.isSearching)
        assertTrue(search.isCompleted)
    }

    @Test fun theListEndsTheSameWhateverAnswersFirst() = runTest {
        val names = listOf("fastest", "changes", "walking", "open")
        val ends = listOf(names, names.reversed(), listOf("walking", "open", "fastest", "changes")).map { order ->
            val gate = Gate()
            val tfl = FakeProvider(
                ProviderID.tfl, gate, Way("fastest", listOf(route("Northern"), route("Jubilee", 12))),
                Way("changes", listOf(route("Northern", 2, way = "Fewer changes"))), Way("walking", listOf(route("Northern", 5, way = "Less walking"))),
            )
            val open = FakeProvider(ProviderID.transitous, gate, Way("open", listOf(route("Northern", 1, ProviderID.transitous))))
            val model = model(tfl, open)
            searching(model, ProviderID.tfl, ProviderID.transitous)
            for (name in order) { gate.release(name); advanceTimeBy(1_000) }
            advanceUntilIdle()
            model.state.value.journeys.map { "${it.routeSignature} ${it.departure} ${it.providers} ${it.sources.size}" }
        }
        assertEquals(3, ends[0].size)
        assertEquals(ends[0], ends[1])
        assertEquals(ends[0], ends[2])
    }

    /** The same route found again by a slower way is the same card, not a new one in its place. */
    @Test fun aCardKeepsItsPlaceWhenASlowerWayFindsItToo() = runTest {
        val gate = Gate()
        val model = model(FakeProvider(
            ProviderID.tfl, gate, Way("changes", listOf(route("Northern", way = "Fewer changes"))),
            Way("fastest", listOf(route("Northern", way = "Fastest"), route("Northern", 5))),
        ))
        searching(model, ProviderID.tfl)
        gate.release("changes"); runCurrent()
        val card = model.state.value.journeys.single().id
        gate.release("fastest"); advanceUntilIdle()
        val journeys = model.state.value.journeys
        assertEquals(2, journeys.size)
        assertEquals(card, journeys.first().id)
        assertEquals(2, journeys.map { it.id }.toSet().size)
    }

    /** A copy taking the lead from the one on screen takes its id, and a card never shares one. */
    @Test fun aCardTakenOverLeavesNoTwoAlike() {
        val shown = route("Northern")
        val leads = route("Northern", 2)
        val merged = SearchModel.keepingIDs(listOf(shown), listOf(leads, route("Northern", 60).copy(id = shown.id)))
        assertEquals(shown.id, merged[0].id)
        assertNotEquals(shown.id, merged[1].id)
        assertEquals(listOf(leads), SearchModel.keepingIDs(emptyList(), listOf(leads)))
    }

    /** Answers close together change the list once, so it isn't reshuffled under a finger. */
    @Test fun laterAnswersFromTheSameSourceGather() = runTest {
        val gate = Gate()
        val model = model(FakeProvider(
            ProviderID.tfl, gate, Way("a", listOf(route("Northern"))), Way("b", listOf(route("Jubilee", 10))),
            Way("c", listOf(route("Bakerloo", 20))), Way("d", listOf(route("Central", 30))),
        ), settling = 500)
        searching(model, ProviderID.tfl)
        gate.release("a"); runCurrent()
        assertEquals(1, model.state.value.journeys.size)
        gate.release("b"); advanceTimeBy(300)
        gate.release("c"); advanceTimeBy(100)
        assertEquals(1, model.state.value.journeys.size, "waits for the rest")
        advanceTimeBy(101)
        assertEquals(3, model.state.value.journeys.size, "half a second after the first of them")
        gate.release("d"); runCurrent()
        assertEquals(4, model.state.value.journeys.size, "the source's last answer shows at once")
    }

    @Test fun aSourceFailsOnlyWhenEveryWayDoes() = runTest {
        val gate = Gate().apply { listOf("a", "b", "c", "d").forEach(::release) }
        val half = FakeProvider(ProviderID.tfl, gate, Way("a", error = SocketTimeoutException("timeout")), Way("b", listOf(route("Northern"))))
        val none = FakeProvider(ProviderID.transitous, gate, Way("c", error = SocketTimeoutException("timeout")), Way("d", error = SocketTimeoutException("timeout")))
        val model = model(half, none)
        searching(model, ProviderID.tfl, ProviderID.transitous); advanceUntilIdle()
        assertEquals(ProviderStatus.Done(1), model.state.value.statuses[ProviderID.tfl])
        assertEquals(ProviderStatus.Failed(SourceFailure.Unreachable("Timed out")), model.state.value.statuses[ProviderID.transitous])
    }

    /** One way timing out doesn't hide that another was answered: nobody serves the trip. */
    @Test fun anAnswerOfNoneCountsAsAnswered() = runTest {
        val gate = Gate().apply { release("a"); release("b") }
        val model = model(FakeProvider(ProviderID.tfl, gate, Way("a", error = SocketTimeoutException("timeout")), Way("b", error = ProviderError.NoRoutes)))
        searching(model, ProviderID.tfl); advanceUntilIdle()
        assertEquals(ProviderStatus.Failed(SourceFailure.NoRoutes), model.state.value.statuses[ProviderID.tfl])
    }

    /** A search replaced by another leaves nothing behind in the new one's list. */
    @Test fun aReplacedSearchAddsNothing() = runTest {
        val gate = Gate()
        val model = model(FakeProvider(ProviderID.tfl, gate, Way("old", listOf(route("Northern")))))
        searching(model, ProviderID.tfl)
        searching(model)
        gate.release("old"); advanceUntilIdle()
        assertTrue(model.state.value.journeys.isEmpty())
        assertEquals(ProviderStatus.Off("Turned off"), model.state.value.statuses[ProviderID.tfl])
    }

    // Why nothing came back

    @Test fun whyASourceGaveNothing() {
        val offline = listOf(
            java.net.UnknownHostException("api.tfl.gov.uk"), java.net.NoRouteToHostException("No route to host"),
            java.net.ConnectException("connect failed: ENETUNREACH (Network is unreachable)"),
            // The signal went while the answer was on its way.
            java.net.SocketException("Software caused connection abort"),
        )
        for (error in offline) assertEquals(SourceFailure.Offline, SourceFailure.of(error), "$error")
        assertEquals(SourceFailure.Unreachable("Timed out"), SourceFailure.of(SocketTimeoutException("timeout")))
        assertEquals(SourceFailure.NoRoutes, SourceFailure.of(ProviderError.NoRoutes))
        assertEquals(SourceFailure.Unreachable("Rate limited"), SourceFailure.of(ProviderError.Http(429)))
        assertEquals(SourceFailure.Unreachable("Didn't answer"), SourceFailure.of(IOException("unexpected end of stream")), "an error nobody expected isn't an answer of none")
    }

    /** TfL answers 404 where it has no journey between two points. */
    @Test fun tflWithNoJourneyIsAnAnswer() = runTest {
        suspend fun failure(status: Int): SourceFailure {
            val tfl = TfLProvider(HTTP({ HttpResponse(status, ByteArray(0)) }, "test"))
            return SourceFailure.of(runCatching { tfl.journeys(query, true) }.exceptionOrNull()!!)
        }
        assertEquals(SourceFailure.NoRoutes, failure(404))
        assertEquals(SourceFailure.Unreachable("HTTP 500"), failure(500))
    }

    /** A kept copy says the same as the search did, and one from before reasons had kinds still opens. */
    @Test fun aKeptCopyKeepsWhyASourceGaveNothing() {
        for (why in listOf(SourceFailure.Offline, SourceFailure.NoRoutes, SourceFailure.Unreachable("Timed out"))) {
            val copy = Snapshot.Search(query, mapOf(ProviderID.tfl to ProviderStatus.Failed(why)), emptyList(), false, nine)
            assertEquals(ProviderStatus.Failed(why), Snapshot.decodeSearch(Snapshot.encode(copy))!!.statuses[ProviderID.tfl])
        }
    }
}
