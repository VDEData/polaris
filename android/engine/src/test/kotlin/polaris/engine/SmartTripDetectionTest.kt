package polaris.engine

import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * What Go reads out of a run of fixes: a late bus that outranks the timetable, a bus crawling in
 * traffic, a fix left over from the platform, getting off early, riding past the stop, and lingering
 * at the destination. Mirrors SmartTripDetectionTests.swift.
 */
class SmartTripDetectionTest {
    private val t0 = Go.t0
    private fun at(clock: String) = Go.at(clock)
    private fun s(seconds: Number): Instant = t0.plusSeconds(seconds.toDouble())
    private fun alongRide(metres: Double) = Go.alongRide(metres)
    private fun drive(scope: TestScope, journey: Journey, start: Instant, fix: Coordinate?, boards: Map<String, DepartureBoard> = emptyMap()) =
        Drive(scope, journey, start, boards, fix)

    // A good fix outranks the timetable

    @Test fun delayedBusWithFreshGPSDoesNotEndByClock() {
        val journey = Go.busJourney()
        // Half way along at the time it was due in.
        assertEquals(1, TripProgress.advance(journey, 1, s(950), alongRide(900.0), rideArrival = s(900), speed = 2.0, accuracy = 12.0))
        // With no fix (underground), the clock decides.
        assertEquals(2, TripProgress.advance(journey, 1, s(950), null, rideArrival = s(900)))
    }

    @Test fun cruisingPastStopAtHighSpeedDoesNotPrematurelyAlight() {
        val journey = Go.busJourney()
        val nearEnd = alongRide(1780.0)
        assertEquals(1, TripProgress.advance(journey, 1, s(850), nearEnd, speed = 10.0, accuracy = 10.0))
        assertEquals(2, TripProgress.advance(journey, 1, s(865), nearEnd, speed = 0.8, accuracy = 10.0))
    }

    @Test fun shortOneStopBusRideStillAlightsCleanly() {
        val end = alongRide(100.0)
        val shortBus = Leg(mode = LegMode.bus, line = "25", fromName = "Stop A", toName = "Stop B",
            departure = t0, arrival = s(120), path = listOf(Go.b, end))
        assertTrue(TripProgress.atStartDistance(shortBus) < 50)
        assertTrue(TripProgress.finished(shortBus, s(90), end, boarded = true, speed = 0.5, accuracy = 8.0))
    }

    @Test fun coarseStationFixAndBigStationWalkAllowClockCompletion() {
        val tube = Leg(mode = LegMode.tube, line = "Victoria", fromName = "Oxford Circus", toName = "King's Cross",
            departure = t0, arrival = s(600), path = listOf(Go.b, Go.c))
        // The station's Wi-Fi, 120 m vague, doesn't hold the ride once it's due.
        assertTrue(TripProgress.finished(tube, s(660), alongRide(900.0), boarded = true, speed = 1.0, accuracy = 120.0))
        // On foot 220 m past the station's pin: over two minutes after it was due.
        val pastExit = Go.east(Go.c, 220.0)
        assertFalse(TripProgress.finished(tube, s(630), pastExit, boarded = true, speed = 1.0, accuracy = 10.0))
        assertTrue(TripProgress.finished(tube, s(730), pastExit, boarded = true, speed = 1.0, accuracy = 10.0))
    }

