package polaris.engine

import polaris.engine.DepartureChoices.Caption
import polaris.engine.PlannedTripFixture.at
import polaris.engine.PlannedTripFixture.board
import polaris.engine.PlannedTripFixture.departure
import polaris.engine.PlannedTripFixture.stop
import polaris.engine.PlannedTripFixture.t0
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The buses you could still catch, whichever you picked: which are on the map, what each says, and
 * that the departures, the page's line and Go all go by the same rule. From CatchableBusesTests.swift.
 */
class CatchableBusesTest {
    private fun bus(
        id: String, line: String = "244", due: Number?, waiting: Boolean = false, extraWalk: Double = 0.0, heading: Double? = null, where: Coordinate = stop,
        isStale: Boolean = false,
    ) = LiveBusStore.DrawnBus(
        id, line.lowercase(), line, where, heading, "", dueAtBoarding = due?.let(::at), stopsAway = null, isYours = false, isSelected = false,
        waiting = waiting, isStale = isStale, extraWalk = extraWalk,
    )

    private fun catchable(buses: List<LiveBusStore.DrawnBus>, yours: String? = null, selected: String? = null, reach: BusReach? = null) =
        LiveBusStore.catchable(buses, yours, selected, reach).map { it.id }

    // Which

    /** Six minutes' walk, and the bus you didn't pick is due in three. */
    @Test fun aBusYouWouldRunForIsOnTheMapAndSaysSo() {
        val reach = BusReach.of(ready = at(6), run = PlannedTrip.run(6 * 60.0), now = t0)
        assertTrue(reach.canCatch(at(3)) && reach.needsRun(at(3)))
        assertTrue(!reach.canCatch(at(1)), "not even at a run")
        assertTrue(!reach.canCatch(at(2.4)), "a run is a run: no minute's grace on top")
        assertTrue(reach.canCatch(at(7)) && !reach.needsRun(at(7)))
        val all = listOf(bus("gone", due = 1), bus("run", due = 3), bus("yours", due = 9))
        assertEquals(listOf("run", "yours"), catchable(all, yours = "yours", reach = reach))
    }

    /** A walk of half an hour isn't a run of a quarter. */
    @Test fun nobodyRunsForLongerThanFiveMinutes() {
        assertEquals(2 * 60.0, PlannedTrip.run(4 * 60.0))
        assertEquals(5 * 60.0, PlannedTrip.run(30 * 60.0))
        assertEquals(0.0, PlannedTrip.run(-5.0))
        val reach = BusReach.of(ready = at(30), run = PlannedTrip.run(30 * 60.0), now = t0)
        assertTrue(!reach.canCatch(at(24)) && reach.canCatch(at(25)))
    }

    @Test fun atTheStopThereIsNothingToRunFor() {
        val reach = BusReach.of(ready = at(0.3), now = t0)
        assertTrue(reach.canCatch(t0) && !reach.needsRun(t0))
        // The other line's stop is two minutes along the road.
        assertTrue(!reach.canCatch(t0, extraWalk = 120.0))
        assertTrue(reach.needsRun(at(1.5), extraWalk = 120.0) && !reach.needsRun(at(3), extraWalk = 120.0))
    }

    /** Every one you could get, soonest first, with yours and one you've tapped always there. */
    @Test fun theMapShowsEveryBusYouCouldCatchYoursAndTheOneYouTapped() {
        val all = listOf(bus("a", due = 1), bus("b", due = 4, waiting = true), bus("c", due = 6), bus("d", due = 9), bus("e", due = 15), bus("past", due = null))
        assertEquals(listOf("a", "b", "c", "d", "e"), catchable(all, yours = "e"))
        assertEquals(listOf("a", "b", "c", "d", "e", "past"), catchable(all, selected = "past"))
        val reach = BusReach.of(ready = at(8), run = PlannedTrip.run(5 * 60.0), now = t0)
        assertEquals(listOf("a", "c", "d", "e"), catchable(all, yours = "a", reach = reach))
        val many = (1..12).map { bus("m$it", due = it) }
        assertEquals((1..8).map { "m$it" } + "m12", catchable(many, yours = "m12"), "not a map of buses")
    }

