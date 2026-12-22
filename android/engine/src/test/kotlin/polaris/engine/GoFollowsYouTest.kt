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
 * Go only says you're on a ride when it knows: a train that leaves with no word of you is asked
 * about, never assumed. Mirrors GoFollowsYouTests.swift; where iOS checks a sentence, these check
 * the fact the app words.
 */
class GoFollowsYouTest {
    private fun at(clock: String) = Go.at(clock)
    /** The sample trip as a planner that walks you between platforms gives it (TfL gives a change inside a station no walk). */
    private val bakerloo = Go.bakerloo.copy(sources = listOf(SourceTag(ProviderID.transitous, "Fastest")))
    private val ride get() = bakerloo.legs[1]

    private fun TestScope.go(
        journey: Journey, start: String, fix: Coordinate?, boards: Map<String, DepartureBoard> = Go.bakerlooBoards(journey),
        search: (suspend (JourneyQuery, Replan.Watch) -> ReplanAnswer)? = null, live: LiveRides = LiveRides.None,
    ) = Drive(this, journey, at(start), boards, fix, search, live = live).also { it.tick(start, fix) }

    private val LiveTrip.waiting get() = assertIs<TripCard.Step.Waiting>(card().step)

    /** The phone kept Go looking all along, or slept and has just woken: the answer is the same. */
    private fun Drive.reach(time: String, asleep: Boolean, place: Coordinate? = null) {
        if (!asleep) steady(time)
        if (asleep || place != null) tick(time, place)
    }

    // Live times

    @Test fun arrivalComesFromATrainYouCanStillCatch() = runTest {
        val drive = go(bakerloo, "06:45:00", null)
        drive.tick("06:45:30", Go.paddington)
        assertEquals(1, drive.trip.legIndex)
        // The 06:48: Baker Street 06:56, a minute's margin on the change, the 07:03 Jubilee, there 07:28.
        assertEquals(at("06:48:00"), drive.trip.rideDeparture)
        assertEquals(at("07:28:00"), drive.trip.eta)
        // At 06:50 the 06:48 has gone and the phone has said nothing new: the 06:52, not the 06:48.
        drive.steady("06:50:00")
        assertEquals(at("06:52:00"), drive.trip.rideDeparture)
        assertEquals(at("07:32:00"), drive.trip.eta)
    }

    /** With no board the next one is a guess: to the whole minute, so nothing moves with each two-second look, and the notification counts to the arrival. */
    @Test fun aStalledRideWithNoBoardMovesAtMostOnceAMinute() = runTest {
        val planner = Planner(emptyList())
        val drive = go(bakerloo, "06:38:00", Go.paddington, emptyMap(), planner.search)
        val trip = drive.trip
        drive.steady("06:43:10")
        assertTrue(trip.isWaiting)
        assertEquals(at("06:41:00"), trip.gone?.departure)
        val card = trip.card()
        val eta = trip.eta
        val news = trip.serviceNews
        val schedules = drive.alerts.schedules
        drive.tick("06:43:12")
        drive.tick("06:43:14")
        assertEquals(card, trip.card())
        assertEquals(eta, trip.eta)
        assertEquals(schedules, drive.alerts.schedules)
        assertEquals(TripCard.Countdown.arrive, card.countdown)
        assertEquals(card.arrival, card.countdownTo)

        drive.steady("06:53:10")
        assertTrue(trip.eta > drive.clock)
        assertTrue(trip.card().arrival > card.arrival)
        // The clock moving a guess on is no news of the trip: it mustn't keep a forgotten one alive.
        assertEquals(news, trip.serviceNews)
        advanceUntilIdle()
        assertTrue(planner.queries.isEmpty())
    }

    // Before boarding

    @Test fun walkingToTheFirstRide() = runTest {
        val trip = go(bakerloo, "06:30:00", Go.start).trip
        val step = assertIs<TripCard.Step.WalkToRide>(trip.card().step)
        assertEquals("Paddington", step.stop)
        assertEquals("3", step.platform)
        assertFalse(step.change)
        assertEquals(at("06:41:00"), trip.nextRideDeparture)
        assertEquals(LiveTrip.Step.Boarded(ride), trip.manualStep)
    }

