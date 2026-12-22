package polaris.engine

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import polaris.engine.MultiBusFixture.arrivalLines
import polaris.engine.MultiBusFixture.asked
import polaris.engine.MultiBusFixture.json
import polaris.engine.PlannedTripFixture.at
import polaris.engine.PlannedTripFixture.bus
import polaris.engine.PlannedTripFixture.home
import polaris.engine.PlannedTripFixture.minutes
import polaris.engine.PlannedTripFixture.off
import polaris.engine.PlannedTripFixture.stop
import polaris.engine.PlannedTripFixture.t0
import polaris.engine.RideTimes.State
import java.io.IOException
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The planner behind the route's page: which bus it goes for, what a tap does, what it asks for and
 * how often, and that "not known" is never said as "none". From TripPlannerTests.swift and
 * LiveTimesTests.swift.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class TripPlannerTest {
    private val journey = bus()
    private val ride = journey.legs[1]

    /** TfL and Transitous, answered as told, on a clock that goes on with the test's own waits. */
    private class World(private val scope: TestScope, budget: TfLRequestBudget = TfLRequestBudget(100)) {
        private var skipped = 0L
        var now: Instant
            get() = t0.plusMillis(skipped + scope.testScheduler.currentTime)
            set(value) { skipped = value.toEpochMilli() - t0.toEpochMilli() - scope.testScheduler.currentTime }
        val asked = mutableListOf<String>()
        val boards = mutableListOf<String>()
        var failing: ((String) -> Exception?)? = null
        /** Buses due at Stop A, in minutes from t0, by vehicle and line. */
        var buses = listOf(Triple("LTZ244", "244", 8.0), Triple("LTZ380", "380", 3.0))
        /** Trains or buses off the timetable, in minutes from t0. */
        var timetable = listOf<Pair<String, Double>>()
        /** Asked for a train's departures: a board to answer with, or a failure. */
        var trains: (() -> HttpResponse)? = null

        private val http = HTTP(HttpTransport { request ->
            if ("transitous" in request.url) {
                boards += request.url
                return@HttpTransport trains?.takeIf { "mode=BUS" !in request.url }?.invoke() ?: json(stopTimes())
            }
            asked += request.asked
            failing?.invoke(request.asked)?.let { throw it }
            val lines = request.arrivalLines
            when {
                lines != null -> json(arrivals(lines))
                "outbound" in request.url -> json(MultiBusFixture.routeJson(if ("/380/" in request.url) "380" else "244"))
                else -> HttpResponse(404, ByteArray(0))
            }
        }, "test")

        val feed = TfLBusFeed(http, budget, { now }, StandardTestDispatcher(scope.testScheduler))
        val departures = DepartureStore(DepartureProvider(http), { now })
        val rides = RideTimes(feed)
        val planner = TripPlanner(departures, rides, { now })

        suspend fun refresh(watch: BusWatch) = rides.refresh(listOf(watch), null, now)

        private fun arrivals(lines: List<String>) = MultiBusFixture.arrivalsJson(*buses.filter { it.second in lines }.flatMap { (id, line, at) ->
            listOf(MultiBusFixture.prediction(id, line, 1, at * 60), MultiBusFixture.prediction(id, line, 3, (at + 12) * 60))
        }.toTypedArray())

        private fun stopTimes() = timetable.joinToString(",", """{"stopTimes":[""", "]}") { (line, at) ->
            val (leaves, there) = at(at) to at(at + 12)
            """{"tripId":"$line-$at","routeShortName":"$line","mode":"BUS","headsign":"Abbey Wood","realTime":false,
                "place":{"name":"Stop A","lat":${stop.latitude},"lon":${stop.longitude},"departure":"$leaves","scheduledDeparture":"$leaves"},
                "nextStops":[{"name":"Abbey Wood","lat":${off.latitude},"lon":${off.longitude},"arrival":"$there","scheduledArrival":"$there"}]}"""
        }
    }

    private val watch = assertNotNull(BusWatch.fromLeg(ride))

    // Taps

    @Test fun aTapTakesADepartureAndTappingItsOwnChoiceHandsItBack() = runTest {
        val world = World(this).apply { timetable = listOf("244" to 6.0, "244" to 12.0, "244" to 20.0) }
        val planner = world.planner
        world.departures.load(ride)
        fun plan() = planner.plan(journey, TimeMode.LeaveNow, world.now)
        val (a, b, c) = assertNotNull(plan().board(ride)).departures
        assertEquals(a.id, plan().service(ride)?.id)
        planner.take(b, ride, journey, TimeMode.LeaveNow)
        assertEquals(b.id, plan().service(ride)?.id)
        assertEquals(26.0, minutes(plan().journey.arrival), "and the rest of the route goes with it")
        assertEquals(true, planner.state.value.picks[ride.id]?.byYou)
        planner.take(a, ride, journey, TimeMode.LeaveNow)
        assertEquals(a.id, plan().service(ride)?.id)
        assertEquals(false, planner.state.value.picks[ride.id]?.byYou, "its own choice: free to move on when that's gone")

        // Taken, then gone: it says so, and goes for the next.
        planner.take(b, ride, journey, TimeMode.LeaveNow)
        world.now = at(14)
        val after = plan()
        assertEquals(b.id, after.lost[ride.id]?.pick?.id)
        planner.settle(after)
        assertEquals(b.id, planner.state.value.lost[ride.id]?.pick?.id)
        assertEquals(c.id, plan().service(ride)?.id)
        planner.settle(plan())
        assertEquals(b.id, planner.state.value.lost[ride.id]?.pick?.id, "still said, until you tap another")
        planner.take(c, ride, journey, TimeMode.LeaveNow)
        assertNull(planner.state.value.lost[ride.id])
    }

    @Test fun theWalkLeftCountsOnlyOnTheWay() {
        val half = Coordinate((home.latitude + stop.latitude) / 2, (home.longitude + stop.longitude) / 2)
        assertEquals(150.0, assertNotNull(TripPlanner.walkLeft(journey, half)), 5.0, "half of five minutes")
        assertNull(TripPlanner.walkLeft(journey, home), "all of it still to go: the plan's own")
        assertNull(TripPlanner.walkLeft(journey, off), "looking at it from somewhere else")
    }

    @Test fun aRouteForThisEveningKeepsItsTimetable() = runTest {
        val planner = World(this).planner
        assertEquals(1, planner.watches(bus(leaves = 20.0), t0).size)
        assertTrue(planner.watches(bus(leaves = 90.0), t0).isEmpty())
        assertNull(planner.liveState(bus(leaves = 90.0).legs[1], t0))
    }

    // The list of routes

    /** A card's times are its page's, off the same live bus. */
    @Test fun aCardGoesByTheSameBusAsItsPage() = runTest {
        val world = World(this).apply { buses = listOf(Triple("LTZ244", "244", 8.0), Triple("LTZ999", "244", 19.0)) }
        val planner = world.planner
        assertNull(planner.live(journey, TimeMode.LeaveNow, t0), "nothing live yet: the search's times stand")
        world.rides.refresh(planner.firstBuses(listOf(journey), t0), null, t0)
        fun card() = assertNotNull(planner.live(journey, TimeMode.LeaveNow, t0))
        fun page() = planner.plan(journey, TimeMode.LeaveNow, t0)
        assertEquals(page().journey.departure to page().journey.arrival, card().departure to card().arrival)
        assertEquals(22.0, minutes(card().arrival))
        assertEquals(true, card().legs[1].isRealtime)
        // Tapped on the page, it's on the card too.
        planner.take(page().board(ride)!!.departures.last(), ride, journey, TimeMode.LeaveNow)
        assertEquals(33.0, minutes(card().arrival))
        assertEquals(page().journey.arrival, card().arrival)
        val later = bus(leaves = 90.0).let { journey -> journey.copy(legs = journey.legs.map { it.copy(id = it.id + "-later") }) }
        assertNull(planner.live(later, TimeMode.LeaveNow, t0))
    }

    /** The card says what the route's page does: by its departures once they're had, and by the one you chose, whether or not anything is following it. */
    @Test fun aCardGoesByTheOneYouChose() = runTest {
        val world = World(this).apply { timetable = listOf("244" to 6.0, "244" to 16.0) }
        val planner = world.planner
        fun page() = planner.plan(journey, TimeMode.LeaveNow, world.now).journey
        assertNull(planner.live(journey, TimeMode.LeaveNow, world.now), "none had: the search's times")
        world.departures.load(ride)
        assertEquals(page().arrival, planner.live(journey, TimeMode.LeaveNow, world.now)?.arrival)
        val (a, b) = assertNotNull(planner.plan(journey, TimeMode.LeaveNow, world.now).board(ride)).departures
        planner.take(b, ride, journey, TimeMode.LeaveNow)
        val card = assertNotNull(planner.live(journey, TimeMode.LeaveNow, world.now))
        assertEquals(planner.plan(journey, TimeMode.LeaveNow, world.now).journey.arrival, card.arrival)
        assertEquals(b.expected, card.legs[1].departure)
        planner.take(a, ride, journey, TimeMode.LeaveNow)
        val own = assertNotNull(planner.live(journey, TimeMode.LeaveNow, world.now))
        assertEquals(a.expected to page().arrival, own.legs[1].departure to own.arrival)
    }

    /** The best route follows every line you could take, the rest their own alone: each new line is two more requests. */
    @Test fun theListAsksForNoMoreThanItNeeds() = runTest {
        fun route(line: String, leaves: Double = 10.0) = bus(leaves = leaves).let { journey ->
            journey.copy(legs = journey.legs.map { if (it.mode == LegMode.bus) it.copy(line = line).withAlternatives(listOf(MultiBusFixture.also380)) else it })
        }
        val watches = World(this).planner.firstBuses(listOf(route("244"), route("53"), route("244"), route("99", leaves = 80.0)), t0)
        assertEquals(listOf(listOf("244", "380"), listOf("53")), watches.map { watch -> watch.allLines.map { it.lineID } })
    }

    // One answer for the page

    @Test fun theLiveBusYouCanReachIsThePages() = runTest {
        val world = World(this).apply { buses = listOf(Triple("LTZ380", "380", 3.0), Triple("LTZ244", "244", 8.0), Triple("LTZ999", "244", 19.0)) }
        val planner = world.planner
        val journey = journey.copy(legs = journey.legs.map { if (it.id == ride.id) it.withAlternatives(listOf(MultiBusFixture.also380)) else it })
        val ride = journey.legs[1]
        assertEquals(State.loading, planner.liveState(ride, t0))
        world.rides.refresh(planner.watches(journey, t0), null, t0)
        assertEquals(State.live, planner.liveState(ride, t0))
        val plan = planner.plan(journey, TimeMode.LeaveNow, t0)
        assertEquals(listOf("380", "244", "244"), plan.board(ride)?.departures?.map { it.line })
        // Not the 380 due before you could be there.
        assertEquals("tfl-LTZ244", plan.service(ride)?.id)
        assertEquals(22.0, minutes(plan.journey.arrival))
        assertEquals(1, planner.bus(plan.service(ride), ride, t0)?.stopsAway)
        planner.take(plan.board(ride)!!.departures.last(), ride, journey, TimeMode.LeaveNow)
        assertEquals("tfl-LTZ999", planner.plan(journey, TimeMode.LeaveNow, t0).service(ride)?.id)
    }

    @Test fun thePageAndTheMapAskTfLOnce() = runTest {
        val world = World(this)
        val map = LiveBusStore(HTTP(HttpTransport { error("asks through the feed") }, "test"), clock = { world.now },
            dispatcher = StandardTestDispatcher(testScheduler), feed = world.feed)
        val page = launch { world.planner.follow(journey, TimeMode.LeaveNow) { null } }
        val watching = launch { map.run(watch) { null } }
        advanceTimeBy(20_000)
        assertEquals(State.live, world.planner.liveState(ride, world.now))
        assertNotNull(map.ride.value)
        assertEquals(1, world.asked.count { it.endsWith("/Arrivals") })
        assertEquals(2, world.asked.count { "/Route/" in it })
        page.cancelAndJoin()
        watching.cancelAndJoin()
    }

    /**
     * The map asked 20 seconds before the page opened: from then on both hear TfL's times together,
     * so a bus on the map never says other minutes than the page.
     */
    @Test fun thePageHearsTfLsTimesWhenTheMapDoes() = runTest {
        val world = World(this)
        val map = LiveBusStore(HTTP(HttpTransport { error("asks through the feed") }, "test"), clock = { world.now },
            dispatcher = StandardTestDispatcher(testScheduler), feed = world.feed)
        val watching = launch { map.run(watch) { null } }
        advanceTimeBy(20_000)
        val page = launch { world.planner.follow(journey, TimeMode.LeaveNow) { null } }
        for (seconds in 1..70) {
            advanceTimeBy(1_000)
            // A look at the clock every second or two is as far apart as they get.
            if (seconds % 30 == 13) assertEquals(map.ride.value?.updatedAt, world.rides.snapshot(watch)?.updatedAt, "after ${20 + seconds} s")
        }
        page.cancelAndJoin()
        watching.cancelAndJoin()
    }

    // How often

    @Test fun boardsAreAskedForEachMinuteAndBusesEachHalfMinute() = runTest {
        val world = World(this).apply { timetable = listOf("244" to 6.0, "244" to 16.0, "244" to 26.0) }
        val page = launch { world.planner.follow(journey, TimeMode.LeaveNow) { null } }
        runCurrent()
        assertEquals(1, world.boards.size)
        advanceTimeBy(3 * 60_000 + 5_000)
        assertEquals(4, world.boards.size, "as it opens, then each minute")
        val arrivals = world.asked.count { it.endsWith("/Arrivals") }
        assertTrue(arrivals in 6..7, "$arrivals answers in three minutes")
        // Every request is for the plan's own board, wherever the bus has slipped to.
        assertEquals(1, world.boards.distinct().size)
        page.cancelAndJoin()
        val after = world.asked.size + world.boards.size
        advanceTimeBy(120_000)
        assertEquals(after, world.asked.size + world.boards.size, "nothing more once the page is left")
    }

    /** When you'd get there rests on every ride's departures, so one that didn't come is asked for again though it isn't the next. */
    @Test fun aBoardThatDidntComeIsAskedForAgainByItself() = runTest {
        val asked = mutableListOf<Long>()
        val world = World(this).apply {
            timetable = listOf("244" to 6.0)
            trains = {
                asked += (now since t0).toLong()
                if (asked.size < 3) throw IOException("timed out")
                json("""{"stopTimes":[]}""")
            }
        }
        val journey = PlannedTripFixture.busThenTrain(22.0, 32.0)
        val page = launch { world.planner.follow(journey, TimeMode.LeaveNow) { null } }
        advanceTimeBy(6 * 60_000)
        assertEquals(listOf(0L, 60L, 120L), asked, "once a minute until it answers")
        assertNotNull(world.departures.board(journey.legs[2])?.value)
        page.cancelAndJoin()
    }

    /** A source that stays down is asked for them less and less often. */
    @Test fun aBoardThatNeverComesIsNotAskedForEveryMinute() = runTest {
        val asked = mutableListOf<Long>()
        val world = World(this).apply {
            timetable = listOf("244" to 6.0)
            trains = { asked += (now since t0).toLong(); throw IOException("timed out") }
        }
        val page = launch { world.planner.follow(PlannedTripFixture.busThenTrain(22.0, 32.0), TimeMode.LeaveNow) { null } }
        advanceTimeBy(10 * 60_000)
        page.cancelAndJoin()
        assertTrue(asked.zipWithNext().all { (a, b) -> b - a >= 60 }, "$asked")
        assertTrue(asked.size in 5..7, "$asked")
    }

    @Test fun aRouteForTomorrowIsAskedForOnceAndNotKeptUp() = runTest {
        val world = World(this)
        val page = launch { world.planner.follow(bus(leaves = 24 * 60.0), TimeMode.DepartAt(at(24 * 60))) { null } }
        advanceTimeBy(180_000)
        assertEquals(1, world.boards.size)
        assertTrue(world.asked.isEmpty())
        page.cancelAndJoin()
    }

    // Not known is not none

    @Test fun noBusesAndNoAnswerAreToldApart() = runTest {
        val quiet = World(this).apply { buses = emptyList() }
        assertEquals(State.loading, quiet.rides.state(watch, t0))
        quiet.refresh(watch)
        assertEquals(State.noBuses, quiet.rides.state(watch, t0))
        val cut = World(this).apply { failing = { IOException("offline") } }
        cut.refresh(watch)
        assertEquals(State.unavailable, cut.rides.state(watch, t0))
    }

    @Test fun aSpentAllowanceIsNotAnEmptyRoad() = runTest {
        val world = World(this, TfLRequestBudget(1).also { it.take(null, t0) })
        world.refresh(watch)
        assertEquals(State.unavailable, world.rides.state(watch, t0))
        assertTrue(world.asked.isEmpty())
    }

    @Test fun aBusTfLDoesNotRunSaysSo() = runTest {
        val world = World(this).apply { failing = { ProviderError.Http(404) } }
        world.refresh(watch)
        assertEquals(State.notTfL, world.rides.state(watch, t0))
        // One that runs, but not from this stop.
        val elsewhere = watch.copy(boarding = Coordinate(51.52, -0.10), alighting = Coordinate(51.53, -0.09))
        val other = World(this)
        other.refresh(elsewhere)
        assertEquals(State.notTfL, other.rides.state(elsewhere, t0))
    }

    @Test fun noneComingWaitsForEveryLineToBeLookedFor() = runTest {
        val both = watch.copy(alternatives = listOf(BusWatch.WatchedLine("380", "380", boarding = stop, alighting = off)))
        val world = World(this).apply { buses = emptyList(); failing = { if ("380/Route" in it) IOException("timed out") else null } }
        world.refresh(both)
        assertEquals(State.unavailable, world.rides.state(both, t0), "the 380 couldn't be looked for")
        world.failing = null
        world.now = at(1)
        world.refresh(both)
        assertEquals(State.noBuses, world.rides.state(both, world.now))
    }

    /** One line answered for and the other not: each goes by its own answer. */
    @Test fun eachLineIsAsFreshAsItsOwnAnswer() = runTest {
        val both = watch.copy(alternatives = listOf(BusWatch.WatchedLine("380", "380", boarding = stop, alighting = off)))
        val world = World(this).apply { buses = listOf(Triple("LTZ244", "244", 8.0), Triple("LTZ380", "380", 9.0)) }
        world.refresh(both)
        val snapshot = assertNotNull(world.rides.snapshot(both))
        assertEquals(setOf("244", "380"), snapshot.followed(t0))
        assertEquals(2, snapshot.approaching(t0).size)
        // Three minutes on, only the 244 has been answered for again: the 380's times are too old to say anything.
        val later = at(3)
        val apart = snapshot.copy(updatedAt = later, lines = snapshot.lines.map { if (it.line.lineID == "244") it.copy(answeredAt = later) else it })
        assertEquals(setOf("244"), apart.followed(later))
        assertEquals(listOf("244"), apart.approaching(later).map { it.lineID })
    }

    /** None coming, then TfL can't be asked: that's no longer known. */
    @Test fun noneComingIsOnlySaidWhileTfLAnswers() = runTest {
        val world = World(this).apply { buses = emptyList() }
        world.refresh(watch)
        assertEquals(State.noBuses, world.rides.state(watch, world.now))
        world.failing = { ProviderError.Http(503) }
        world.now = world.now.plusSeconds(40)
        world.refresh(watch)
        assertEquals(State.unavailable, world.rides.state(watch, world.now))
    }

    /** A blip keeps the last answer on show, until it's too old to go by. */
    @Test fun aBlipKeepsTheLastAnswer() = runTest {
        val world = World(this)
        world.refresh(watch)
        assertEquals(State.live, world.rides.state(watch, world.now))
        world.failing = { ProviderError.Http(503) }
        world.now = world.now.plusSeconds(40)
        world.refresh(watch)
        assertEquals(State.live, world.rides.state(watch, world.now))
        world.now = world.now.plusSeconds(600)
        assertEquals(State.unavailable, world.rides.state(watch, world.now))
        world.failing = null
        world.buses = listOf(Triple("LTZ244", "244", 14.0))
        world.refresh(watch)
        assertEquals(State.live, world.rides.state(watch, world.now))
    }
}
