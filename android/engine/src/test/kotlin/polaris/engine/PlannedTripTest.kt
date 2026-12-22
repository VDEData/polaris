package polaris.engine

import polaris.engine.PlannedTripFixture.at
import polaris.engine.PlannedTripFixture.board
import polaris.engine.PlannedTripFixture.bus
import polaris.engine.PlannedTripFixture.busThenTrain
import polaris.engine.PlannedTripFixture.departure
import polaris.engine.PlannedTripFixture.make
import polaris.engine.PlannedTripFixture.minutes
import polaris.engine.PlannedTripFixture.t0
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Which departure a route's page goes for, and every time after it following from that. From PlannedTripTests.swift. */
class PlannedTripTest {
    private val journey = bus()
    private val ride = journey.legs[1]

    // Which bus

    @Test fun theFirstBusYouCanWalkToIsYours() {
        // The 380 in three minutes is gone before a 5-minute walk is done.
        val trip = make(journey, listOf(departure("tfl-A", "380", 3), departure("tfl-B", at = 9), departure("tfl-C", at = 18)))
        assertEquals("tfl-B", trip.service(ride)?.id)
        // Everything follows from it: you set off to be there, get off when it does, and walk on.
        assertEquals(9.0, minutes(trip.journey.legs[1].departure))
        assertEquals(23.0, minutes(trip.journey.arrival))
        assertEquals(4.0, minutes(trip.journey.departure))
        assertFalse(trip.hasPassed)
    }

    @Test fun aBusAlreadyLeavingAsYouArriveIsNotYours() {
        // Five minutes' walk and a bus due in five and a half: its time still moves, so it isn't promised.
        assertEquals("tfl-B", make(journey, listOf(departure("tfl-A", at = 5.5), departure("tfl-B", at = 12))).service(ride)?.id)
        // With nothing else coming, it's the one to hurry for.
        val only = make(journey, listOf(departure("tfl-A", at = 5.5)))
        assertEquals("tfl-A", only.service(ride)?.id)
        assertEquals(0.5, minutes(only.journey.departure))
    }

    @Test fun theQuickerOfTwoLinesIsYours() {
        // The 380 leaves two minutes later and is there six minutes sooner.
        val trip = make(journey, listOf(departure("tfl-A", at = 7, ride = 20.0), departure("tfl-B", "380", 9, ride = 12.0)))
        assertEquals("tfl-B", trip.service(ride)?.id)
    }

    @Test fun itDoesntChangeItsMindAsTimesShift() {
        val first = make(journey, listOf(departure("tfl-A", at = 8), departure("tfl-B", "380", 9)))
        assertEquals("tfl-A", first.picks[ride.id]?.id)
        // A slips behind B by a minute, then two: still A.
        val slipped = make(journey, listOf(departure("tfl-A", at = 11), departure("tfl-B", "380", 9)), held = first.picks, now = 1)
        assertEquals("tfl-A", slipped.picks[ride.id]?.id)
        assertEquals(at(11), slipped.picks[ride.id]?.time, "held with its time as it now stands")
        // Four minutes is worth telling you about.
        val late = make(journey, listOf(departure("tfl-A", at = 13), departure("tfl-B", "380", 9)), held = slipped.picks, now = 2)
        assertEquals("tfl-B", late.picks[ride.id]?.id)
    }

    @Test fun oneYouCanNoLongerReachIsLetGo() {
        val buses = listOf(departure("tfl-A", at = 6), departure("tfl-B", at = 14))
        val first = make(journey, buses)
        assertEquals("tfl-A", first.picks[ride.id]?.id)
        // Three minutes later you're still at home, five minutes from the stop.
        assertEquals("tfl-B", make(journey, buses, held = first.picks, now = 3).picks[ride.id]?.id)
        // Two minutes of that walk already behind you: it's still yours.
        val onTheWay = make(journey, buses, held = first.picks, now = 3, walkLeft = 2.5 * 60)
        assertEquals("tfl-A", onTheWay.picks[ride.id]?.id)
        assertEquals(6.0, minutes(onTheWay.journey.legs[1].departure))
    }

    @Test fun aTrainStaysThePlannedOneUntilYouCantMakeIt() {
        val trains = listOf(departure("early", at = 5.2, mode = LegMode.rail), departure("planned", at = 6, mode = LegMode.rail), departure("later", at = 9, mode = LegMode.rail))
        assertEquals("planned", make(journey, trains, "planned").service(ride)?.id)
        assertEquals("later", make(journey, trains, "planned", now = 3).service(ride)?.id)
        // It has gone and nothing follows: the plan's own times, and it says so.
        val gone = make(journey, listOf(trains[1]), "planned", now = 9)
        assertTrue(gone.hasPassed)
        assertEquals(journey.arrival, gone.journey.arrival)
        assertFalse(gone.isArrivalCertain)
    }