    /** Due before the stop you'd wait at is one thing; another line's own stop is further on. */
    @Test fun aBusFromAnotherStopNeedsTheWalkToIt() {
        val reach = BusReach.of(ready = at(4), now = t0)
        val all = listOf(bus("near", due = 4), bus("far", "380", due = 4, extraWalk = 180.0), bus("later", "380", due = 8, extraWalk = 180.0))
        assertEquals(listOf("near", "later"), catchable(all, reach = reach))
        assertEquals(0.0, extraWalk(50.0), "one stop, by two sources")
        assertTrue(extraWalk(200.0) > 120)
    }

    /** The map takes in the couple before yours, never the ones behind it. */
    @Test fun theMapFramesTheOnesBeforeYours() {
        val yours = bus("yours", due = 6)
        val buses = listOf(bus("a", due = 1), bus("b", due = 3), bus("c", due = 4), yours, bus("after", due = 8))
        val shown = LiveBusStore.RenderedState(buses)
        assertEquals(listOf("a", "b"), shown.sooner(yours, reach = null).map { it.id })
        val reach = BusReach.of(ready = at(4), run = 60.0, now = t0)
        assertEquals(listOf("b", "c"), shown.sooner(yours, reach).map { it.id })
        assertEquals(listOf("b", "c"), shown.sooner(null, reach).map { it.id })
        assertTrue(LiveBusStore.RenderedState(buses.map { it.copy(isStale = true) }).sooner(yours, reach = null).isEmpty())
    }

    /** "3 stops away" shows the stop and the ones coming to it; the next of all where none is near. */
    @Test fun theMapShowsTheStopWithTheBusesComingToIt() {
        fun east(metres: Double) = Coordinate(stop.latitude, stop.longitude + metres / (111_320 * kotlin.math.cos(Math.toRadians(stop.latitude))))
        val near = bus("near", due = 3, where = east(-600.0))
        val far = bus("far", due = 5, where = east(-4_000.0))
        val reach = BusReach.of(ready = at(2), now = t0)
        assertEquals(listOf(stop, near.coordinate), LiveBusStore.RenderedState(listOf(near, far)).around(stop, reach))
        assertEquals(listOf(stop, far.coordinate), LiveBusStore.RenderedState(listOf(far)).around(stop, reach))
        assertTrue(LiveBusStore.RenderedState(listOf(bus("gone", due = 0.5))).around(stop, reach).isEmpty(), "nothing to show")
    }

    /** On the 73, the 73s behind it are nothing to you. */
    @Test fun onTheBusOnlyYoursIsOnTheMap() {
        val all = listOf(bus("ahead", due = null), bus("yours", due = null), bus("behind", due = 3))
        assertEquals(listOf("yours"), LiveBusStore.aboard(all, yours = "yours", selected = null).map { it.id })
        assertEquals(listOf("yours", "behind"), LiveBusStore.aboard(all, yours = "yours", selected = "behind").map { it.id })
        assertEquals(3, LiveBusStore.aboard(all, yours = null, selected = null).size, "any of them may be yours")
        assertEquals(3, LiveBusStore.aboard(all, yours = "unknown", selected = null).size)
        val points = all.mapIndexed { i, bus -> bus.id to ScreenPoint(50.0 + 100 * i, 50.0) }.toMap()
        val shown = BusTag.marks(all, points, yours = null, selected = null, width = { PILL }, saysDue = false)
        assertEquals(all.associate { it.id to BusMark.Line }, shown)
    }

    // What each says. The app measures the line's name; here every pill is as wide as the 244's.

    private data class Place(val id: String, val x: Double, val y: Double, val heading: Double? = null) {
        constructor(id: String, x: Int, y: Int) : this(id, x.toDouble(), y.toDouble())

        val point get() = ScreenPoint(x, y)
    }

    private val view = ScreenRect(0.0, 0.0, 400.0, 600.0)

    private fun marks(
        places: List<Place>, yours: String? = null, selected: String? = null, view: ScreenRect? = null, covered: List<ScreenRect> = emptyList(),
        stop: ScreenPoint? = null, before: Map<String, BusMark> = emptyMap(),
    ) = BusTag.marks(
        places.mapIndexed { i, place -> bus(place.id, due = i + 2, heading = place.heading) }, places.associate { it.id to it.point }, yours, selected,
        width = { PILL }, view = view, covered = covered, keepingOff = listOfNotNull(stop), before = before,
    )

