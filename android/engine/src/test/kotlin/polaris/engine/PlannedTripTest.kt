package polaris.engine

import polaris.engine.PlannedTrip.Lost.Reason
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
        // The plan is a bus in 26 minutes; one that goes much sooner only means waiting there.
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
        assertEquals(at(20), after.lost[ride.id]?.pick?.time)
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

    /** A bus you tapped is yours while running could still get you there, and no longer. */
    @Test fun oneYouTappedIsLetGoOnceYouCantReachIt() {
        val buses = listOf(departure("tfl-A", at = 20), departure("tfl-B", at = 29))
        val mine = mapOf(ride.id to DeparturePick(buses[0], byYou = true))
        assertEquals("tfl-A", make(journey, buses, held = mine, now = 17).service(ride)?.id)
        val late = make(journey, buses, held = mine, now = 19)
        assertEquals("tfl-B", late.service(ride)?.id)
        assertEquals(PlannedTrip.Lost(mine.getValue(ride.id), Reason.tooFar), late.lost[ride.id])
        assertEquals(43.0, minutes(late.journey.arrival), "timed by the one you'll catch")
        // Most of the walk behind you, there's still time.
        assertEquals("tfl-A", make(journey, buses, held = mine, now = 19, walkLeft = 90.0).service(ride)?.id)
    }

    /** TfL stops listing it: not swapped without a word, and not on one answer alone. */
    @Test fun oneYouTappedThatTfLNoLongerListsIsSaidToBeGone() {
        val mine = mapOf(ride.id to DeparturePick(departure("tfl-A", at = 12), byYou = true, seen = at(2)))
        fun make(now: Double, followed: Set<String>) = PlannedTrip.make(journey, TimeMode.LeaveNow, mine, at(now)) {
            if (it.id == ride.id) board(listOf(departure("tfl-B", at = 24))).copy(followed = followed) else null
        }
        assertEquals("tfl-A", make(2.5, setOf("244")).service(ride)?.id)
        val gone = make(3.0, setOf("244"))
        assertEquals("tfl-B", gone.service(ride)?.id)
        assertEquals(Reason.notComing, gone.lost[ride.id]?.reason)
        // Nobody to say so: it stays yours by the last time it had, and isn't called live.
        val cut = make(5.0, emptySet())
        assertEquals("tfl-A", cut.service(ride)?.id)
        assertEquals(false, cut.service(ride)?.isRealtime)
        assertTrue(cut.lost.isEmpty())
        // Its time past, it has gone whoever says so.
        assertEquals(Reason.gone, make(14.0, emptySet()).lost[ride.id]?.reason)
    }

    @Test fun oneYouTappedOutlastsABoardThatCantBeLoaded() {
        val mine = mapOf(ride.id to DeparturePick(departure("tfl-A", at = 20), byYou = true, seen = t0))
        val trip = PlannedTrip.make(journey, TimeMode.LeaveNow, mine, at(1)) { null }
        assertEquals("tfl-A", trip.service(ride)?.id)
        assertEquals(34.0, minutes(trip.journey.arrival))
    }

    /** Nothing runs instead: no arrival is promised, and it says why. */
    @Test fun aCancelledOneWithNothingAfterItPromisesNothing() {
        val off = departure("off", at = 6, mode = LegMode.rail, cancelled = true)
        val trip = make(journey, listOf(off), "off")
        assertEquals("off", trip.cancelled?.id)
        assertTrue(trip.hasPassed)
        assertEquals(true, trip.service(ride)?.isCancelled)
        assertFalse(trip.isArrivalCertain)
        // With one after it, that's yours.
        val next = make(journey, listOf(off, departure("on", at = 16, mode = LegMode.rail)), "off")
        assertNull(next.cancelled)
        assertEquals("on", next.service(ride)?.id)
    }

    /** The stop round the corner is further to walk: you leave sooner for it. */
    @Test fun aBusFromTheNextStopCountsTheWalkThere() {
        val other = departure("tfl-B", "380", 9).copy(stopCoordinate = Coordinate(51.4930, 0.0650)) // 222 m on
        val trip = make(journey, listOf(other))
        assertEquals("tfl-B", trip.service(ride)?.id)
        val extra = other.extraWalk(ride)
        assertTrue(extra > 180 && extra < 260)
        assertEquals(5 * 60 + extra, trip.journey.legs[0].duration, 1.0)
        assertTrue(trip.journey.legs[0].arrival <= at(9))
        assertFalse(other.isTooSoon(ride, at(5)))
        assertTrue(other.isTooSoon(ride, at(7)))
    }

    // Changes

    /** Bus then train: a 5-minute walk, twelve minutes on the bus, then the train at 22. */
    private fun change(trainAt: Double = 22.0) = busThenTrain(trainAt, trainAt + 10)
    private fun train(id: String, at: Double) = departure(id, "Mildmay", at, 10.0, LegMode.rail)

    /** The train is running early and goes before the bus gets in: it isn't the one you'll be on. */
    @Test fun aConnectionThatLeavesBeforeYouArriveIsntPromised() {
        val journey = change(20.0)
        val train = journey.legs[2]
        val early = train("t1", 20.0).copy(expected = at(17.5), arrivalThere = at(27.5))
        fun make(board: DepartureBoard) = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0) { if (it.id == train.id) board else board(listOf(departure("tfl-A", at = 6))) }
        val trip = make(board(listOf(early, train("t2", 35.0)), "t1"))
        assertEquals("t2", trip.service(train)?.id)
        assertEquals(45.0, minutes(trip.journey.arrival))
        // As tight as the plan always had it is no reason to give it up.
        assertEquals("t1", make(board(listOf(train("t1", 20.0)), "t1")).service(train)?.id)
    }

    /** Two buses, one after the other: the second one you picked is held as itself, and let go of by name. */
    @Test fun aLaterRidesPickIsItselfOrSaidToBeLost() {
        val journey = change()
        val (_, bus, train) = journey.legs
        val trains = listOf(22.0, 37.0, 52.0).map { train("t${it.toInt()}", it) }
        val mine = mapOf(train.id to DeparturePick(trains[1], byYou = true, seen = t0))
        fun make(leaves: Double, trains: List<Departure>) = PlannedTrip.make(journey, TimeMode.LeaveNow, mine, t0) {
            if (it.id == bus.id) board(listOf(departure("tfl-A", at = leaves))) else board(trains, "t22")
        }
        val moved = listOf(trains[0], trains[1].copy(id = "t37-again", expected = at(38)), trains[2])
        assertEquals("t37-again", make(6.0, moved).picks[train.id]?.id, "kept as the one it was found to be")
        val late = make(28.0, trains)
        assertEquals("t52", late.service(train)?.id)
        assertEquals(Reason.tooFar, late.lost[train.id]?.reason)
        assertNull(late.picks[train.id])
    }

    /** The caption says what a tap would do, from the same boards the tap would start from. */
    @Test fun whatALaterBusCostsIsWhatTappingItDoes() {
        val journey = change()
        val (_, bus, train) = journey.legs
        // Yours gets in late for the 22; one after it meets the 37 all the same.
        val buses = listOf(departure("tfl-A", at = 11), departure("tfl-B", at = 14))
        val trains = listOf(22.0, 27.0, 37.0).map { train("t${it.toInt()}", it) }
        fun make(held: Map<String, DeparturePick>) = PlannedTrip.make(journey, TimeMode.LeaveNow, held, t0, comparing = true) {
            if (it.id == bus.id) board(buses) else board(trains, "t22")
        }
        val trip = make(emptyMap())
        assertEquals("tfl-A" to "t27", trip.service(bus)?.id to trip.service(train)?.id)
        val taken = make(mapOf(bus.id to DeparturePick(buses[1], byYou = true)))
        assertEquals(Strip.shownMinutes(trip.journey.arrival, taken.journey.arrival), trip.differences[bus.id]?.get("tfl-B"))
    }

    /** 10:20 to 10:23 is three minutes, whatever the seconds behind them. */
    @Test fun aCaptionAgreesWithTheClocksBesideIt() {
        val trip = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0, comparing = true) { board(listOf(departure("tfl-A", at = 8.9), departure("tfl-B", at = 12.1))) }
        assertEquals(4, trip.differences[ride.id]?.get("tfl-B"))
    }

    // Being there by a time

    @Test fun arrivingByATimeIsNeverMissedForANearerBus() {
        val journey = bus(leaves = 26.0)
        // Nearest the plan's 26 is the 28, which gets there a minute late.
        val buses = listOf(departure("tfl-A", at = 9), departure("tfl-B", at = 21), departure("tfl-C", at = 28))
        assertEquals("tfl-B", make(journey, buses, leaving = TimeMode.ArriveBy(at(41))).service(journey.legs[1])?.id)
        assertEquals("tfl-C", make(journey, buses, leaving = TimeMode.ArriveBy(at(42))).service(journey.legs[1])?.id)
    }

    // Live and timetable together

    /**
     * Too far off for TfL to be following it: the timetable's stays, and the buses on the road now
     * don't take its place.
     */
    @Test fun aBusThatHasntSetOutKeepsItsPlace() {
        val ride = bus(leaves = 26.0).legs[1]
        val timetable = board(listOf(departure("s1", at = 16), departure("s2", at = 26), departure("s3", at = 36)), "s2")
        val far = DepartureBoard.merging(listOf(departure("tfl-A", at = 5)), ride, timetable, t0)
        assertEquals(listOf("tfl-A", "s2", "s3"), far.departures.map { it.id })
        assertEquals("s2", far.plannedId)
        // Followed at last, it's the live one.
        val live = DepartureBoard.merging(listOf(departure("tfl-A", at = 5), departure("tfl-B", at = 28)), ride, timetable, t0)
        assertEquals(listOf("tfl-A", "tfl-B", "s3"), live.departures.map { it.id })
        assertEquals("tfl-B", live.plannedId)
    }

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
        assertEquals(mapOf("tfl-B" to 0, "tfl-C" to 15), plan.differences[bus.id])
        assertEquals(mapOf("t40" to 15), plan.differences[train.id])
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
        assertNull(DeparturePick(departure("tfl-Z", at = 9)).find(board(listOf(departure("tfl-A", at = 9)))), "another bus TfL is following is another bus")
        assertEquals("s1", DeparturePick(departure("tfl-Z", at = 9)).find(board(listOf(departure("s1", at = 11))))?.id)
    }
}