    /**
     * The bus stop outside the door, 5 m of "walk" away: no fix is that good, so being about the stop
     * is being at it. Planned from somewhere you aren't, or with no fix yet, you've still to walk.
     */
    @Test fun aWalkOfNothingIsOverOnceYoureAboutTheStop() = runTest {
        val bus = s(300)
        val planned = Go.busJourney()
        val door = Leg(mode = LegMode.walk, fromName = "Door", toName = "B", departure = bus, arrival = bus, distanceMeters = 5.0, path = listOf(alongRide(-5.0), Go.b))
        val journey = planned.copy(departure = bus, legs = listOf(door) + planned.legs.drop(1))
        assertEquals(1, TripProgress.advance(journey, 0, t0, alongRide(-35.0), accuracy = 12.0))
        assertEquals(0, TripProgress.advance(journey, 0, t0, Go.a, accuracy = 12.0))
        assertEquals(0, TripProgress.advance(journey, 0, t0, null))

        // Set for later it stays set for later; an hour before, Go has you waiting with no walk to do.
        val drive = drive(this, journey, s(-6900), alongRide(-20.0))
        drive.refresh()
        assertTrue(drive.trip.isUpcoming)
        assertEquals(0, drive.trip.legIndex)
        drive.clock = t0
        drive.fix = LiveTrip.Fix(alongRide(-20.0), t0, accuracy = 12.0)
        drive.refresh()
        assertEquals(1, drive.trip.legIndex)
        assertTrue(drive.trip.isWaiting)

        // Off one bus where the next one stops: nothing to walk, seen or not.
        val off = journey.legs[1].arrival
        val change = Leg(mode = LegMode.walk, fromName = "C", toName = "C", departure = off, arrival = off, distanceMeters = 4.0, path = listOf(alongRide(1796.0), Go.c))
        val next = Leg(mode = LegMode.bus, line = "73", fromName = "C", toName = "D", departure = s(1200), arrival = s(1500), path = listOf(Go.c, Go.d))
        val two = journey.copy(legs = journey.legs.take(2) + change + next)
        assertEquals(3, TripProgress.advance(two, 1, s(950), null))
        assertEquals(3, TripProgress.advance(two, 1, s(850), alongRide(1760.0), speed = 0.5, accuracy = 12.0))
    }

    /** 30 m to the stop over the road: within a good fix's error of it will do. Between platforms it's still a third of the way. */
    @Test fun aFewStepsToABusStopCanEnd() {
        val walk = Leg(mode = LegMode.walk, fromName = "Door", toName = "B", departure = t0, arrival = s(60), distanceMeters = 45.0, path = listOf(alongRide(-30.0), Go.b))
        assertEquals(20.0, TripProgress.walkArrivedDistance(walk, LegMode.bus))
        assertTrue(TripProgress.walkArrivedDistance(walk, LegMode.tube) < 11)
    }

    /** A change of 44 m between platforms isn't over the moment you step off the train; a big station is reached from its door. */
    @Test fun aWalkEndsByTheKindOfPlaceItLeadsTo() {
        val change = Go.bakerloo.legs[2]
        val span = change.start!!.distance(change.end!!)
        assertEquals(span * 0.35, TripProgress.walkArrivedDistance(change, LegMode.tube), 0.01)
        val toStation = Go.bakerloo.legs[0]
        assertEquals(75.0, TripProgress.walkArrivedDistance(toStation, LegMode.tube))
        assertEquals(55.0, TripProgress.walkArrivedDistance(toStation, LegMode.bus))
        assertEquals(TripProgress.arrivedDistance, TripProgress.walkArrivedDistance(toStation, null))
    }

    @Test fun catchUpDoesNotAdvanceBoardedBusOnStaleOrHighSpeedFix() = runTest {
        val journey = Go.busJourney()
        val log = TripLog(began = t0, ended = mapOf(0 to s(240)), boardings = mapOf(1 to TripLog.Boarding(s(300))))
        val query = JourneyQuery(Place(name = "Start", coordinate = Go.a), Place(name = "D", coordinate = Go.d), TimeMode.LeaveNow)
        val saved = SavedTrip(journey = journey, query = query, legIndex = 1, log = log, replanWatch = Replan.Watch(),
            checkedWaits = emptySet(), arrival = journey.arrival)
        val now = s(700)
        // At stop C 70 s ago: too old to say you got off there.
        val stale = Drive(this, journey, now, emptyMap(), null, saved = saved, savedFix = LiveTrip.Fix(Go.c, now.plusSeconds(-70), 0.5, 10.0))
        stale.trip.catchUp()
        assertTrue(stale.trip.legIndex == 1 && stale.trip.boarded)
        // At stop C, but running through it.
        val fast = Drive(this, journey, now, emptyMap(), null, saved = saved, savedFix = LiveTrip.Fix(Go.c, now, 10.0, 10.0))
        fast.trip.catchUp()
        assertTrue(fast.trip.legIndex == 1 && fast.trip.boarded)
        // Stopped there just now: off it.
        val off = Drive(this, journey, now, emptyMap(), null, saved = saved, savedFix = LiveTrip.Fix(Go.c, now, 0.5, 10.0))
        off.trip.catchUp()
        assertEquals(2, off.trip.legIndex)
    }

    // Getting on