    @Test fun waitingAtTheStop() = runTest {
        val trip = go(bakerloo, "06:38:00", Go.paddington).trip
        assertEquals(1, trip.legIndex)
        assertTrue(trip.isWaiting)
        assertEquals(TripCard.Countdown.leaves, trip.card().countdown)
        assertEquals(at("06:41:00"), trip.card().countdownTo)
        assertNull(trip.waiting.gone)
        assertNull(trip.waiting.missed)
        assertEquals(LiveTrip.Step.Boarded(ride), trip.manualStep)
    }

    // The train leaves

    @Test fun aTrainLeavingWithNoSignOfYouAsks() = runTest {
        for (asleep in listOf(false, true)) {
            val drive = go(bakerloo, "06:38:00", Go.paddington)
            val trip = drive.trip
            drive.reach("06:43:00", asleep)
            assertEquals(1, trip.legIndex)
            assertEquals(at("06:41:00"), trip.asking?.departure)
            // If not, the 06:44 gets you there at 07:24.
            assertEquals(at("06:44:00"), trip.rideDeparture)
            assertEquals(at("07:24:00"), trip.eta)
            // The question has the buttons: no second one under it.
            assertNull(trip.manualStep)

            // When the 06:41 would be at Baker Street: still at Paddington as far as Go knows.
            drive.reach("06:50:00", asleep)
            assertEquals(1, trip.legIndex)
            assertTrue(trip.isWaiting)
            assertNull(trip.manualStep)
            // Still the 06:41 it asks about, not each train after it, and the notification says the same.
            assertEquals(at("06:41:00"), trip.asking?.departure)
            assertEquals(at("06:41:00"), trip.waiting.gone)
            assertEquals(TripCard.Countdown.next, trip.card().countdown)
        }
    }

    @Test fun onItTimesTheTripFromTheTrainThatLeft() = runTest {
        val drive = go(bakerloo, "06:38:00", Go.paddington)
        drive.steady("06:50:00")
        drive.clock = at("06:50:10")
        drive.trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals(at("06:41:00"), drive.trip.yourDeparture?.expected)
        drive.tick("06:50:20")
        assertEquals(2, drive.trip.legIndex)
        assertTrue(drive.trip.isChange(2))
        assertEquals(at("07:20:00"), drive.trip.eta)
    }

    @Test fun missedSeenAtTheStop() = runTest {
        for (asleep in listOf(false, true)) {
            val drive = go(bakerloo, "06:38:00", Go.paddington)
            val trip = drive.trip
            drive.reach("06:43:00", asleep, Go.paddington)
            assertTrue(trip.missedSeen && trip.missedRide)
            assertNull(trip.asking)
            assertEquals(at("06:41:00"), trip.waiting.missed)
            assertEquals(at("06:44:00"), trip.rideDeparture)
            assertEquals(at("07:24:00"), trip.eta)
            assertEquals(LiveTrip.Step.Boarded(ride), trip.manualStep)
            drive.clock = at("06:43:30")
            trip.take(LiveTrip.Step.Boarded(ride))
            assertEquals(at("06:44:00"), trip.yourDeparture?.expected)
        }
    }

    @Test fun aFixInTheDepartingMinuteIsNotAMiss() = runTest {
        val journey = Island.toIsland
        val planner = Planner(emptyList())
        val drive = go(journey, "06:38:00", Go.paddington, Island.boards(journey), planner.search)
        drive.steady("06:41:10")
        drive.tick("06:41:10", Go.paddington)
        drive.steady("06:43:00")
        advanceUntilIdle()
        assertFalse(drive.trip.missedRide)
        assertEquals(at("06:41:00"), drive.trip.asking?.departure)
        assertTrue(planner.queries.isEmpty())
        drive.steady("06:50:00")
        drive.trip.take(LiveTrip.Step.Boarded(journey.legs[1]))
        assertEquals(at("06:41:00"), drive.trip.yourDeparture?.expected)
    }

    @Test fun onItAfterASeenMissTakesTheTrainNearestTheTap() = runTest {
        val drive = go(bakerloo, "06:38:00", Go.paddington)
        drive.steady("06:42:30")
        drive.tick("06:42:30", Go.paddington)
        assertTrue(drive.trip.missedRide)
        drive.clock = at("06:42:40")
        drive.trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals(at("06:41:00"), drive.trip.yourDeparture?.expected)
    }