    /** Four on one street, all with room: each says when. */
    @Test fun everyBusSaysWhenItsDueWhereThereIsRoom() {
        val street = (0..3).map { Place("b$it", 40 + 80 * it, 300) }
        assertEquals(street.associate { it.id to BusMark.Due(isAbove = false) }, marks(street, yours = "b2", view = view))
    }

    /** The room a mark takes on the screen. */
    private fun room(mark: BusMark?, at: Place): List<ScreenRect> = when (mark) {
        is BusMark.Due -> listOf(BusTag.pill(PILL, at.point), BusTag.minutes(at.point, mark.isAbove, at.heading))
        is BusMark.Aside -> listOf(BusTag.aside(PILL, at.point, mark.by)) + if (mark.hasDot) listOf(BusTag.dot(at.point)) else emptyList()
        BusMark.Line -> listOf(BusTag.pill(PILL, at.point))
        BusMark.Dot, null -> emptyList()
    }

    /** None of them on another's words, or cut off by the edge of the map. */
    private fun isClear(marks: Map<String, BusMark>, places: List<Place>, view: ScreenRect): Boolean {
        val rooms = places.map { room(marks[it.id], it) }
        return rooms.withIndex().all { (index, mine) -> mine.all { rect -> view.holds(rect) && rooms.drop(index + 1).flatten().none(rect::meets) } }
    }

    /**
     * The whole route in view on the closed Duo: the bus you'd run for, the 476 and yours within
     * twenty points of each other, by the stop and you. All three say when.
     */
    @Test fun withTheWholeRouteInViewTheOthersStillSayWhen() {
        val places = listOf(Place("run", 118, 140), Place("476", 110, 143), Place("yours", 100, 145), Place("next", 97, 147), Place("last", 94, 149), Place("sixth", 90, 150))
        val map = ScreenRect(0.0, 0.0, 382.0, 280.0)
        val shown = marks(places, yours = "yours", view = map, covered = listOf(ScreenRect(330.0, 12.0, 374.0, 102.0)), stop = ScreenPoint(140.0, 131.0))
        assertIs<BusMark.Due>(shown["yours"])
        assertTrue(shown["run"] is BusMark.Aside && shown["476"] is BusMark.Aside, "$shown")
        assertTrue(shown.values.count { it is BusMark.Aside } <= BusTag.MOST_ASIDE)
        assertTrue(isClear(shown, places, map), "$shown")
    }

    /** Nose to tail there's no room on the road for the second's minutes: they go beside it. */
    @Test fun noTwoRunIntoEachOther() {
        val places = listOf(Place("a", 200, 300), Place("b", 205, 315), Place("c", 230, 296), Place("d", 200, 354))
        val shown = marks(places, view = view)
        assertTrue(shown["a"] is BusMark.Due && shown["b"] is BusMark.Aside && shown["c"] is BusMark.Aside, "$shown")
        assertTrue(isClear(shown, places, view), "$shown")
        // As the buses creep on, a tag keeps its side of the road.
        val moved = places.map { it.copy(x = it.x + 3, y = it.y - 1) }
        val after = marks(moved, view = view, before = shown)
        assertEquals(assertIs<BusMark.Aside>(shown["b"]).by, assertIs<BusMark.Aside>(after["b"]).by)
        assertTrue(isClear(after, moved, view))
    }

    /** Yours is never the one that gives way, however late it is, and nothing touches it. */
    @Test fun nothingCoversYours() {
        val places = listOf(Place("soon", 210, 300), Place("beside", 232, 292), Place("yours", 200, 300))
        val shown = marks(places, yours = "yours", view = view)
        assertEquals<BusMark?>(BusMark.Due(isAbove = false), shown["yours"])
        assertTrue(isClear(shown, places, view), "$shown")
        // From under yours, its line starts at the edge of it.
        val soon = assertIs<BusMark.Aside>(shown["soon"])
        assertTrue(!soon.hasDot && !BusTag.pill(PILL, ScreenPoint(200.0, 300.0)).holds(ScreenPoint(210 + soon.from.x, 300 + soon.from.y)))
        assertEquals<BusMark?>(BusMark.Due(isAbove = false), marks(listOf(Place("a", 200, 300), Place("tapped", 300, 300)), selected = "tapped")["tapped"])
    }

