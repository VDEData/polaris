package polaris.android

import polaris.android.journey.LeaveKind
import polaris.android.journey.RideDepartures
import polaris.android.journey.RouteHeading
import polaris.android.journey.RouteStep
import polaris.android.journey.ShareFacts
import polaris.android.journey.StatusTone
import polaris.android.journey.leaveState
import polaris.android.journey.pickerRoom
import polaris.android.journey.tone
import polaris.engine.Coordinate
import polaris.engine.Departure
import polaris.engine.DepartureBoard
import polaris.engine.Journey
import polaris.engine.Leg
import polaris.engine.LegMode
import polaris.engine.PlannedTrip
import polaris.engine.RideStatus
import polaris.engine.TimeMode
import java.time.Instant
import java.time.ZoneOffset
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** What a route's page and its full list of departures say, before it's put into words. */
class RoutePageTest {
    private val t0 = Instant.parse("2026-11-09T09:00:00Z")
    private val home = Coordinate(51.4900, 0.0600)
    private val stop = Coordinate(51.4910, 0.0650)
    private val off = Coordinate(51.4910, 0.0850)
    private fun at(minutes: Number): Instant = t0.plusMillis(Math.round(minutes.toDouble() * 60_000))

    private fun walk(id: String, from: String, to: String, leaves: Number, arrives: Number) =
        Leg(id, LegMode.walk, fromName = from, toName = to, departure = at(leaves), arrival = at(arrives), path = listOf(home, stop))
    private fun ride(id: String, line: String, mode: LegMode, from: String, to: String, leaves: Number, arrives: Number) =
        Leg(id, mode, line, headsign = to, fromName = from, toName = to, departure = at(leaves), arrival = at(arrives), path = listOf(stop, off))
    private fun journey(vararg legs: Leg) = Journey("journey", legs.first().departure, legs.last().arrival, legs.toList(), emptyList())

    /** Five minutes to the 244, twelve on it and two more on foot. */
    private val bus = journey(
        walk("walk", "Home", "Stop A", 1, 6), ride("bus", "244", LegMode.bus, "Stop A", "Abbey Wood", 6, 18), walk("on", "Abbey Wood", "Work", 18, 20),
    )

    private fun departure(id: String, at: Number, line: String = "244", cancelled: Boolean = false, there: Boolean = true) = Departure(
        id = id, line = line, mode = LegMode.bus, lineColor = null, headsign = "Abbey Wood", stopName = "Stop A", stopCoordinate = stop,
        scheduled = at(at), expected = at(at), isRealtime = true, isCancelled = cancelled, arrivalThere = if (there) at(at.toDouble() + 12) else null,
    )
    private fun plan(vararg departures: Departure, now: Number = 0, planned: String? = null) = PlannedTrip.make(bus, TimeMode.LeaveNow, now = at(now), comparing = true) {
        if (it.id == "bus") DepartureBoard("Stop A", departures.toList(), planned) else null
    }

    // The steps

    /** Each place is named once: a change of platforms inside one station has its name over the walk, not again over the train. */
    @Test fun eachPlaceIsNamedOnce() {
        val change = journey(
            walk("walk", "Home", "Baker Street", 0, 5), ride("a", "Jubilee", LegMode.tube, "Baker Street", "Bond Street", 5, 8),
            walk("change", "Bond Street", "Bond Street", 8, 11), ride("b", "Elizabeth", LegMode.rail, "Bond Street", "Farringdon", 11, 16),
        )
        assertEquals(listOf("Home", "Baker Street", "Bond Street", null), change.legs.indices.map { RouteStep.place(it, change, "Home") })
        assertTrue(RouteStep.isInside(change.legs[2]))
        assertFalse(RouteStep.isInside(change.legs[0]))
        // Another station's platforms are another place.
        assertEquals(listOf("Home", "Stop A", "Abbey Wood"), bus.legs.indices.map { RouteStep.place(it, bus, "Home") })
    }