    @Test fun onItAfterSayingMissedIsALaterTrain() = runTest {
        val drive = go(bakerloo, "06:38:00", Go.paddington)
        drive.steady("06:42:02")
        assertNotNull(drive.trip.asking)
        drive.clock = at("06:42:05")
        drive.trip.missedIt()
        drive.clock = at("06:42:10")
        drive.trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals(at("06:44:00"), drive.trip.yourDeparture?.expected)
    }

    @Test fun afterAMissTheNextOneIsAskedAboutTheSameWayEverywhere() = runTest {
        val drive = go(bakerloo, "06:38:00", Go.paddington)
        val trip = drive.trip
        drive.steady("06:43:00")
        drive.tick("06:43:00", Go.paddington)
        assertEquals(at("06:41:00"), trip.waiting.missed)
        drive.steady("06:46:00")
        assertEquals(at("06:44:00"), trip.asking?.departure)
        assertFalse(trip.missedRide)
        assertEquals(at("06:44:00"), trip.waiting.gone)
        assertNull(trip.manualStep)
        drive.clock = at("06:46:10")
        trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals(at("06:44:00"), trip.yourDeparture?.expected)
    }

    @Test fun fixesAloneCarryTheTripThrough() = runTest {
        val drive = go(bakerloo, "06:30:00", Go.start)
        val trip = drive.trip
        val steps = mutableListOf(trip.manualStep)
        drive.steady("06:39:00")
        drive.tick("06:39:00", Go.paddington)
        assertEquals(1, trip.legIndex)
        steps += trip.manualStep
        drive.steady("06:55:00")
        assertEquals(1, trip.legIndex)
        steps += trip.manualStep
        drive.steady("07:16:00")
        drive.tick("07:16:00", Go.canaryWharf)
        assertEquals(4, trip.legIndex)
        assertFalse(trip.arrived)
        steps += trip.manualStep
        drive.steady("07:20:00")
        drive.tick("07:20:00", Go.canadaSquare)
        assertTrue(trip.arrived)
        assertFalse(steps.any { it is LiveTrip.Step.GotOff })
    }

    @Test fun passingALaterStationEarlyIsNotGettingThere() = runTest {
        val drive = go(bakerloo, "06:30:00", Go.start)
        drive.tick("06:31:00", Go.bakerStreet)
        assertEquals(0, drive.trip.legIndex)
    }

    @Test fun saidMissedIsAnEventForAReplan() = runTest {
        val journey = Island.toIsland
        val elizabeth = Journey(departure = at("06:46:00"), arrival = at("07:20:00"), sources = listOf(SourceTag(ProviderID.transitous, "Fastest")), legs = listOf(
            Leg(mode = LegMode.elizabeth, line = "Elizabeth", headsign = "Abbey Wood", fromName = "Paddington", toName = "Canary Wharf",
                departure = at("06:46:00"), arrival = at("07:03:00"), path = listOf(Go.paddington, Go.canaryWharf)),
            Leg(mode = LegMode.walk, fromName = "Canary Wharf", toName = "Island", departure = at("07:03:00"), arrival = at("07:20:00"),
                path = listOf(Go.canaryWharf, Island.island)),
        ))
        val planner = Planner(listOf(elizabeth))
        val drive = go(journey, "06:38:00", Go.paddington, Island.boards(journey), planner.search)
        val trip = drive.trip
        drive.steady("06:43:00")
        advanceUntilIdle()
        // Asking whether you got on: no search on a guess.
        assertNotNull(trip.asking)
        assertTrue(planner.queries.isEmpty())

        drive.clock = at("06:43:10")
        trip.missedIt()
        assertTrue(trip.saidMissed && trip.missedRide)
        assertEquals(at("06:41:00"), trip.waiting.missed)
        advanceUntilIdle()
        assertEquals(1, planner.queries.size)
        assertEquals("Paddington", planner.queries.first().origin.name)
        assertEquals(34 * 60.0, trip.offer?.gain)
        // Looks that change nothing don't ask again.
        drive.tick("06:43:30")
        advanceUntilIdle()
        assertEquals(1, planner.queries.size)
    }