    /** The first second at which a run of fixes, [every] seconds apart, shows you on a ride. */
    private fun found(until: Double, every: Double, corroborated: Int? = null, fix: (Double) -> LiveTrip.Fix): Int? {
        val journey = Go.busJourney()
        val detector = BoardingDetector()
        var second = 0.0
        while (second <= until) {
            detector.ride(journey, 0, null, fix(second), corroborated)?.let { return it }
            second += every
        }
        return null
    }

    @Test fun detectsSlowTrafficLondonBusWithoutFalsePositivesFromWalkersOrNoise() {
        // Crawling at 2.4 m/s for under two minutes.
        assertEquals(1, found(110.0, 5.0) { LiveTrip.Fix(alongRide(80 + it * 2.4), s(it), 2.4, 12.0, 90.0) })
        // Slower still, with a live bus that just left your stop right beside you.
        val slower = { second: Double -> LiveTrip.Fix(alongRide(70 + second * 1.9), s(second), 1.9, 12.0, 90.0) }
        assertEquals(1, found(60.0, 5.0, corroborated = 1, fix = slower))
        assertNull(found(60.0, 5.0, fix = slower), "nothing says it isn't a brisk walk")
        // A vague fix jumping about.
        assertNull(found(8.0, 8.0) { LiveTrip.Fix(alongRide(120 + it * 11), s(it), 0.2, 80.0) })
        // The same road, the other way.
        assertNull(found(16.0, 2.0) { LiveTrip.Fix(alongRide(150 + it * 6), s(it), 6.0, 10.0, 270.0) })
        // The same reading, seen again.
        assertNull(found(8.0, 2.0) { LiveTrip.Fix(alongRide(150 + it * 14), t0, 6.0, 10.0, 90.0) })
    }

    /** One reading repeated every two seconds for 40 s, then one 50 m on: a walker, not a bus. */
    @Test fun aRepeatedFixIsNotTimeSpentStill() {
        val journey = Go.busJourney()
        val detector = BoardingDetector()
        val still = LiveTrip.Fix(alongRide(150.0), t0, 1.4, 10.0)
        repeat(20) { assertNull(detector.ride(journey, 0, null, still)) }
        assertNull(detector.ride(journey, 0, null, LiveTrip.Fix(alongRide(200.0), s(40), 1.4, 10.0)))
    }

    /** A bus of another acceptable line that takes its own road between the same stops. */
    @Test fun aBusOnAnotherRoadIsSeenOnItsOwnPath() {
        val journey = Go.busJourney()
        val detour = listOf(Go.b, Go.south(Go.b, 300.0), Go.south(Go.c, 300.0), Go.c)
        val along = { second: Double -> LiveTrip.Fix(PathProgress.point(500 + second * 6, detour)!!, s(second), 6.0, 10.0) }
        val without = BoardingDetector()
        val with = BoardingDetector()
        var seen: Int? = null
        for (second in 0..20 step 2) {
            assertNull(without.ride(journey, 0, null, along(second.toDouble())))
            seen = with.ride(journey, 0, null, along(second.toDouble())) { listOf(BoardingDetector.RoadPath("380", detour)) } ?: seen
        }
        assertEquals(1, seen)
    }

    @Test fun boardedMidRideDoesNotSkipOntoParallelLaterLeg() = runTest {
        val walk = Leg(mode = LegMode.walk, fromName = "A", toName = "B", departure = t0, arrival = s(60), path = listOf(Go.a, Go.b))
        val bus1 = Leg(mode = LegMode.bus, line = "25", fromName = "B", toName = "C", departure = s(60), arrival = s(660), path = listOf(Go.b, Go.c))
        val bus2 = Leg(mode = LegMode.bus, line = "205", fromName = "B", toName = "C2", departure = s(700), arrival = s(1200),
            path = listOf(Go.b, alongRide(2500.0)))
        val drive = drive(this, Journey(departure = t0, arrival = s(1200), legs = listOf(walk, bus1, bus2), sources = emptyList()), s(65), Go.b)
        drive.trip.take(LiveTrip.Step.Boarded(bus1))
        for (second in 70..110 step 4) drive.see(s(second), alongRide(150.0 + (second - 70) * 8), 8.0, 90.0)
        assertEquals(1, drive.trip.legIndex, "still on the first bus")
        assertTrue(drive.trip.boarded)
    }

