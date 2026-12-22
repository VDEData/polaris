package polaris.android

import polaris.android.journey.ChoiceState
import polaris.android.journey.LeaveKind
import polaris.android.journey.RideDepartures
import polaris.android.journey.RouteHeading
import polaris.android.journey.RouteStep
import polaris.android.journey.ShareFacts
import polaris.android.journey.StatusTone
import polaris.android.journey.canBeTaken
import polaris.android.journey.filled
import polaris.android.journey.headerCounts
import polaris.android.journey.headerFacts
import polaris.android.journey.leaveState
import polaris.android.journey.pickerHeight
import polaris.android.journey.pickerRoom
import polaris.android.journey.pickerWidth
import polaris.android.journey.state
import polaris.android.journey.tone
import polaris.engine.BusReach
import polaris.engine.Coordinate
import polaris.engine.Departure
import polaris.engine.DepartureBoard
import polaris.engine.DepartureChoices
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
import kotlin.test.assertNotNull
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

    // The map

    /** The buses on the map are the opened bus's, else the step's picked out, else the first; a train's departures leave them there. */
    @Test fun anotherRidesDeparturesLeaveYourBusesOnTheMap() {
        val two = journey(
            ride("bus", "244", LegMode.bus, "Stop A", "Abbey Wood", 6, 18), ride("train", "Elizabeth", LegMode.elizabeth, "Abbey Wood", "Whitechapel", 20, 28),
            ride("later", "25", LegMode.bus, "Whitechapel", "Bow", 30, 40),
        )
        fun followed(opened: String? = null, focused: String? = null, journey: Journey = two) = RouteStep.busRide(journey, opened, focused, now = t0)?.id
        assertEquals("bus", followed())
        assertEquals("bus", followed(opened = "train"))
        assertEquals("later", followed(opened = "later", focused = "bus"))
        assertEquals("later", followed(opened = "train", focused = "later"))
        // One too far off for TfL to have anything on: still not your first bus's place.
        val far = two.copy(legs = two.legs.map { if (it.id == "later") it.copy(departure = at(180), arrival = at(190)) else it })
        assertEquals("bus", followed(opened = "later", journey = far))
        assertNull(followed(journey = journey(ride("train", "Elizabeth", LegMode.elizabeth, "Abbey Wood", "Whitechapel", 22, 40))))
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

    /** The stop is right outside and the bus stops at the door: no "Walk 0 min, 10 m", and the end said once. */
    @Test fun aWalkOfNothingIsNoStep() {
        fun near(id: String, from: String, to: String, start: Int, metres: Double, seconds: Long = 0) =
            walk(id, from, to, start, start).let { it.copy(arrival = it.departure.plusSeconds(seconds), distanceMeters = metres) }
        val ride = ride("bus", "73", LegMode.bus, "Stop E", "Newington Green", 0, 20)
        val door = journey(near("out", "Home", "Stop E", 0, 10.0), ride, near("in", "Newington Green", "Newington Green", 20, 4.0, seconds = 20))
        assertEquals(listOf(1), door.steps)
        assertEquals("Stop E", RouteStep.place(1, door, "Home"))
        // Half a minute, or a way that no one timed, is still a walk.
        assertEquals(listOf(0, 1, 2), journey(near("out", "Home", "Stop E", 0, 40.0, seconds = 40), ride, near("in", "Newington Green", "Work", 20, 300.0)).steps)
        assertEquals(listOf(0), journey(near("all", "Home", "Next door", 0, 20.0, seconds = 20)).steps, "the walk is all there is")
    }

    /** Going for a bus earlier than the plan's, the walk to it sets off earlier too. */
    @Test fun theWalkToAnEarlierBusStartsEarlier() {
        assertEquals(at(1), RouteStep.starts(0, bus))
        val earlier = bus.copy(legs = bus.legs.map { if (it.id == "bus") it.copy(departure = at(5)) else it })
        assertEquals(at(0), RouteStep.starts(0, earlier))
        assertEquals(at(18), RouteStep.starts(2, earlier), "the walk after the ride is as it was")
    }

    /** Before you go, the walk to the first ride is worded for what's left of it, as its times are. */
    @Test fun aWalkSaysWhatsLeftOfIt() {
        val walk = walk("walk", "Home", "Stop A", 0, 3).copy(distanceMeters = 210.0)
        val whole = RouteStep.WalkLeft(180.0, 210.0)
        assertEquals(whole, RouteStep.walkLeft(walk))
        assertEquals(whole, RouteStep.walkLeft(walk, left = 180.0, to = LegMode.bus))
        assertEquals(RouteStep.WalkLeft(60.0, 70.0), RouteStep.walkLeft(walk, left = 60.0, to = LegMode.bus))
        val there = RouteStep.walkLeft(walk, left = 0.0, to = LegMode.bus)
        assertTrue(there.isThere && there.toStop && there.metres == null)
        assertTrue(RouteStep.walkLeft(walk, left = 0.0, to = LegMode.tube).let { it.isThere && !it.toStop })
        // No one takes seven minutes over 80 m.
        assertEquals(RouteStep.WalkLeft(420.0, null), RouteStep.walkLeft(walk("down", "Oxford Circus", "Oxford Circus", 0, 7).copy(distanceMeters = 80.0)))
        assertEquals(null, RouteStep.walkLeft(walk.copy(distanceMeters = 0.0)).metres)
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

    /** One that has gone, or goes before you can be there, is named; nothing is in the warning colour, and Go still looks for another way. */
    @Test fun aDepartureYouCantMakeIsNamed() {
        fun heading(plan: PlannedTrip, now: Number) = RouteHeading.of(bus, plan, trip = null, notRunning = null, at(now))
        val gone = heading(plan(departure("a", 6), now = 8, planned = "a"), now = 8)
        assertEquals(RouteHeading.Kind.Missed(at(6), hasGone = true), gone.kind)
        assertTrue(gone.hasGo && gone.needsAnother && !gone.isUrgent)
        val tooLate = heading(plan(departure("a", 6), now = 4, planned = "a"), now = 4)
        assertEquals(RouteHeading.Kind.Missed(at(6), hasGone = false), tooLate.kind)
        assertTrue(tooLate.needsAnother)
        // No departures to go by at all: when it was due to leave.
        val passed = heading(PlannedTrip.make(bus, TimeMode.LeaveNow, now = at(40)) { null }, now = 40)
        assertTrue(assertIs<RouteHeading.Kind.Leave>(passed.kind).hasPassed && passed.needsAnother)
        // With another after it there's nothing to say: the page moves on to that one.
        assertIs<RouteHeading.Kind.Leave>(heading(plan(departure("a", 6), departure("b", 16), now = 8, planned = "a"), now = 8).kind)
    }

    private val change = journey(
        walk("walk", "Home", "Stop A", 1, 6), ride("bus", "244", LegMode.bus, "Stop A", "Abbey Wood", 6, 18),
        walk("over", "Abbey Wood", "Abbey Wood Station", 18, 22), ride("train", "Elizabeth", LegMode.elizabeth, "Abbey Wood Station", "Work", 25, 35),
    )
    private fun train(id: String, at: Number, cancelled: Boolean = false) =
        departure(id, at, line = "Elizabeth", cancelled = cancelled).copy(mode = LegMode.elizabeth, arrivalThere = at(at.toDouble() + 10))
    private fun change(vararg trains: Departure, planned: String?, bus: Number = 6) = PlannedTrip.make(change, TimeMode.LeaveNow, now = at(0), comparing = true) {
        when (it.id) {
            "bus" -> DepartureBoard("Stop A", listOf(departure("a", bus)), "a")
            "train" -> DepartureBoard("Abbey Wood Station", trains.toList(), planned)
            else -> null
        }
    }

    /** A change's train that isn't running stops the route as surely as the first ride's. */
    @Test fun aCancelledChangeIsTheHeading() {
        val off = RouteHeading.of(change, change(train("t", 25, cancelled = true), planned = "t"), trip = null, notRunning = null, at(0))
        assertEquals(RouteHeading.Kind.Cancelled(at(25)), off.kind)
        assertTrue(off.needsAnother && off.isUrgent)
    }

    /** Past what a later ride's departures cover, the arrival is about then. */
    @Test fun anArrivalPastWhatIsListedIsAGuess() {
        fun heading(plan: PlannedTrip) = RouteHeading.of(change, plan, trip = null, notRunning = null, at(0))
        assertFalse(heading(change(train("t", 25), planned = "t")).isGuess)
        // A bus ten minutes later gets in after the last train listed.
        val later = heading(change(train("t", 25), planned = "t", bus = 16))
        assertIs<RouteHeading.Kind.Leave>(later.kind)
        assertTrue(later.isGuess && !later.needsAnother)
    }

    /** The changes and the walking are said where the line has room, the walking giving way first. */
    @Test fun theHeadersExtrasGiveWayWhereThereIsNoRoom() {
        assertEquals(
            listOf(listOf("38 min", "1 change", "8 min walk", "£1.85"), listOf("38 min", "1 change", "£1.85"), listOf("38 min", "£1.85")),
            headerFacts("38 min", "1 change", "8 min walk", "£1.85"),
        )
        assertEquals(listOf(listOf("12 min", "7 min walk"), listOf("12 min")), headerFacts("12 min", null, "7 min walk", null))
        assertEquals(listOf(listOf("12 min")), headerFacts("12 min", null, null, null))
        assertEquals(1 to 9, headerCounts(change))
        assertEquals(0 to 7, headerCounts(bus))
        val onFoot = journey(walk("walk", "Home", "Work", 0, 20))
        assertEquals(0 to 0, headerCounts(onFoot), "a walk all the way is its own length")
    }

    /** At large text the line breaks between facts, never inside one, and no line starts or ends with a dot. */
    @Test fun factsFillTheirLinesWithNoDotLeftHanging() {
        val facts = listOf("38 min", "1 change", "8 min walk", "£1.85")
        assertEquals(listOf("38 min ·\u00A01 change", "8 min walk ·\u00A0£1.85").map(::plain), filled(facts) { it.length <= 20 }.map(::plain))
        assertEquals(facts, filled(facts) { it.length <= 10 }, "one to a line where two don't fit")
        assertEquals(facts, filled(facts) { false }, "and one too long for its line still has it to itself")
        assertEquals(1, filled(facts) { true }.size)
        assertTrue(filled(emptyList()) { true }.isEmpty())
    }
    private fun plain(line: String) = line.replace('\u00A0', ' ')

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
        val plan = plan(departure("early", 2), departure("run", 3), departure("yours", 9), departure("next", 19), departure("off", 24, cancelled = true))
        val rows = RideDepartures.of(plan, bus.legs[1], at(0)).rows.associateBy { it.departure.id }
        assertEquals(at(23), rows.getValue("yours").arrives)
        assertTrue(rows.getValue("yours").isYours)
        assertNull(rows.getValue("yours").change)
        assertEquals(at(33) to 10, rows.getValue("next").let { it.arrives to it.change })
        assertNull(rows.getValue("next").stopOff)
        assertTrue(rows.getValue("early").isTooSoon && rows.getValue("early").isOpen && !rows.getValue("early").needsRun, "dimmed, and yours to take all the same")
        assertTrue(rows.getValue("run").needsRun && !rows.getValue("run").isTooSoon && rows.getValue("run").isOpen)
        assertEquals(at(17) to -6, rows.getValue("run").let { it.arrives to it.change })
        assertEquals(listOf("run"), rows.values.filter { it.needsRun }.map { it.departure.id })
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

    /** The one the plan had, cancelled: it isn't yours any more, nor is one that has left without you. */
    @Test fun oneThatIsOffOrGoneIsNotYoursOnTheList() {
        val off = RideDepartures.of(plan(departure("a", 9, cancelled = true), planned = "a"), bus.legs[1], at(0)).rows.single()
        assertEquals(ChoiceState.off, off.state)
        assertFalse(off.isYours || off.isOpen)
        val stopped = departure("a", 9).copy(notRunning = "No service.")
        assertEquals(ChoiceState.off, RideDepartures.of(plan(stopped, planned = "a"), bus.legs[1], at(0)).rows.single().state)
        val gone = RideDepartures.of(plan(departure("a", 6), now = 8, planned = "a"), bus.legs[1], at(8)).rows.single()
        assertTrue(gone.isGone && !gone.isYours && !gone.isOpen)
        assertNull(gone.arrives, "nothing on the route is timed by it")
    }

    /** The dot is for a live time that still matters, and the list's last line explains it only where one is on show. */
    @Test fun onlyALiveTimeToTakeHasTheDot() {
        fun live(vararg departures: Departure, now: Number = 0) = RideDepartures.of(plan(*departures, now = now), bus.legs[1], at(now)).rows.map { it.isLive }
        assertEquals(listOf(true, false), live(departure("a", 9), departure("b", 16).copy(isRealtime = false)))
        assertEquals(listOf(false, false, true), live(departure("a", 6), departure("b", 9, cancelled = true), departure("c", 16), now = 8))
    }

    /** In its last minute one can still be caught, so it isn't "Gone" and a tap takes it. */
    @Test fun whatSaysItHasGoneCantBeTaken() {
        fun row(seconds: Int) = at(6).plusSeconds(seconds.toLong()).let { now ->
            RideDepartures.of(DepartureBoard("Stop A", listOf(departure("a", 6), departure("b", 16)), "b"), bus.legs[1], reach = null, emptyMap(), arrival = null, now).rows.first()
        }
        assertEquals(ChoiceState.open, row(50).state)
        assertTrue(row(50).isOpen)
        assertEquals(ChoiceState.gone, row(70).state)
        assertFalse(row(70).isOpen)
    }

    /** Where nothing says what one does to when you get there, it says when it's at its own stop, by name, and no figure. */
    @Test fun anUnknownDifferenceIsNeverANumber() {
        val board = DepartureBoard("Stop A", listOf(departure("early", 2), departure("yours", 9), departure("known", 19), departure("unknown", 29)), "yours")
        val rows = RideDepartures.of(board, bus.legs[1], BusReach.of(at(6), now = at(0)), mapOf("known" to 10), arrival = at(23), at(0)).rows.associateBy { it.departure.id }
        assertEquals(Triple(null, null, at(41)), rows.getValue("unknown").let { Triple(it.arrives, it.change, it.named) })
        assertEquals(Triple(at(33), 10, null), rows.getValue("known").let { Triple(it.arrives, it.change, it.named) })
        assertNull(rows.getValue("early").named, "you can't be there for it")
        // With the route's own arrival not known, each says when it's at the stop and differs from yours there.
        val alone = RideDepartures.of(board, bus.legs[1], BusReach.of(at(6), now = at(0)), emptyMap(), arrival = null, at(0)).rows.associateBy { it.departure.id }
        assertEquals(Triple(at(31), 10, null), alone.getValue("known").let { Triple(it.stopOff, it.change, it.named) })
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

    /** One or two times don't stretch across the page. */
    @Test fun theControlIsNoWiderThanItsTimesNeed() {
        assertEquals(338f, pickerWidth(338f, count = 5, more = 48f))
        assertEquals(132f + 48f, pickerWidth(338f, count = 1, more = 48f))
        assertEquals(2 * 132f + 48f, pickerWidth(700f, count = 2, more = 48f))
        assertEquals(700f, pickerWidth(700f, count = 6, more = 48f))
    }

    /** As tall while its times are on the way as when they're in, whether or not each says its line. */
    @Test fun theControlKeepsItsHeight() {
        assertTrue(pickerHeight(isShared = false, fontScale = 1f) >= 48f)
        assertTrue(pickerHeight(isShared = true, fontScale = 1f) > pickerHeight(isShared = false, fontScale = 1f))
        assertEquals(pickerHeight(isShared = true, fontScale = 1f) * 1.3f, pickerHeight(isShared = true, fontScale = 1.3f), 0.01f)
        // A ride two lines serve says so before any of its departures are in.
        val both = bus.legs[1].copy(alternativeLines = listOf(Leg.AlternativeLine("380")))
        assertTrue(RouteStep(both, null, null, both.departure, both.arrival).isShared)
        assertFalse(RouteStep(bus.legs[1], null, null, bus.legs[1].departure, bus.legs[1].arrival).isShared)
    }

    private fun states(plan: PlannedTrip, now: Number = 0): Map<String, ChoiceState> {
        val ride = bus.legs[1]
        val choices = DepartureChoices.make(plan.board(ride), ride, assertNotNull(plan.reach(ride, at(now))), at(now), plan.differences[ride.id], room = 6).choices
        return choices.associate { it.departure.id to it.state(at(now)) }
    }

    /** Only one you can still take is the raised one: never one that's off, nor one that has gone. */
    @Test fun oneThatIsOffOrGoneIsNeverTheRaisedOne() {
        assertEquals(
            mapOf("early" to ChoiceState.tooSoon, "yours" to ChoiceState.yours, "next" to ChoiceState.open, "off" to ChoiceState.off),
            states(plan(departure("early", 2), departure("yours", 9), departure("next", 19), departure("off", 24, cancelled = true))),
        )
        assertEquals(mapOf("run" to ChoiceState.open, "yours" to ChoiceState.yours), states(plan(departure("run", 3), departure("yours", 9))), "there to be run for")
        assertEquals(mapOf("a" to ChoiceState.off), states(plan(departure("a", 9, cancelled = true), planned = "a")), "its own, cancelled")
        // Held on show after it left, as Go holds the one it's asking about.
        val left = DepartureChoices.make(DepartureBoard("Stop A", listOf(departure("a", 6)), "a"), bus.legs[1], BusReach.of(at(6), now = at(8)), at(8), emptyMap(), room = 4).choices.single()
        assertEquals(ChoiceState.gone, left.state(at(8)))
        assertEquals(listOf(true, true, true, false, false), listOf(ChoiceState.yours, ChoiceState.open, ChoiceState.tooSoon, ChoiceState.off, ChoiceState.gone).map { it.canBeTaken })
    }

    /** With everything gone there's nothing to choose between, and still a way to the full list. */
    @Test fun withNothingLeftThereIsNoChoice() {
        val plan = plan(departure("a", 3), departure("b", 6), now = 8, planned = "b")
        assertTrue(states(plan, now = 8).isEmpty())
        assertTrue(plan.board(bus.legs[1])!!.departures.isNotEmpty())
    }

    @Test fun whatTheLineUnderThemSoundsLike() {
        assertEquals(StatusTone.live, RideStatus.Coming(2, "British Library").tone)
        assertEquals(StatusTone.good, RideStatus.OnTime.tone)
        assertEquals(StatusTone.quiet, RideStatus.TimetableOnly.tone)
        assertEquals(StatusTone.warning, RideStatus.Late(3).tone)
        assertEquals(StatusTone.warning, RideStatus.Lost(at(9), PlannedTrip.Lost.Reason.gone, next = null).tone)
    }
}