    /** Going for a bus earlier than the plan's, the walk to it sets off earlier too. */
    @Test fun theWalkToAnEarlierBusStartsEarlier() {
        assertEquals(at(1), RouteStep.starts(0, bus))
        val earlier = bus.copy(legs = bus.legs.map { if (it.id == "bus") it.copy(departure = at(5)) else it })
        assertEquals(at(0), RouteStep.starts(0, earlier))
        assertEquals(at(18), RouteStep.starts(2, earlier), "the walk after the ride is as it was")
    }

    @Test fun theLineYouAreGoingForLeads() {
        val leg = bus.legs[1]
        fun step(board: DepartureBoard?) = RouteStep(leg, bus.legs[0], "Stop A", leg.departure, leg.arrival, board = board)
        assertEquals(listOf("244"), step(null).lines.map { it.first })
        val mixed = DepartureBoard("Stop A", listOf(departure("a", 6), departure("b", 9, line = "380")), plannedId = "b")
        assertEquals("380", step(mixed).lines.first().first)
        assertTrue("244" in step(mixed).lines.map { it.first })
    }

    // The heading

    @Test fun theHeadingSaysWhenToLeaveUntilSomethingIsWrong() {
        fun heading(plan: PlannedTrip, now: Number = 0, notRunning: String? = null) = RouteHeading.of(bus, plan, trip = null, notRunning, at(now))
        val leave = assertIs<RouteHeading.Kind.Leave>(heading(plan(departure("a", 9))).kind)
        assertEquals(LeaveKind.inMinutes to 4, leave.leave.kind to leave.leave.minutes)
        assertFalse(leave.hasPassed)
        // Its only bus is off: no arrival is promised, and Go can still look for another way.
        val off = heading(plan(departure("a", 9, cancelled = true), planned = "a"))
        assertEquals(RouteHeading.Kind.Cancelled(at(9)), off.kind)
        assertTrue(off.isUrgent && off.hasGo)
        // Nothing runs at all: nothing for Go to follow.
        assertFalse(heading(plan(departure("a", 9)), notRunning = "No service.").hasGo)
    }

    /** A walk all the way has nothing to catch, so it's never late or urgent. */
    @Test fun aWalkGoesWhenYouAreReady() {
        assertEquals(LeaveKind.whenReady, leaveState(at(5), at(0), isWalk = true).kind)
        assertFalse(leaveState(at(0), at(1), isWalk = true).urgent)
        assertEquals(LeaveKind.inMinutes, leaveState(at(0), at(20), isWalk = true).kind)
    }

    // Share

    /** Sharing names the bus you're taking, which may not be the one the plan had. */
    @Test fun sharingSaysWhatYouAreTaking() {
        val soon = ShareFacts.of(plan(departure("b", 9, line = "380")).timeline, isArrivalCertain = true, at(0), ZoneOffset.UTC)
        assertEquals(listOf("380"), soon.lines)
        assertNull(soon.leaves, "leaving within the hour: on your way")
        assertEquals(at(23), soon.arrives)
        assertFalse(soon.arrivesAnotherDay)
        val later = ShareFacts.of(plan(departure("b", 9)).timeline, isArrivalCertain = false, at(-120), ZoneOffset.UTC)
        assertEquals(at(4), later.leaves)
        assertNull(later.arrives, "an arrival nobody can promise isn't sent")
        // Ten to midnight there: off tonight, there tomorrow.
        assertTrue(ShareFacts.of(plan(departure("b", 9)).timeline, isArrivalCertain = true, at(0), ZoneOffset.ofHoursMinutes(14, 50)).arrivesAnotherDay)
    }

    // The full list