    @Test fun delayedBusPastScheduledArrivalDoesNotJumpToParallelBus() = runTest {
        val walk = Leg(mode = LegMode.walk, fromName = "Start", toName = "B", departure = t0, arrival = s(60), path = listOf(Go.a, Go.b))
        val bus1 = Leg(mode = LegMode.bus, line = "25", fromName = "B", toName = "C", departure = s(60), arrival = s(400), path = listOf(Go.b, Go.c))
        val bus2 = Leg(mode = LegMode.bus, line = "205", fromName = "B2", toName = "C2", departure = s(350), arrival = s(900), path = listOf(Go.b, Go.c))
        val drive = drive(this, Journey(departure = t0, arrival = s(900), legs = listOf(walk, bus1, bus2), sources = emptyList()), s(65), Go.b)
        drive.trip.take(LiveTrip.Step.Boarded(bus1))
        // A minute past the time it was due in, a kilometre short of C on the road both take.
        for (second in 420..460 step 4) drive.see(s(second), alongRide(500.0 + (second - 420) * 6), 6.0, 90.0)
        assertEquals(1, drive.trip.legIndex)
        assertTrue(drive.trip.boarded)
    }

    /** A platform fix ten seconds after the train left doesn't hold you there once you say you're on it. */
    @Test fun stalePlatformFixAfterBoardingDoesNotPinUndergroundTrain() = runTest {
        val journey = Go.bakerloo
        val drive = drive(this, journey, at("06:38:00"), Go.paddington, Go.bakerlooBoards(journey))
        drive.tick("06:38:00", Go.paddington)
        drive.steady("06:41:10")
        drive.tick("06:41:10", Go.paddington)
        drive.steady("06:43:00")
        assertEquals(at("06:41:00"), drive.trip.gone?.departure)
        drive.steady("06:45:00")
        drive.trip.take(LiveTrip.Step.Boarded(journey.legs[1]))
        assertTrue(drive.trip.boarded)
        assertNull(drive.trip.trustedPosition)
        assertNotNull(drive.trip.estimatedPosition)
        // Due in at 06:49: the clock ends it.
        drive.steady("06:49:10")
        assertEquals(2, drive.trip.legIndex)
    }

    @Test fun busWaitingAtLightsPastStopIsNotMarkedMissed() {
        val bus = Go.busJourney().legs[1]
        assertFalse(TripProgress.missed(bus, s(390), alongRide(90.0), speed = 0.5))
        assertTrue(TripProgress.missed(bus, s(390), alongRide(15.0), speed = 0.2))
    }

    // Off early, and past the stop

    /** Aboard the bus and 400 m along it. */
    private fun TestScope.aboard(journey: Journey = Go.busJourney(), search: (suspend (JourneyQuery, Replan.Watch) -> ReplanAnswer)? = null): Drive {
        val bus = journey.legs.first { it.mode.isTransit }
        val drive = Drive(this, journey, s(300), emptyMap(), Go.b, search)
        drive.trip.take(LiveTrip.Step.Boarded(bus))
        drive.see(s(355), alongRide(380.0), 8.0, 90.0)
        drive.see(s(360), alongRide(400.0), 8.0, 90.0)
        return drive
    }

    private fun Drive.walkOff(from: Int, start: Double, step: Double = 12.0, times: Int = 4, course: Double? = 180.0) {
        for (i in 0 until times) see(s(from + i * 8), Go.south(alongRide(400.0), start + i * step), 1.4, course)
    }

    @Test fun earlyAlightingAdvancesToWalkAndCanBeUndone() = runTest {
        val drive = aboard()
        assertEquals(1, drive.trip.legIndex)
        drive.walkOff(from = 400, start = 115.0)
        assertEquals(2, drive.trip.legIndex)
        assertEquals(LiveTrip.Change.GotOffEarly("25"), drive.trip.undo)
        // The words and the alert both go back with you.
        assertNull(drive.alerts.time("getoff.1"))
        drive.trip.undoLast()
        assertEquals(1, drive.trip.legIndex)
        assertTrue(drive.trip.boarded)
        assertNotNull(drive.alerts.time("getoff.1"))
    }

    /** What looked like getting off was the bus crawling down a side road: once it's moving, you're back on it, with its alert. */
    @Test fun aBusThatCrawledOffItsRoadIsRiddenAgainOnceItMoves() = runTest {
        val drive = aboard()
        drive.walkOff(from = 400, start = 115.0)
        assertEquals(2, drive.trip.legIndex)
        // Well after the undo has gone.
        for (i in 0..5) drive.see(s(450 + i * 4), Go.south(alongRide(400.0 + i * 28), 160.0), 7.0, 90.0)
        assertEquals(1, drive.trip.legIndex)
        assertTrue(drive.trip.boarded)
        assertNotNull(drive.alerts.time("getoff.1"))
        // On foot it stays off.
        val walked = aboard()
        walked.walkOff(from = 400, start = 115.0, times = 12)
        assertEquals(2, walked.trip.legIndex)
    }