    // What iOS gets wrong

    /** A live board drops the 06:41 as it pulls out: "I'm on it" is still the 06:41, not the 06:44 behind it. */
    @Test fun onItIsTheOneAskedAboutThoughItsBoardHasDroppedIt() = runTest {
        val full = Go.bakerlooBoards(bakerloo).getValue(ride.id)
        val dropsLeft = object : LiveRides {
            override fun board(ride: Leg, timetable: DepartureBoard?, now: Instant) =
                timetable?.copy(departures = timetable.departures.filter { it.expected >= now }, plannedId = timetable.plannedId)
        }
        val drive = go(bakerloo, "06:38:00", Go.paddington, mapOf(ride.id to full), live = dropsLeft)
        // A tap moments after it went, before Go has had to ask.
        drive.steady("06:41:20")
        drive.trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals(at("06:41:00"), drive.trip.yourDeparture?.expected)
        drive.trip.undoLast()
        // And the answer to the question itself.
        drive.steady("06:43:30")
        assertEquals(at("06:41:00"), drive.trip.asking?.departure)
        drive.trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals(at("06:41:00"), drive.trip.yourDeparture?.expected)
        assertEquals(at("06:49:00"), drive.trip.rideArrival)
    }

    /** The 08:12 by the timetable, then by a live feed as the 08:15: one bus, three minutes late, not one missed. */
    private fun lateBus(line: String = "25", at: String = "08:15:00"): Pair<Journey, LiveRides> {
        val bus = Leg(mode = LegMode.bus, line = "25", fromName = "B", toName = "C", departure = at("08:12:00"), arrival = at("08:22:00"), path = listOf(Go.b, Go.c))
        val walk = Leg(mode = LegMode.walk, fromName = "Start", toName = "B", departure = at("08:05:00"), arrival = at("08:10:00"), path = listOf(Go.a, Go.b))
        val journey = Journey(departure = walk.departure, arrival = bus.arrival, legs = listOf(walk, bus), sources = emptyList())
        val feed = object : LiveRides {
            override fun board(ride: Leg, timetable: DepartureBoard?, now: Instant): DepartureBoard? {
                if (now < at("08:11:00") || now > at("08:20:00")) return timetable
                val live = timetable!!.departures.first().copy(id = "tfl-LTZ1", line = line, expected = at(at), arrivalThere = null)
                return timetable.copy(departures = listOf(live).filter { it.expected >= now } + timetable.departures.last().copy(id = "tfl-LTZ2"), plannedId = "tfl-LTZ1")
            }
        }
        return journey to feed
    }

    private fun busBoard(leg: Leg) = Go.tubeBoard(leg, listOf("08:12:00", "08:24:00"), run = 10.0, planned = "08:12:00")

    @Test fun aLateBusIsNotMissedWhenOnlyTheSourceOfItsTimeChanged() = runTest {
        val (journey, feed) = lateBus()
        val bus = journey.legs[1]
        val drive = go(journey, "08:10:10", Go.b, mapOf(bus.id to busBoard(bus)), live = feed)
        val trip = drive.trip
        assertEquals(at("08:12:00"), trip.rideDeparture)
        for (clock in listOf("08:11:00", "08:12:00", "08:13:00", "08:13:30", "08:14:20", "08:15:30")) {
            drive.tick(clock, Go.b)
            assertNull(trip.gone, "called gone at $clock")
            assertFalse(trip.missedRide)
        }
        // Then it does leave without you.
        drive.tick("08:16:10", Go.b)
        assertEquals(at("08:15:00"), trip.gone?.departure)
        assertTrue(trip.missedRide)
    }

    @Test fun aLiveBusOfAnotherLineOrMuchLaterIsNotTheSameOne() = runTest {
        for ((line, time) in listOf("205" to "08:15:00", "25" to "08:19:00")) {
            val (journey, feed) = lateBus(line, time)
            val bus = journey.legs[1]
            val drive = go(journey, "08:10:10", null, mapOf(bus.id to busBoard(bus)), live = feed)
            for (clock in listOf("08:11:00", "08:12:00", "08:13:30")) drive.tick(clock)
            assertEquals(at("08:12:00"), drive.trip.gone?.departure, "the $time $line")
        }
    }