    @Test fun aRouteThatStartsAtItsStopMovesOnTheSameWay() {
        val atTheStop = journey.copy(legs = journey.legs.drop(1), departure = ride.departure)
        val trains = listOf(departure("planned", at = 6, mode = LegMode.rail), departure("later", at = 9, mode = LegMode.rail))
        assertEquals("planned", make(atTheStop, trains, "planned", now = 5).service(ride)?.id)
        val missed = make(atTheStop, trains, "planned", now = 7.5)
        assertEquals("later", missed.service(ride)?.id)
        assertEquals(9.0, minutes(missed.journey.departure))
        assertEquals(23.0, minutes(missed.journey.arrival))
        assertTrue(make(atTheStop, trains.take(1), "planned", now = 7.5).hasPassed)
        // With no departures loaded the plan stands, until its time has gone.
        assertFalse(PlannedTrip.make(atTheStop, TimeMode.LeaveNow, now = at(5)) { null }.hasPassed)
        assertTrue(PlannedTrip.make(atTheStop, TimeMode.LeaveNow, now = at(9)) { null }.hasPassed)
    }

    @Test fun arrivingByATimeKeepsToThePlan() {
        // The plan is a bus in 26 minutes; an earlier one is no use for being there by then.
        val buses = listOf(departure("tfl-A", at = 9), departure("tfl-B", at = 25))
        assertEquals("tfl-B", make(bus(leaves = 26.0), buses, leaving = TimeMode.ArriveBy(at(40))).service(ride)?.id)
        assertEquals("tfl-A", make(bus(leaves = 26.0), buses).service(ride)?.id)
    }

    @Test fun leavingLaterSkipsWhatGoesBefore() {
        val trip = make(bus(leaves = 16.0), listOf(departure("tfl-A", at = 9), departure("tfl-B", at = 17)), leaving = TimeMode.DepartAt(at(10)))
        assertEquals("tfl-B", trip.service(ride)?.id)
    }

    @Test fun aWalkAllTheWayStartsWhenYouDo() {
        val walk = journey.copy(legs = journey.legs.take(1), arrival = journey.legs[0].arrival)
        val trip = PlannedTrip.make(walk, TimeMode.LeaveNow, now = at(4)) { null }
        assertEquals(4.0 to 9.0, minutes(trip.journey.departure) to minutes(trip.journey.arrival))
        assertEquals(walk, PlannedTrip.make(walk, TimeMode.LeaveNow, now = t0) { null }.journey)
    }

    // The one you tapped

    @Test fun theOneYouTappedStaysUntilItGoes() {
        val buses = listOf(departure("tfl-A", at = 8), departure("tfl-B", at = 20))
        val mine = mapOf(ride.id to DeparturePick(buses[1], byYou = true))
        val trip = make(journey, buses, held = mine)
        assertEquals("tfl-B", trip.service(ride)?.id)
        assertEquals(true, trip.picks[ride.id]?.byYou)
        assertEquals(15.0, minutes(trip.journey.departure))
        assertEquals(34.0, minutes(trip.journey.arrival))
        assertTrue(trip.isArrivalCertain)
        // Tight, even too tight, it's still what you asked for.
        val tight = make(journey, buses, held = mine, now = 17)
        assertEquals("tfl-B", tight.service(ride)?.id)
        assertFalse(tight.isArrivalCertain, "one you'd have to run for is a guess")
        // Gone: the next, and the page can say which one went.
        val after = make(journey, listOf(departure("tfl-C", at = 32)), held = mine, now = 22)
        assertEquals("tfl-C", after.service(ride)?.id)
        assertEquals(at(20), after.lost[ride.id]?.time)
        assertEquals(false, after.picks[ride.id]?.byYou)
    }

    @Test fun aTimetableBusYouTappedBecomesTheLiveOne() {
        val mine = mapOf(ride.id to DeparturePick(departure("timetable-1", at = 20), byYou = true))
        // TfL starts following it, two minutes behind its timetable.
        val near = make(journey, listOf(departure("tfl-A", at = 9), departure("tfl-B", at = 22)), held = mine)
        assertEquals("tfl-B", near.service(ride)?.id)
        assertTrue(near.lost.isEmpty())
        // Seven behind: still the first of that line from its time on, never the one before it.
        assertEquals("tfl-B", make(journey, listOf(departure("tfl-A", at = 9), departure("tfl-B", at = 27)), held = mine).service(ride)?.id)
    }