    @Test fun overshootingStopSurfacesWarningCard() = runTest {
        val drive = aboard()
        drive.steady(s(840))
        drive.see(s(850), Go.c, 10.0, 90.0)
        assertEquals(1, drive.trip.legIndex, "still cruising past the stop")
        drive.see(s(885), Go.east(Go.c, 320.0), 9.0, 90.0)
        assertTrue(drive.trip.overshot)
        assertTrue(assertIs<TripCard.Step.Riding>(drive.trip.card().step).passed)
        assertEquals(TripCard.Countdown.arrive, drive.trip.card().countdown)
        assertEquals(LiveTrip.Step.GotOff(drive.trip.leg), drive.trip.manualStep)
        val told = drive.alerts.immediate.single { it.id == "overshot.1" }
        assertEquals(TripAlert.Kind.Passed("C"), told.kind)
        // "Get off next" isn't true any more: it is neither still to come nor left showing.
        assertEquals("getoff.1", told.ends)
        assertNull(drive.alerts.time("getoff.1"))
        // Said once, however much further it goes.
        drive.see(s(895), Go.east(Go.c, 410.0), 9.0, 90.0)
        assertEquals(1, drive.alerts.immediate.count { it.id == "overshot.1" })
    }

    @Test fun overshootRecoveryWorksOnMidLegFinalLegAndBudgetCap() = runTest {
        val bus = Go.busJourney()
        val past = Go.east(Go.c, 320.0)
        // Ten minutes later than the plan, and the only way there is now.
        val back = Journey(departure = s(900), arrival = bus.arrival.plusSeconds(600), sources = listOf(SourceTag(ProviderID.tfl, "Fastest")),
            legs = listOf(Leg(mode = LegMode.walk, fromName = Replan.HERE, toName = "D", departure = s(900), arrival = bus.arrival.plusSeconds(600), path = listOf(past, Go.d))))
        fun Drive.ridePast() {
            steady(s(840))
            see(s(850), Go.c, 10.0, 90.0)
            see(s(885), past, 9.0, 90.0)
            assertTrue(trip.overshot)
        }
        val planner = Planner(listOf(back))
        val drive = aboard(bus, planner.search)
        drive.ridePast()
        drive.trip.findWayFromHere()
        advanceUntilIdle()
        assertEquals(past, planner.queries.last().origin.coordinate)
        assertNotNull(drive.trip.offer)
        assertEquals(ReplanMessage.Than.Lost, drive.trip.offerMessage?.than)
        drive.trip.acceptOffer()
        assertFalse(drive.trip.overshot)
        assertFalse(drive.trip.leg.mode.isTransit)

        // On the last ride there's no "I've got off": that would say you're there.
        val last = Journey(departure = s(300), arrival = s(900), legs = listOf(bus.legs[1]), sources = emptyList())
        val final = aboard(last, planner.search)
        final.ridePast()
        assertNull(final.trip.manualStep)
        final.trip.findWayFromHere()
        advanceUntilIdle()
        assertNotNull(final.trip.offer)
        final.trip.acceptOffer()
        assertFalse(final.trip.overshot || final.trip.arrived || final.trip.leg.mode.isTransit)

        // All three searches used: it says so.
        var watch = Replan.Watch()
        repeat(Replan.searchesPerTrip) { i -> watch = watch.asked(Replan.Reason.Asked, s(i * 300), usedGoogle = false, answered = true) }
        val saved = final.trip.saved.copy(replanWatch = watch)
        val capped = Drive(this, last, s(1500), emptyMap(), past, planner.search, saved = saved)
        val asked = planner.queries.size
        capped.trip.findWayFromHere()
        advanceUntilIdle()
        assertEquals(LiveTrip.ReplanState.Said(ReplanMessage.NoMoreSearches(spent = true)), capped.trip.replan)
        assertEquals(asked, planner.queries.size)
    }

    // Arriving

