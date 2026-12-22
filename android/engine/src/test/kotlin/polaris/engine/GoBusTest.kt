package polaris.engine

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import polaris.engine.MultiBusFixture.after
import polaris.engine.MultiBusFixture.arrivalLines
import polaris.engine.MultiBusFixture.json
import polaris.engine.PlannedTripFixture.at
import polaris.engine.PlannedTripFixture.home
import polaris.engine.PlannedTripFixture.minutes
import polaris.engine.PlannedTripFixture.stop
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Go with TfL's buses: it sets off for the bus the route's page had, keeps hold of it while it's
 * coming, knows which one you're on and what's left of it, and walks you to the stop it really
 * leaves from. From GoBusTests.swift, MultiBusTests.swift and TripPlannerTests.swift.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class GoBusTest {
    /** Home, five minutes' walk, the 244 (or the 380) at six minutes past, twelve minutes on it. */
    private val journey = PlannedTripFixture.bus().let { plan ->
        plan.copy(legs = plan.legs.map { if (it.id == "bus") it.copy(alternativeLines = listOf(MultiBusFixture.also380)) else it })
    }
    private val ride = journey.legs[1]

    /** TfL as told, a clock moved by hand, and a trip that hears about both. */
    private class Road(scope: TestScope, private val road380: Double = 51.4910) {
        var now: Instant = after(0)
        var fix: LiveTrip.Fix? = null
        /** A bus's times at each stop it has still to reach, in seconds from t0. */
        var buses = listOf<TfLBuses.Prediction>()
        var asked = 0
        val boards = mutableMapOf<String, DepartureBoard>()

        private val http = MultiBusFixture.http { request ->
            val lines = request.arrivalLines
            when {
                lines != null -> { asked += 1; json(MultiBusFixture.arrivalsJson(*buses.filter { it.lineID in lines }.toTypedArray())) }
                "outbound" !in request.url -> HttpResponse(404, ByteArray(0))
                "/380/" in request.url -> json(MultiBusFixture.routeJson("380", bendLat = 51.4910).replace("51.491", "$road380"))
                else -> json(MultiBusFixture.routeJson("244", bendLat = 51.4910))
            }
        }
        val rides = RideTimes(TfLBusFeed(http, TfLRequestBudget(100), { now }, StandardTestDispatcher(scope.testScheduler)))
        val planner = TripPlanner(DepartureStore(DepartureProvider(http), { now }), rides, { now })
        val live = LiveBuses(rides, { boards[it.id] }, { null }, { fix })
        private val scope = scope

        fun trip(journey: Journey, picks: Map<String, DeparturePick> = emptyMap(), startingFrom: Journey? = null) = LiveTrip(
            journey, JourneyQuery(Place(name = "Home", coordinate = home), Place(name = "Work", coordinate = home), TimeMode.LeaveNow),
            scope, { now }, { fix }, { boards[it.id] }, {}, RecordedAlerts(), live = live, picks = picks, startingFrom = startingFrom,
        )

        fun see(place: Coordinate, speed: Double? = null) { fix = LiveTrip.Fix(place, now, speed, 10.0) }

        /** TfL asked again, a half minute or more after the last time. */
        suspend fun hear(ride: Leg) = rides.refresh(listOf(assertNotNull(BusWatch.fromLeg(ride))), null, now)
    }

    /** A bus due at stops 1 (yours) to 3 (where you get off), in seconds from t0. */
    private fun bus(id: String, line: String, vararg at: Pair<Int, Int>) = at.map { (stop, seconds) -> MultiBusFixture.prediction(id, line, stop, seconds) }

    // From the page to Go

    /** The map asked 20 seconds before Go did: Go's times are new when the map's are, not half a minute after it last looked. */
    @Test fun goHearsTfLsTimesWhenTheMapDoes() = runTest {
        val road = Road(this)
        road.buses = bus("LTZ244", "244", 1 to 480, 3 to 1200)
        road.hear(ride)
        road.now = after(20)
        road.live.follow(ride, road.now)
        assertEquals(1, road.asked, "the answer it has is new enough")
        road.now = after(31)
        road.live.follow(ride, road.now)
        assertEquals(2, road.asked)
    }

    /**
     * Waiting for the 25 with another bus to come first and get there sooner: the 205, or a 25 you
     * were too far off for when yours was picked. Said, not switched to. Not on the walk, not for one
     * that gets there no sooner or can't be walked to in time, nor for a 25 only the timetable has or
     * one you chose to let go.
     */
    @Test fun atTheStopASoonerBusIsSaid() = runTest {
        val bus25 = Go.busJourney().let { plan -> plan.copy(legs = plan.legs.mapIndexed { i, leg -> if (i == 1) leg.copy(alternativeLines = listOf(Leg.AlternativeLine("205"))) else leg }) }
        val leg = bus25.legs[1]
        fun at(seconds: Int) = Go.t0.plusSeconds(seconds.toLong())
        fun bus(id: String, line: String, seconds: Int, runs: Int = 600, from: Coordinate = Go.b) = Departure(
            id = id, line = line, mode = LegMode.bus, lineColor = null, headsign = "Ilford", stopName = "B", stopCoordinate = from,
            scheduled = at(seconds), expected = at(seconds), isRealtime = id.startsWith("tfl-"), isCancelled = false, arrivalThere = at(seconds + runs),
        )
        val yours = bus("tfl-X", "25", 780)
        fun sooner(first: Departure, place: Coordinate? = Go.b, byYou: Boolean = false): LiveTrip.Sooner? {
            val drive = Drive(this, bus25, at(302), mapOf(leg.id to DepartureBoard("B", listOf(first, yours), "tfl-X")), place, picks = mapOf(leg.id to DeparturePick(yours, byYou)))
            drive.refresh()
            assertEquals(at(780), drive.trip.timeline.steps[1].departure)
            // Off the screen it's said just the same.
            val said = (drive.trip.card().step as? TripCard.Step.Waiting)?.sooner
            assertEquals(drive.trip.soonerBus?.let { listOf(it.bus.line, it.bus.expected, it.minutes) }, said?.let { listOf(it.line, it.at, it.minutes) })
            assertEquals(drive.trip.soonerBus?.let { it.bus.line == "25" }, said?.isEarlier)
            return drive.trip.soonerBus
        }
        assertEquals("tfl-Z" to 7, sooner(bus("tfl-Z", "205", 360))?.let { it.bus.id to it.minutes })
        assertEquals("tfl-W" to 7, sooner(bus("tfl-W", "25", 360))?.let { it.bus.id to it.minutes })
        assertNull(sooner(bus("tfl-W", "25", 360), byYou = true))
        assertEquals("tfl-Z", sooner(bus("tfl-Z", "205", 360), byYou = true)?.bus?.id, "another line's you may not know of")
        assertNull(sooner(bus("t-W", "25", 360)))
        assertNull(sooner(bus("tfl-Z", "205", 360, runs = 1200)))
        assertNull(sooner(bus("tfl-Z", "205", 360), place = Go.a))
        assertNull(sooner(bus("tfl-Z", "205", 360), place = null))
        assertNull(sooner(bus("tfl-W", "25", 720)), "two running together are as good as each other")
        val across = Go.south(Go.b, 145.0)
        assertNull(sooner(bus("tfl-Z", "205", 390, from = across)))
        assertEquals("tfl-Z", sooner(bus("tfl-Z", "205", 420, from = across))?.bus?.id)
    }

    /** A faster way is held back while the bus coming to your stop does as well, and back once it's let go. */
    @Test fun aFasterWayWaitsWhileTheNextBusDoesAsWell() = runTest {
        fun at(seconds: Int) = Go.t0.plusSeconds(seconds.toLong())
        for ((arrives, isShown) in listOf(1230 to false, 900 to true)) {
            val way = Journey(departure = at(300), arrival = at(arrives), legs = listOf(
                Leg(mode = LegMode.tube, line = "Northern", fromName = "B", toName = "C", departure = at(360), arrival = at(arrives - 300), path = listOf(Go.b, Go.c)),
                Leg(mode = LegMode.walk, fromName = "C", toName = "D", departure = at(arrives - 300), arrival = at(arrives), path = listOf(Go.c, Go.d)),
            ), sources = listOf(SourceTag(ProviderID.tfl, "Fastest")))
            fun bus(id: String, seconds: Int) = Departure(
                id = id, line = "25", mode = LegMode.bus, lineColor = null, headsign = "Ilford", stopName = "B", stopCoordinate = Go.b,
                scheduled = at(seconds), expected = at(seconds), isRealtime = true, isCancelled = false, arrivalThere = at(seconds + 600),
            )
            val planned = Go.busJourney()
            val leg = planned.legs[1]
            val yours = bus("tfl-X", 780)
            val drive = Drive(this, planned, at(240), mapOf(leg.id to DepartureBoard("B", listOf(bus("tfl-W", 330), yours), "tfl-X")), Go.b,
                Planner(listOf(way)).search, picks = mapOf(leg.id to DeparturePick(yours)))
            drive.see(at(240), Go.b)
            drive.refresh()
            drive.trip.findFaster()
            testScheduler.advanceUntilIdle()
            assertNotNull(drive.trip.offer)
            assertEquals(isShown, drive.trip.offerMessage != null)
            drive.boards[leg.id] = DepartureBoard("B", listOf(yours), "tfl-X")
            drive.see(at(350), Go.b)
            drive.refresh()
            assertNull(drive.trip.soonerBus)
            assertTrue(drive.trip.offer == null || drive.trip.offerMessage != null)
        }
    }

    @Test fun goStartsWithThePagesBus() = runTest {
        val road = Road(this)
        road.buses = bus("LTZ380", "380", 1 to 180, 3 to 900) + bus("LTZ244", "244", 1 to 480, 3 to 1200) + bus("LTZ999", "244", 1 to 1140, 3 to 1860)
        road.hear(ride)
        fun plan() = road.planner.plan(journey, TimeMode.LeaveNow, road.now)
        val plan = plan()
        assertEquals(listOf("380", "244", "244"), plan.board(ride)?.departures?.map { it.line })
        assertEquals("tfl-LTZ244", plan.service(ride)?.id)
        assertEquals(22.0, minutes(plan.journey.arrival))
        road.see(home)
        val trip = road.trip(journey, plan.picks)
        assertEquals("tfl-LTZ244", trip.board(ride)?.planned?.id)
        assertEquals(plan.journey.arrival, trip.eta)
        assertEquals("LTZ244", trip.markedBus, "and the map picks out the same one")

        // Closed and opened again, it's still that one.
        val kept = assertNotNull(SavedTrip.decode(SavedTrip.encode(trip.saved)))
        assertEquals(trip.saved.picks, kept.picks)
        assertEquals("tfl-LTZ244", kept.picks[ride.id]?.id)
        // A trip saved before picks were kept still opens.
        val older = SavedTrip.encode(trip.saved.copy(picks = emptyMap())).replace(Regex(""","picks":\[]"""), "")
        assertTrue("picks" !in older)
        assertEquals(emptyMap(), SavedTrip.decode(older)?.picks)

        // Tapping the later one, before Go or during it, comes to the same thing.
        val later = assertNotNull(plan.board(ride)).departures.last()
        road.planner.take(later, ride, journey, TimeMode.LeaveNow)
        assertEquals("tfl-LTZ999", plan().service(ride)?.id)
        trip.pick(later, ride)
        assertEquals("tfl-LTZ999", trip.board(ride)?.planned?.id)
        assertEquals(plan().journey.arrival, trip.eta)
    }

    /** With a later bus to go for, you're still to set off, whatever the plan's own times say. */
    @Test fun goStartsOnTheWalkToTheBusThePageHas() = runTest {
        val road = Road(this)
        road.now = at(7)
        road.boards[ride.id] = PlannedTripFixture.board(listOf(PlannedTripFixture.departure("a", at = 6), PlannedTripFixture.departure("b", at = 16)), planned = "a")
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, emptyMap(), road.now) { road.boards[it.id] }
        assertEquals("b", plan.service(ride)?.id)
        assertEquals(0, road.trip(journey, plan.picks, plan.journey).legIndex)
        assertTrue(road.trip(journey, plan.picks).legIndex > 0)
    }

    // The buses on the map

    /** On the way to the stop only the buses you could be there for, a run included; at it every one still to come; on the bus only yours. */
    @Test fun theMapShowsOnlyBusesYouCouldCatch() = runTest {
        val road = Road(this)
        road.buses = bus("X", "244", 1 to 400, 3 to 1120) + bus("Y", "244", 1 to 960, 3 to 1680)
        road.hear(ride)
        road.see(home)
        val trip = road.trip(journey)
        trip.refresh()
        assertEquals(0, trip.legIndex)
        val reach = assertNotNull(trip.busReach)
        val onFoot = assertNotNull(trip.ready(ride))
        assertTrue(reach.canCatch(onFoot.plusSeconds(-90)) && reach.needsRun(onFoot.plusSeconds(-90)), "at a run")
        assertTrue(!reach.canCatch(after(60)), "nobody covers it in a minute")
        assertTrue(!reach.needsRun(onFoot.plusSeconds(60)))
        road.now = after(300)
        road.hear(ride)
        road.see(stop)
        trip.refresh()
        assertTrue(trip.isWaiting && !trip.isOnBus)
        assertEquals(ride.id, trip.departuresAhead?.ride?.id, "still the thing to decide")
        val waiting = assertNotNull(trip.busReach)
        assertTrue(waiting.canCatch(after(300)) && !waiting.needsRun(after(300)), "nothing to run for at the stop")
        road.now = after(410)
        trip.take(LiveTrip.Step.Boarded(ride))
        assertTrue(trip.isRiding)
        assertTrue(trip.busReach == null && trip.isOnBus)
        assertNull(trip.departuresAhead)
    }

    /** One you'd have to run for is offered as that, taken it's yours, and one gone before you could run there isn't mentioned. */
    @Test fun anEarlierBusYoudRunForIsOfferedAsARun() = runTest {
        val planned = Go.busJourney()
        val leg = planned.legs[1]
        fun at(seconds: Int) = Go.t0.plusSeconds(seconds.toLong())
        fun bus(id: String, seconds: Int) = Departure(
            id = id, line = "25", mode = LegMode.bus, lineColor = null, headsign = "Ilford", stopName = "B", stopCoordinate = Go.b,
            scheduled = at(seconds), expected = at(seconds), isRealtime = true, isCancelled = false, arrivalThere = at(seconds + 600),
        )
        val buses = listOf(bus("tfl-W", 60), bus("tfl-Z", 170), bus("tfl-X", 410))
        val drive = Drive(this, planned, at(0), mapOf(leg.id to DepartureBoard("B", buses, "tfl-X")), Go.a, picks = mapOf(leg.id to DeparturePick(buses[2])))
        drive.see(at(0), Go.a)
        drive.refresh()
        val trip = drive.trip
        val earlier = trip.earlier(assertNotNull(trip.connection))
        assertEquals(Triple("tfl-Z", 4, true), earlier?.let { Triple(it.departure.id, it.minutes, it.isRun) })
        assertEquals(mapOf("tfl-Z" to -4), trip.differences(leg))
        // They're at the top of the page while you walk, not after you've scrolled for them.
        val ahead = assertNotNull(trip.departuresAhead)
        assertEquals(leg.id to 3, ahead.ride.id to ahead.board.departures.size)
        assertTrue(!trip.isARun)
        trip.pick(buses[1], leg)
        assertEquals(at(170), trip.nextRideDeparture)
        assertNull(trip.connection?.let(trip::earlier))
        // You know a walk won't do: it says run, until a run wouldn't do either.
        assertEquals(Connection.Verdict.missing, trip.connection?.verdict)
        assertTrue(trip.isARun)
        drive.see(at(110), Go.a)
        drive.refresh()
        assertEquals(Connection.Verdict.missing to at(170), trip.connection?.verdict to trip.nextRideDeparture)
        assertTrue(!trip.isARun)
    }

    /** A walk just does it: that's a brisk one, not a run, on the card as on the map, though the card counts half a minute more for getting to the pole. */
    @Test fun theCardSaysRunOnlyWhereTheMapDoes() = runTest {
        val planned = Go.busJourney()
        val leg = planned.legs[1]
        fun at(seconds: Int) = Go.t0.plusSeconds(seconds.toLong())
        fun bus(id: String, seconds: Int) = Departure(
            id = id, line = "25", mode = LegMode.bus, lineColor = null, headsign = "Ilford", stopName = "B", stopCoordinate = Go.b,
            scheduled = at(seconds), expected = at(seconds), isRealtime = true, isCancelled = false, arrivalThere = at(seconds + 600),
        )
        val seen = mutableSetOf<String>()
        for (due in 100..260 step 10) for (yours in listOf("tfl-Z", "tfl-X")) {
            val buses = listOf(bus("tfl-Z", due), bus("tfl-X", 700))
            val drive = Drive(this, planned, at(0), mapOf(leg.id to DepartureBoard("B", buses, yours)), Go.a, picks = mapOf(leg.id to DeparturePick(buses.single { it.id == yours })))
            drive.see(at(0), Go.a)
            drive.refresh()
            val trip = drive.trip
            val reach = assertNotNull(trip.busReach)
            if (yours == "tfl-Z") {
                if (trip.nextRideDeparture != at(due)) continue
                assertEquals(reach.needsRun(at(due)), trip.isARun, "$due s")
                if (reach.canCatch(at(due)) && !trip.isARun) assertEquals(Connection.Verdict.tight, trip.connection?.verdict, "$due s")
                seen += if (trip.isARun) "run" else "walk"
            } else {
                val earlier = trip.earlier(assertNotNull(trip.connection)) ?: continue
                assertEquals("tfl-Z" to reach.needsRun(at(due)), earlier.departure.id to earlier.isRun, "$due s")
                seen += if (earlier.isRun) "offered at a run" else "offered at a walk"
            }
        }
        assertEquals(setOf("run", "walk", "offered at a run", "offered at a walk"), seen)
    }

    /** Undo names the bus Go took the tap to mean, when that's another line's that was at the stop. */
    @Test fun undoNamesTheBusItLogged() = runTest {
        val planned = Go.busJourney().let { plan -> plan.copy(legs = plan.legs.map { if (it.mode == LegMode.bus) it.copy(alternativeLines = listOf(Leg.AlternativeLine("205"))) else it }) }
        val leg = planned.legs[1]
        fun at(seconds: Int) = Go.t0.plusSeconds(seconds.toLong())
        fun bus(id: String, line: String, seconds: Int) = Departure(
            id = id, line = line, mode = LegMode.bus, lineColor = null, headsign = "Ilford", stopName = "B", stopCoordinate = Go.b,
            scheduled = at(seconds), expected = at(seconds), isRealtime = true, isCancelled = false, arrivalThere = at(seconds + 600),
        )
        val buses = listOf(bus("tfl-Z", "205", 290), bus("tfl-X", "25", 700))
        val drive = Drive(this, planned, at(270), mapOf(leg.id to DepartureBoard("B", buses, "tfl-X")), Go.b, picks = mapOf(leg.id to DeparturePick(buses[1])))
        drive.see(at(270), Go.b)
        drive.refresh()
        drive.trip.take(LiveTrip.Step.Boarded(leg))
        assertEquals("205", drive.trip.yourDeparture?.line)
        assertEquals<LiveTrip.Change?>(LiveTrip.Change.Boarded("205"), drive.trip.undo)
    }

    /** A walk with no path drawn is measured straight to its end: 280 m is no three-minute walk, nor a run of a minute and a half. */
    @Test fun aWalkWithNoPathDrawnIsMeasuredStraight() = runTest {
        fun at(seconds: Int) = Go.t0.plusSeconds(seconds.toLong())
        val planned = Go.busJourney().let { plan -> plan.copy(legs = plan.legs.mapIndexed { i, leg -> if (i == 0) leg.copy(path = listOf(Go.b)) else leg }) }
        val leg = planned.legs[1]
        fun bus(id: String, seconds: Int) = Departure(
            id = id, line = "25", mode = LegMode.bus, lineColor = null, headsign = "Ilford", stopName = "B", stopCoordinate = Go.b,
            scheduled = at(seconds), expected = at(seconds), isRealtime = true, isCancelled = false, arrivalThere = at(seconds + 600),
        )
        val drive = Drive(this, planned, at(200), mapOf(leg.id to DepartureBoard("B", listOf(bus("tfl-X", 330), bus("tfl-Y", 900)), "tfl-X")), Go.a,
            picks = mapOf(leg.id to DeparturePick(bus("tfl-X", 330))))
        drive.see(at(200), Go.a)
        drive.refresh()
        val trip = drive.trip
        assertEquals(0, trip.legIndex)
        assertNull(trip.walkProgress)
        val reach = assertNotNull(trip.busReach(leg))
        assertTrue(!reach.needsRun(at(390)) && reach.needsRun(at(389)), "207 seconds off, to the half minute, though the walk was to end at 300")
        assertTrue(reach.canCatch(at(300)) && !reach.canCatch(at(299)), "half of that at a run")
        assertTrue(trip.isARun, "the one at 330")
        drive.see(at(270), Go.a)
        drive.refresh()
        assertEquals(Connection.Verdict.missing to at(330), trip.connection?.verdict to trip.nextRideDeparture)
        assertTrue(!trip.isARun)
    }

    // From another stop

    private fun after0(seconds: Int): Instant = Go.t0.plusSeconds(seconds.toLong())
    private fun bus25(id: String, line: String, seconds: Int, from: Coordinate = Go.b, name: String = "B") = Departure(
        id = id, line = line, mode = LegMode.bus, lineColor = null, headsign = "Ilford", stopName = name, stopCoordinate = from,
        scheduled = after0(seconds), expected = after0(seconds), isRealtime = true, isCancelled = false, arrivalThere = after0(seconds + 600),
    )
    private val either = Go.busJourney().let { plan -> plan.copy(legs = plan.legs.mapIndexed { i, leg -> if (i == 1) leg.copy(alternativeLines = listOf(Leg.AlternativeLine("205"))) else leg }) }
    private fun stopAt(place: Coordinate) = BusReach.Stop.of(place, null)

    /** Walking to a 205 from a stop on the 25's road. */
    private fun TestScope.walkingPast(due: Int, others: List<Departure> = emptyList(), stop: Coordinate): Drive {
        val yours = bus25("tfl-Z", "205", due, stop, "Station Road")
        val drive = Drive(this, either, after0(0), mapOf(either.legs[1].id to DepartureBoard("B", (listOf(yours) + others).sortedBy { it.expected }, "tfl-Z")), Go.a,
            picks = mapOf(either.legs[1].id to DeparturePick(yours)))
        for (second in listOf(0, 31, 32)) {
            drive.see(after0(second), Go.a)
            drive.refresh()
        }
        return drive
    }

    /**
     * The walk there is measured once: the bus you've time for isn't one to run for, and the ones from
     * the stop you pass on the way are reached sooner, not later.
     */
    @Test fun theWalkToAnotherStopIsCountedOnce() = runTest {
        val along = Go.alongRide(200.0)
        val drive = walkingPast(660, listOf(bus25("tfl-N", "25", 200), bus25("tfl-X", "25", 900)), along)
        val trip = drive.trip
        val ride = trip.journey.legs[1]
        assertEquals(0, trip.legIndex)
        assertEquals(477.0, trip.remainingWalk ?: 0.0, 10.0)
        // 400 s to the 205's stop, the last 200 m of it along streets, and 205 s to the 25's on the way.
        val reach = assertNotNull(trip.busReach)
        val there = stopAt(along)
        val own = stopAt(Go.b)
        assertTrue(reach.canCatch(after0(660), there) && !reach.needsRun(after0(660), there))
        assertTrue(!reach.needsRun(after0(440), there), "a walk still does it")
        assertTrue(reach.needsRun(after0(330), there))
        assertTrue(!reach.canCatch(after0(180), there), "and no run would")
        assertTrue(reach.needsRun(after0(200), own))
        assertTrue(!reach.needsRun(after0(250), own))
        assertTrue(!reach.canCatch(after0(100), own))
        assertTrue(!trip.isARun)
        assertEquals(32.0 + 400, assertNotNull(trip.standBy(ride)) since Go.t0, 12.0)
        assertNotNull(trip.differences(ride)["tfl-N"], "the 25 you'd run for is still on offer")
    }

    /** Its stop is the nearer one: getting there isn't by way of the ride's own. */
    @Test fun aNearerStopIsReachedSooner() = runTest {
        val nearer = Go.alongRide(-150.0)
        val trip = walkingPast(300, stop = nearer).trip
        assertTrue((trip.remainingWalk ?: 0.0) < 160, "${trip.remainingWalk} m")
        val reach = assertNotNull(trip.busReach)
        assertTrue(!reach.needsRun(after0(155), stopAt(nearer)), "two minutes' walk")
        assertTrue(reach.needsRun(after0(200), stopAt(Go.b)) && !reach.needsRun(after0(250), stopAt(Go.b)))
    }

    /**
     * Standing at it, there's nothing to run for there; the ride's own stop is the one that's a walk
     * away, and still is once that bus has gone.
     */
    @Test fun waitingAtAnotherStopItIsTheOneYoureAt() = runTest {
        val along = Go.alongRide(200.0)
        val there = stopAt(along)
        val own = stopAt(Go.b)
        val drive = walkingPast(520, listOf(bus25("tfl-X", "25", 900)), along)
        val trip = drive.trip
        val ride = trip.journey.legs[1]
        for ((second, place) in listOf(400 to along, 440 to null)) {
            if (place != null) drive.see(after0(second), place) else {
                drive.clock = after0(second)
                drive.fix = null
                drive.refresh()
            }
            assertTrue(trip.legIndex == 1 && trip.isWaiting, "$second s: ${trip.legIndex}")
            val reach = assertNotNull(trip.busReach)
            assertTrue(reach.canCatch(after0(second + 5), there) && !reach.needsRun(after0(second + 5), there), "$second s: $reach")
            assertTrue(!reach.canCatch(after0(second + 60), own) && reach.needsRun(after0(second + 150), own), "$second s: $reach")
            val choices = DepartureChoices.make(trip.board(ride), ride, reach, trip.now, room = 4).choices
            assertTrue(choices.first().departure.id == "tfl-Z" && choices.none { it.needsRun }, "$choices")
        }
        // It has gone, and the next is the 25 from its own stop. You're still where you were.
        drive.boards[ride.id] = DepartureBoard("B", listOf(bus25("tfl-X", "25", 900)), "tfl-X")
        drive.see(after0(600), along)
        drive.refresh()
        assertTrue(assertNotNull(trip.busReach).needsRun(after0(770), own))
    }

    /** At the ride's own stop, and you take one from the next stop along: that's a walk from here. */
    @Test fun takingOneFromTheNextStopAlongItIsAWalkFromHere() = runTest {
        val along = Go.alongRide(200.0)
        val far = bus25("tfl-Z", "205", 480, along, "Station Road")
        val yours = bus25("tfl-X", "25", 420)
        val drive = Drive(this, either, after0(240), mapOf(either.legs[1].id to DepartureBoard("B", listOf(yours, far), "tfl-X")), Go.b, picks = mapOf(either.legs[1].id to DeparturePick(yours)))
        drive.see(after0(240), Go.b)
        drive.refresh()
        drive.trip.pick(far, either.legs[1])
        drive.see(after0(250), Go.b)
        drive.refresh()
        val reach = assertNotNull(drive.trip.busReach)
        assertTrue(reach.canCatch(after0(260), stopAt(Go.b)) && !reach.needsRun(after0(260), stopAt(Go.b)))
        assertTrue(!reach.canCatch(after0(340), stopAt(along)) && reach.needsRun(after0(400), stopAt(along)))
    }

    /** At a change too: the bus from the other stop you're walking to isn't refused for a walk that's already in the time left. */
    @Test fun aChangeOnToAnotherStopIsTimedOnce() {
        val journey = Go.bakerloo.let { plan -> plan.copy(legs = plan.legs.mapIndexed { i, leg -> if (i == 3) leg.copy(mode = LegMode.bus, platform = null) else leg }) }
        val ride = journey.legs[3]
        val start = assertNotNull(ride.start)
        val now = journey.legs[1].arrival
        val along = Coordinate(start.latitude + 200 / 111_195.0, start.longitude)
        val extra = stopAt(along).walk(stopAt(start))
        assertEquals(193.0, extra, 2.0)
        val log = TripLog(began = journey.departure, boardings = mapOf(1 to TripLog.Boarding(journey.legs[1].departure, null)), ended = mapOf(0 to journey.legs[0].arrival, 1 to now))
        /** Five minutes' walk to it, with the bus due [due] seconds from now. */
        fun service(due: Int, isElsewhere: Boolean, current: Int = 2): String? {
            val at = now.plusSeconds(due.toLong())
            val bus = Departure("tfl-Z", "205", LegMode.bus, null, "", "Station Road", along, at, at, isRealtime = true, isCancelled = false, arrivalThere = at.plusSeconds(600))
            return TripTimeline.make(
                journey, if (current == 3) log.copy(ended = log.ended + (2 to now)) else log, current, now, walkLeft = if (current == 2) 300.0 else null,
                ways = if (isElsewhere) TripTimeline.Ways(if (current == 2) listOf(stopAt(along) to 300.0, stopAt(start) to 300 - extra) else listOf(stopAt(along) to 0.0, stopAt(start) to extra)) else null,
                aim = stopAt(along).takeIf { isElsewhere && current == 2 }, held = setOf(ride.id),
            ) { if (it.id == ride.id) DepartureBoard("", listOf(bus), "tfl-Z", isInsisted = true) else null }.steps[3].service?.id
        }
        assertEquals("tfl-Z", service(330, isElsewhere = true))
        assertEquals("tfl-Z", service(170, isElsewhere = true), "at a run")
        assertNull(service(170, isElsewhere = false), "from the ride's own stop it would be another three minutes")
        assertEquals("tfl-Z", service(60, isElsewhere = true, current = 3), "at its stop, with it due in a minute")
    }

    /** Running for it, the faster you go the sooner you're there. */
    @Test fun runningFasterIsNeverLater() = runTest {
        val yours = bus25("tfl-X", "25", 400)
        val drive = Drive(this, either, after0(0), mapOf(either.legs[1].id to DepartureBoard("B", listOf(yours), "tfl-X")), Go.a, picks = mapOf(either.legs[1].id to DeparturePick(yours)))
        var before = after0(10_000)
        for ((second, speed) in listOf(1.4, 2.2, 2.9, 3.3, 4.5).withIndex()) {
            drive.see(after0(second), Go.a, speed = speed)
            drive.refresh()
            val left = assertNotNull(drive.trip.ready(either.legs[1])).plusSeconds(-second.toLong())
            assertTrue(left <= before.plusMillis(100), "$speed m/s")
            before = left
        }
    }

    /** Well off the walk, it's at least as far as it is in a straight line. */
    @Test fun aWalkFromFarOffIsAsLongAsItIs() = runTest {
        val yours = bus25("tfl-X", "25", 900)
        val far = Go.south(Go.b, 1_350.0)
        val drive = Drive(this, either, after0(0), mapOf(either.legs[1].id to DepartureBoard("B", listOf(yours), "tfl-X")), far, picks = mapOf(either.legs[1].id to DeparturePick(yours)))
        drive.see(after0(0), far)
        drive.refresh()
        assertNull(drive.trip.walkProgress)
        assertEquals(far.distance(Go.b), drive.trip.remainingWalk ?: 0.0, 1.0)
        val reach = assertNotNull(drive.trip.busReach)
        assertTrue(reach.needsRun(after0(900)) && !reach.needsRun(after0(1_000)), "a quarter of an hour and more on foot")
    }

    // The bus you're going for

    /** Its live times drop out, and the timetable's bus is what's left: the one to show is still yours, where it last was. */
    @Test fun theBusYouWereGoingForIsHeldWithoutItsTimes() = runTest {
        val yours = bus25("tfl-X", "25", 420)
        for (place in listOf(Go.a, Go.b)) {
            val from = if (place == Go.a) 0 else 240
            val drive = Drive(this, either, after0(from), mapOf(either.legs[1].id to DepartureBoard("B", listOf(yours), "tfl-X")), place, picks = mapOf(either.legs[1].id to DeparturePick(yours)))
            drive.see(after0(from), place)
            drive.refresh()
            assertEquals("X" to "X", drive.trip.markedBus to drive.trip.heldBus)
            drive.boards[either.legs[1].id] = DepartureBoard("B", listOf(yours.copy(id = "t-5", isRealtime = false)), "t-5")
            drive.see(after0(from + 10), place)
            drive.refresh()
            assertNull(drive.trip.markedBus)
            assertEquals("X", drive.trip.heldBus)
        }
    }

    /** Held at the lights: its time passes and TfL's next answer still has it coming. It's yours, not the one behind. */
    @Test fun aBusHeldAtTheLightsIsStillYours() = runTest {
        val road = Road(this)
        road.now = after(300)
        road.buses = bus("X", "244", 1 to 360, 3 to 1080) + bus("Y", "244", 1 to 720, 3 to 1440)
        road.hear(ride)
        road.see(stop)
        val trip = road.trip(journey)
        trip.refresh()
        assertEquals("tfl-X", trip.timeline.steps[1].service?.id)
        // Ten seconds past its time, with nothing new from TfL.
        road.now = after(370)
        trip.refresh()
        assertEquals("tfl-X", trip.timeline.steps[1].service?.id)
        // TfL's next answer: a minute and a half late, and still coming.
        road.now = after(375)
        road.buses = bus("X", "244", 1 to 450, 3 to 1170) + bus("Y", "244", 1 to 720, 3 to 1440)
        road.hear(ride)
        trip.refresh()
        assertEquals("tfl-X", trip.timeline.steps[1].service?.id)
        assertEquals(after(450), trip.rideDeparture)
        // Gone from the next one, it has left: the one behind is yours.
        road.now = after(460)
        road.buses = bus("Y", "244", 1 to 720, 3 to 1440)
        road.hear(ride)
        trip.refresh()
        assertEquals("tfl-Y", trip.timeline.steps[1].service?.id)
    }

    /** Go asks for the ride's buses itself, no more than twice a minute however often it looks. */
    @Test fun goKeepsItsBusesComing() = runTest {
        val road = Road(this)
        road.buses = bus("X", "244", 1 to 360, 3 to 1080)
        road.see(home)
        val trip = road.trip(journey)
        trip.start()
        for (second in 0..58 step 2) {
            road.now = after(second)
            trip.refresh()
            runCurrent()
        }
        assertEquals(2, road.asked)
        assertEquals("tfl-X", trip.timeline.steps[1].service?.id)
        trip.stop()
    }

    // The bus you're on

    @Test fun ridingTheStopsLeftAndTheArrivalAreTheBusesOwn() = runTest {
        val road = Road(this)
        road.now = after(300)
        road.buses = bus("X", "244", 1 to 360, 2 to 700, 3 to 1080)
        road.hear(ride)
        road.see(stop)
        val trip = road.trip(journey)
        trip.refresh()
        road.now = after(365)
        trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals("tfl-X", trip.yourDeparture?.id)
        // Past the stop, and running four minutes late by the time it gets to yours.
        road.now = after(480)
        road.buses = bus("X", "244", 2 to 640, 3 to 1320)
        road.hear(ride)
        road.see(Coordinate(51.4910, 0.0690))
        trip.refresh()
        assertEquals(1, trip.rideProgress?.stopsLeft)
        assertEquals("Mid Stop", trip.rideProgress?.nextStop)
        assertEquals(after(1320), trip.timeline.steps[1].arrival)
        assertEquals("X", trip.markedBus)
    }

    /** TfL's board drops a bus the moment it goes, whichever line it was: a tap just after is about that one. */
    @Test fun aTapJustAfterAnotherLineLeavesIsThatBus() = runTest {
        val road = Road(this)
        road.now = after(300)
        road.see(stop)
        fun departure(id: String, line: String, seconds: Int) = PlannedTripFixture.departure(id, line, at = seconds / 60.0)
        road.boards[ride.id] = PlannedTripFixture.board(listOf(departure("tfl-Z", "380", 320), departure("tfl-X", "244", 540)), "tfl-X")
        val trip = road.trip(journey)
        trip.refresh()
        assertEquals("tfl-X", trip.timeline.steps[1].service?.id)
        road.boards[ride.id] = PlannedTripFixture.board(listOf(departure("tfl-X", "244", 540)), "tfl-X")
        road.now = after(326)
        trip.refresh()
        road.now = after(340)
        trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals("tfl-Z", trip.yourDeparture?.id)
        assertEquals("380", trip.activeLeg(1).line)
    }

    /** The 244 leaves and the 380 is next: missed (or asked about) by its own number. */
    @Test fun theOneThatLeftKeepsItsOwnNumber() = runTest {
        fun departure(id: String, line: String, seconds: Int) = PlannedTripFixture.departure(id, line, at = seconds / 60.0)
        for (seen in listOf(true, false)) {
            val road = Road(this)
            road.now = after(320)
            road.see(stop)
            road.boards[ride.id] = PlannedTripFixture.board(listOf(departure("tfl-X", "244", 360), departure("tfl-Z", "380", 510)), "tfl-X")
            val trip = road.trip(journey)
            trip.refresh()
            assertTrue(trip.isWaiting)
            road.boards[ride.id] = PlannedTripFixture.board(listOf(departure("tfl-Z", "380", 510)), "tfl-Z")
            road.now = after(425)
            if (seen) road.see(stop)
            trip.refresh()
            assertEquals(seen, trip.missedRide)
            val gone = assertNotNull(trip.gone)
            assertTrue(trip.namesLine(gone))
            assertEquals("244", trip.lineOf(gone))
            assertEquals("380", Replan.ride(trip.activeLeg(gone.leg)))
            val step = assertNotNull(trip.card().step as? TripCard.Step.Waiting)
            assertEquals("244", step.leftLine)
            assertEquals(after(360), if (seen) step.missed else step.gone)
            assertEquals("380", trip.card().line)
        }
    }

    /** One line at the stop: its time alone says which. */
    @Test fun theOneThatLeftNeedsNoNumberWhereOnlyOneLineStops() = runTest {
        val only = journey.copy(legs = journey.legs.map { it.copy(alternativeLines = emptyList()) })
        val road = Road(this)
        road.now = after(320)
        road.see(stop)
        road.boards[ride.id] = PlannedTripFixture.board(listOf(PlannedTripFixture.departure("tfl-X", at = 6.0), PlannedTripFixture.departure("tfl-Y", at = 8.5)), "tfl-X")
        val trip = road.trip(only)
        trip.refresh()
        road.boards[ride.id] = PlannedTripFixture.board(listOf(PlannedTripFixture.departure("tfl-Y", at = 8.5)), "tfl-Y")
        road.now = after(425)
        trip.refresh()
        assertTrue(!trip.namesLine(assertNotNull(trip.gone)))
        assertNull((trip.card().step as? TripCard.Step.Waiting)?.leftLine)
    }

    /** What you'd catch instead, and an earlier one worth hurrying for, are named when they're another line's than the one you're going for. */
    @Test fun theNextOneIsNamedWhenItsAnotherLines() = runTest {
        val road = Road(this)
        road.see(home)
        val planned = PlannedTripFixture.departure("tfl-X", "244", at = 8.0)
        val other = PlannedTripFixture.departure("tfl-Z", "380", at = 10.0)
        road.boards[ride.id] = PlannedTripFixture.board(listOf(planned, other), "tfl-X")
        val trip = road.trip(journey)
        trip.refresh()
        assertEquals("244", Replan.ride(trip.activeLeg(1)))
        assertEquals("380", trip.otherLine(other))
        assertNull(trip.otherLine(planned))
        // Going for the 380, it's the 244 that needs its number.
        trip.pick(other, ride)
        assertEquals("380", Replan.ride(trip.activeLeg(1)))
        assertNull(trip.otherLine(other))
        assertEquals("244", trip.otherLine(planned))
    }

    /** One TfL stopped reporting before its time never came, so it isn't the one you got on. */
    @Test fun aBusThatNeverCameIsNotTheOneYouGotOn() = runTest {
        val road = Road(this)
        road.now = after(300)
        road.see(stop)
        fun departure(id: String, seconds: Int) = PlannedTripFixture.departure(id, at = seconds / 60.0)
        road.boards[ride.id] = PlannedTripFixture.board(listOf(departure("tfl-X", 360), departure("tfl-Y", 510)), "tfl-X")
        val trip = road.trip(journey)
        trip.refresh()
        road.boards[ride.id] = PlannedTripFixture.board(listOf(departure("tfl-Y", 510)), "tfl-Y")
        road.now = after(310)
        trip.refresh()
        road.now = after(400)
        trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals("tfl-Y", trip.yourDeparture?.id)
    }

    private fun snapshot(vararg predictions: List<TfLBuses.Prediction>, road380: Double = 51.4910): BusSnapshot {
        val watch = assertNotNull(BusWatch.fromLeg(ride))
        val lines = watch.allLines.map { line ->
            val text = MultiBusFixture.routeJson(line.lineID, bendLat = 51.4910).let { if (line.lineID == "380") it.replace("51.491", "$road380") else it }
            BusSnapshot.Line(line, TfLBuses.parseRoutes(text.toByteArray()).single(), 1, 3)
        }
        return BusSnapshot(watch, lines, predictions.toList().flatten(), after(0))
    }

    /** The 244 is level with you 400 m away on a parallel street; the 380 is right beside you. */
    @Test fun parallelStreet244DoesNotWinMatchOrCorroborationOverNearby380() {
        val snapshot = snapshot(bus("BUS244", "244", 1 to -60, 2 to 60), bus("BUS380", "380", 1 to -60, 2 to 60), road380 = 51.4946)
        val you = Coordinate(51.4946, 0.0700)
        assertEquals("BUS380", snapshot.yours(you, last = "BUS244", chosen = "BUS244", now = after(0))?.second?.id)
        assertEquals("BUS380", snapshot.besideYou(you, chosen = "BUS244", now = after(0))?.id)
    }

    /** The one you meant to get is still coming to the stop; the one that has just left it is right by you. */
    @Test fun aBusThatHasLeftYourStopIsYoursBeforeOneStillComing() {
        val snapshot = snapshot(bus("BUS244", "244", 1 to 20, 2 to 240), bus("BUS380", "380", 1 to -40, 2 to 120))
        assertEquals("BUS380", snapshot.yours(Coordinate(51.4910, 0.0672), last = null, chosen = "BUS244", now = after(0))?.second?.id)
        // With no idea where you are, it's the one you said.
        assertEquals("BUS244", snapshot.yours(null, last = null, chosen = "BUS244", now = after(0))?.second?.id)
        assertNull(snapshot.yours(null, last = null, chosen = null, now = after(0)))
    }

    /** Taken down as on the 244, and the live buses have you on the 380: seen twice running, that's what it says. */
    @Test fun onAnotherLinesBusItsNameAndTimesAreThatOnes() = runTest {
        val there = journey.copy(legs = journey.legs.map { if (it.id == "bus") it.copy(alternativeLines = listOf(MultiBusFixture.also380.copy(
            start = Coordinate(51.4928, 0.0650), end = Coordinate(51.4928, 0.0850)))) else it })
        val ride = there.legs[1]
        // Asked just before the buses came, or only once they had gone: then nothing says which you got on.
        for ((asked, logged) in listOf(330 to "tfl-BUS244", 360 to null)) {
            val road = Road(this, road380 = 51.4946)
            road.now = after(asked)
            road.buses = bus("BUS244", "244", 1 to 360, 2 to 480, 3 to 1080) + bus("BUS380", "380", 1 to 360, 2 to 480, 3 to 960)
            road.hear(ride)
            road.now = after(360)
            val trip = road.trip(there)
            trip.take(LiveTrip.Step.Boarded(ride))
            assertEquals(logged, trip.yourDeparture?.id)
            for ((second, seen) in listOf(420 to "244", 424 to "380")) {
                road.now = after(second)
                road.see(Coordinate(51.4946, 0.0700))
                trip.refresh()
                assertEquals(seen, trip.activeLeg(1).line, "at $second")
            }
            assertEquals("tfl-BUS380", trip.yourDeparture?.id)
            assertEquals(after(360), trip.yourDeparture?.expected)
            assertEquals(after(960), trip.timeline.steps[1].arrival)
        }
    }

    /** The 380 takes another street from the same stop: riding along it puts you on the bus with no tap. */
    @Test fun autoBoardsAlternative380RunningOnDifferentStreetWithoutTap() = runTest {
        val road = Road(this, road380 = 51.4925)
        val atStop = journey.copy(legs = journey.legs.drop(1).map { if (it.id == "bus") it.copy(alternativeLines = listOf(MultiBusFixture.also380.copy(
            start = Coordinate(51.4925, 0.0650), end = Coordinate(51.4925, 0.0850)))) else it })
        val ride = atStop.legs[0]
        road.now = after(360)
        road.buses = bus("BUS380", "380", 1 to 330, 2 to 450, 3 to 660)
        road.hear(ride)
        assertEquals(listOf("380"), road.live.roads(ride).map { it.id })
        road.see(Coordinate(51.4925, 0.0700), speed = 7.0)
        val trip = road.trip(atStop)
        trip.refresh()
        assertTrue(!trip.boarded)
        road.now = after(380)
        road.see(Coordinate(51.4925, 0.0725), speed = 7.0)
        trip.refresh()
        assertTrue(trip.boarded)
    }

    // From the next stop along

    private val across = Coordinate(stop.latitude + 0.0013, stop.longitude)
    private fun fromAcross(name: String = "Station Road", at: Coordinate = across) =
        PlannedTripFixture.departure("tfl-Z", "380", at = 9).copy(stopName = name, stopCoordinate = at)

    @Test fun aBusFromAnotherStopNamesThatStop() = runTest {
        for ((bus, name) in listOf(fromAcross() to "Station Road", fromAcross("Stop A / High Street", stop) to "Stop A")) {
            val road = Road(this)
            road.see(home)
            road.boards[ride.id] = PlannedTripFixture.board(listOf(bus), "tfl-Z")
            val trip = road.trip(journey)
            trip.refresh()
            assertEquals(name, trip.activeLeg(1).fromName)
        }
    }

    /** At the plan's own stop there's still a road to cross: the walk goes on to the stop your bus leaves from. */
    @Test fun theWalkGoesToTheStopYourBusLeavesFrom() = runTest {
        val road = Road(this)
        road.see(stop)
        road.boards[ride.id] = PlannedTripFixture.board(listOf(fromAcross()), "tfl-Z")
        val trip = road.trip(journey)
        trip.refresh()
        assertEquals(0, trip.legIndex)
        assertEquals(across, trip.walk?.path?.last())
        assertTrue(assertNotNull(trip.remainingWalk) > 100)
        road.now = after(100)
        road.see(across)
        trip.refresh()
        assertEquals(1, trip.legIndex)
    }
}
