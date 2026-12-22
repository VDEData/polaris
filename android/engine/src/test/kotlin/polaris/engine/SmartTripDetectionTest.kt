package polaris.engine

import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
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
}