    @Test fun arrivalRequiresGoodFixAndSupportsBuildingEntranceDwell() = runTest {
        val journey = Go.bakerloo
        val drive = drive(this, journey, at("07:16:00"), Go.canaryWharf, Go.bakerlooBoards(journey))
        drive.tick("07:16:00", Go.canaryWharf)
        assertEquals(4, drive.trip.legIndex)
        // Vague, on top of the door.
        drive.see(at("07:16:30"), Go.canadaSquare, 1.0, accuracy = 80.0)
        assertFalse(drive.trip.arrived)
        // Past it in a car.
        drive.see(at("07:17:00"), Go.canadaSquare, 9.0)
        assertFalse(drive.trip.arrived)
        // Standing 65 m from the pin for half a minute: that's the building.
        val entrance = Go.south(Go.canadaSquare, 65.0)
        for (second in 0..35 step 7) drive.see(at("07:18:00").plusSeconds(second.toLong()), entrance, 0.2, accuracy = 12.0)
        assertTrue(drive.trip.arrived)
    }

    @Test fun manualHereWorksIndoorsPastETAAndCanBeUndone() = runTest {
        val journey = Go.bakerloo
        val drive = drive(this, journey, at("07:20:00"), null, Go.bakerlooBoards(journey))
        drive.tick("07:20:00")
        assertEquals(4, drive.trip.legIndex)
        assertEquals(LiveTrip.Step.Here, drive.trip.manualStep)
        drive.trip.take(LiveTrip.Step.Here)
        assertTrue(drive.trip.arrived)
        assertEquals(LiveTrip.Change.Arrived, drive.trip.undo)
        drive.trip.undoLast()
        assertFalse(drive.trip.arrived)
        assertEquals(4, drive.trip.legIndex)
        drive.tick("07:20:02")
        assertFalse(drive.trip.arrived)
    }

    /** With no location at all there's nothing to see you arrive by: "I'm here" is there for the whole walk. */
    @Test fun withLocationOffImHereIsThereAllAlong() = runTest {
        val journey = Go.bakerloo
        val drive = drive(this, journey, at("07:16:00"), null, Go.bakerlooBoards(journey))
        assertNull(drive.trip.manualStep)
        drive.locationAllowed = false
        assertEquals(LiveTrip.Step.Here, drive.trip.manualStep)
    }

    /** One stray fix on the pin, then you're plainly still walking. */
    @Test fun arrivingByAStrayFixIsTakenBack() = runTest {
        val journey = Go.bakerloo
        val drive = drive(this, journey, at("07:16:00"), Go.canaryWharf, Go.bakerlooBoards(journey))
        drive.tick("07:16:10", Go.canaryWharf)
        drive.see(at("07:16:20"), Go.canadaSquare, 1.2)
        assertTrue(drive.trip.arrived)
        drive.see(at("07:16:40"), Go.canaryWharf, 1.2)
        assertFalse(drive.trip.arrived)
        assertEquals(4, drive.trip.legIndex)
    }

    // Undo

    @Test fun undoExpiresAfterTenSecondsEvenAfterArrivalWithoutRefresh() = runTest {
        val journey = Go.bakerloo
        for ((later, back) in listOf("07:20:09" to true, "07:20:11" to false)) {
            val drive = drive(this, journey, at("07:20:00"), null, Go.bakerlooBoards(journey))
            drive.tick("07:20:00")
            drive.trip.take(LiveTrip.Step.Here)
            drive.clock = at(later)
            assertEquals(back, drive.trip.undo != null)
            drive.trip.undoLast()
            assertEquals(!back, drive.trip.arrived)
        }
    }

    @Test fun undoPreservesMonotonicReplanRequestAccounting() = runTest {
        val journey = Go.bakerloo
        val planner = Planner(emptyList())
        var watch = Replan.Watch()
        for (clock in listOf("06:20:00", "06:25:00")) watch = watch.asked(Replan.Reason.Asked, at(clock), usedGoogle = false, answered = true)
        val before = drive(this, journey, at("06:38:00"), Go.paddington, Go.bakerlooBoards(journey)).trip.saved.copy(legIndex = 1, replanWatch = watch)
        val drive = Drive(this, journey, at("06:38:00"), Go.bakerlooBoards(journey), Go.paddington, planner.search, saved = before)
        drive.trip.take(LiveTrip.Step.Boarded(journey.legs[1]))
        drive.clock = at("06:38:04")
        drive.trip.findFaster()
        advanceUntilIdle()
        assertEquals(1, planner.queries.size)
        assertEquals(3, drive.trip.replanWatch.sends)
        // Taking the step back doesn't give the search back.
        drive.clock = at("06:38:06")
        drive.trip.undoLast()
        assertEquals(3, drive.trip.replanWatch.sends)
        drive.steady("06:45:00")
        drive.trip.findFaster()
        advanceUntilIdle()
        assertEquals(1, planner.queries.size)
        assertEquals(3, assertNotNull(SavedTrip.decode(SavedTrip.encode(drive.trip.saved))).replanWatch.sends)
    }