    /** The live times stop coming (the feed is down): the late bus is held till its own minute is up, not lost to the timetable's next. */
    @Test fun losingTheLiveTimesDoesNotLoseTheBus() = runTest {
        val (journey, feed) = lateBus()
        var up = true
        val flaky = object : LiveRides {
            override fun board(ride: Leg, timetable: DepartureBoard?, now: Instant) = if (up) feed.board(ride, timetable, now) else timetable
        }
        val bus = journey.legs[1]
        val drive = go(journey, "08:10:10", null, mapOf(bus.id to busBoard(bus)), live = flaky)
        drive.tick("08:12:00")
        up = false
        for (clock in listOf("08:12:30", "08:13:20", "08:14:10", "08:15:10")) {
            drive.tick(clock)
            assertNull(drive.trip.gone, "called gone at $clock")
        }
        drive.tick("08:16:05")
        assertEquals(at("08:15:00"), drive.trip.gone?.departure)
    }

    /** No board yet when Go started; it comes in showing the planned train three minutes late. */
    @Test fun aBoardComingInLateIsTheTrainRunningLate() = runTest {
        val drive = go(bakerloo, "06:40:00", null, emptyMap())
        drive.steady("06:41:30")
        val board = Go.bakerlooBoards(bakerloo).getValue(ride.id)
        drive.boards[ride.id] = board.copy(departures = board.departures.map { if (it.id == board.plannedId) it.copy(expected = at("06:43:40")) else it })
        drive.steady("06:43:30")
        assertNull(drive.trip.gone)
        assertEquals(at("06:43:40"), drive.trip.rideDeparture)
    }

    @Test fun aCancelledTrainDidNotLeaveWithoutYou() = runTest {
        val drive = go(bakerloo, "06:38:00", Go.paddington)
        val board = drive.boards.getValue(ride.id)
        drive.boards[ride.id] = board.copy(departures = board.departures.map { if (it.id == board.plannedId) it.copy(isCancelled = true) else it })
        drive.steady("06:43:00")
        assertNull(drive.trip.gone)
        assertEquals(at("06:44:00"), drive.trip.rideDeparture)
    }

    /**
     * Go pressed half a minute after the walk was due to end, at 06:39, for the 06:41 the route's page
     * was going for. The clock says you're at Paddington; the first good fix says you're still at the
     * start of the walk, so that's the step.
     */
    @Test fun goPressedLateKeepsTheWalk() = runTest {
        val board = Go.bakerlooBoards(bakerloo).getValue(ride.id)
        val drive = Drive(this, bakerloo, at("06:39:30"), Go.bakerlooBoards(bakerloo), null, picks = mapOf(ride.id to DeparturePick(assertNotNull(board.planned))))
        drive.tick("06:39:32")
        assertEquals(1, drive.trip.legIndex)
        // Too vague to say where you are.
        drive.see(at("06:39:34"), Go.start, accuracy = 90.0)
        assertEquals(1, drive.trip.legIndex)
        drive.see(at("06:39:36"), Go.start)
        assertEquals(0, drive.trip.legIndex)
        assertEquals(at("06:41:00"), drive.trip.nextRideDeparture)
        assertEquals(Connection.Verdict.missing, drive.trip.connection?.verdict)
    }

    /** Half a minute later there's no being there for it, hurry or not: the walk is for the next you'll make. */
    @Test fun goPressedTooLateWalksToTheNext() = runTest {
        val drive = Drive(this, bakerloo, at("06:40:00"), Go.bakerlooBoards(bakerloo), null)
        drive.tick("06:40:02")
        assertEquals(1, drive.trip.legIndex)
        drive.see(at("06:40:06"), Go.start)
        assertEquals(0, drive.trip.legIndex)
        assertEquals(at("06:48:00"), drive.trip.nextRideDeparture)
        assertEquals(Connection.Verdict.comfortable, drive.trip.connection?.verdict)
    }

