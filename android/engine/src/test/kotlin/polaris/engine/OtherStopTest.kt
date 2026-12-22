package polaris.engine

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import polaris.engine.MultiBusFixture.after
import polaris.engine.MultiBusFixture.arrivalLines
import polaris.engine.MultiBusFixture.arrivalsJson
import polaris.engine.MultiBusFixture.asked
import polaris.engine.MultiBusFixture.busLeg
import polaris.engine.MultiBusFixture.http
import polaris.engine.MultiBusFixture.json
import polaris.engine.MultiBusFixture.prediction
import polaris.engine.MultiBusFixture.routeJson
import java.io.IOException
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/**
 * One line of a ride leaves from its own stop and another from the next one along: Go times each stop
 * from where you are, so what it offers, what it goes for and what its card says are the same buses.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class OtherStopTest {
    private fun at(seconds: Int): Instant = Go.t0.plusSeconds(seconds.toLong())
    private fun bus(id: String, line: String, seconds: Int, from: Coordinate = Go.b) = Departure(
        id = id, line = line, mode = LegMode.bus, lineColor = null, headsign = "Ilford", stopName = if (from == Go.b) "B" else "Station Road", stopCoordinate = from,
        scheduled = at(seconds), expected = at(seconds), isRealtime = true, isCancelled = false, arrivalThere = at(seconds + 600),
    )

    /** The 25 from B, and the 205 that would do, from wherever its departures say. */
    private val either = Go.busJourney().let { plan ->
        plan.copy(legs = plan.legs.mapIndexed { i, leg -> if (i == 1) leg.copy(alternativeLines = listOf(Leg.AlternativeLine("205"))) else leg })
    }
    private val ride = either.legs[1]
    private fun stop(place: Coordinate) = BusReach.Stop.of(place, null)

    /** The same with a walk of [metres] to B. */
    private fun walking(metres: Double): Journey {
        val end = at((metres / Connection.walkingSpeed).toInt())
        return either.copy(legs = either.legs.mapIndexed { i, leg ->
            when (i) {
                0 -> leg.copy(path = listOf(Go.alongRide(-metres), Go.b), distanceMeters = metres, arrival = end)
                1 -> leg.copy(departure = end, arrival = end.plusSeconds(600))
                else -> leg
            }
        })
    }

    private fun TestScope.go(vararg buses: Departure, yours: Departure, plan: Journey = either, start: Coordinate = Go.a, byYou: Boolean = false) =
        Drive(this, plan, at(0), mapOf(ride.id to DepartureBoard("B", buses.toList(), yours.id)), start, picks = mapOf(ride.id to DeparturePick(yours, byYou = byYou)))
            .also { drive -> for (second in listOf(0, 1, 2)) drive.stand(second, start) }

    private fun Drive.stand(second: Int, place: Coordinate, speed: Double? = null) {
        see(at(second), place, speed = speed)
        refresh()
    }

    private val Drive.goingFor: String? get() = trip.timeline.steps[1].service?.id
    private val Drive.reach: BusReach get() = assertNotNull(trip.busReach)
    private fun BusReach.walks(second: Int, from: Coordinate) = canCatch(at(second), stop(from)) && !needsRun(at(second), stop(from))

    /** On the way past B to the 205's stop, B's own bus is nearer: tapped, it's yours. */
    @Test fun aBusYouPassOnTheWayCanBeTaken() = runTest {
        val far = Go.alongRide(400.0)
        val own = bus("tfl-N", "25", 250)
        val drive = go(own, bus("tfl-Z", "205", 900, far), yours = bus("tfl-Z", "205", 900, far))
        assertEquals("tfl-Z", drive.goingFor)
        assertTrue(drive.reach.walks(250, Go.b))
        assertEquals(-11, drive.trip.differences(ride)["tfl-N"])
        drive.trip.pick(own, ride)
        assertEquals("tfl-N", drive.goingFor)
        assertEquals(277.0, assertNotNull(drive.trip.remainingWalk), 3.0)
    }

    /** One nobody could get to at the far stop doesn't put off the one a minute ahead of you. */
    @Test fun aBusOutOfReachFromAnotherStopHidesNoneFromYours() = runTest {
        val far = Go.alongRide(400.0)
        val cancelled = bus("tfl-OLD", "25", 300).copy(isCancelled = true)
        val drive = go(cancelled, bus("tfl-Z", "205", 380, far), bus("tfl-OK", "25", 420), bus("tfl-LATE", "25", 900), yours = cancelled)
        drive.stand(240, Go.a)
        drive.stand(290, Go.alongRide(-60.0))
        drive.stand(300, Go.alongRide(-60.0))
        assertFalse(drive.reach.canCatch(at(380), stop(far)))
        assertEquals("tfl-OK", drive.goingFor)
    }

    /** Waiting where the 205 stops, with it gone from the board: not the 25 leaving B, three minutes back, in ten seconds. */
    @Test fun waitingAtAnotherStopTheNextIsOneYouCanReach() = runTest {
        val along = Go.alongRide(200.0)
        val yours = bus("tfl-Z", "205", 520, along)
        val drive = go(yours, yours = yours)
        drive.stand(400, along)
        assertTrue(drive.trip.isWaiting)
        drive.boards[ride.id] = DepartureBoard("B", listOf(bus("tfl-IMP", "25", 610), bus("tfl-LATER", "25", 900)), null)
        drive.stand(600, along)
        assertFalse(drive.reach.canCatch(at(610), stop(Go.b)))
        assertEquals("tfl-LATER", drive.goingFor)
    }

    /** Paddington to Baker Street, then a bus there or from [metres] along the road. */
    private inner class Change(metres: Double) {
        val journey = Go.bakerloo.let { plan -> plan.copy(legs = plan.legs.mapIndexed { i, leg -> if (i == 3) leg.copy(mode = LegMode.bus, platform = null) else leg }) }
        val ride = journey.legs[3]
        val own = assertNotNull(ride.start)
        val along = Coordinate(own.latitude + metres / 111_195.0, own.longitude)
        val back = stop(along).walk(stop(own))
        val got = journey.legs[1].arrival
        val log = TripLog(began = journey.departure, boardings = mapOf(1 to TripLog.Boarding(journey.legs[1].departure, null)), ended = mapOf(0 to journey.legs[0].arrival, 1 to got))
        fun bus(id: String, due: Instant) = Departure(id, "25", LegMode.bus, null, "", "Own", own, due, due, isRealtime = true, isCancelled = false, arrivalThere = due.plusSeconds(600))
    }

    /** At a change too, however long you've stood there. */
    @Test fun waitingAtAnotherStopOfAChangeTheNextIsOneYouCanReach() {
        val change = Change(200.0)
        val now = change.got.plusSeconds(300)
        val timeline = TripTimeline.make(
            change.journey, change.log.copy(ended = change.log.ended + (2 to change.got)), current = 3, now = now,
            ways = TripTimeline.Ways(listOf(stop(change.along) to 0.0, stop(change.own) to change.back)),
        ) { if (it.id == change.ride.id) DepartureBoard("", listOf(change.bus("tfl-IMP", now.plusSeconds(10)), change.bus("tfl-LATER", now.plusSeconds(400))), null) else null }
        assertEquals("tfl-LATER", timeline.steps[3].service?.id)
    }

    /** The run to a stop you pass is a run to there, not to the far one. */
    @Test fun aRunToAStopOnTheWayIsMeasuredToThatStop() {
        val change = Change(400.0)
        fun service(due: Long) = TripTimeline.make(
            change.journey, change.log, current = 2, now = change.got, walkLeft = 590.0,
            ways = TripTimeline.Ways(listOf(stop(change.along) to 590.0, stop(change.own) to 205.0)), aim = stop(change.along), held = setOf(change.ride.id),
        ) {
            if (it.id == change.ride.id) DepartureBoard("", listOf(change.bus("tfl-IMP", change.got.plusSeconds(due)), change.bus("tfl-LATER", change.got.plusSeconds(600))), "tfl-IMP", isInsisted = true) else null
        }.steps[3].service?.id
        assertEquals("tfl-LATER", service(5))
        assertEquals("tfl-IMP", service(110), "three and a half minutes' walk, at a run")
    }

    /** The phone loses you on the way: you're where you were last seen, not at a stop beyond it. */
    @Test fun losingTheFixPutsYouAtNoStop() = runTest {
        val nearer = Go.alongRide(-150.0)
        val yours = bus("tfl-Z", "205", 500, nearer)
        val drive = go(yours, yours = yours)
        drive.clock = at(132)
        drive.refresh()
        assertEquals(null, drive.trip.trustedPosition)
        assertFalse(drive.reach.walks(137, Go.b))
        assertFalse(drive.reach.canCatch(at(137), stop(nearer)))
    }

    /** Past B on the way to the 205's stop, and going back for the 25: it's the walk back, near or far. */
    @Test fun goingBackForABusIsTheWalkBack() = runTest {
        for (metres in listOf(140.0, 160.0)) {
            val along = Go.alongRide(metres + 60)
            val own = bus("tfl-X", "25", 1_400)
            val other = bus("tfl-Z", "205", 1_600, along)
            val drive = go(own, other, yours = other, plan = walking(1_500.0), start = Go.alongRide(-1_500.0))
            drive.stand(1_000, Go.alongRide(metres))
            assertEquals(0, drive.trip.legIndex)
            drive.trip.pick(own, ride)
            val left = assertNotNull(drive.trip.remainingWalk)
            assertTrue(left in metres - 2..metres * ALONG_STREETS + 2, "$left m")
            assertFalse(drive.reach.canCatch(at(1_005), stop(Go.b)))
            assertTrue(drive.reach.walks(1_400, Go.b))
        }
    }

    /** Undo puts the trip back, and you back at the stop you were standing at. */
    @Test fun undoLeavesYouAtTheStopYoureAt() = runTest {
        val along = Go.alongRide(200.0)
        val other = bus("tfl-Z", "205", 520, along)
        val own = bus("tfl-X", "25", 900)
        val drive = go(other, own, yours = other)
        drive.stand(400, along)
        drive.boards[ride.id] = DepartureBoard("B", listOf(own), "tfl-X")
        drive.stand(600, along)
        assertFalse(drive.reach.canCatch(at(610), stop(Go.b)))
        drive.trip.take(LiveTrip.Step.Boarded(ride))
        drive.trip.undoLast()
        drive.stand(602, along)
        assertFalse(drive.reach.canCatch(at(610), stop(Go.b)))
        assertTrue(drive.reach.walks(900, Go.b))
    }

    /** Nobody's told to run for one that may not be coming. */
    @Test fun oneThatMayNotRunIsNoReasonToRun() = runTest {
        val closed = bus("tfl-Z", "25", 150).copy(reportedClosed = at(0))
        val drive = go(closed, bus("tfl-X", "25", 600), yours = closed, byYou = true)
        assertEquals("tfl-Z", drive.goingFor)
        assertFalse(drive.trip.isARun)
        val coming = go(closed.copy(reportedClosed = null), yours = closed.copy(reportedClosed = null), byYou = true)
        assertTrue(coming.trip.isARun)
    }

    /** A walk the planner drew no path for is still as far as the stop the bus leaves from. */
    @Test fun aWalkWithNoPathGoesOnToTheOtherStop() = runTest {
        val along = Go.alongRide(200.0)
        val plan = either.copy(legs = either.legs.mapIndexed { i, leg -> if (i == 0) leg.copy(path = emptyList()) else leg })
        val other = bus("tfl-Z", "205", 360, along)
        val query = JourneyQuery(Place(name = "Start", coordinate = Go.a), Place(name = "End", coordinate = Go.d), TimeMode.LeaveNow)
        var now = at(0)
        var place = Go.a
        val boards = mutableMapOf(ride.id to DepartureBoard("B", listOf(other), "tfl-Z"))
        val trip = LiveTrip(plan, query, this, { now }, { LiveTrip.Fix(place, now, null, 10.0) }, { boards[it.id] }, {}, RecordedAlerts(), picks = mapOf(ride.id to DeparturePick(other)))
        trip.refresh()
        assertTrue(assertNotNull(trip.busReach).needsRun(at(360), stop(along)))
        assertEquals(Connection.Verdict.missing, trip.connection?.verdict)
        now = at(300)
        place = along
        trip.refresh()
        assertEquals(1, trip.legIndex)
        boards[ride.id] = DepartureBoard("B", listOf(bus("tfl-X", "25", 900)), "tfl-X")
        now = at(450)
        trip.refresh()
        assertFalse(assertNotNull(trip.busReach).canCatch(at(460), stop(Go.b)), "B is three minutes back")
    }

    /** The 205's stop comes first on the walk to B: its buses are timed from there, not by going on to B and back. */
    @Test fun aStopYouPassIsTimedFromWhereYouAre() = runTest {
        val nearer = Go.alongRide(-300.0)
        val own = bus("tfl-X", "25", 900)
        val drive = go(bus("tfl-N", "205", 480, nearer), bus("tfl-S", "205", 720, nearer), own, yours = own, plan = walking(810.0), start = Go.alongRide(-810.0))
        assertTrue(drive.reach.walks(480, nearer))
        assertTrue(drive.reach.walks(720, nearer))
        assertTrue(drive.reach.needsRun(at(300), stop(nearer)))
        assertFalse(drive.reach.canCatch(at(120), stop(nearer)))
        assertFalse(drive.reach.walks(480, Go.b))
    }

    /** The route's page says the same before you press Go. */
    @Test fun aStopYouPassIsTimedFromWhereYouAreOnTheRoutesPageToo() {
        val nearer = Go.alongRide(-300.0)
        val early = bus("tfl-N", "205", 480, nearer)
        val own = bus("tfl-X", "25", 900)
        fun page(vararg held: Departure) = PlannedTrip.make(
            walking(810.0), TimeMode.LeaveNow, held.associate { ride.id to DeparturePick(it, byYou = true) }, at(0), comparing = true,
        ) { if (it.id == ride.id) DepartureBoard("B", listOf(bus("tfl-GONE", "205", 120, nearer), bus("tfl-R", "205", 300, nearer), early, own), "tfl-X") else null }
        val trip = page()
        val reach = assertNotNull(trip.reach(ride, at(0)))
        assertTrue(early.isTooSoon(reach).not() && !early.needsRun(reach))
        assertTrue(bus("tfl-R", "205", 300, nearer).needsRun(reach))
        assertTrue(bus("tfl-GONE", "205", 120, nearer).isTooSoon(reach))
        assertEquals("tfl-N", trip.service(ride)?.id, "the first you can walk to")
        val run = page(bus("tfl-R", "205", 300, nearer))
        assertEquals("tfl-R", run.service(ride)?.id)
        assertTrue(run.lost.isEmpty())
        // Six and a bit minutes to that stop, where B is ten.
        assertEquals(378.0, assertNotNull(run.standBy(ride)) since at(0), 5.0)
        // It's nearer, where the next stop along is further on.
        assertTrue(walking(810.0).walkOn(stop(nearer), 1) < 0)
        assertTrue(walking(810.0).walkOn(stop(Go.alongRide(200.0)), 1) > 0)
    }

    /** Ambling along, the card and the map go by one pace. */
    @Test fun aSlowWalkIsOnePace() = runTest {
        val yours = bus("tfl-X", "25", 1_410)
        val drive = go(yours, yours = yours, plan = walking(1_000.0), start = Go.alongRide(-1_000.0))
        drive.stand(4, Go.alongRide(-1_000.0), speed = 0.65)
        assertEquals(Connection.Verdict.comfortable, drive.trip.connection?.verdict)
        assertTrue(drive.reach.walks(1_410, Go.b))
    }

    /** Woken well off the walk, the far stop is as far as it is, once. */
    @Test fun wokenOffTheWalkTheOtherStopIsCountedOnce() = runTest {
        val along = Go.alongRide(200.0)
        val other = bus("tfl-Z", "205", 1_500, along)
        val drive = go(other, yours = other)
        val off = Go.south(Go.b, 500.0)
        drive.see(at(102), off)
        val there = assertNotNull(drive.trip.standBy(ride)) since at(102)
        val straight = off.distance(along) / Connection.walkingSpeed
        assertTrue(there in straight - 5..straight * ALONG_STREETS + 5, "$there s for $straight s in a straight line")
    }

    /** Off the walk altogether, the nearer stop is the sooner. */
    @Test fun offTheWalkTheNearerStopIsTheSooner() = runTest {
        val along = Go.alongRide(200.0)
        val other = bus("tfl-Z", "205", 1_600, along)
        val drive = go(other, yours = other)
        drive.stand(35, Go.south(Go.b, 1_350.0))
        for (due in 1_000..1_500 step 30) {
            if (drive.reach.walks(35 + due, along)) assertTrue(drive.reach.walks(35 + due, Go.b), "$due s")
            if (drive.reach.canCatch(at(35 + due), stop(along))) assertTrue(drive.reach.canCatch(at(35 + due), stop(Go.b)), "$due s")
        }
    }

    /** Walking from one stop to the other as you wait, the page follows. */
    @Test fun walkingBetweenStopsRedrawsThePage() = runTest {
        val along = Go.alongRide(200.0)
        val far = bus("tfl-Z", "205", 480, along)
        val own = bus("tfl-X", "25", 700)
        val drive = Drive(this, either, at(240), mapOf(ride.id to DepartureBoard("B", listOf(far, own), "tfl-X")), Go.b, picks = mapOf(ride.id to DeparturePick(own)))
        drive.see(at(240), Go.b)
        drive.trip.pick(far, ride)
        drive.see(at(242), Go.b)
        val shown = drive.trip.shown.value
        val before = drive.reach
        drive.see(at(285), Go.alongRide(120.0))
        assertNotEquals(before, drive.reach)
        assertNotEquals(shown, drive.trip.shown.value)
    }

    /** TfL stops answering while yours waits behind another at its first stop: it's still the one shown. */
    @Test fun yoursStaysWhereItWasWhenTfLStopsAnswering() = runTest {
        fun waiting(id: String, minutes: Int) = arrayOf(
            prediction(id, "244", 0, minutes * 60 - 120), prediction(id, "244", 1, minutes * 60), prediction(id, "244", 3, minutes * 60 + 720),
        )
        val coming = arrayOf(prediction("COMING", "244", 1, 100), prediction("COMING", "244", 3, 820))
        var isDown = false
        val store = LiveBusStore(
            http { request ->
                if (request.arrivalLines == null) {
                    val (_, line, _, _, way) = request.asked.split("/")
                    if (way == "outbound") json(routeJson(line)) else json("""{"lineId":"$line","stopPointSequences":[]}""")
                } else if (isDown) throw IOException("down")
                else json(arrivalsJson(*coming, *waiting("A", 9), *waiting("B", 17)))
            },
            TfLRequestBudget(1000), clock = { after(currentTime / 1000.0) }, dispatcher = StandardTestDispatcher(testScheduler),
        )
        val watch = assertNotNull(BusWatch.fromLeg(busLeg("244"))).copy(isGoMode = true)
        backgroundScope.launch { store.run(watch) { null } }
        runCurrent()
        val reach = BusReach.of(ready = after(60), now = after(0))
        store.mark(LiveBusStore.Marks(yours = "B", held = "B", reach = reach))
        advanceTimeBy(2_000)
        runCurrent()
        assertTrue("B" in store.rendered.value.buses.map { it.id })
        isDown = true
        advanceTimeBy(((BusSnapshot.FRESH_SECONDS + 10) * 1000).toLong())
        runCurrent()
        store.mark(LiveBusStore.Marks(yours = null, held = "B", reach = reach))
        advanceTimeBy(2_000)
        runCurrent()
        assertEquals(listOf("B"), store.rendered.value.buses.map { it.id })
    }
}