    // The alert to get off

    @Test fun shortRidesReceiveTimeSensitiveAlertsWithAccurateClosingWording() {
        val ride = Leg(mode = LegMode.overground, line = "Windrush", fromName = "Shadwell", toName = "Wapping",
            departure = at("08:00:00"), arrival = at("08:02:00"), stopCount = 1, path = listOf(Go.paddington, Go.bakerStreet))
        val journey = Journey(departure = ride.departure, arrival = ride.arrival, legs = listOf(ride), sources = emptyList())
        val planned = TripAlerts.plan(TripTimeline.plan(journey), 0, TripLog(began = at("07:59:00")), "Wapping", at("07:59:00")).filter { it.kind is TripAlert.Kind.GetOff }
        val alert = planned.single()
        assertTrue(alert.date > ride.departure && alert.date < ride.arrival)
        assertEquals(TripAlert.Then.There("Wapping"), (alert.kind as TripAlert.Kind.GetOff).then)
    }

    @Test fun proximityNudgeFiresOnceWhenApproachingStop() = runTest {
        val drive = aboard()
        drive.steady(s(640))
        assertTrue(drive.alerts.immediate.isEmpty())
        // 180 m short, well before the timed one.
        drive.see(s(650), alongRide(1620.0), 6.0, 90.0)
        val nudge = drive.alerts.immediate.single()
        assertEquals("getoff.now.1", nudge.id)
        assertEquals("getoff.1", nudge.replaces)
        assertEquals("C", assertIs<TripAlert.Kind.GetOff>(nudge.kind).stop)
        assertNull(drive.alerts.time("getoff.1"), "the timed one would say it twice")
        drive.see(s(655), alongRide(1650.0), 5.5, 90.0)
        assertEquals(1, drive.alerts.immediate.size)
        assertNull(drive.alerts.time("getoff.1"))
    }

    @Test fun delayedBusDoesNotAlertEarlyAndLateProximityNudgeStillFires() = runTest {
        val drive = aboard()
        // Due in at 900 s, the alert at 810 s. The bus is 1.5 km short in traffic.
        for (second in 400..850 step 10) {
            drive.see(s(second), alongRide(300.0 + (second - 400) * 0.1), 2.0, 90.0)
            assertTrue((drive.alerts.time("getoff.1") ?: s(9999)) > s(second), "due at $second with the bus far off")
        }
        assertTrue(drive.alerts.immediate.isEmpty())
        val progress = assertNotNull(drive.trip.rideProgress)
        assertFalse(progress.approaching)
        assertTrue(progress.isEstimated)
        assertFalse(assertIs<TripCard.Step.Riding>(drive.trip.card().step).next)
        // Three minutes after it was due, it gets near.
        for (second in 860..1070 step 10) drive.see(s(second), alongRide(345.0 + (second - 850) * 5), 5.0, 90.0)
        drive.see(s(1080), alongRide(1650.0), 5.0, 90.0)
        assertEquals("getoff.now.1", drive.alerts.immediate.single().id)
        assertTrue(assertNotNull(drive.trip.rideProgress).approachingIsLive)
        assertTrue(assertIs<TripCard.Step.Riding>(drive.trip.card().step).next)
    }

    /** Held in traffic, the arrival it shows moves later with it, a whole minute at a time, and never sooner than the timetable. */
    @Test fun aBusHeldUpPushesTheArrivalBack() = runTest {
        val drive = aboard()
        assertEquals(s(900), drive.trip.rideArrival)
        val seen = mutableListOf(drive.trip.rideArrival)
        for (second in 400..900 step 10) {
            drive.see(s(second), alongRide(400.0 + (second - 400) * 0.2), 2.0, 90.0)
            seen += drive.trip.rideArrival
        }
        assertEquals(seen.sorted(), seen)
        assertTrue(drive.trip.rideArrival > s(960), "1.3 km short of the stop at the time it was due in")
        assertTrue(seen.toSet().size < 14, "it moves by the minute, not with every fix")
    }

