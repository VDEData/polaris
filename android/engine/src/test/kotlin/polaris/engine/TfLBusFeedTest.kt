package polaris.engine

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import polaris.engine.MultiBusFixture.after
import polaris.engine.MultiBusFixture.arrivalLines
import polaris.engine.MultiBusFixture.arrivalsJson
import polaris.engine.MultiBusFixture.asked
import polaris.engine.MultiBusFixture.http
import polaris.engine.MultiBusFixture.json
import polaris.engine.MultiBusFixture.prediction
import polaris.engine.MultiBusFixture.routeJson
import polaris.engine.MultiBusFixture.t0
import java.io.IOException
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** TfL is asked for each thing once, however many are listening. */
@OptIn(ExperimentalCoroutinesApi::class)
class TfLBusFeedTest {
    private var now: Instant = t0
    private val asked = mutableListOf<String>()

    private fun TestScope.feed(budget: TfLRequestBudget = TfLRequestBudget(limit = 100), answer: suspend (HttpRequest) -> HttpResponse) =
        TfLBusFeed(http { asked += it.asked; answer(it) }, budget, { now }, StandardTestDispatcher(testScheduler))

    /** A bus for each line asked about, six minutes from the ride's stop. */
    private fun oneBusEach(request: HttpRequest): HttpResponse =
        json(arrivalsJson(*request.arrivalLines!!.map { prediction("BUS$it", it, 1, 360) }.toTypedArray()))

    private fun TfLBusFeed.Times.vehicles() = answers.mapValues { (_, answer) -> answer.predictions.map { it.vehicleID } }

    @Test fun severalLinesTakeOneRequestAndHalfAMinuteApart() = runTest {
        val reader = feed { oneBusEach(it) }.reader()
        val first = reader.times(listOf("244", "380"), null)
        assertEquals(mapOf("244" to listOf("BUS244"), "380" to listOf("BUS380")), first.vehicles())
        assertEquals(30.0, first.nextInSeconds)
        now = after(29)
        val again = reader.times(listOf("244", "380"), null)
        assertEquals(first.answers, again.answers)
        assertNull(again.problem, "being too soon to ask is no problem")
        assertEquals(1.0, again.nextInSeconds)
        assertEquals(listOf("Line/244,380/Arrivals"), asked)
        now = after(30)
        reader.times(listOf("244", "380"), null)
        assertEquals(listOf("Line/244,380/Arrivals", "Line/244,380/Arrivals"), asked)
    }

    @Test fun aLineAddedLaterIsAskedForAtOnceThenKeepsStepWithTheRest() = runTest {
        val reader = feed { oneBusEach(it) }.reader()
        reader.times(listOf("244"), null)
        now = after(10)
        val both = reader.times(listOf("244", "380"), null)
        assertEquals(listOf("Line/244/Arrivals", "Line/380/Arrivals"), asked, "the 244 isn't asked for twice in half a minute")
        assertEquals(setOf("244", "380"), both.answers.keys)
        now = after(10 + both.nextInSeconds)
        reader.times(listOf("244", "380"), null)
        assertEquals("Line/244,380/Arrivals", asked.last())
        assertEquals(3, asked.size)
    }

    @Test fun twoReadersShareOneRequest() = runTest {
        val gate = CompletableDeferred<Unit>()
        val feed = feed { gate.await(); oneBusEach(it) }
        val one = async { feed.reader().times(listOf("244"), null) }
        val other = async { feed.reader().times(listOf("244"), null) }
        runCurrent()
        gate.complete(Unit)
        assertEquals(one.await().answers, other.await().answers)
        assertEquals(listOf("Line/244/Arrivals"), asked)
    }

    @Test fun oneReaderLeavingDoesNotTakeTheAnswerFromTheOther() = runTest {
        val gate = CompletableDeferred<Unit>()
        val feed = feed { gate.await(); oneBusEach(it) }
        val leaving = launch { feed.reader().times(listOf("244"), null) }
        val staying = async { feed.reader().times(listOf("244"), null) }
        runCurrent()
        leaving.cancel()
        runCurrent()
        gate.complete(Unit)
        assertEquals(setOf("244"), staying.await().answers.keys)
        assertEquals(1, asked.size)
    }

    @Test fun anInterruptedRequestCanBeAskedAgainAtOnce() = runTest {
        val gate = CompletableDeferred<Unit>()
        val feed = feed {
            if (asked.size == 1) {
                // An answer that comes even though nobody is waiting for it any more.
                try { gate.await() } catch (_: Exception) { }
                json(arrivalsJson(prediction("OLD", "244", 1, 60)))
            } else oneBusEach(it)
        }
        val first = launch { feed.reader().times(listOf("244"), null) }
        runCurrent()
        first.cancel()
        runCurrent()
        val second = feed.reader().times(listOf("244"), null)
        assertEquals(2, asked.size)
        assertEquals(mapOf("244" to listOf("BUS244")), second.vehicles())
    }

    @Test fun aClosedReaderDropsItsRequestSoTheNextIsNotStuckBehindIt() = runTest {
        val feed = feed { if (asked.size == 1) CompletableDeferred<Unit>().await(); oneBusEach(it) }
        val old = feed.reader()
        val stuck = async { old.times(listOf("244"), null) }
        runCurrent()
        old.close()
        assertEquals(setOf("244"), feed.reader().times(listOf("244"), null).answers.keys)
        stuck.await()
        assertEquals(emptyMap(), old.times(listOf("380"), null).answers)
        assertEquals(2, asked.size)
    }