    @Test fun goPressedLateAtTheStopOrByHandStaysPut() = runTest {
        // At the stop.
        val there = Drive(this, bakerloo, at("06:40:00"), Go.bakerlooBoards(bakerloo), null)
        there.see(at("06:40:04"), Go.paddington)
        assertEquals(1, there.trip.legIndex)
        // On the train's own line already.
        val aboard = Drive(this, bakerloo, at("06:43:00"), Go.bakerlooBoards(bakerloo), null)
        aboard.see(at("06:43:04"), PathProgress.point(600.0, listOf(Go.paddington, Go.bakerStreet))!!)
        assertEquals(1, aboard.trip.legIndex)
        // You said so.
        val told = Drive(this, bakerloo, at("06:40:00"), Go.bakerlooBoards(bakerloo), null)
        told.trip.take(LiveTrip.Step.Boarded(ride))
        told.see(at("06:40:04"), Go.start)
        assertEquals(1, told.trip.legIndex)
        // Long after Go started, a fix is just a fix.
        val later = Drive(this, bakerloo, at("06:39:30"), Go.bakerlooBoards(bakerloo), null)
        later.steady("06:41:40")
        later.see(at("06:41:42"), Go.start)
        assertEquals(1, later.trip.legIndex)
    }

    /** The one you'd get on next runs on another line: every place that names it says that line. */
    @Test fun multiLineBoardPropagatesAlternativeLineIdentity() = runTest {
        val met = Leg(mode = LegMode.tube, line = "Metropolitan", headsign = "Aldgate", fromName = "King's Cross", toName = "Farringdon",
            departure = at("18:07:00"), arrival = at("18:10:00"), stopCount = 1, path = listOf(Go.paddington, Go.bakerStreet), platform = "1")
        val walk = Leg(mode = LegMode.walk, fromName = "Farringdon", toName = "Office", departure = at("18:10:00"), arrival = at("18:14:00"),
            path = listOf(Go.bakerStreet, Go.canadaSquare))
        fun train(id: String, line: String, time: String, headsign: String) = Departure(id, line, LegMode.tube, null, headsign, "King's Cross", Go.paddington,
            at(time), at(time), isRealtime = true, isCancelled = false, arrivalThere = at(time).plusSeconds(180))
        val board = DepartureBoard("King's Cross", listOf(train("met-1807", "Metropolitan", "18:07:00", "Aldgate"), train("cir-1809", "Circle", "18:09:00", "Hammersmith")), "met-1807")
        val journey = Journey(departure = met.departure, arrival = walk.arrival, legs = listOf(met, walk), sources = emptyList())
        val drive = Drive(this, journey, at("18:08:30"), mapOf(met.id to board), Go.paddington)
        drive.tick("18:08:30", Go.paddington)
        assertEquals("Circle", drive.trip.card().line)
        assertEquals("Hammersmith", drive.trip.waiting.headsign)
        assertEquals("Circle", drive.trip.activeLeg(0).line)
        assertEquals(met.id, drive.trip.activeLeg(0).id)
    }

    // Change here

    @Test fun aChangeInsideAStationSaysSo() = runTest {
        val drive = go(bakerloo, "06:38:00", Go.paddington)
        val trip = drive.trip
        drive.steady("06:40:30")
        trip.take(LiveTrip.Step.Boarded(ride))
        assertTrue(trip.isRiding)
        assertEquals(LiveTrip.Step.GotOff(ride), trip.manualStep)
        drive.steady("06:49:30")
        drive.tick("06:49:30", Go.bakerStreet)
        assertEquals(2, trip.legIndex)
        assertTrue(trip.isChange(2))
        assertTrue(assertIs<TripCard.Step.WalkToRide>(trip.card().step).change)
        assertEquals(LiveTrip.Step.Boarded(bakerloo.legs[3]), trip.manualStep)
        // A walk between two rides with different names, a kilometre apart, isn't a change.
        val far = bakerloo.legs[3].copy(fromName = "Bond Street", path = listOf(Coordinate(51.5142, -0.1494), Go.canaryWharf))
        assertFalse(GoGuide.isChange(bakerloo.copy(legs = bakerloo.legs.mapIndexed { i, leg -> if (i == 3) far else leg }), 2))
    }

    /** West Hampstead's two stations and Shadwell's, as TfL routes between them: a walk with a street in it. */
    @Test fun separateStationsOfOneNameAreAWalk() = runTest {
        val journeys = TfLProvider.parse(Fixtures.bytes("tfl-journeys-separate-stations.json"), "Fastest")
        assertEquals(listOf("West Hampstead", "Shadwell"), journeys.map { it.legs[1].fromName })
        for (journey in journeys) {
            assertEquals(listOf(true, false, true), journey.legs.map { it.mode.isTransit })
            assertFalse(GoGuide.isChange(journey, 1))
        }
    }

