package polaris.engine

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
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
 * Where the route's page, the list and Go could each have named a different bus, or promised one
 * nobody could be on. From RightBusEdgeTests.swift.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class RightBusEdgeTest {
    private fun TestScope.trip(
        journey: Journey, leaving: TimeMode = TimeMode.LeaveNow, picks: Map<String, DeparturePick> = emptyMap(), saved: SavedTrip? = null,
        clock: () -> Instant = { t0 }, fix: () -> LiveTrip.Fix? = { null }, store: TripStore? = null, board: (Leg) -> DepartureBoard?,
    ) = LiveTrip(
        journey, JourneyQuery(Place(name = "Home", coordinate = home), Place(name = "Work", coordinate = off), leaving), this, clock, fix, board, {},
        RecordedAlerts(), isOnline = { false }, store = store, saved = saved, picks = picks,
    )

    private fun alerts(timeline: TripTimeline, log: TripLog = TripLog(began = t0)) = TripAlerts.plan(timeline, 0, log, "Work", t0)

    /** The change as a bus, the 53, at [leaves]. */
    private fun busThenBus(leaves: Double = 22.0) = busThenTrain(leaves, leaves + 10).let { plan ->
        plan.copy(legs = plan.legs.map { if (it.id == "train") it.copy(mode = LegMode.bus, line = "53") else it })
    }

    // Out of reach

    @Test fun goLetsGoOfABusYouCantReachAndLooksForAnotherWay() = runTest {
        val board = board(listOf(departure("tfl-A", at = 1)), planned = "tfl-A")
        val trip = trip(bus()) { if (it.mode == LegMode.bus) board else null }
        assertNull(trip.timeline.steps[1].service)
        assertTrue(trip.timeline.steps[1].isEstimate)
        assertEquals("late.1", Replan.reason(trip.journey, trip.timeline, trip.log, trip.legIndex, missedRide = false) { board }?.key)
        assertEquals(emptyList(), alerts(trip.timeline, trip.log), "no bus to leave for, or get off")
    }

    @Test fun oneYoureGoingForIsStillWorthARunInGo() = runTest {
        val board = board(listOf(departure("tfl-A", at = 2), departure("tfl-B", at = 12)), planned = "tfl-A")
        val held = trip(bus(), picks = mapOf("bus" to DeparturePick(departure("tfl-A", at = 2)))) { board }
        assertEquals("tfl-A", held.timeline.steps[1].service?.id)
        assertEquals("tfl-B", trip(bus()) { board }.timeline.steps[1].service?.id, "never told to go for it")
    }

    /** With a fix, the train to go for instead is one the will-you-make-it check says you'll make. */
    @Test fun theNextOneIsOneYoullBeOnThePlatformFor() {
        val journey = bus().let { plan -> plan.copy(legs = plan.legs.map { if (it.id == "bus") it.copy(mode = LegMode.tube, line = "Jubilee") else it }) }
        fun train(id: String, at: Double) = departure(id, "Jubilee", at = at, mode = LegMode.tube)
        val board = board(listOf(train("a", 1.0), train("b", 5.5), train("c", 8.0)), planned = "a")
        val timeline = TripTimeline.make(journey, TripLog(began = t0), current = 0, now = t0, walkLeft = 300.0) { board }
        val service = assertNotNull(timeline.steps[1].service)
        val connection = Connection.make(300 * Connection.walkingSpeed, null, t0, service.expected, LegMode.tube)
        assertEquals("c", service.id)
        assertTrue(connection.verdict != Connection.Verdict.missing)
    }

    /** Off the first bus, the connection the next stop along is no nearer than it was. */
    @Test fun gettingOffDoesntSendYouRunningToAnotherStop() {
        val journey = busThenBus(19.0)
        val far = departure("tfl-C", "380", at = 19).copy(stopCoordinate = Coordinate(51.4928, 0.085))
        val onward = board(listOf(far, departure("tfl-D", "53", at = 26)), planned = "tfl-C")
        for ((current, now) in listOf(1 to 17, 2 to 18, 2 to 19)) {
            val log = TripLog(
                began = t0, boardings = mapOf(1 to TripLog.Boarding(at(6))),
                ended = if (current == 1) mapOf(0 to at(5)) else mapOf(0 to at(5), 1 to at(18)),
            )
            val timeline = TripTimeline.make(journey, log, current, at(now)) { if (it.line == "53") onward else null }
            assertEquals("tfl-D", timeline.steps[2].service?.id, "leg $current at $now")
        }
    }

    // Nothing to promise

    @Test fun aConnectionThatIsntListedIsNoPromise() {
        val journey = busThenTrain(22.0, 32.0)
        val gone = board(listOf(departure("X", "Mildmay", at = 12, mode = LegMode.rail)))
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0, comparing = true) { leg ->
            if (leg.mode == LegMode.bus) board(listOf(departure("tfl-A", at = 6), departure("tfl-B", at = 15))) else gone
        }
        assertTrue(plan.isGuess && !plan.needsAnother)
        assertEquals(32.0, minutes(plan.journey.arrival), "the plan's time, as a guess")
        assertEquals(emptyMap(), plan.differences["bus"])
        val alerts = alerts(plan.timeline)
        assertTrue(alerts.none { it.id == "getoff.2" })
        val then = (alerts.first { it.id == "getoff.1" }.kind as TripAlert.Kind.GetOff).then as TripAlert.Then.Ride
        assertNull(then.at)
        // One that is listed is what you'd catch, though the plan's own isn't there.
        val next = board(listOf(departure("Y", "Mildmay", at = 25, ride = 10.0, mode = LegMode.rail)))
        val other = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0) { if (it.mode == LegMode.bus) board(listOf(departure("tfl-A", at = 6))) else next }
        assertTrue(other.service(journey.legs[2])?.id == "Y" && !other.isGuess)
        // Nothing listed at all is a source that spells the stop another way: the plan stands.
        val blank = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0) { if (it.mode == LegMode.bus) board(listOf(departure("tfl-A", at = 6))) else board(emptyList()) }
        assertFalse(blank.isGuess)
    }

    /** TfL only looks half an hour ahead: a later bus not on its list yet may well be coming. */
    @Test fun aBusPastWhereTfLLooksIsntMissing() {
        val journey = busThenBus()
        val ride = journey.legs[2]
        fun plan(minutes: Double): PlannedTrip {
            val now = at(minutes)
            val live = DepartureBoard.merging(listOf(departure("tfl-C", "53", at = minutes + 4)), ride, null, now)
            return PlannedTrip.make(journey, TimeMode.LeaveNow, now = now) { if (it.id == ride.id) live else null }
        }
        assertFalse(plan(-10.0).isGuess)
        assertTrue(plan(-5.0).isGuess)
    }

    @Test fun aGuessAtWhenYoursGetsThereComparesWithNothing() = runTest {
        val journey = busThenTrain(22.0, 32.0)
        val ride = journey.legs[1]
        val boards = mapOf(
            "bus" to board(listOf(departure("tfl-A", at = 6), departure("tfl-B", at = 15))),
            "train" to board(listOf(departure("X", "Mildmay", at = 22, ride = 10.0, mode = LegMode.rail)), planned = "X"),
        )
        val held = mapOf(ride.id to DeparturePick(departure("tfl-B", at = 15), byYou = true))
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, held, t0, comparing = true) { boards[it.id] }
        assertTrue(plan.isGuess)
        assertEquals(emptyMap(), plan.differences[ride.id], "not 30 min sooner than a time nobody knows")
        assertEquals(emptyMap(), trip(journey, picks = plan.picks) { boards[it.id] }.differences(ride))
    }

    /** An earlier bus, with the train after it still loading: it may meet an earlier train. */
    @Test fun whatAnEarlierBusWouldMeetIsntKnownUntilItsListed() = runTest {
        val journey = busThenTrain(22.0, 32.0)
        val ride = journey.legs[1]
        val buses = board(listOf(departure("tfl-A", at = 6), departure("tfl-B", at = 8), departure("tfl-C", at = 9)))
        val held = mapOf(ride.id to DeparturePick(departure("tfl-B", at = 8), byYou = true))
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, held, t0, comparing = true) { if (it.id == ride.id) buses else null }
        assertEquals(setOf("tfl-C"), plan.differences[ride.id]?.keys)
        assertEquals(setOf("tfl-C"), trip(journey, picks = plan.picks) { if (it.id == ride.id) buses else null }.differences(ride).keys)
    }

    @Test fun leavingAtATimeHoldsWhateverThePlannerSaid() = runTest {
        val journey = bus(leaves = 15.0).let { plan ->
            plan.copy(departure = at(7), legs = plan.legs.map { if (it.id == "walk") it.copy(departure = at(7), arrival = at(12)) else it })
        }
        val departures = listOf(departure("tfl-A", at = 16))
        val plan = make(journey, departures, leaving = TimeMode.DepartAt(at(10)))
        assertEquals(10.0, minutes(plan.journey.departure))
        assertEquals("tfl-A", plan.service(journey.legs[1])?.id)
        val trip = trip(journey, TimeMode.DepartAt(at(10)), plan.picks) { if (it.mode == LegMode.bus) board(departures) else null }
        assertEquals(10.0, minutes(trip.timeline.journey.departure))
    }

    // TfL's buses

    @Test fun aBusGoingNoFurtherThanYourStopIsLeftOutHoweverFarOff() {
        val ride = bus().legs[1]
        val watch = assertNotNull(BusWatch.fromLeg(ride))
        val route = MultiBusFixture.route("244")
        fun departures(destination: String) = BusSnapshot(
            watch, listOf(BusSnapshot.Line(watch.allLines.single(), route, stopIndex = 1, endIndex = 3)),
            listOf(0 to 20, 1 to 23).map { (stop, due) -> MultiBusFixture.prediction("A", "244", stop, due * 60, destination) }, updatedAt = t0,
        ).departures(ride, t0)
        assertEquals(emptyList(), departures(route.stops[1].name))
        assertEquals(1, departures(route.stops[3].name).size, "its forecast only runs out there")
    }

    // In Go

    @Test fun oneMissedAnswerDoesntLoseGoTheBusYouChose() = runTest {
        val journey = bus(leaves = 20.0)
        val yours = departure("tfl-B", at = 20)
        val now = at(0.5)
        val others = board(listOf(departure("tfl-A", at = 12), departure("tfl-C", at = 28)), planned = "tfl-A").copy(followed = setOf(Journey.normalise("244")))
        val pick = DeparturePick(yours, byYou = true, seen = t0)
        assertEquals("tfl-B", others.keeping(pick, now)?.plannedId)
        assertNull(others.keeping(pick, at(1)), "twice running, it isn't coming")
        assertNull(others.keeping(DeparturePick(yours, seen = t0), now), "picked for you, another will do")
        var clock = now
        val trip = trip(journey, picks = mapOf("bus" to pick), clock = { clock }) { if (it.id == "bus") others else null }
        assertEquals("tfl-B", trip.timeline.steps[1].service?.id)
        // The look after doesn't take the miss for having seen it.
        trip.refresh()
        assertEquals("tfl-B", trip.timeline.steps[1].service?.id)
        assertEquals(t0, trip.saved.picks["bus"]?.seen)
        clock = at(1)
        trip.refresh()
        assertEquals("tfl-A", trip.timeline.steps[1].service?.id)
    }

    /** With nothing picked for you, Go doesn't take hold of a bus it has found you can't be there for. */
    @Test fun goHoldsOnlyABusYouCanBeThereFor() = runTest {
        val board = board(listOf(departure("tfl-A", at = 2), departure("tfl-B", at = 12)), planned = "tfl-A")
        val trip = trip(bus()) { board }
        trip.refresh()
        trip.refresh()
        assertEquals("tfl-B", trip.timeline.steps[1].service?.id)
        assertTrue(trip.saved.picks["bus"]?.id != "tfl-A")
    }

    @Test fun aTrainCancelledStaysCancelledAcrossARelaunchWithNoSignal() = runTest {
        val journey = bus(leaves = 12.0)
        val picks = mapOf("bus" to DeparturePick(departure("a", at = 12)))
        fun again(board: DepartureBoard): LiveTrip {
            val saved = assertNotNull(SavedTrip.decode(SavedTrip.encode(trip(journey, picks = picks) { if (it.id == "bus") board else null }.saved)))
            return trip(journey, saved = saved) { null }.also { it.catchUp() }
        }
        val moved = again(board(listOf(departure("a", at = 12, cancelled = true), departure("b", at = 27)), planned = "a"))
        assertEquals(27.0, minutes(moved.timeline.steps[1].departure))
        assertEquals(41.0, minutes(moved.eta))
        val none = again(board(listOf(departure("a", at = 12, cancelled = true)), planned = "a"))
        assertTrue(none.timeline.steps[1].isEstimate)
        assertEquals(emptyList(), alerts(none.timeline, none.log))
    }

    @Test fun theAlertToLeaveNamesTheStopYourBusLeavesFrom() = runTest {
        val journey = bus(leaves = 20.0).let { plan -> plan.copy(legs = plan.legs.map { if (it.id == "bus") it.copy(platform = "A") else it }) }
        fun leave(service: Departure): Pair<TripAlert.Kind.Leave, LiveTrip> {
            val trip = trip(journey, picks = mapOf("bus" to DeparturePick(service))) { if (it.id == "bus") board(listOf(service), planned = service.id) else null }
            return alerts(trip.timeline, trip.log).first { it.id == "leave" }.kind as TripAlert.Kind.Leave to trip
        }
        val (other, trip) = leave(departure("tfl-A", "380", at = 20).copy(stopName = "Stop B", stopCoordinate = Coordinate(51.4928, 0.0650), platform = "B"))
        assertEquals("Stop B" to "B", other.from to other.platform, "its letter too: two stops can go by one name")
        assertEquals("380", other.line)
        assertEquals("Stop B", trip.activeLeg(1).fromName, "as the walk there says")
        // From the ride's own stop, the stop's name is enough.
        assertEquals("Stop A" to null, leave(departure("tfl-A", at = 20)).first.let { it.from to it.platform })
    }

    /** Set for later, the word to open Polaris names the same bus and stop as the word to leave does. */
    @Test fun theWordToOpenPolarisNamesTheSameBusAsTheOneToLeave() = runTest {
        val service = departure("a", "380", at = 90).copy(stopName = "Stop B", stopCoordinate = Coordinate(51.4928, 0.0650), platform = "B")
        val trip = trip(bus(leaves = 90.0), picks = mapOf("bus" to DeparturePick(service))) { if (it.id == "bus") board(listOf(service), planned = "a") else null }
        val follow = alerts(trip.timeline, trip.log).first { it.id == "follow" }.kind as TripAlert.Kind.Follow
        assertEquals("380" to "Stop B", follow.line to follow.from)
    }

    /** Cancelled while you're on the way, it's written down then, not only at the next step you take. */
    @Test fun aCancellationIsSavedAsItComes() = runTest {
        val store = TripStore.Memory()
        var board = board(listOf(departure("a", at = 12)), planned = "a")
        val trip = trip(bus(leaves = 12.0), picks = mapOf("bus" to DeparturePick(departure("a", at = 12))), store = store) { if (it.id == "bus") board else null }
        trip.start()
        assertEquals(false, store.trip?.picks?.get("bus")?.departure?.isCancelled)
        board = board(listOf(departure("a", at = 12, cancelled = true)), planned = "a")
        trip.refresh()
        assertEquals(true, store.trip?.picks?.get("bus")?.departure?.isCancelled)
        trip.stop()
    }

    // On the list

    @Test fun aCardGoesByTheTrainAfterOneThatsCancelled() = runTest {
        val journey = busThenTrain(22.0, 32.0)
        val (_, first, second) = journey.legs
        // The 244 at 6 is off; trains at 22 and 42.
        fun stopTimes(line: String, mode: String, from: Coordinate, to: Pair<String, Coordinate>, ride: Int, vararg leaves: Pair<Int, Boolean>) =
            leaves.joinToString(",", """{"stopTimes":[""", "]}") { (minutes, isOff) ->
                """{"tripId":"$line-$minutes","routeShortName":"$line","mode":"$mode","headsign":"${to.first}","realTime":false,"cancelled":$isOff,
                    "place":{"name":"Stop","lat":${from.latitude},"lon":${from.longitude},"departure":"${at(minutes)}","scheduledDeparture":"${at(minutes)}"},
                    "nextStops":[{"name":"${to.first}","lat":${to.second.latitude},"lon":${to.second.longitude},"arrival":"${at(minutes + ride)}","scheduledArrival":"${at(minutes + ride)}"}]}"""
            }
        var asked = 0
        val http = HTTP(HttpTransport { request ->
            if ("stoptimes" !in request.url) throw java.io.IOException("offline")
            asked += 1
            HttpResponse(200, (if ("mode=BUS" in request.url) stopTimes("244", "BUS", stop, "Abbey Wood" to off, 12, 6 to true, 9 to false, 20 to false)
                else stopTimes("Mildmay", "REGIONAL_RAIL", off, "Work" to home, 10, 22 to false, 42 to false)).encodeToByteArray())
        }, "test")
        var now = t0
        val store = DepartureStore(DepartureProvider(http), { now })
        val planner = TripPlanner(store, RideTimes(TfLBusFeed(http, TfLRequestBudget(100), { now })), { now })
        fun card() = planner.live(journey, TimeMode.LeaveNow, now)
        assertNull(card(), "nothing known: the search's times stand")
        planner.loadDepartures(journey)
        assertEquals(2, asked)
        assertEquals(9.0, minutes(assertNotNull(card()).legs[1].departure))
        // A later train chosen moves the card as it moves the page.
        planner.take(assertNotNull(store.board(second)?.value).departures[1], second, journey, TimeMode.LeaveNow)
        assertEquals(52.0, minutes(assertNotNull(card()).arrival))
        // Once the first has gone, the next is there to say when you could go.
        now = at(7)
        assertFalse(StaleResults.isGone(assertNotNull(card()), now))
        assertEquals(20.0, minutes(assertNotNull(card()).legs[1].departure), "five minutes' walk away, the 9 is out of reach")
        // Once only: the same departures aren't asked for again for being looked at.
        planner.loadDepartures(journey)
        assertEquals(2, asked)
        assertNotNull(store.board(first)?.value)
    }
}