    /** One with no minutes to say, behind yours: a dot beside its pill, and nothing at all on its minutes. */
    @Test fun aDotNeverCoversWhenYoursIsDue() {
        fun behind(x: Double, y: Double) = BusTag.marks(
            listOf(bus("yours", due = 3), bus("behind", due = null)), mapOf("yours" to ScreenPoint(200.0, 300.0), "behind" to ScreenPoint(x, y)),
            yours = "yours", selected = null, width = { PILL }, view = view,
        )["behind"]
        assertNull(behind(200.0, 320.0))
        assertNull(behind(210.0, 304.0))
        assertEquals<BusMark?>(BusMark.Dot, behind(236.0, 318.0))
        assertEquals<BusMark?>(BusMark.Line, behind(300.0, 300.0))
    }

    /** Coming down to the stop from the north, its minutes go over it: the stop and you are under it. */
    @Test fun minutesKeepOffTheStop() {
        fun yours(stop: ScreenPoint) = marks(listOf(Place("yours", 200, 300)), yours = "yours", stop = stop)["yours"]
        assertEquals<BusMark?>(BusMark.Due(isAbove = true), yours(ScreenPoint(200.0, 320.0)))
        assertEquals(mapOf<String, BusMark>("other" to BusMark.Due(isAbove = true)), marks(listOf(Place("other", 200, 300)), stop = ScreenPoint(205.0, 322.0)))
        assertEquals<BusMark?>(BusMark.Due(isAbove = false), yours(ScreenPoint(200.0, 400.0)))
        // One beside the stop or just past it keeps them under.
        assertEquals<BusMark?>(BusMark.Due(isAbove = false), yours(ScreenPoint(280.0, 320.0)))
        assertEquals<BusMark?>(BusMark.Due(isAbove = false), yours(ScreenPoint(200.0, 280.0)))
    }

    /** Half a number at the edge of the screen is worse than none. */
    @Test fun noneIsCutOffAtTheEdgeOrUnderTheMapsButtons() {
        for (place in listOf(Place("a", 390, 300), Place("a", 6, 300), Place("a", 200, 590), Place("a", 200, 12), Place("a", 398, 4))) {
            val shown = marks(listOf(place), view = view)["a"]
            assertTrue(shown is BusMark.Due || shown is BusMark.Aside, "$place: $shown")
            assertTrue(room(shown, place).all(view.grownBy(7.0)::holds), "$place: $shown")
        }
        // The pill is about the bus here, not over it, so it needs a little more room than on iOS.
        assertEquals<BusMark?>(BusMark.Due(isAbove = true), marks(listOf(Place("a", 200, 584)), view = view)["a"], "over it, where under it is past the edge")
        assertEquals<BusMark?>(BusMark.Due(isAbove = false), marks(listOf(Place("a", 600, 300)), view = view)["a"], "off the map altogether")
        val buttons = ScreenRect(340.0, 60.0, 390.0, 160.0)
        val under = Place("a", 350, 100)
        val beside = marks(listOf(under), view = view, covered = listOf(buttons))["a"]
        assertTrue(beside is BusMark.Aside && !room(beside, under).first().meets(buttons), "$beside")
        assertIs<BusMark.Due>(marks(listOf(Place("yours", 390, 300)), yours = "yours", view = view)["yours"], "yours says all the same")
    }

    @Test fun beforeTheMapIsDrawnOnlyYoursIsPlaced() {
        val shown = BusTag.marks(listOf(bus("a", due = 2), bus("yours", due = 5)), emptyMap(), yours = "yours", selected = null, width = { PILL })
        assertEquals(mapOf<String, BusMark>("yours" to BusMark.Due(isAbove = false)), shown)
    }