    /** A row says when the whole route gets there, not only when the bus reaches your stop. */
    @Test fun theListTimesTheWholeRoute() {
        val plan = plan(departure("early", 3), departure("yours", 9), departure("next", 19), departure("off", 24, cancelled = true))
        val rows = RideDepartures.of(plan, bus.legs[1], at(0)).rows.associateBy { it.departure.id }
        assertEquals(at(23), rows.getValue("yours").arrives)
        assertTrue(rows.getValue("yours").isYours)
        assertNull(rows.getValue("yours").change)
        assertEquals(at(33) to 10, rows.getValue("next").let { it.arrives to it.change })
        assertNull(rows.getValue("next").stopOff)
        assertTrue(rows.getValue("early").isTooSoon && rows.getValue("early").isOpen, "dimmed, and yours to run for")
        assertFalse(rows.getValue("off").isOpen)
        assertNull(rows.getValue("off").arrives)
    }

    /** Sooner or later at the stop off says nothing of when you get there with a ride after it, and that's what the words mean. */
    @Test fun aRideWithAnotherAfterItComparesOnlyWholeRoutes() {
        val change = journey(walk("walk", "Home", "Stop A", 1, 6), ride("bus", "244", LegMode.bus, "Stop A", "Abbey Wood", 6, 18), ride("train", "Mildmay", LegMode.rail, "Abbey Wood", "Work", 22, 32))
        // The train's departures are in, and all of them go before the bus gets there.
        val plan = PlannedTrip.make(change, TimeMode.LeaveNow, now = at(0), comparing = true) {
            if (it.id == "bus") DepartureBoard("Stop A", listOf(departure("yours", 6), departure("next", 15)), "yours")
            else DepartureBoard("Abbey Wood", listOf(departure("gone", 12, line = "Mildmay").copy(mode = LegMode.rail)))
        }
        val next = RideDepartures.of(plan, change.legs[1], at(0)).rows.single { it.departure.id == "next" }
        assertNull(next.change)
        assertNull(next.arrives)
        assertEquals(at(27), next.stopOff, "said as when it gets to the stop, which is known")
        // On the last ride the stop off is as good as there.
        val board = DepartureBoard("Stop A", listOf(departure("yours", 6), departure("next", 15)), "yours")
        assertEquals(listOf(null, 9), RideDepartures.of(board, bus.legs[1], null, emptyMap(), arrival = null, at(0)).rows.map { it.change })
    }

    /** The last two gone stay, dimmed and not to be taken. */
    @Test fun theLastTwoGoneStayOnTheList() {
        val plan = plan(departure("a", 1), departure("b", 3), departure("c", 5), departure("d", 16), now = 8)
        val rows = RideDepartures.of(plan, bus.legs[1], at(8)).rows
        assertEquals(listOf("b" to true, "c" to true, "d" to false), rows.map { it.departure.id to it.isGone })
        assertTrue(rows.filter { it.isGone }.none { it.isOpen || it.isTooSoon })
    }

    // Room

    /** As many times as fit whole beside the way to them all, and never none. */
    @Test fun departuresAreLeftOutBeforeTheyAreCut() {
        assertEquals(5, pickerRoom(338f, 1f, 48f))
        assertEquals(4, pickerRoom(295f, 1f, 48f))
        assertEquals(3, pickerRoom(295f, 1.3f, 48f))
        assertEquals(6, pickerRoom(900f, 1f, 0f), "more than six is a list")
        assertEquals(1, pickerRoom(60f, 1.45f, 48f))
    }

    @Test fun whatTheLineUnderThemSoundsLike() {
        assertEquals(StatusTone.live, RideStatus.Coming(2, "British Library", isTight = false).tone)
        assertEquals(StatusTone.good, RideStatus.OnTime.tone)
        assertEquals(StatusTone.quiet, RideStatus.TimetableOnly.tone)
        assertEquals(StatusTone.warning, RideStatus.Late(3).tone)
        assertEquals(StatusTone.warning, RideStatus.Lost(at(9), PlannedTrip.Lost.Reason.gone, next = null).tone)
    }
}
