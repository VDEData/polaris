package polaris.engine

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import polaris.engine.MultiBusFixture.arrivalLines
import polaris.engine.MultiBusFixture.json
import polaris.engine.PlannedTripFixture.at
import polaris.engine.PlannedTripFixture.board
import polaris.engine.PlannedTripFixture.bus
import polaris.engine.PlannedTripFixture.busThenTrain
import polaris.engine.PlannedTripFixture.departure
import polaris.engine.PlannedTripFixture.home
import polaris.engine.PlannedTripFixture.make
import polaris.engine.PlannedTripFixture.minutes
import polaris.engine.PlannedTripFixture.off
import polaris.engine.PlannedTripFixture.stop
import polaris.engine.PlannedTripFixture.t0
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The awkward cases of which departure you're told to go for, and what the page, the results and Go
 * say follows from it. From RightBusTests.swift.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class RightBusTest {
    private val query = JourneyQuery(Place(name = "Home", coordinate = home), Place(name = "Work", coordinate = off), TimeMode.LeaveNow)

    private fun TestScope.trip(
        journey: Journey, picks: Map<String, DeparturePick> = emptyMap(), startingFrom: Journey? = null, saved: SavedTrip? = null,
        clock: () -> Instant = { t0 }, board: (Leg) -> DepartureBoard?,
    ) = LiveTrip(journey, query, this, clock, { null }, board, {}, RecordedAlerts(), isOnline = { false }, saved = saved, picks = picks, startingFrom = startingFrom)

    private fun leave(trip: LiveTrip): Instant =
        TripAlerts.plan(trip.timeline, 0, trip.log, "Work", t0).first { it.kind is TripAlert.Kind.Leave }.date

    // Before Go

    @Test fun aBusYouCantReachIsntYoursEvenWithNoOther() {
        val journey = bus(leaves = 5.0)
        val ride = journey.legs[1]
        val board = DepartureBoard.merging(listOf(departure("tfl-A", at = 1)), ride, null, t0)
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0) { board }
        assertNull(plan.service(ride))
        assertTrue(plan.hasPassed && plan.needsAnother)
        assertEquals("tfl-A", plan.missed?.id)
        assertTrue(plan.journey.legs[0].arrival <= plan.journey.legs[1].departure)
    }

    @Test fun aBusLessThanAMinuteTooSoonIsStillWorthARun() {
        val journey = bus(leaves = 5.0)
        val plan = make(journey, listOf(departure("tfl-A", at = 4.2)))
        assertEquals("tfl-A", plan.service(journey.legs[1])?.id)
        assertFalse(plan.needsAnother)
    }

    @Test fun leavingAtATimeNeverSetsOffBeforeIt() {
        val journey = bus(leaves = 18.0).let { plan ->
            plan.copy(departure = at(10), legs = plan.legs.mapIndexed { i, leg -> if (i == 0) leg.copy(departure = at(10), arrival = at(15)) else leg })
        }
        val plan = make(journey, listOf(departure("tfl-A", at = 16)), leaving = TimeMode.DepartAt(at(10)))
        assertEquals(10.0, minutes(plan.journey.departure))
    }

    @Test fun arrivingByATimeHurriesRatherThanBeingLate() {
        val journey = bus(leaves = 6.0)
        val plan = make(journey, listOf(departure("tfl-A", at = 5.5), departure("tfl-B", at = 12)), leaving = TimeMode.ArriveBy(at(20)))
        assertEquals("tfl-A", plan.service(journey.legs[1])?.id)
        assertTrue(minutes(plan.journey.arrival) <= 20)
    }

    @Test fun arrivingByATimeLooksPastTheNearestFew() {
        val journey = bus(leaves = 26.0)
        val buses = listOf(departure("tfl-A", at = 15)) + (20..27).map { departure("tfl-$it", at = it, ride = 22.0) }
        assertTrue(minutes(make(journey, buses, leaving = TimeMode.ArriveBy(at(40))).journey.arrival) <= 40)
    }

    @Test fun anUnknownEffectIsAWaitNotADifference() {
        val journey = busThenTrain(22.0, 32.0)
        val ride = journey.legs[1]
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0, comparing = true) { leg ->
            if (leg.id == ride.id) board(listOf(departure("tfl-A", at = 6), departure("tfl-B", at = 15)))
            else board(listOf(departure("X", "Mildmay", at = 22, ride = 10.0, mode = LegMode.rail)), "X")
        }
        val later = DepartureChoices.make(plan.board(ride), ride, BusReach.of(at(5), now = t0, at = ride.stop), t0, plan.differences[ride.id], room = 4).choices.last()
        assertEquals(DepartureChoices.Caption.In(15), later.caption)
        assertTrue(later.isWait && !later.isYours)
        // An hour off and not yours, it isn't called yours.
        val far = DepartureChoices.make(board(listOf(departure("tfl-A", at = 6), departure("s1", at = 75)), "tfl-A"), ride, BusReach.of(at(5), now = t0, at = ride.stop), t0, emptyMap(), room = 4)
        assertEquals(listOf(DepartureChoices.Caption.In(6), DepartureChoices.Caption.Later), far.choices.map { it.caption })
    }

    @Test fun aCancelledChangeWithNothingAfterItPromisesNoArrival() {
        val journey = busThenTrain(22.0, 32.0)
        val train = journey.legs[2]
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0) { leg ->
            if (leg.mode == LegMode.bus) board(listOf(departure("tfl-A", at = 6)))
            else board(listOf(departure("X", "Mildmay", at = 22, ride = 10.0, mode = LegMode.rail, cancelled = true)), "X")
        }
        assertEquals("X", plan.cancelled?.id)
        assertTrue(plan.needsAnother && !plan.hasPassed)
        assertEquals("tfl-A", plan.service(journey.legs[1])?.id, "the bus to it still runs")
        assertEquals(true, plan.service(train)?.isCancelled)
        assertEquals(32.0, minutes(plan.journey.arrival), "the plan's, not a time made up from where the board ends")
        assertTrue(plan.isGuess && !plan.isArrivalCertain)
        val alerts = TripAlerts.plan(plan.timeline, 0, TripLog(began = t0), "Work", t0)
        assertTrue("getoff.2" !in alerts.map { it.id })
    }

    @Test fun theWalkToAnotherStopCountsAtAChangeToo() {
        val journey = busThenTrain(22.0, 32.0).let { plan -> plan.copy(legs = plan.legs.map { if (it.id == "train") it.copy(mode = LegMode.bus, line = "53") else it }) }
        val ride = journey.legs[2]
        val far = departure("tfl-C", "380", at = 19).copy(stopCoordinate = Coordinate(51.4928, 0.085))
        assertTrue(far.isTooSoon(ride, at(18)))
        val near = departure("tfl-D", "53", at = 22).copy(stopCoordinate = off)
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, mapOf(ride.id to DeparturePick(far, byYou = true)), t0) { leg ->
            if (leg.id == ride.id) board(listOf(far, near), "tfl-D") else board(listOf(departure("tfl-A", at = 6)))
        }
        assertEquals("tfl-D", plan.service(ride)?.id)
        assertEquals(PlannedTrip.Lost.Reason.tooFar, plan.lost[ride.id]?.reason)
    }

    /** A timetable's bus due any minute, on a line TfL has listed every bus of, would be on the road. */
    @Test fun aTimetableBusTfLDoesntHaveIsntComing() {
        val pick = DeparturePick(departure("s1", at = 8), byYou = true)
        val followed = board(listOf(departure("tfl-A", at = 27))).copy(followed = setOf(Journey.normalise("244")))
        assertEquals(DeparturePick.Standing.Lost(PlannedTrip.Lost.Reason.notComing), pick.standing(followed, t0))
        assertEquals(DeparturePick.Standing.Unseen, pick.standing(board(listOf(departure("tfl-A", at = 27))), t0), "not listed yet")
        assertEquals(DeparturePick.Standing.On(departure("tfl-A", at = 15)), pick.standing(board(listOf(departure("tfl-A", at = 15))), t0), "running late")
        val later = DeparturePick(departure("s2", at = 20), byYou = true)
        assertEquals(DeparturePick.Standing.On(departure("tfl-A", at = 27)), later.standing(followed, t0))
    }

    // TfL's buses

    private fun snapshot(watch: BusWatch, vararg predictions: TfLBuses.Prediction, answered: Map<String, Instant> = mapOf("244" to t0)) = BusSnapshot(
        watch, watch.allLines.map { BusSnapshot.Line(it, MultiBusFixture.route(it.lineID), stopIndex = 1, endIndex = 3, answeredAt = answered[it.lineID]) },
        predictions.toList(), updatedAt = answered.values.max(),
    )

    private fun due(vehicle: String, stop: Int, minutes: Double, to: String = "Abbey Wood") = MultiBusFixture.prediction(vehicle, "244", stop, minutes * 60, to)
    private val watch = BusWatch("244", "244", boarding = stop, alighting = off)

    @Test fun aBusThatFinishesAtYourStopIsntOffered() {
        val ride = bus().legs[1]
        fun coming(vararg predictions: TfLBuses.Prediction) = snapshot(watch, *predictions).departures(ride, at(1)).map { it.id }
        assertEquals(emptyList(), coming(due("A", 0, 3.0, "Woolwich Stop A"), due("A", 1, 6.0, "Woolwich Stop A")), "it says so on the front")
        assertEquals(listOf("tfl-A"), coming(due("A", 1, 6.0)), "nothing says it stops here")
        assertEquals(listOf("tfl-B"), coming(due("A", 1, 6.0), due("B", 1, 9.0), due("B", 3, 21.0)), "TfL lists the stops after it for the next one")
    }

    @Test fun oneLinesOldTimesDontPassForAnothersNewOnes() {
        val ride = bus().legs[1]
        val both = watch.copy(alternatives = listOf(BusWatch.WatchedLine("380", "380", boarding = stop, alighting = off)))
        val snapshot = snapshot(both, due("A", 1, 6.0), due("A", 3, 16.0), answered = mapOf("244" to t0, "380" to at(1)))
        assertEquals(listOf("tfl-A"), snapshot.departures(ride, at(1.5)).map { it.id })
        assertTrue(snapshot.isFresh(at(2.5)) && !snapshot.isFresh(snapshot.lines[0], at(2.5)))
        assertEquals(emptyList(), snapshot.departures(ride, at(2.5)))
    }

    /** The timetable lists another line at the stop before; it calls at yours too, so that's where you get on. */
    @Test fun anotherLineIsCaughtFromYourOwnStop() {
        val known = MultiBusFixture.route("380").let { route ->
            // 150 m before yours: near enough to be taken for it.
            route.copy(stops = route.stops.mapIndexed { i, at -> if (i == 0) at.copy(coordinate = Coordinate(stop.latitude, stop.longitude - 0.0022)) else at })
        }
        val other = BusWatch.WatchedLine("380", "380", boarding = known.stops[0].coordinate, alighting = off)
        val ride = BusRide(watch.copy(alternatives = listOf(other))).looking(other, TfLBusFeed.Routes(listOf(known), null))
        assertEquals(1, ride.found["380"]?.stopIndex)
        assertEquals(3, ride.found["380"]?.endIndex)
    }

    // On the list

    @Test fun aCardNamesTheBusItsTimesAreFor() = runTest {
        val journey = bus().let { plan ->
            plan.copy(legs = plan.legs.map { if (it.id == "bus") it.copy(platform = "A", alternativeLines = listOf(MultiBusFixture.also380)) else it })
        }
        val http = MultiBusFixture.http { request ->
            val lines = request.arrivalLines
            when {
                lines != null -> json(MultiBusFixture.arrivalsJson(
                    MultiBusFixture.prediction("V380", "380", 1, 480), MultiBusFixture.prediction("V380", "380", 3, 1200), due("V244", 1, 18.0), due("V244", 3, 30.0)))
                "outbound" in request.url -> json(MultiBusFixture.routeJson(if ("/380/" in request.url) "380" else "244"))
                else -> HttpResponse(404, ByteArray(0))
            }
        }
        val rides = RideTimes(TfLBusFeed(http, TfLRequestBudget(100), { t0 }, StandardTestDispatcher(testScheduler)))
        val planner = TripPlanner(DepartureStore(DepartureProvider(http), { t0 }), rides, { t0 })
        rides.refresh(listOf(assertNotNull(BusWatch.fromLeg(journey.legs[1]))), null, t0)
        val bus = assertNotNull(planner.plan(journey, TimeMode.LeaveNow, t0).service(journey.legs[1]))
        assertEquals("380", bus.line)
        val card = assertNotNull(planner.live(journey, TimeMode.LeaveNow, t0)).legs[1]
        assertEquals("380", card.line)
        assertEquals(bus.platform, card.platform)
        assertEquals(listOf("380", "244"), card.allLines, "the planned one is still one you could take")
        assertEquals(journey.legs[1].id, card.id)
    }

    // In Go

    @Test fun goSaysToLeaveForTheBusYouChose() = runTest {
        val journey = bus(leaves = 25.0)
        val ride = journey.legs[1]
        val early = departure("early", at = 11)
        val board = board(listOf(early, departure("a", at = 25)), "a")
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, mapOf(ride.id to DeparturePick(early, byYou = true)), t0) { board }
        val trip = trip(journey, plan.picks, plan.journey) { board }
        assertEquals(11.0, minutes(trip.timeline.steps[1].departure))
        assertTrue(trip.timeline.steps[0].arrival <= trip.timeline.steps[1].departure)
        assertTrue(minutes(leave(trip)) in 4.0..6.0, "in time for the 11, not the 25: ${minutes(leave(trip))}")
    }

    @Test fun aLaterBusChosenHoldsThroughARelaunchWithNoSignal() = runTest {
        val journey = bus(leaves = 15.0)
        val ride = journey.legs[1]
        val later = departure("later", at = 30)
        val board = board(listOf(departure("a", at = 15), later), "a")
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, mapOf(ride.id to DeparturePick(later, byYou = true)), t0) { board }
        val trip = trip(journey, plan.picks, plan.journey) { board }
        assertEquals(minutes(plan.journey.departure), minutes(trip.timeline.journey.departure))
        assertTrue(minutes(leave(trip)) in 23.0..25.0, "for the 30: ${minutes(leave(trip))}")
        var now = t0
        val again = trip(journey, saved = assertNotNull(SavedTrip.decode(SavedTrip.encode(trip.saved))), clock = { now }) { null }
        again.catchUp()
        assertEquals(30.0, minutes(again.timeline.steps[1].departure))
        assertEquals(44.0, minutes(again.eta))
        assertEquals(false, again.timeline.steps[1].service?.isRealtime, "nothing says it's live")
        assertNull(again.board(ride), "and there's no list to show")
        // Once it has gone with still nothing known, the guess is the soonest it could be, not hours off.
        now = at(33)
        again.refresh()
        assertTrue(minutes(again.eta) < 60)
    }

    @Test fun changingYourMindAtTheStopIsntMissingTheFirst() = runTest {
        val journey = bus(leaves = 5.0).let { plan -> plan.copy(legs = plan.legs.drop(1), departure = at(5)) }
        val ride = journey.legs[0]
        val later = departure("b", at = 15)
        val board = board(listOf(departure("a", at = 5), later), "a")
        var now = t0
        val trip = trip(journey, clock = { now }) { board }
        trip.pick(later, ride)
        for (minute in 1..7) {
            now = at(minute)
            trip.refresh()
        }
        assertEquals(at(15), trip.rideDeparture)
        assertNull(trip.gone)
    }

    @Test fun gettingOnTheOneYouChoseRecordsThatOne() = runTest {
        val journey = bus(leaves = 5.0)
        val ride = journey.legs[1]
        val later = departure("b", at = 15)
        val board = board(listOf(departure("a", at = 5), departure("c", "380", at = 15), later), "a")
        var now = at(5)
        val trip = trip(journey, clock = { now }) { board }
        trip.pick(later, ride)
        for (minute in 6..15) {
            now = at(minute)
            trip.refresh()
        }
        trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals("b", trip.yourDeparture?.id)
        assertEquals(29.0, minutes(trip.eta))
    }

    @Test fun aTrainHeldAfterYouGotOnGetsYouThereLater() = runTest {
        val journey = Go.bakerloo
        val ride = journey.legs[1]
        val drive = Drive(this, journey, Go.at("06:41:00"), Go.bakerlooBoards(journey), null)
        val trip = drive.trip
        trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals("Bakerloo-06:41:00", trip.yourDeparture?.id)
        val held = drive.boards.getValue(ride.id)
        drive.boards[ride.id] = held.copy(departures = held.departures.map { if (it.id == "Bakerloo-06:41:00") it.copy(arrivalThere = Go.at("06:59:00")) else it })
        drive.steady("06:44:00")
        assertEquals(Go.at("06:59:00"), trip.rideArrival)
        assertTrue(assertNotNull(drive.alerts.time("getoff.1")) > Go.at("06:56:00"))
        drive.steady("06:49:30")
        assertEquals(1, trip.legIndex)
        // Off its board since, it keeps the time it last had.
        drive.boards[ride.id] = held.copy(departures = held.departures.filter { it.id != "Bakerloo-06:41:00" })
        drive.steady("06:52:00")
        assertEquals(Go.at("06:59:00"), trip.rideArrival)
    }

    @Test fun getOffNextIsSaidOnceAcrossARelaunch() = runTest {
        val journey = Go.busJourney()
        val drive = Drive(this, journey, Go.t0.plusSeconds(300), emptyMap(), Go.b)
        drive.trip.take(LiveTrip.Step.Boarded(journey.legs[1]))
        drive.steady(Go.t0.plusSeconds(640))
        drive.see(Go.t0.plusSeconds(650), Go.alongRide(1620.0), 6.0, 90.0)
        assertEquals(listOf("getoff.now.1"), drive.alerts.immediate.map { it.id })
        val saved = assertNotNull(SavedTrip.decode(SavedTrip.encode(drive.trip.saved)))
        val again = Drive(this, journey, Go.t0.plusSeconds(652), emptyMap(), Go.alongRide(1625.0), saved = saved)
        again.trip.catchUp()
        again.see(Go.t0.plusSeconds(655), Go.alongRide(1630.0), 6.0, 90.0)
        assertEquals(emptyList(), again.alerts.immediate.map { it.id })
    }
}