    @Test fun lateAtAChangeIsOneCard() = runTest {
        val drive = go(bakerloo, "06:38:00", Go.paddington)
        // Watched the 06:41 go, and got the 06:44.
        drive.steady("06:42:30")
        drive.tick("06:42:30", Go.paddington)
        drive.steady("06:44:10")
        drive.trip.take(LiveTrip.Step.Boarded(ride))
        drive.steady("06:52:10")
        drive.tick("06:52:10", Go.bakerStreet)
        assertTrue(drive.trip.isChange(drive.trip.legIndex))
        val late = assertIs<ReplanMessage.OtherRide>(drive.trip.replanStatus)
        assertFalse(late.early)
        assertEquals(at("06:59:00"), late.departure)
        assertEquals(late.departure, drive.trip.nextRideDeparture)
        assertEquals(4, late.minutes)
    }

    @Test fun whatCountsAsAChangeInsideAStation() {
        val t = at("08:00:00")
        fun leg(mode: LegMode, from: String, to: String, start: Coordinate, end: Coordinate) =
            Leg(mode = mode, line = if (mode == LegMode.walk) null else "Line", fromName = from, toName = to, departure = t, arrival = t.plusSeconds(300), path = listOf(start, end))
        fun change(vararg legs: Leg) = GoGuide.isChange(
            Journey(departure = t, arrival = t.plusSeconds(3600), legs = legs.toList(), sources = listOf(SourceTag(ProviderID.transitous, "Fastest"))), 1)
        val edgwareBakerloo = Coordinate(51.5200, -0.1700)
        val edgwareCircle = Coordinate(51.5203, -0.1724)
        assertFalse(change(
            leg(LegMode.tube, "Paddington", "Edgware Road (Bakerloo) Underground Station", Go.paddington, edgwareBakerloo),
            leg(LegMode.walk, "Edgware Road (Bakerloo) Underground Station", "Edgware Road (Circle Line) Underground Station", edgwareBakerloo, edgwareCircle),
            leg(LegMode.tube, "Edgware Road (Circle Line) Underground Station", "Baker Street", edgwareCircle, Go.bakerStreet)))
        val central = Coordinate(51.5178, -0.0823)
        val elizabeth = Coordinate(51.5185, -0.0805)
        assertTrue(change(
            leg(LegMode.elizabeth, "Paddington", "Liverpool Street", Go.paddington, elizabeth),
            leg(LegMode.walk, "Liverpool Street", "Liverpool Street", elizabeth, central),
            leg(LegMode.tube, "Liverpool Street Underground Station", "Bank", central, Go.bakerStreet)))
        // Shadwell's DLR and Overground stations, 80 m apart, by their full names.
        val dlr = Coordinate(51.5116728, -0.0558884)
        val rail = Coordinate(51.5113083, -0.0568885)
        assertFalse(change(
            leg(LegMode.dlr, "Limehouse DLR Station", "Shadwell DLR Station", Island.heronQuays, dlr),
            leg(LegMode.walk, "Shadwell DLR Station", "Shadwell Rail Station", dlr, rail),
            leg(LegMode.overground, "Shadwell Rail Station", "Wapping Rail Station", rail, Go.canaryWharf)))
        assertFalse(change(
            leg(LegMode.tube, "Baker Street", "Canary Wharf", Go.bakerStreet, Go.canaryWharf),
            leg(LegMode.walk, "Canary Wharf", "Canary Wharf Station", Go.canaryWharf, Island.busStop),
            leg(LegMode.bus, "Canary Wharf Station", "Crossharbour", Island.busStop, Island.crossharbour)))
    }

