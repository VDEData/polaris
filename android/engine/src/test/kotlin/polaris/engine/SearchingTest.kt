package polaris.engine

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** A search isn't over until TfL's status is in or has failed: delays mustn't arrive after it ends. */
class SearchingTest {
    private val now = iso("2026-11-24T08:30:00Z")
    private val query = JourneyQuery(
        Place(name = "King's Cross", coordinate = Coordinate(51.5308, -0.1238)),
        Place(name = "Canary Wharf", coordinate = Coordinate(51.5054, -0.0235)),
        TimeMode.DepartAt(iso("2026-10-28T11:55:00Z")),
    )

    @Test fun searchingLastsUntilTfLsStatusIsIn() = runTest {
        val status = CompletableDeferred<Unit>()
        val transport = object : RecordingTransport() {
            override suspend fun send(request: HttpRequest): HttpResponse {
                if ("/Line/Mode/" in request.url || "/StopPoint/Mode/" in request.url) status.await()
                return super.send(request)
            }
        }
        val clock = MutableClock(now)
        val settings = AppSettings(build = BuildDefaults(googleKey = null, contact = "https://example.org/polaris"))
        val model = SearchModel.create(settings, GoogleUsage(InMemoryKeyValueStore()), "0.1.0", AppIdentity(), transport, NetworkStatusCache(clock), clock)
        val search = launch { model.search(query, settings) }
        runCurrent()
        val answered = model.state.value.statuses.values.none { it == ProviderStatus.Loading }
        assertTrue(answered, "every source has answered")
        assertTrue(model.state.value.isSearching, "still waiting for TfL's status")
        status.complete(Unit)
        advanceUntilIdle()
        assertTrue(search.isCompleted)
        assertFalse(model.state.value.isSearching)
        assertTrue(model.state.value.network != null)
    }
}
