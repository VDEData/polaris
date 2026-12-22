package polaris.engine

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import polaris.engine.MultiBusFixture.after
import polaris.engine.MultiBusFixture.also380
import polaris.engine.MultiBusFixture.arrivalLines
import polaris.engine.MultiBusFixture.arrivalsJson
import polaris.engine.MultiBusFixture.asked
import polaris.engine.MultiBusFixture.busLeg
import polaris.engine.MultiBusFixture.http
import polaris.engine.MultiBusFixture.json
import polaris.engine.MultiBusFixture.prediction
import polaris.engine.MultiBusFixture.routeJson
import polaris.engine.MultiBusFixture.stopA
import polaris.engine.MultiBusFixture.t0
import java.io.IOException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The live map follows every bus that would do for a ride, over TfL's answers as they come and go.
 * From MultiBusTests.swift. The clock is the test's own, so half a minute takes no time.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class MultiBusTest {
    private val asked = mutableListOf<String>()
    private val timesAsked get() = asked.filter { it.endsWith("/Arrivals") }

    private val watch244 = assertNotNull(BusWatch.fromLeg(busLeg("244")))
    private val watchBoth = assertNotNull(BusWatch.fromLeg(busLeg("244"), extraLines = listOf(also380)))

    private val bus380 = arrayOf(prediction("BUS380", "380", 0, 60, "Belmarsh"), prediction("BUS380", "380", 1, 180, "Belmarsh"),
        prediction("BUS380", "380", 2, 540, "Belmarsh"), prediction("BUS380", "380", 3, 900, "Belmarsh"))
    private val bus244 = arrayOf(prediction("BUS244", "244", 0, 200), prediction("BUS244", "244", 1, 360), prediction("BUS244", "244", 3, 1080))

    private fun times(request: HttpRequest): HttpResponse =
        json(arrivalsJson(*(bus380 + bus244).filter { it.lineID in request.arrivalLines!! }.toTypedArray()))

    private fun route(request: HttpRequest): HttpResponse {
        val (_, line, _, _, direction) = request.asked.split("/")
        // The other way has stops of its own, across the road and in the other order.
        return if (direction == "outbound") json(routeJson(line)) else json("""{"lineId":"$line","stopPointSequences":[]}""")
    }

    private fun TestScope.store(
        budget: TfLRequestBudget = TfLRequestBudget(limit = 1000),
        answer: suspend (HttpRequest) -> HttpResponse = { if (it.arrivalLines != null) times(it) else route(it) },
    ) = LiveBusStore(
        http { asked += it.asked; answer(it) }, budget,
        clock = { after(currentTime / 1000.0) }, dispatcher = StandardTestDispatcher(testScheduler),
    )

    private fun TestScope.follow(store: LiveBusStore, watch: BusWatch): Job =
        backgroundScope.launch { store.run(watch) { null } }.also { runCurrent() }

    private fun TestScope.passTime(seconds: Double) { advanceTimeBy((seconds * 1000).toLong()); runCurrent() }

    private fun LiveBusStore.onMap() = rendered.value.buses.map { it.lineName }.toSet()

    @Test fun a380InThreeMinutesShowsAlongsideThePlanned244InSix() = runTest {
        val store = store()
        follow(store, watchBoth)
        assertEquals(listOf("Line/244,380/Arrivals"), timesAsked)
        val sheet = store.sheet.value
        assertEquals(listOf("380", "244"), sheet.approaching.map { it.lineName })
        assertFalse(sheet.isLoading)
        assertNull(sheet.problem)
        assertEquals(listOf(false, true), sheet.approaching.map { it.isYours }, "yours is still the one you planned")
        assertEquals(setOf("244", "380"), store.onMap())
        assertEquals(listOf("244" to false, "380" to true), store.polylines.value.map { it.lineID to it.isDashed })
        val road = store.polylines.value.first().points
        assertEquals(0.055, road.first().longitude, 1e-6)
        assertEquals(0.085, road.last().longitude, 1e-6, "the ride too, not only the way in")
        assertEquals(listOf("tfl-BUS380", "tfl-BUS244"), assertNotNull(store.ride.value).departures(busLeg("244"), after(0)).map { it.id })
    }

    /** iOS holds back every line for half a minute after any request; here each line keeps its own half minute. */
    @Test fun findingMoreLinesKeepsTheBusOnTheMapAndAsksOnlyForTheNewOne() = runTest {
        val store = store()
        val first = follow(store, watch244)
        passTime(10.0)
        first.cancel()
        backgroundScope.launch { store.run(watchBoth) { null } }
        while (timesAsked.size < 2) {
            assertTrue("244" in store.onMap(), "the 244 never leaves the map")
            assertTrue(testScheduler.currentTime < 11_000)
            advanceTimeBy(1)
        }
        runCurrent()
        assertEquals(setOf("244", "380"), store.onMap())
        assertEquals(listOf("Line/244/Arrivals", "Line/380/Arrivals"), timesAsked)
        assertEquals(1, asked.count { it == "Line/244/Route/Sequence/outbound" })
        passTime(30.0)
        assertEquals(listOf("Line/244/Arrivals", "Line/380/Arrivals", "Line/244,380/Arrivals"), timesAsked)
    }

    @Test fun aLineWhoseRouteCouldNotBeFetchedJoinsOnALaterRound() = runTest {
        var isDown = true
        val store = store { if ("380/Route" in it.asked && isDown) throw IOException("no signal") else if (it.arrivalLines != null) times(it) else route(it) }
        follow(store, watchBoth)
        assertEquals(setOf("244"), store.onMap())
        assertEquals(listOf("244"), store.sheet.value.approaching.map { it.lineName })
        isDown = false
        passTime(30.0)
        assertEquals(setOf("244", "380"), store.onMap())
        assertEquals(2, store.polylines.value.size)
    }

    @Test fun oneWayFailingIsNotTheSameAsNoRoute() = runTest {
        // One way answers and doesn't do the ride; the other can't be reached the first time.
        var isDown = true
        val store = store {
            when {
                it.arrivalLines != null -> times(it)
                "380/Route/Sequence/outbound" in it.asked && isDown -> HttpResponse(503, ByteArray(0))
                else -> route(it)
            }
        }
        follow(store, watchBoth)
        assertEquals(setOf("244"), store.onMap())
        isDown = false
        passTime(30.0)
        assertEquals(setOf("244", "380"), store.onMap())
        assertEquals(1, asked.count { it == "Line/380/Route/Sequence/inbound" })
    }

    @Test fun aLineTfLHasNoRouteForIsLeftAlone() = runTest {
        val store = store { if ("380/Route" in it.asked) HttpResponse(404, ByteArray(0)) else if (it.arrivalLines != null) times(it) else route(it) }
        follow(store, watchBoth)
        assertNull(store.sheet.value.problem)
        passTime(65.0)
        assertEquals(2, asked.count { "380/Route" in it }, "once each way")
        assertEquals(listOf("Line/244,380/Arrivals", "Line/244/Arrivals", "Line/244/Arrivals"), timesAsked)

        asked.clear()
        val none = store { if (it.arrivalLines != null) json("[]") else HttpResponse(404, ByteArray(0)) }
        follow(none, watch244)
        assertEquals(LiveBusStore.PROBLEM_NO_TIMES, none.sheet.value.problem)
        assertFalse(none.sheet.value.isLoading)
    }

    @Test fun thePlannedLineShowsWhileTheOthersAreStillLookedFor() = runTest {
        val gate = CompletableDeferred<Unit>()
        val store = store { if ("380/Route" in it.asked) gate.await(); if (it.arrivalLines != null) times(it) else route(it) }
        follow(store, watchBoth)
        assertEquals(setOf("244"), store.onMap())
        assertEquals(listOf("244"), store.sheet.value.approaching.map { it.lineName })
        assertTrue(store.sheet.value.isLoading, "there may be more to come")
        gate.complete(Unit)
        runCurrent()
        assertEquals(setOf("244", "380"), store.onMap())
        assertFalse(store.sheet.value.isLoading)
        assertEquals(1, timesAsked.size, "its times came with the first request")
    }

    @Test fun theOtherLinesAreLookedForSideBySide() = runTest {
        val gate = CompletableDeferred<Unit>()
        val store = store { if (it.arrivalLines == null) gate.await(); if (it.arrivalLines != null) times(it) else route(it) }
        val more = listOf("380", "178", "96", "422", "161").map { also380.copy(line = it) }
        val watch = assertNotNull(BusWatch.fromLeg(busLeg("244"), extraLines = more))
        follow(store, watch)
        assertEquals(listOf("96", "178", "380", "422"), watch.alternatives.map { it.lineID })
        assertEquals(watch.allLines.map { it.lineID }.toSet(), asked.filter { "/Route/" in it }.map { it.split("/")[1] }.toSet())
    }

    @Test fun whenRequestsRunShortThePlannedLineGoesFirst() = runTest {
        val budget = TfLRequestBudget(limit = 3) { after(currentTime / 1000.0) }
        val store = store(budget)
        follow(store, watchBoth)
        assertEquals(setOf("Line/244/Route/Sequence/inbound", "Line/244/Route/Sequence/outbound", "Line/244,380/Arrivals"), asked.toSet())
        assertEquals(listOf("244"), store.sheet.value.approaching.map { it.lineName })
        passTime(61.0)
        assertEquals(setOf("244", "380"), store.onMap())
    }

    @Test fun whenTfLGoesQuietTheBusesStayPutWithoutMinutesUntilItAnswers() = runTest {
        var isDown = false
        val store = store { if (it.arrivalLines != null && isDown) throw IOException("no signal") else if (it.arrivalLines != null) times(it) else route(it) }
        follow(store, watchBoth)
        isDown = true
        passTime(119.0)
        assertTrue(store.rendered.value.buses.none { it.isStale })
        assertEquals(LiveBusStore.PROBLEM_UNREACHABLE, store.sheet.value.problem)
        passTime(3.0)
        val quiet = store.rendered.value.buses
        assertEquals(setOf("244", "380"), quiet.map { it.lineName }.toSet())
        assertTrue(quiet.all { it.isStale && it.dueAtBoarding == null && it.stopsAway == null })
        // With no times to go by, nobody can say which could be caught: yours, or all of them.
        store.mark(LiveBusStore.Marks(yours = "BUS244", reach = BusReach.of(ready = after(180), now = after(122))))
        assertEquals(setOf("BUS244"), store.rendered.value.buses.map { it.id }.toSet())
        store.mark(null)
        assertEquals(quiet.map { it.id }, store.rendered.value.buses.map { it.id })
        passTime(170.0)
        assertEquals(quiet, store.rendered.value.buses, "a bus isn't moved on by times nobody stands behind")
        passTime(10.0)
        assertEquals(emptyList(), store.rendered.value.buses, "five minutes on, it could be anywhere")
        assertEquals(emptyList(), store.sheet.value.approaching)
        assertEquals(LiveBusStore.PROBLEM_UNREACHABLE, store.sheet.value.problem)
        isDown = false
        passTime(30.0)
        val back = store.rendered.value.buses
        assertTrue(back.isNotEmpty() && back.none { it.isStale })
        assertNotNull(back.first { it.id == "BUS244" }.dueAtBoarding)
        assertNull(store.sheet.value.problem)
    }

    // A route's page

    /**
     * One line's times kept up don't vouch for another's that stopped coming: its buses leave the
     * map, and Go doesn't find you on one where it was two minutes ago.
     */
    @Test fun aLineTfLStoppedAnsweringForIsNotFreshBecauseAnotherIs() = runTest {
        fun due(line: String) = arrayOf(prediction("BUS$line", line, 1, 200), prediction("BUS$line", line, 2, 600))
        var isDown = false
        val http = http {
            asked += it.asked
            val lines = it.arrivalLines
            when {
                lines == null -> route(it)
                "380" in lines && isDown -> throw IOException("timed out")
                else -> json(arrivalsJson(*lines.flatMap { line -> due(line).toList() }.toTypedArray()))
            }
        }
        val clock = { after(currentTime / 1000.0) }
        val feed = TfLBusFeed(http, TfLRequestBudget(1000), clock, StandardTestDispatcher(testScheduler))
        val store = LiveBusStore(http, clock = clock, dispatcher = StandardTestDispatcher(testScheduler), feed = feed)
        val rides = RideTimes(feed)
        // The 244 is asked about for a card on the list too, so the 380 is left to be asked about alone.
        rides.refresh(listOf(watch244), null, clock())
        passTime(10.0)
        follow(store, watchBoth)
        assertEquals(setOf("BUS244", "BUS380"), store.rendered.value.buses.map { it.id }.toSet())
        isDown = true
        repeat(4) {
            passTime(if (it == 0) 21.0 else 30.0)
            rides.refresh(listOf(watch244), null, clock())
        }
        passTime(12.0)
        assertEquals(listOf("Line/244/Arrivals", "Line/380/Arrivals"), timesAsked.takeLast(2))
        assertEquals(listOf("BUS244"), store.rendered.value.buses.map { it.id })
        assertFalse(store.rendered.value.buses.single().isStale)
        val known = assertNotNull(store.ride.value)
        assertTrue(known.isFresh(clock()))
        val there = known.buses(known.lines.last(), clock()).single()
        assertEquals("BUS380", there.id)
        assertNull(known.yours(there.coordinate, last = "BUS380", chosen = "BUS380", now = clock())?.takeIf { it.second.id == "BUS380" })
    }

    /** One that turns before your stop off isn't one of yours coming: it's on a line's own map with no time on it, and not on a route's. */
    @Test fun aBusThatTurnsBackSaysNoTimeOnTheMap() = runTest {
        val short = arrayOf(prediction("SHORT", "244", 1, 120), prediction("SHORT", "244", 2, 400))
        val onItsWay = arrayOf(prediction("BUS244", "244", 1, 200), prediction("BUS244", "244", 3, 920))
        val store = store { if (it.arrivalLines != null) json(arrivalsJson(*short, *onItsWay)) else route(it) }
        follow(store, watch244)
        val drawn = store.rendered.value.buses.associateBy { it.id }
        assertEquals(after(200), drawn["BUS244"]?.dueAtBoarding)
        assertNotNull(drawn["SHORT"])
        assertNull(drawn["SHORT"]?.dueAtBoarding)
        store.mark(LiveBusStore.Marks(yours = "BUS244"))
        assertEquals(listOf("BUS244"), store.rendered.value.buses.map { it.id })
    }

    /** Half an hour from the stop, the bus a minute away from it is nobody's. */
    @Test fun aBusYouCantBeThereForIsNotOnTheMap() {
        fun bus(id: String, due: Int?) = LiveBusStore.DrawnBus(id, "244", "244", stopA, null, "",
            dueAtBoarding = due?.let { after(it * 60) }, stopsAway = due?.let { 3 }, isYours = false, isSelected = false, waiting = false)
        val all = listOf(bus("a", 1), bus("b", 9), bus("c", 26), bus("d", 28), bus("past", null))
        val reach = BusReach.of(ready = after(27 * 60), now = t0)
        assertTrue(reach.canCatch(after(26 * 60)) && !reach.canCatch(after(26 * 60 - 1)), "a minute late is worth hurrying for")
        assertEquals(reach, BusReach.of(ready = after(27 * 60 + 29), now = t0), "the map isn't told of every second")
        fun shown(yours: String? = null, selected: String? = null, reach: BusReach? = null) = LiveBusStore.catchable(all, yours, selected, reach).map { it.id }
        assertEquals(listOf("c", "d"), shown(reach = reach))
        assertEquals(listOf("a", "b", "c", "d"), shown(yours = "b", selected = "a", reach = reach))
        assertEquals(listOf("a", "b", "c", "d"), shown(), "with nothing to say when you'd be there, all still coming")
    }

    /** In Go the one a minute away goes from the map while you walk, and is back with no new question once it's yours. */
    @Test fun inGoTheBusYouCantBeThereForGoesFromTheMap() = runTest {
        val aMinuteAway = arrayOf(prediction("BUS244", "244", 1, 60), prediction("BUS244", "244", 3, 780))
        val store = store { if (it.arrivalLines != null) json(arrivalsJson(*bus380, *aMinuteAway)) else route(it) }
        follow(store, watchBoth.copy(isGoMode = true))
        fun drawn() = store.rendered.value.buses.map { it.id }.toSet()
        assertEquals(setOf("BUS380", "BUS244"), drawn())
        val asked = asked.size
        val reach = BusReach.of(ready = after(180), now = t0)
        store.mark(LiveBusStore.Marks(yours = "BUS380", reach = reach))
        assertEquals(setOf("BUS380"), drawn())
        passTime(2.0)
        assertEquals(setOf("BUS380"), drawn())
        store.mark(LiveBusStore.Marks(yours = "BUS244", reach = reach))
        assertEquals(setOf("BUS380", "BUS244"), drawn())
        // Before it's known which is yours, the plan's own time still picks one, and it stays.
        store.mark(LiveBusStore.Marks(reach = BusReach.of(ready = after(3660), now = t0)))
        assertEquals(mapOf("BUS244" to true), store.rendered.value.buses.associate { it.id to it.isYours })
        assertEquals(asked, this@MultiBusTest.asked.size, "nothing more is asked of TfL for it")
    }

    /**
     * Pulling in as its time passes, with TfL's next answer still to come: it's at the stop saying it's
     * due, on the map as in the departures, for as long as they list it.
     */
    @Test fun aBusDueNowStaysAtTheStopUntilTfLSaysItHasLeft() = runTest {
        var isDown = false
        // The second is listed no further than your stop.
        val dueNow = arrayOf(prediction("BUS380", "380", 1, 15, "Belmarsh"), prediction("BUS380", "380", 2, 300, "Belmarsh"), prediction("LAST", "380", 1, 15, "Belmarsh"))
        val store = store { if (it.arrivalLines == null) route(it) else if (isDown) throw IOException("no signal") else json(arrivalsJson(*dueNow, *bus244)) }
        follow(store, watchBoth.copy(isGoMode = true, alighting = null, alternatives = watchBoth.alternatives.map { it.copy(alighting = null) }))
        store.mark(LiveBusStore.Marks(yours = "BUS244", reach = BusReach.of(ready = t0, now = t0)))
        isDown = true
        fun drawn(id: String) = store.rendered.value.buses.firstOrNull { it.id == id }
        fun listed() = assertNotNull(store.ride.value).approaching(after(currentTime / 1000.0)).map { it.vehicleID }.toSet()
        passTime(16.0)
        for (id in listOf("BUS380", "LAST")) {
            val bus = assertNotNull(drawn(id), id)
            assertEquals(after(15), bus.dueAtBoarding)
            assertEquals(0, bus.stopsAway)
            assertTrue(bus.coordinate.distance(stopA) < 5, "at the stop, not ${bus.coordinate.distance(stopA)} m from it")
        }
        assertEquals(setOf("BUS380", "LAST", "BUS244"), listed())
        passTime(56.0)
        assertTrue(assertNotNull(drawn("BUS380")).coordinate.distance(stopA) < 5, "it doesn't creep on, or back")
        passTime(6.0)
        assertEquals(listOf("BUS244"), store.rendered.value.buses.map { it.id }, "nobody can say after a minute")
        assertEquals(setOf("BUS244"), listed())
    }

    /** On it, it leaves the stop with you: nobody is waiting for TfL to say so. */
    @Test fun aboardYoursIsNotKeptAtTheStopItHasLeft() = runTest {
        val store = store { if (it.arrivalLines != null) json(arrivalsJson(prediction("BUS244", "244", 1, 15), prediction("BUS244", "244", 3, 735))) else route(it) }
        follow(store, watch244.copy(isGoMode = true))
        store.mark(LiveBusStore.Marks(yours = "BUS244", isAboard = true))
        passTime(29.0)
        assertTrue(store.rendered.value.buses.single().coordinate.distance(stopA) > 15)
    }

    /** Boarding a stop after the first: of the buses yet to start only the next is there, with yours and one you've tapped. */
    @Test fun theBusesYetToStartDontPileUp() = runTest {
        fun waiting(id: String, minutes: Int) = arrayOf(prediction(id, "244", 0, minutes * 60 - 120), prediction(id, "244", 1, minutes * 60), prediction(id, "244", 3, minutes * 60 + 720))
        val coming = arrayOf(prediction("COMING", "244", 1, 100), prediction("COMING", "244", 3, 820))
        val store = store { if (it.arrivalLines != null) json(arrivalsJson(*coming, *waiting("A", 9), *waiting("B", 17), *waiting("C", 25))) else route(it) }
        fun drawn() = store.rendered.value.buses.map { it.id }.toSet()
        for (watch in listOf(watch244, watchBoth)) {
            follow(store, watch)
            store.mark(LiveBusStore.Marks(yours = "COMING"))
            passTime(2.0)
            assertEquals(setOf("COMING", "A"), drawn())
            store.mark(LiveBusStore.Marks(yours = "B"))
            passTime(2.0)
            assertEquals(setOf("COMING", "A", "B"), drawn(), "yours is always there")
            store.selectBus("C")
            passTime(2.0)
            assertEquals(setOf("COMING", "A", "B", "C"), drawn())
            store.selectBus(null)
            passTime(2.0)
            // Asked for by its row in a list, one that isn't drawn is still somewhere.
            assertEquals(setOf("COMING", "A", "B"), drawn())
            assertEquals(0.055, assertNotNull(store.whereIs("C")).longitude, 1e-6)
            assertNull(store.whereIs("gone"))
            store.mark(null)
            store.clear()
        }
        // A line's own page has them all.
        follow(store, watch244)
        assertEquals(setOf("COMING", "A", "B", "C"), drawn())
    }

    /** With the whole route in view and no bus of yours on the road, the way in to the stop is only a smudge beside it. */
    @Test fun theRoadInIsDrawnForYourBus() = runTest {
        val store = store { if (it.arrivalLines != null) json(arrivalsJson(*bus380)) else route(it) }
        follow(store, watchBoth)
        store.mark(LiveBusStore.Marks(isWholeRoute = true))
        assertTrue(!store.rendered.value.showsRoad)
        passTime(2.0)
        assertTrue(!store.rendered.value.showsRoad)
        store.mark(LiveBusStore.Marks(yours = "NOTSEEN", isWholeRoute = true))
        assertTrue(!store.rendered.value.showsRoad, "it isn't on the road yet")
        store.mark(LiveBusStore.Marks(yours = "BUS380", isWholeRoute = true))
        assertTrue(store.rendered.value.showsRoad)
        // At the stop's own view, and in Go, it's what the map is about.
        store.mark(LiveBusStore.Marks())
        assertTrue(store.rendered.value.showsRoad)
        assertEquals(watchBoth.boarding, store.rendered.value.stop)
        store.mark(null)
        assertTrue(store.rendered.value.showsRoad)
        assertNull(store.rendered.value.stop, "a stop's own map keeps its minutes where they are")
    }

    /** The page's own pick is the one marked, and moves without the ride being followed afresh. The others you could catch stay. */
    @Test fun thePagesPickIsTheOneMarked() = runTest {
        val onItsWay = arrayOf(prediction("BUS244", "244", 1, 60), prediction("BUS244", "244", 3, 780))
        val store = store { if (it.arrivalLines != null) json(arrivalsJson(*bus380, *onItsWay)) else route(it) }
        follow(store, watchBoth)
        assertEquals("BUS244", store.rendered.value.buses.single { it.isYours }.id, "by the plan's time, with nothing else said")
        val asked = asked.size
        store.mark(LiveBusStore.Marks(yours = "BUS380", isWholeRoute = true))
        assertEquals(mapOf("BUS380" to true, "BUS244" to false), store.rendered.value.buses.associate { it.id to it.isYours })
        store.selectBus("BUS244")
        assertEquals(listOf("BUS244"), store.rendered.value.buses.filter { it.isSelected }.map { it.id })
        store.selectBus(null)
        passTime(2.0)
        assertEquals(mapOf("BUS380" to true, "BUS244" to false), store.rendered.value.buses.associate { it.id to it.isYours })
        // Its departures open, close in: the same buses.
        store.mark(LiveBusStore.Marks(yours = "BUS380"))
        assertEquals(setOf("BUS380", "BUS244"), store.rendered.value.buses.map { it.id }.toSet())
        assertEquals(asked, this@MultiBusTest.asked.size, "nothing more is asked of TfL for it")
    }

    /** One you'd run for says so on the map, till you're at the stop. On your bus the other goes, and is there while yours isn't known. */
    @Test fun aRunIsMarkedOnTheMapAndAboardOnlyYoursIsThere() = runTest {
        val store = store { if (it.arrivalLines != null) json(arrivalsJson(*bus380, prediction("BUS244", "244", 1, 360), prediction("BUS244", "244", 3, 1080))) else route(it) }
        follow(store, watchBoth.copy(isGoMode = true))
        fun runs() = store.rendered.value.buses.associate { it.id to it.needsRun }
        store.mark(LiveBusStore.Marks(yours = "BUS244", reach = BusReach.of(ready = after(300), run = 150.0, now = t0)))
        assertEquals(mapOf("BUS380" to true, "BUS244" to false), runs())
        assertTrue(!store.rendered.value.isAboard)
        store.mark(LiveBusStore.Marks(yours = "BUS244", reach = BusReach.of(ready = t0, now = t0)))
        assertEquals(mapOf("BUS380" to false, "BUS244" to false), runs())
        store.mark(LiveBusStore.Marks(yours = "BUS244", isAboard = true))
        assertEquals(mapOf("BUS244" to false), runs())
        assertTrue(store.rendered.value.isAboard)
        passTime(2.0)
        assertEquals(setOf("BUS244"), store.rendered.value.buses.map { it.id }.toSet())
        store.mark(LiveBusStore.Marks(isAboard = true))
        assertEquals(setOf("BUS380", "BUS244"), store.rendered.value.buses.map { it.id }.toSet(), "either may be the one you're on")
    }

    /** TfL stops answering on the way to the stop: yours stays where it was, still yours, though the page can't say which it is any more. */
    @Test fun withNoWordFromTfLTheMapKeepsYours() = runTest {
        var isDown = false
        val store = store {
            if (it.arrivalLines == null) route(it)
            else if (isDown) throw IOException("down")
            else json(arrivalsJson(*bus380, prediction("BUS244", "244", 1, 360), prediction("BUS244", "244", 3, 1080)))
        }
        for (isGo in listOf(false, true)) {
            isDown = false
            follow(store, watchBoth.copy(isGoMode = isGo))
            val reach = BusReach.of(ready = after(currentTime / 1000.0 + 60), now = after(currentTime / 1000.0))
            store.mark(LiveBusStore.Marks(yours = "BUS244", reach = reach))
            isDown = true
            passTime(BusSnapshot.FRESH_SECONDS + 20.0)
            assertTrue(store.rendered.value.buses.all { it.isStale })
            store.mark(LiveBusStore.Marks(held = "BUS244".takeIf { isGo }, reach = reach))
            assertEquals(listOf("BUS244" to true), store.rendered.value.buses.map { it.id to it.isYours }, "Go: $isGo")
            store.mark(null)
        }
    }

    /** A stop's own map says when every bus is due, so the map is told whose buses these are. */
    @Test fun theMapKnowsARoutesBusesFromAStops() = runTest {
        val store = store { if (it.arrivalLines != null) json(arrivalsJson(*bus380)) else route(it) }
        follow(store, watchBoth)
        assertTrue(!store.rendered.value.isRoute)
        store.mark(LiveBusStore.Marks())
        assertTrue(store.rendered.value.isRoute)
        passTime(2.0)
        assertTrue(store.rendered.value.isRoute)
        store.mark(null)
        assertTrue(!store.rendered.value.isRoute)
        // In Go nothing says which is yours until it's known, and it's still your route.
        follow(store, watchBoth.copy(isGoMode = true))
        assertTrue(store.rendered.value.isRoute)
    }

    @Test fun aBusKeepsMovingAsTfLDropsTheStopsBehindIt() = runTest {
        // Slow to the first stop, then quicker: the stops ahead are no guide to the stretch it's on.
        val calls = listOf(5, 185, 245, 305).mapIndexed { stop, at -> prediction("BUS", "244", stop, at) }
        val store = store { request ->
            if (request.arrivalLines == null) route(request)
            else json(arrivalsJson(*calls.filter { it.expected > after(currentTime / 1000.0) }.toTypedArray()))
        }
        follow(store, watch244)
        passTime(8.0)
        val steps = (1..150).map {
            val before = store.rendered.value.buses.single().coordinate
            passTime(1.6)
            before.distance(store.rendered.value.buses.single().coordinate)
        }
        // About 700 m from stop to stop: 6 m in 1.6 s at first, then 19 m.
        assertTrue(steps.min() > 4.0, "it stalled: ${steps.min()} m")
        assertTrue(steps.max() < 25.0, "it lurched: ${steps.max()} m")
    }

    @Test fun theSameRideOpenedAgainAsksNothingNew() = runTest {
        val store = store()
        follow(store, watchBoth).cancel()
        runCurrent()
        val before = asked.size
        store.clear()
        passTime(5.0)
        follow(store, watchBoth)
        assertEquals(before, asked.size)
        assertEquals(setOf("244", "380"), store.onMap())
        passTime(24.9)
        assertEquals(before, asked.size)
        passTime(0.2)
        assertEquals(listOf("Line/244,380/Arrivals", "Line/244,380/Arrivals"), timesAsked, "asked again as soon as it's worth it")
    }

    @Test fun anInterruptedWatchAsksAgainAtOnce() = runTest {
        val store = store { if (timesAsked.size == 1 && it.arrivalLines != null) CompletableDeferred<Unit>().await(); if (it.arrivalLines != null) times(it) else route(it) }
        follow(store, watch244).cancel()
        runCurrent()
        passTime(1.0)
        follow(store, watch244)
        assertEquals(2, timesAsked.size)
        assertEquals(setOf("244"), store.onMap())
    }

    @Test fun aStopAndARideShareWhatTfLSaid() = runTest {
        val store = store { request ->
            when {
                "StopPoint" in request.asked -> json("""[{"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound","destinationName":"Abbey Wood","expectedArrival":"${after(360)}"}]""")
                request.arrivalLines != null -> times(request)
                else -> route(request)
            }
        }
        val ride = follow(store, watch244)
        passTime(10.0)
        ride.cancel()
        val stop = BusStop.of("244-s1", "Woolwich", coordinate = stopA, lines = listOf("244"))
        backgroundScope.launch { store.runStop(BusStopWatch(stop, "244")) { null } }
        runCurrent()
        assertEquals("BUS244", store.rendered.value.buses.single().id)
        assertEquals(listOf("Line/244/Arrivals"), asked.filter { it.startsWith("Line/") && it.endsWith("/Arrivals") })
        assertEquals(1, asked.count { it == "Line/244/Route/Sequence/outbound" })
    }

    @Test fun aStopsBusesStayPutToo() = runTest {
        var isDown = false
        var opened = 0.0
        val store = store { request ->
            when {
                isDown -> throw IOException("no signal")
                "StopPoint" in request.asked -> json("""[{"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound","destinationName":"Abbey Wood","expectedArrival":"${after(opened + 150)}"}]""")
                request.arrivalLines != null || "Vehicle" in request.asked ->
                    json(arrivalsJson(prediction("BUS244", "244", 0, opened + 20), prediction("BUS244", "244", 1, opened + 150), prediction("BUS244", "244", 3, opened + 700)))
                else -> route(request)
            }
        }
        for (filter in listOf(null, "244")) {
            isDown = false
            opened = currentTime / 1000.0
            val job = backgroundScope.launch { store.runStop(BusStopWatch(BusStop.of("244-s1", "Woolwich", coordinate = stopA, lines = listOf("244")), filter)) { null } }
            runCurrent()
            assertFalse(store.rendered.value.buses.single().isStale)
            isDown = true
            passTime(125.0)
            val quiet = store.rendered.value.buses.single()
            assertTrue(quiet.isStale && quiet.dueAtBoarding == null, "filter $filter")
            passTime(200.0)
            assertEquals(quiet, store.rendered.value.buses.single())
            assertEquals(LiveBusStore.PROBLEM_UNREACHABLE, store.sheet.value.problem)
            job.cancel()
            store.clear()
            runCurrent()
        }
    }

    @Test fun aTappedBusIsMarkedAtOnce() = runTest {
        val store = store()
        follow(store, watchBoth)
        store.selectBus("BUS380")
        assertEquals(listOf("BUS380"), store.rendered.value.buses.filter { it.isSelected }.map { it.id })
        assertEquals("380", store.sheet.value.selectedBus?.lineName)
        passTime(2.0)
        assertEquals("BUS380", store.sheet.value.selectedBus?.id)
        store.selectBus(null)
        assertTrue(store.rendered.value.buses.none { it.isSelected })
        assertNull(store.sheet.value.selectedBus)
    }

    @Test fun anotherLinesStopIsNamedOnlyWhenItIsNotYours() = runTest {
        val store = store()
        follow(store, watchBoth)
        assertTrue(store.sheet.value.approaching.all { it.otherStop == null })
        // The ride starts about 55 m short of the stop both routes call at.
        val down = busLeg("244").let { it.copy(path = listOf(stopA.copy(longitude = 0.0642)) + it.path.drop(1)) }
        val other = store()
        follow(other, assertNotNull(BusWatch.fromLeg(down, extraLines = listOf(also380))))
        val stops = other.sheet.value.approaching.associate { it.lineName to it.otherStop?.letter }
        assertEquals(mapOf("380" to "K", "244" to null), stops)
        // What's 55 m off by two sources' reckoning is no walk on.
        assertTrue(other.sheet.value.approaching.all { bus -> bus.stop?.let { assertNotNull(down.stop).walk(it) } == 0.0 })
    }
}
