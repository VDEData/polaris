package polaris.engine

import polaris.engine.DepartureChoices.Caption
import polaris.engine.PlannedTrip.Lost.Reason
import polaris.engine.PlannedTripFixture.at
import polaris.engine.PlannedTripFixture.board
import polaris.engine.PlannedTripFixture.bus
import polaris.engine.PlannedTripFixture.departure
import polaris.engine.PlannedTripFixture.stop
import polaris.engine.PlannedTripFixture.t0
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The departures a ride offers, what each says, and the line under them. From TripPlannerTests.swift. */
class DepartureChoicesTest {
    private val ride = bus().legs[1]

    private fun choices(departures: List<Departure>, planned: String?, ready: Number, now: Number = 0, room: Int = 4) =
        DepartureChoices.make(board(departures, planned), ride, BusReach.of(at(ready), now = at(now)), at(now), room = room)

    private fun every(vararg minutes: Int) = minutes.map { departure("d$it", at = it) }
    private val DepartureChoices.ids get() = choices.map { it.departure.id }

    @Test fun theControlStartsOneBeforeTheFirstYouCanMake() {
        val shown = choices(every(2, 4, 9, 15, 22, 30), "d9", ready = 6)
        assertEquals(listOf("d4", "d9", "d15", "d22"), shown.ids)
        assertEquals(listOf(Caption.TooSoon, Caption.In(9), Caption.Change(6), Caption.Change(13)), shown.choices.map { it.caption })
        assertEquals(listOf(false, true, false, false), shown.choices.map { it.isYours })
        assertEquals(2, shown.more)
    }

    @Test fun itDoesntMoveUnderYourFinger() {
        val all = every(4, 9, 15, 22, 30)
        val after = choices(all, "d15", ready = 6)
        assertEquals(choices(all, "d9", ready = 6).ids, after.ids)
        assertEquals(listOf(Caption.TooSoon, Caption.Change(-6), Caption.In(15), Caption.Change(7)), after.choices.map { it.caption })
        // One off the end is brought in, with the one after it.
        assertEquals(listOf("d15", "d22", "d30"), choices(all, "d30", ready = 6, room = 3).ids)
        assertEquals(listOf("d15", "d22", "d30"), choices(all, "d22", ready = 6, room = 3).ids)
    }

    @Test fun oneThatHasGoneOrIsCancelledIsNoChoice() {
        val shown = choices(listOf(departure("gone", at = -3), departure("off", at = 7, cancelled = true), departure("next", at = 12)), "next", ready = 6)
        assertEquals(listOf("off", "next"), shown.ids)
        assertTrue(shown.choices[0].isOff)
        assertEquals(Caption.Cancelled, shown.choices[0].caption)
        assertEquals(DepartureChoices(), DepartureChoices.make(null, ride, BusReach.of(t0, now = t0), t0, room = 4))
    }

    @Test fun anotherLineIsNamed() {
        val shown = choices(listOf(departure("a", at = 9), departure("b", "380", 12)), "a", ready = 6)
        assertEquals(listOf(null, "380"), shown.choices.map { it.line })
        assertEquals(listOf(null, "380"), shown.choices.map { it.lineSaid(ride) })
        assertEquals(listOf("244", "380"), shown.choices.map { it.lineSaid(ride, isShared = true) }, "each says whose it is")
    }

    /** Past what the later rides' boards cover: when it leaves, never a comparison of another kind. */
    @Test fun oneThatCantBeComparedOverTheWholeRouteSaysOnlyWhenItLeaves() {
        val board = DepartureBoard("Stop", every(6, 9, 12), plannedId = "d6")
        val shown = DepartureChoices.make(board, ride, BusReach.of(at(5), now = at(0)), at(0), mapOf("d9" to 10), room = 4).choices
        assertEquals(listOf(Caption.In(6), Caption.Change(10), Caption.In(12)), shown.map { it.caption })
    }

    @Test fun yoursCountsDownThenSaysOnlyThatItsYours() {
        assertEquals(Caption.In(0), choices(every(9), "d9", ready = 6, now = 8.5).choices[0].caption)
        assertEquals(Caption.In(0), choices(every(9), "d9", ready = 6, now = 9.5).choices[0].caption)
        assertEquals(Caption.In(59), choices(every(60), "d60", ready = 6, now = 0.5).choices[0].caption)
        assertEquals(Caption.Yours, choices(every(60), "d60", ready = 6).choices[0].caption)
    }

    // The full list

    @Test fun theFullListKeepsTheLastCoupleThatHaveGone() {
        val all = listOf(-20, -12, -5, 3, 9).map { departure("d$it", at = it) }
        assertEquals(listOf("d-12", "d-5", "d3", "d9"), DepartureList.of(board(all), t0).departures.map { it.id })
        assertTrue(DepartureList.of(null, t0).departures.isEmpty())
    }