    @Test fun aLaterRideKeepsTheOneYouTapped() {
        val journey = bus().let { it.copy(legs = it.legs + busThenTrain(22.0, 32.0).legs.last(), arrival = at(32)) }
        val train = journey.legs.last()
        val trains = listOf(departure("t1", "Mildmay", 22, 10.0, LegMode.rail), departure("t2", "Mildmay", 37, 10.0, LegMode.rail))
        fun made(held: Map<String, DeparturePick>) = PlannedTrip.make(journey, TimeMode.LeaveNow, held, t0) {
            if (it.id == ride.id) board(listOf(departure("tfl-A", at = 6))) else board(trains, "t1")
        }
        assertEquals("t1", made(emptyMap()).service(train)?.id)
        val mine = made(mapOf(train.id to DeparturePick(trains[1], byYou = true)))
        assertEquals("t2", mine.service(train)?.id)
        assertEquals(47.0, minutes(mine.journey.arrival))
        assertEquals(true, mine.picks[train.id]?.byYou)
    }

    // Live and timetable together

    @Test fun liveBusesTakeThePlaceOfTheTimetablesWhereTfLIsLooking() {
        val timetable = board(
            listOf(6, 14, 22, 30, 38).mapIndexed { i, at -> departure("s${i + 1}", at = at) }.plus(departure("x1", "380", 10)).sortedBy { it.expected }, "s1",
        )
        val merged = DepartureBoard.merging(listOf(departure("tfl-A", at = 8), departure("tfl-B", at = 26)), ride, timetable, t0)
        // The 244's own timetable up to half an hour out is the same buses, or ones that aren't
        // running; the one just after the last live bus is that bus. The 380 TfL said nothing of stays.
        assertEquals(listOf("tfl-A", "x1", "tfl-B", "s5"), merged.departures.map { it.id })
        assertEquals("tfl-A", merged.plannedId)
        // Nothing live for the line at all: its timetable stands.
        assertEquals(6, DepartureBoard.merging(emptyList(), ride, timetable, t0).departures.size)
    }

    /** What a tap would do to the arrival at the top of the page, not just to the next stop. */
    @Test fun aLaterBusThatMeetsTheSameTrainCostsNothing() {
        val journey = busThenTrain(25.0, 35.0)
        val (_, bus, train) = journey.legs
        val buses = board(listOf(departure("tfl-A", at = 8), departure("tfl-B", at = 11), departure("tfl-C", at = 16)))
        val trains = board(listOf(25, 40).map { departure("t$it", "Mildmay", it, 10.0, LegMode.rail) }, "t25")
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0, comparing = true) { if (it.id == bus.id) buses else trains }
        assertEquals("tfl-A", plan.service(bus)?.id)
        assertEquals(mapOf("tfl-B" to 0.0, "tfl-C" to 15 * 60.0), plan.differences[bus.id])
        assertEquals(mapOf("t40" to 15 * 60.0), plan.differences[train.id])
        val choices = DepartureChoices.make(plan.board(bus), bus, plan.ready.getValue(bus.id), t0, plan.differences.getValue(bus.id), room = 4)
        assertEquals(listOf(DepartureChoices.Caption.In(8), DepartureChoices.Caption.Same, DepartureChoices.Caption.Change(15)), choices.choices.map { it.caption })
        // And tapping it does exactly that.
        val taken = PlannedTrip.make(journey, TimeMode.LeaveNow, mapOf(bus.id to DeparturePick(buses.departures[2], byYou = true)), t0) { if (it.id == bus.id) buses else trains }
        assertEquals(plan.journey.arrival.plusSeconds(15 * 60), taken.journey.arrival)
    }

    // When you can be there. From DepartureHintTests.swift.

    @Test fun aFirstRideIsReachedAWalkFromNowOrFromWhenYouAskedToLeave() {
        val now = Reach.forRide(1, journey, TimeMode.LeaveNow)
        assertEquals(at(5), now.earliest(t0))
        assertEquals(at(8), now.earliest(at(3)), "and moves with the clock")
        assertEquals(at(15), Reach.forRide(1, journey, TimeMode.DepartAt(at(10))).earliest(t0))
        assertEquals(at(5), Reach.forRide(1, journey, TimeMode.ArriveBy(at(40))).earliest(t0), "arriving by a time says nothing about when you set off")
    }

    @Test fun aChangeIsReachedOnceTheRideBeforeIsInAndTheWalkDone() {
        val legs = journey.legs + busThenTrain(25.0, 35.0).legs.last()
        val reach = Reach.forRide(3, journey.copy(legs = legs), TimeMode.LeaveNow)
        assertEquals(at(20), reach.earliest(t0))
        assertEquals(at(22), reach.earliest(at(22)), "once that has gone by, now")
    }

    @Test fun nothingPickedFindsNothingItCannotName() {
        assertNull(DeparturePick("tfl-Z", "244", at(9)).find(board(listOf(departure("tfl-A", at = 9)))), "another bus TfL is following is another bus")
        assertEquals("s1", DeparturePick("tfl-Z", "244", at(9)).find(board(listOf(departure("s1", at = 11))))?.id)
    }
}