    /** Go looks every two seconds; a page is drawn again only when what it shows has changed, and at once for a tap. */
    @Test fun onlyALookThatChangesSomethingIsShown() = runTest {
        val drive = go(bakerloo, "06:36:00", Go.paddington)
        val trip = drive.trip
        drive.tick("06:36:02", Go.paddington)
        val shown = trip.shown.value
        val looks = trip.version.value
        repeat(60) {
            drive.clock = drive.clock.plusSeconds(2)
            drive.fix = LiveTrip.Fix(Go.paddington, drive.clock)
            drive.refresh()
        }
        assertEquals(60, trip.version.value - looks)
        // Two minutes: the clock's own minutes, and nothing else.
        assertEquals(2, trip.shown.value - shown)
        val before = trip.shown.value
        trip.take(LiveTrip.Step.Boarded(ride))
        assertEquals(before + 1, trip.shown.value)
        trip.undoLast()
        assertEquals(before + 2, trip.shown.value)
        // Its last two minutes are counted in seconds: the page has to know they've begun.
        drive.steady("06:38:50")
        val far = trip.shown.value
        drive.tick("06:38:56")
        assertEquals(far + 1, trip.shown.value)
        trip.stop()
        assertEquals(far + 2, trip.shown.value)
    }

    // Arrived

    @Test fun arrivingEndsTheTrip() = runTest {
        val scratch = TripStore.Memory()
        val drive = Drive(this, bakerloo, at("07:16:00"), Go.bakerlooBoards(bakerloo), Go.canaryWharf, store = scratch)
        drive.start()
        drive.tick("07:16:02", Go.canaryWharf)
        assertEquals(4, drive.trip.legIndex)
        assertNotNull(scratch.trip)
        drive.tick("07:17:00", Go.canadaSquare)
        assertTrue(drive.trip.arrived)
        assertEquals(at("07:17:00"), drive.trip.arrivedAt)
        assertEquals(TripCard.Step.There("One Canada Square"), drive.trip.card().step)
        assertNull(drive.trip.manualStep)
        assertTrue(drive.alerts.pending.isEmpty())
        // Nothing to pick up after a relaunch, and looking again changes nothing.
        assertNull(scratch.trip)
        drive.tick("07:17:20")
        assertNull(scratch.trip)
        assertEquals(at("07:17:00"), drive.trip.arrivedAt)
    }

    @Test fun imHereArrives() = runTest {
        val drive = go(bakerloo, "07:16:00", null)
        assertEquals(4, drive.trip.legIndex)
        assertNull(drive.trip.manualStep)
        // Some 300 m off.
        drive.tick("07:16:30", Coordinate(51.5022, -0.0195))
        assertNull(drive.trip.manualStep)
        // About 80 m short of the door.
        drive.steady("07:18:00")
        drive.see(at("07:18:10"), Coordinate(51.5042, -0.0191), speed = 1.2)
        assertFalse(drive.trip.arrived)
        assertEquals(LiveTrip.Step.Here, drive.trip.manualStep)
        drive.trip.take(LiveTrip.Step.Here)
        assertTrue(drive.trip.arrived)
        // Your own word for it: a fix that wanders off doesn't take it back.
        drive.see(at("07:18:40"), Go.canaryWharf)
        assertTrue(drive.trip.arrived)
    }

    // Set for later

    /** Go pressed the evening before: it says when to leave, asks nothing and searches for nothing, and there's no notification yet. */
    @Test fun aTripForTomorrowSaysTheDay() = runTest {
        val planner = Planner(emptyList())
        val evening = iso("2026-11-15T21:00:00Z")
        val drive = Drive(this, bakerloo, evening, Go.bakerlooBoards(bakerloo), Go.start, planner.search)
        drive.start()
        val trip = drive.trip
        assertTrue(trip.isUpcoming)
        assertNull(trip.manualStep)
        assertFalse(trip.canFindFaster)
        assertTrue(drive.presenter.starts.isEmpty())
        // Told when to leave, and an hour before the first ride that it's time to follow.
        assertEquals(at("05:41:00"), drive.alerts.time("follow"))
        assertNotNull(drive.alerts.time("leave"))
        // An hour before the 06:41, Go follows you.
        drive.tick("05:40:59")
        assertTrue(trip.isUpcoming)
        drive.tick("05:41:00")
        assertFalse(trip.isUpcoming)
        assertEquals(listOf(false), drive.presenter.starts)
        assertNull(drive.alerts.time("follow"))
        advanceUntilIdle()
        assertTrue(planner.queries.isEmpty())
    }
}