    /** Three hundred streets at random, arrows and all: no words on other words, none past the edge, and no tag's line over any. */
    @Test fun howeverTheyStandNoneIsOverAnothersWords() {
        val random = Random(73)
        repeat(300) { round ->
            val places = (0..7).map { Place("b$it", random.nextDouble(20.0, 380.0), random.nextDouble(200.0, 400.0), random.nextDouble(0.0, 360.0)) }
            val shown = marks(places, yours = "b5", view = view, stop = ScreenPoint(200.0, 300.0))
            val yours = places.first { it.id == "b5" }
            assertIs<BusMark.Due>(shown["b5"])
            val others = places - yours
            assertTrue(isClear(shown - "b5", others, view), "round $round: $shown")
            assertTrue(others.flatMap { room(shown[it.id], it) }.none { rect -> room(shown["b5"], yours).any(rect::meets) }, "round $round: over yours")
            for (place in others) {
                val tag = shown[place.id] as? BusMark.Aside ?: continue
                // Words, not the dots a line may pass: every pill, minutes and tag placed before it.
                val words = places.filter { it.id != place.id && shown[it.id] !is BusMark.Aside }.takeWhile { it.id == "b5" || it.id < place.id }.flatMap { room(shown[it.id], it) }
                for (step in 0..100) {
                    val along = ScreenPoint(place.x + tag.from.x + (tag.by.x - tag.from.x) * step / 100, place.y + tag.from.y + (tag.by.y - tag.from.y) * step / 100)
                    assertTrue(words.none { it.grownBy(-4.0).holds(along) }, "round $round: ${place.id}'s line crosses words, $shown")
                }
            }
        }
    }

    // The page and Go say the same

    /** The three-minute bus on the page: the strip has it, says what it would save and that it's a run. */
    @Test fun theDeparturesOfferTheOneYoudRunFor() {
        val journey = PlannedTripFixture.bus(leaves = 6.0, walk = 6.0)
        val ride = journey.legs[1]
        val departures = listOf(departure("gone", at = 1), departure("run", at = 3), departure("yours", at = 9), departure("next", at = 15))
        val plan = PlannedTrip.make(journey, TimeMode.LeaveNow, now = t0, comparing = true) { if (it.id == ride.id) board(departures) else null }
        assertEquals("yours", plan.service(ride)?.id, "nobody is sent running by themselves")
        val saved = assertNotNull(plan.runs[ride.id])
        assertEquals(3 * 60.0, saved, 1.0, "half of the six minutes")
        val ready = assertNotNull(plan.ready[ride.id])
        val shown = DepartureChoices.make(plan.board(ride), ride, ready, t0, plan.differences[ride.id].orEmpty(), room = 4, run = saved).choices
        val run = shown.single { it.departure.id == "run" }
        assertTrue(run.needsRun && !run.isTooSoon)
        assertEquals<Caption>(Caption.Change(-6), run.caption)
        assertEquals(listOf("run"), shown.filter { it.needsRun }.map { it.departure.id })
        assertTrue(shown.firstOrNull { it.departure.id == "gone" }?.isTooSoon ?: true)
        // The map goes by the same.
        val reach = BusReach.of(ready, saved, t0)
        for (departure in departures) {
            assertEquals(!departure.isTooSoon(ride, ready, saved), reach.canCatch(departure.expected), departure.id)
            assertEquals(departure.needsRun(ride, ready, t0), reach.needsRun(departure.expected), departure.id)
        }
        // Taken, it's yours, and the page says what it asks of you.
        val taken = PlannedTrip.make(journey, TimeMode.LeaveNow, mapOf(ride.id to DeparturePick(departures[1], byYou = true)), t0) {
            if (it.id == ride.id) board(departures) else null
        }
        assertTrue(taken.service(ride)?.id == "run" && taken.lost.isEmpty())
        assertEquals(plan.journey.arrival.plusSeconds(-6 * 60), taken.journey.arrival)
    }

    @Test fun theLineUnderTheDeparturesSaysHurryRunOrNothing() {
        fun status(due: Number, ready: Number) = RideStatus.make(departure("tfl-a", at = due), null, null, RideTimes.State.live, at(ready), t0)
        assertEquals(RideStatus.Tight(RideStatus.Short.hurry), status(5.5, ready = 6))
        assertEquals(RideStatus.Tight(RideStatus.Short.run), status(3, ready = 6))
        assertNull(status(7, ready = 6))
        assertNull(status(0.1, ready = 0.4), "at the stop as it comes in")
    }

    private companion object {
        const val PILL = 54.0
    }
}