    /** A fix nowhere near the line (the wrong end of town, a street away for good) says nothing about how far the ride has got. */
    @Test fun aFixOffTheLineLeavesTheStopsToTheTimetable() = runTest {
        val drive = aboard()
        drive.see(s(450), alongRide(400.0), 5.0, 90.0)
        assertFalse(assertNotNull(drive.trip.rideProgress).byTimetable)
        val on = alongRide(400.0)
        drive.see(s(460), Coordinate(on.latitude + 0.02, on.longitude), 5.0, 90.0)
        val off = assertNotNull(drive.trip.rideProgress)
        assertTrue(off.byTimetable && off.isEstimated && !off.approachingIsLive)
        drive.lose(s(470))
        assertTrue(assertNotNull(drive.trip.rideProgress).byTimetable)
    }

    /** Android lets Polaris go while the bus is held up: opened again before there's a fix, it's as late as it was, not finished on time. */
    @Test fun aBusHeldUpIsStillLateAfterARelaunch() = runTest {
        val drive = aboard()
        for (second in 400..900 step 10) drive.see(s(second), alongRide(400.0 + (second - 400) * 0.2), 2.0, 90.0)
        val late = drive.trip.rideArrival
        assertTrue(late > s(960))
        val back = assertNotNull(SavedTrip.decode(SavedTrip.encode(drive.trip.saved)))
        val again = Drive(this, drive.trip.journey, s(930), emptyMap(), null, saved = back)
        again.start()
        again.clock = s(932)
        again.refresh()
        assertEquals(1, again.trip.legIndex)
        assertTrue(again.trip.isRiding)
        assertEquals(late, again.trip.rideArrival)
    }

    @Test fun undergroundLockScreenDoesNotAssertLiveNextStop() = runTest {
        val journey = Go.bakerloo
        val drive = drive(this, journey, at("06:41:00"), null, Go.bakerlooBoards(journey))
        drive.trip.take(LiveTrip.Step.Boarded(journey.legs[1]))
        // A minute before it's due in, by the clock alone.
        drive.steady("06:48:00")
        val riding = assertIs<TripCard.Step.Riding>(drive.trip.card().step)
        assertTrue(riding.estimated)
        assertFalse(riding.next)
        assertFalse(assertNotNull(drive.trip.rideProgress).approachingIsLive)
    }

    @Test fun divertedBusAndCurvedRailDoNotTriggerEarlyAlightingAndUndoSticks() = runTest {
        val drive = aboard()
        val trip = drive.trip
        // Stopped on a diversion 120 m off its road, then crawling along it.
        for (second in 0..40 step 8) drive.see(s(380 + second), Go.south(alongRide(400.0), 120.0), 0.0)
        assertTrue(trip.legIndex == 1 && trip.boarded)
        for (i in 0..4) drive.see(s(430 + i * 8), Go.south(alongRide(400.0 + i * 16), 120.0), 2.0)
        assertTrue(trip.legIndex == 1 && trip.boarded)

        // A railway curves away from the straight line between its stops.
        val bus = Go.busJourney()
        val rail = bus.legs[1].copy(mode = LegMode.overground, line = "Windrush")
        val train = aboard(bus.copy(legs = listOf(bus.legs[0], rail, bus.legs[2])))
        train.walkOff(from = 400, start = 110.0, times = 5, course = null)
        assertTrue(train.trip.legIndex == 1 && train.trip.boarded)

        // Walking away is getting off; taken back, it isn't said again on this bus.
        val walker = aboard()
        walker.walkOff(from = 400, start = 115.0, course = null)
        assertEquals(2, walker.trip.legIndex)
        walker.trip.undoLast()
        walker.walkOff(from = 440, start = 120.0, times = 5, course = null)
        assertEquals(1, walker.trip.legIndex)
    }

    @Test fun undergroundTubeHeldInTunnelDoesNotAutoEndAsAbandoned() = runTest {
        val journey = Go.bakerloo
        val drive = drive(this, journey, at("06:41:00"), null, Go.bakerlooBoards(journey))
        drive.start()
        drive.trip.take(LiveTrip.Step.Boarded(journey.legs[1]))
        drive.steady("08:15:00")
        assertFalse(drive.trip.arrived)
    }
}