    @Test fun aFailedRequestWaitsItsTurnAndTheLastAnswerStillHolds() = runTest {
        val feed = feed { if (asked.size == 2) HttpResponse(503, ByteArray(0)) else oneBusEach(it) }
        val reader = feed.reader()
        reader.times(listOf("244"), null)
        now = after(30)
        val failed = reader.times(listOf("244"), null)
        assertEquals(TfLBusFeed.Problem.unreachable, failed.problem)
        assertEquals(t0, failed.answers.getValue("244").at)
        now = after(40)
        assertEquals(TfLBusFeed.Problem.unreachable, reader.times(listOf("244"), null).problem)
        assertEquals(2, asked.size)
        now = after(60)
        assertNull(reader.times(listOf("244"), null).problem)
    }

    @Test fun anAnswerFromLongAgoIsNotPassedOffAsNews() = runTest {
        val feed = feed { if (asked.size == 1) oneBusEach(it) else throw IOException("no signal") }
        feed.reader().times(listOf("244"), null)
        now = after(600)
        val later = feed.reader().times(listOf("244"), null)
        assertEquals(emptyMap(), later.answers)
        assertEquals(TfLBusFeed.Problem.unreachable, later.problem)
    }

    @Test fun aSpentBudgetIsNotARequest() = runTest {
        val budget = TfLRequestBudget(limit = 1) { now }
        val reader = feed(budget) { oneBusEach(it) }.reader()
        reader.times(listOf("380"), null)
        now = after(5)
        assertEquals(TfLBusFeed.Problem.rateLimited, reader.times(listOf("244"), null).problem)
        assertEquals(1, asked.size)
        now = after(61)
        assertNull(reader.times(listOf("244"), null).problem)
        assertEquals("Line/244/Arrivals", asked.last())
    }

    @Test fun aLineTfLDoesNotKnowDoesNotTakeTheOthersWithIt() = runTest {
        val reader = feed { if ("ul5" in it.arrivalLines!!) HttpResponse(404, ByteArray(0)) else oneBusEach(it) }.reader()
        val times = reader.times(listOf("244", "UL5", "380"), null)
        assertEquals(mapOf("244" to listOf("BUS244"), "ul5" to emptyList(), "380" to listOf("BUS380")), times.vehicles())
        assertNull(times.problem, "TfL not knowing it is an answer: nothing runs on it")
        assertEquals(listOf("Line/244,ul5,380/Arrivals", "Line/244/Arrivals", "Line/ul5/Arrivals", "Line/380/Arrivals"), asked)
    }

    @Test fun theStopABusJustLeftIsRemembered() = runTest {
        val feed = feed {
            json(if (asked.size == 1) arrivalsJson(prediction("BUS244", "244", 0, 10), prediction("BUS244", "244", 1, 50))
            else arrivalsJson(prediction("BUS244", "244", 1, 55)))
        }
        val reader = feed.reader()
        reader.times(listOf("244"), null)
        now = after(30)
        val answer = reader.times(listOf("244"), null).answers.getValue("244")
        assertEquals(listOf("244-s1"), answer.predictions.map { it.stopID })
        assertEquals(listOf("244-s0"), answer.passed.map { it.stopID })
        now = after(60)
        reader.times(listOf("244"), null)
        now = after(320)
        assertEquals(emptyList(), reader.times(listOf("244"), null).answers.getValue("244").passed, "five minutes is long enough")
    }

    @Test fun aRouteWithOneWayMissingIsAskedForAgainThatWayOnly() = runTest {
        val feed = feed { if (it.asked.endsWith("outbound") && asked.count { a -> a.endsWith("outbound") } == 1) HttpResponse(429, ByteArray(0))
            else json(routeJson("244", it.asked.substringAfterLast("/"))) }
        val reader = feed.reader()
        val partial = reader.routes("244", null)
        assertEquals(listOf("inbound"), partial.routes.map { it.direction })
        assertEquals(TfLBusFeed.Problem.rateLimited, partial.problem)
        now = after(10)
        assertEquals(TfLBusFeed.Problem.rateLimited, reader.routes("244", null).problem)
        assertEquals(2, asked.size)
        now = after(30)
        val whole = reader.routes("244", null)
        assertEquals(setOf("inbound", "outbound"), whole.routes.map { it.direction }.toSet())
        assertNull(whole.problem)
        assertEquals("Line/244/Route/Sequence/outbound", asked.last())
        now = after(100_000)
        reader.routes("244", null)
        assertEquals(3, asked.size, "routes are kept")
    }

    @Test fun onlyTfLsOwnAnswerMeansThereIsNoSuchRoute() = runTest {
        suspend fun problem(answer: () -> HttpResponse): Pair<TfLBusFeed.Problem?, Int> {
            asked.clear()
            val reader = feed { answer() }.reader()
            now = t0
            val got = reader.routes("244", null)
            assertTrue(got.routes.isEmpty())
            now = after(30)
            reader.routes("244", null)
            return got.problem to asked.size
        }
        assertEquals(null to 2, problem { HttpResponse(404, ByteArray(0)) })
        assertEquals(null to 2, problem { json("""{"lineId":"244","stopPointSequences":[]}""") })
        assertEquals(TfLBusFeed.Problem.unreachable to 4, problem { HttpResponse(503, ByteArray(0)) })
        assertEquals(TfLBusFeed.Problem.unreachable to 4, problem { throw IOException("no signal") })
        assertEquals(TfLBusFeed.Problem.rateLimited to 4, problem { HttpResponse(429, ByteArray(0)) })
    }
}