    @Test fun whatEveryDepartureSharesIsSaidOnce() {
        val (first, other) = departure("a", "73", 3) to departure("b", "476", 6)
        val both = DepartureList(listOf(first, other)).shared
        assertEquals(listOf("73", "476") to first.headsign, both.lines to both.headsign)
        assertTrue(!both.isOneLine && both.isOnePlatform)
        assertNull(DepartureList(listOf(first, other.copy(headsign = "Tottenham Hale"))).shared.headsign)
        assertNull(DepartureList(listOf(first, other.copy(arrivalThere = null))).shared.headsign)
    }

    // The line under the control

    private fun status(
        service: Departure?, bus: BusSnapshot.Approach? = null, lost: PlannedTrip.Lost? = null, state: RideTimes.State? = RideTimes.State.live,
        ready: Number = 6, shown: Boolean = false,
    ) = RideStatus.make(service, bus, lost, state, at(ready), t0, shown)

    @Test fun theLineSaysWhereYourBusIsOrWhyItIsnt() {
        val service = departure("tfl-A", at = 9)
        assertNull(status(service), "nothing to add to the control")
        assertEquals(RideStatus.Tight(RideStatus.Short.hurry), status(service, ready = 10))
        assertEquals(RideStatus.Tight(RideStatus.Short.run), status(service, ready = 10.5))
        val timetable = service.copy(id = "t", isRealtime = false)
        assertEquals(RideStatus.Looking, status(timetable, state = RideTimes.State.loading))
        assertEquals(RideStatus.Unavailable, status(timetable, state = RideTimes.State.unavailable))
        assertEquals(RideStatus.TimetableOnly, status(timetable, state = RideTimes.State.noBuses))
        assertEquals(RideStatus.TimetableOnly, status(timetable, state = RideTimes.State.live), "TfL is following others, not this one")
        // Further off than TfL looks, there's no bus to expect yet.
        assertNull(status(departure("t", at = 29).copy(isRealtime = false), state = RideTimes.State.noBuses))
        // Outside London there's nothing live to miss, so nothing is said.
        assertNull(status(timetable, state = RideTimes.State.notTfL))
        val stop = TfLBuses.Route.Stop("s1", "Stop A", null, stop)
        val approach = BusSnapshot.Approach("A", "244", "244", "Abbey Wood", at(9), 2, "Euston Station", stop, null)
        assertEquals(RideStatus.Coming(2, "Euston Station"), status(service, approach))
        assertEquals(RideStatus.Coming(2, "Euston Station", RideStatus.Short.hurry), status(service, approach, ready = 10))
        assertEquals(RideStatus.Coming(2, "Euston Station", RideStatus.Short.run), status(service, approach, ready = 12))
    }

    @Test fun theLineSaysWhatBecameOfTheOneYouTapped() {
        val service = departure("tfl-A", at = 9)
        fun lost(minutes: Int, reason: Reason) = PlannedTrip.Lost(DeparturePick(departure("tfl-Z", at = minutes), byYou = true), reason)
        assertEquals(RideStatus.Lost(at(-2), Reason.gone, next = at(9)), status(service, lost = lost(-2, Reason.gone)))
        assertEquals(RideStatus.Lost(at(5), Reason.tooFar, next = at(9)), status(service, lost = lost(5, Reason.tooFar)))
        assertEquals(RideStatus.Lost(at(-1), Reason.gone, next = at(9)), status(service, lost = lost(-1, Reason.tooFar)), "past its time it has gone, whatever let go of it")
        assertEquals(RideStatus.Lost(at(5), Reason.notComing, next = null), status(null, lost = lost(5, Reason.notComing)))
        assertEquals(RideStatus.Lost(at(-1), Reason.cancelled, next = null), status(null, lost = lost(-1, Reason.cancelled)))
        val train = departure("t", at = 9, mode = LegMode.rail)
        assertEquals(RideStatus.OnTime, status(train, state = null))
        assertEquals(RideStatus.Late(4), status(train.copy(scheduled = at(5)), state = null))
        assertEquals(RideStatus.Cancelled(at(9)), status(train.copy(isCancelled = true), state = null))
        val struck = train.copy(isCancelled = true, notRunning = "No service", reportedClosed = at(-1))
        assertEquals(RideStatus.NotRunning(at(9), "No service"), status(struck, state = null))
        assertNull(status(struck, state = null, shown = true), "the top of the page has said it")
        assertEquals(RideStatus.MayNotRun(at(9), at(-30)), status(train.copy(reportedClosed = at(-30)), state = null))
    }

    @Test fun theSameLetterIsTheSameStopHoweverFarApartTheSourcesPutIt() {
        val near = departure("tfl-A", at = 9).copy(stopCoordinate = Coordinate(stop.latitude + 0.0005, stop.longitude)) // 56 m
        assertNull(near.otherStop(ride), "no letters: near enough to be one stop")
        assertNull(near.copy(platform = "Stop E").otherStop(ride.copy(platform = "E")))
        assertEquals(55, near.copy(platform = "F").otherStop(ride.copy(platform = "E"))?.toInt())
    }
}
