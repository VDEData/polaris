package polaris.engine

import kotlinx.coroutines.test.runTest
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/** "Leaving near you" and a line's page: only trains still to come, and one request a minute. */
class NearbyBoardTest {
    private val now = Instant.parse("2026-10-31T18:19:00Z")
    private val here = Coordinate(51.5308, -0.1238)

    private fun line(name: String = "Victoria", stop: String = "Warren Street Underground Station", mode: LegMode = LegMode.tube, vararg leaving: Double) = NearbyLine(
        line = name, mode = mode, lineColor = null, headsign = "Brixton Underground Station", stopName = stop, stopCoordinate = here, distance = 120.0,
        departures = leaving.map { minute ->
            val at = now.plusMillis((minute * 60_000).toLong())
            Departure(id = "$name $minute", line = name, mode = mode, lineColor = null, headsign = "Brixton Underground Station", stopName = stop, stopCoordinate = here, scheduled = at, expected = at, isRealtime = true, isCancelled = false)
        },
    )

    // What is still to come

    @Test fun linesWithNothingLeftAreLeftOut() {
        val gone = line(leaving = doubleArrayOf(-8.0, -4.0, -1.0))
        val some = line("Northern", leaving = doubleArrayOf(-5.0, 3.0))
        val left = NearbyLines.leaving(listOf(gone, some), now)
        assertEquals(listOf("Northern"), left.map { it.line })
        assertEquals(1, left[0].departures.size, "and what has gone is off the ones that stay")
        assertTrue(NearbyLines.leaving(listOf(gone), now).isEmpty())
        assertEquals(1, NearbyLines.leaving(listOf(line(leaving = doubleArrayOf(-0.4))), now).size, "one just due is still to come")
    }

    @Test fun aLinesPageDropsWhatHasLeft() {
        val line = line(leaving = doubleArrayOf(-8.0, -6.0, -0.4, 4.0))
        assertEquals(listOf("Victoria -0.4", "Victoria 4.0"), NearbyLines.stillToCome(line.departures, now).map { it.id })
        assertTrue(NearbyLines.stillToCome(line(leaving = doubleArrayOf(-8.0, -6.0, -4.0)).departures, now).isEmpty(), "never three trains long gone, all \"Now\"")
    }

    /** The page follows the board, but only for this line at this stop. */
    @Test fun aLinesPageReadsTheBoardAgain() {
        val opened = line(leaving = doubleArrayOf(1.0))
        val fresh = line(leaving = doubleArrayOf(12.0))
        val elsewhere = line(stop = "Oxford Circus Underground Station", leaving = doubleArrayOf(5.0))
        fun latest(opened: NearbyLine?, board: List<NearbyLine>?) = NearbyLines.latest(fresh.id, fresh.stopName, opened, board)
        assertEquals(fresh, latest(opened, listOf(fresh)))
        assertEquals(opened, latest(opened, listOf(elsewhere)), "you moved and the board is about another stop")
        assertEquals(opened, latest(opened, null))
        assertEquals(null, latest(null, listOf(elsewhere)), "opened before Android closed the app")
    }

    @Test fun aLinesPageIsNamedForItsLine() {
        assertEquals(NearbyLines.Title.Line("Victoria"), NearbyLines.title(line(), stopLetter = null))
        assertEquals(NearbyLines.Title.Bus("73"), NearbyLines.title(line("73", mode = LegMode.bus), stopLetter = null))
        assertEquals(NearbyLines.Title.Stop("G"), NearbyLines.title(line("73", mode = LegMode.bus), stopLetter = "G"))
        assertEquals(NearbyLines.Title.Name("Thameslink"), NearbyLines.title(line("Thameslink", mode = LegMode.rail), stopLetter = null))
        assertEquals(NearbyLines.Title.Name("Victoria line"), NearbyLines.title(line("Victoria line"), stopLetter = null), "never \"Victoria line line\"")
    }

    // One request a minute

    private inner class Wire : HttpTransport {
        var asked = 0
        var at: Instant = now
        var fails: Exception? = null
        val store = DepartureStore(DepartureProvider(HTTP(this, "test")), clock = { at })
        override suspend fun send(request: HttpRequest): HttpResponse {
            asked++
            fails?.let { throw it }
            return HttpResponse(200, Fixtures.bytes("transitous-nearby.json"))
        }
    }

    @Test fun comingBackAsksOnceAMinuteAtMost() = runTest {
        val wire = Wire()
        assertTrue(wire.store.canLoadNearby(here))
        wire.store.loadNearby(here)
        wire.store.loadNearby(here)
        assertEquals(1, wire.asked)
        assertFalse(wire.store.canLoadNearby(here), "Refresh waits with it")
        assertFalse(wire.store.canLoadNearby(null), "and where you are isn't known to have changed")
        wire.at = now.plusSeconds(61)
        assertTrue(wire.store.canLoadNearby(here))
        wire.store.loadNearby(here)
        assertEquals(2, wire.asked)
    }

    @Test fun aServerThatFailedIsLeftAMinuteToo() = runTest {
        for (error in listOf(SocketTimeoutException("timeout"), ProviderError.Http(503))) {
            val wire = Wire().apply { fails = error }
            wire.store.loadNearby(here)
            wire.store.loadNearby(here)
            assertEquals(1, wire.asked, "$error")
            assertIs<Loadable.Failed>(wire.store.nearby)
            wire.at = now.plusSeconds(61)
            wire.fails = null
            wire.store.loadNearby(here)
            assertNotNull(wire.store.nearby?.value)
        }
    }

    /** With no signal the server was never asked: Try again works as soon as there is some. */
    @Test fun noSignalIsNotARequest() = runTest {
        val wire = Wire().apply { fails = UnknownHostException("api.transitous.org") }
        wire.store.loadNearby(here)
        assertEquals(Loadable.Failed(Loadable.Reason.offline), wire.store.nearby)
        assertTrue(wire.store.canLoadNearby(here))
        wire.fails = null
        wire.store.loadNearby(here)
        assertNotNull(wire.store.nearby?.value)
    }

    @Test fun aFailureKeepsTheBoardItHad() = runTest {
        val wire = Wire()
        wire.store.loadNearby(here)
        wire.at = now.plusSeconds(61)
        wire.fails = SocketTimeoutException("timeout")
        wire.store.loadNearby(here)
        assertEquals(2, wire.asked)
        assertNotNull(wire.store.nearby?.value)
    }

    @Test fun somewhereElseIsAnotherBoard() = runTest {
        val wire = Wire()
        wire.store.loadNearby(here)
        assertTrue(wire.store.canLoadNearby(Coordinate(51.5330, -0.1238)))
        wire.store.loadNearby(Coordinate(51.5330, -0.1238)) // 245 m on
        assertEquals(2, wire.asked)
    }
}
