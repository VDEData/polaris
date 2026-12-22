package polaris.engine

import polaris.engine.MultiBusFixture.after
import polaris.engine.MultiBusFixture.also380
import polaris.engine.MultiBusFixture.busLeg
import polaris.engine.MultiBusFixture.prediction
import polaris.engine.MultiBusFixture.route
import polaris.engine.MultiBusFixture.stopA
import polaris.engine.MultiBusFixture.stopB
import polaris.engine.MultiBusFixture.t0
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/** What a ride's live buses say at a given moment, from what TfL last answered. */
class BusSnapshotTest {
    private val ride = busLeg("244").withAlternatives(listOf(also380))
    private val watch = assertNotNull(BusWatch.fromLeg(ride))

    /** The 244 and the 380 found on their routes: on at stop 1, off at stop 3. */
    private fun snapshot(
        vararg predictions: TfLBuses.Prediction, endIndex: Int? = 3, passed: List<TfLBuses.Prediction> = emptyList(),
    ) = BusSnapshot(
        watch,
        watch.allLines.map { BusSnapshot.Line(it, route(it.lineID), stopIndex = 1, endIndex = endIndex) },
        predictions.toList(), updatedAt = t0, passed = passed,
    )

    @Test fun busesOnEveryLineComeSoonestFirst() {
        val both = snapshot(
            prediction("BUS244", "244", 0, 120), prediction("BUS244", "244", 1, 360), prediction("BUS244", "244", 3, 1080),
            prediction("BUS380", "380", 1, 180, "Belmarsh"), prediction("BUS380", "380", 3, 900, "Belmarsh"),
        )
        val coming = both.approaching(t0)
        assertEquals(listOf("380", "244"), coming.map { it.lineName })
        assertEquals(listOf(1, 2), coming.map { it.stopsAway }, "1 is your stop next")
        assertEquals(listOf("Woolwich Stop A", "Prev Stop"), coming.map { it.nextStopName })
        assertEquals(listOf(after(900), after(1080)), coming.map { it.arrival })
        assertEquals("K", coming.first().stop.letter)
    }

    @Test fun twoMinutesIsAsLongAsAnAnswerIsGoodFor() {
        val some = snapshot(prediction("BUS244", "244", 1, 360))
        assertTrue(some.isFresh(after(120)))
        assertFalse(some.isFresh(after(121)))
    }

    @Test fun aLateBusIsDueNowUntilANewerAnswerLeavesItOut() {
        val late = snapshot(prediction("BUS244", "244", 1, 20), prediction("BUS244", "244", 3, 700))
        assertEquals(1, late.approaching(after(19)).single().stopsAway)
        val now = late.approaching(after(21)).single()
        assertEquals(0, now.stopsAway)
        assertEquals(after(20), now.due)
        assertEquals("Woolwich Stop A", now.nextStopName)
        assertEquals("BUS244", late.approaching(after(80)).single().vehicleID)
        assertEquals(emptyList(), late.approaching(after(81)), "a minute is long enough to wait for one")
        // Only yours is held at the stop: the map still places the bus by its times.
        assertTrue(late.buses(late.lines.first(), after(60)).single().nextStop > 1)

        val left = late.copy(predictions = listOf(prediction("BUS244", "244", 3, 700)), updatedAt = after(30))
        assertEquals(emptyList(), left.approaching(after(31)), "TfL's newer answer has it past your stop")
        val moved = late.copy(predictions = listOf(prediction("BUS244", "244", 1, 95)), updatedAt = after(30))
        assertEquals(after(95), moved.approaching(after(31)).single().due)
    }

    @Test fun aBusAlreadyDueWhenTfLAnsweredHasGone() {
        val gone = snapshot(prediction("BUS244", "244", 1, -5), prediction("BUS244", "244", 3, 700))
        assertEquals(emptyList(), gone.approaching(after(1)))
    }

    @Test fun aBusThatTurnsBackBeforeYourStopIsLeftOut() {
        val short = arrayOf(prediction("SHORT", "244", 1, 120), prediction("SHORT", "244", 2, 400))
        assertEquals(emptyList(), snapshot(*short).approaching(t0))
        assertEquals("SHORT", snapshot(*short, endIndex = null).approaching(t0).single().vehicleID, "no telling where you get off")
        val far = snapshot(prediction("FAR", "244", 1, 900), prediction("FAR", "244", 2, 1300))
        assertEquals("FAR", far.approaching(t0).single().vehicleID, "TfL only looks half an hour ahead")
        val onlyYours = snapshot(prediction("ONE", "244", 1, 300))
        assertEquals("ONE", onlyYours.approaching(t0).single().vehicleID)
    }

    /** Every outbound 25 has "City Thameslink" on the front and goes on past it. */
    @Test fun whereABusSaysItIsGoingNeverHidesIt() {
        val route25 = TfLBuses.parseRoutes(Fixtures.bytes("tfl-bus-25-outbound.json")).single()
        val times = TfLBuses.parseArrivals(Fixtures.bytes("tfl-bus-25-arrivals.json"))
        val answered = java.time.Instant.parse("2026-11-10T13:26:03Z")
        val line = BusWatch.WatchedLine("25", "25")
        for (stop in route25.stops.indices) for (end in stop + 1..route25.stops.lastIndex) {
            val snap = BusSnapshot(BusWatch("25", "25"), listOf(BusSnapshot.Line(line, route25, stop, end)), times, answered)
            val listed = route25.own(times).filter { it.stopID == route25.stops[stop].id && it.expected > answered }.map { it.vehicleID }
            assertEquals(listed.toSet(), snap.approaching(answered).map { it.vehicleID }.toSet(), "from stop $stop to $end")
        }
    }

    @Test fun theBusesAreDeparturesWithTheirOwnTimeWhereYouGetOff() {
        val some = snapshot(
            prediction("BUS380", "380", 1, 180, "Belmarsh"), prediction("BUS380", "380", 3, 900, "Belmarsh"),
            prediction("LATER380", "380", 1, 1200, "Belmarsh"),
            prediction("BUS244", "244", 1, 360),
        )
        val board = some.departures(ride, t0)
        assertEquals(listOf("tfl-BUS380", "tfl-BUS244", "tfl-LATER380"), board.map { it.id })
        assertEquals(listOf("380", "244", "380"), board.map { it.line })
        assertTrue(board.all { it.isRealtime && !it.isCancelled && it.scheduled == it.expected && it.platform == "K" })
        assertEquals(after(180), board.first().expected)
        assertEquals(after(900), board.first().arrivalThere)
        assertEquals(after(360).plusSeconds(ride.duration), board[1].arrivalThere, "no 244 has a time there: as long as the plan takes")
        assertEquals(after(1200 + 720), board[2].arrivalThere, "as long as the other 380 takes")
        assertEquals("Belmarsh", board.first().headsign)
        assertEquals("Woolwich Stop A", board.first().stopName)
    }

    @Test fun aBusMovesOnFromTheStopItLastLeft() {
        val before = listOf(prediction("BUS244", "244", 0, 10), prediction("BUS244", "244", 1, 50), prediction("BUS244", "244", 3, 300))
        val fresh = before.drop(1)
        assertEquals(listOf(before.first()), TfLBuses.passed(before, fresh, after(30)))
        val kept = snapshot(*fresh.toTypedArray(), passed = before.take(1)).copy(updatedAt = after(30))
        val line = kept.lines.first()
        // 10 s to 50 s from stop 0 to stop 1, so halfway along that stretch of road at 30 s.
        val along = assertNotNull(line.route.distanceAlong(0, 1, 0.5))
        assertEquals(along, assertNotNull(kept.buses(line, after(30)).single().alongPath), 1.0)
        assertEquals("Abbey Wood", kept.buses(line, after(30)).single().destination)
    }

    @Test fun aStopLeftEarlyCountsAsLeftWhenTheAnswerCame() {
        val before = listOf(prediction("BUS244", "244", 0, 10), prediction("BUS244", "244", 1, 45), prediction("BUS244", "244", 2, 200))
        assertEquals(
            listOf(before[0], before[1].copy(expected = after(30))),
            TfLBuses.passed(before, listOf(prediction("BUS244", "244", 2, 170)), after(30)),
        )
        assertEquals(listOf(before[0]), TfLBuses.passed(before, emptyList(), after(30)), "a bus TfL no longer lists isn't guessed about")
        assertEquals(emptyList(), TfLBuses.passed(before.take(1), emptyList(), after(311)))
    }

    @Test fun aReorderedDepartureBoardIsTheSameWatch() {
        val also178 = Leg.AlternativeLine("178", start = stopA, end = stopB)
        val one = assertNotNull(BusWatch.fromLeg(busLeg("244"), extraLines = listOf(also380, also178)))
        val other = assertNotNull(BusWatch.fromLeg(busLeg("244").copy(id = "other"), extraLines = listOf(also178, also380)))
        assertEquals(one, other)
        assertEquals(listOf("178", "380"), one.alternatives.map { it.lineName })
        assertEquals(listOf("244", "178", "380"), one.allLines.map { it.lineID })
        val alone = assertNotNull(BusWatch.fromLeg(busLeg("244")))
        assertTrue(alone.samePrimary(one) && !alone.isMultiLine && one.isMultiLine)
        assertFalse(alone.samePrimary(assertNotNull(BusWatch.fromLeg(busLeg("380")))))
    }

    @Test fun everyLineOnACardCanBeFollowed() {
        val journeys = listOf("244", "380", "178", "96", "422", "161").mapIndexed { index, line ->
            MultiBusFixture.busJourney(line, departOffsetMin = 6 + index * 0.5)
        }
        val ranked = JourneyRanker.rank(journeys, arriveBy = false)
        for (card in ranked.top + ranked.more) {
            val leg = card.journey.transitLegs.single()
            assertEquals(leg.allLines.toSet(), assertNotNull(BusWatch.fromLeg(leg)).allLines.map { it.lineName }.toSet())
        }
    }

    @Test fun severalLinesAreAskedForTogether() {
        val url = TfLBuses.arrivalsRequest(listOf("244", "380", "244", "N1"), appKey = null).url
        assertEquals("https://api.tfl.gov.uk/Line/244,380,n1/Arrivals", url)
    }

    @Test fun theRideFollowsTheRoadFromStopToStop() {
        val route = route("244")
        val ride = route.legPath(1, 3)
        assertEquals(stopB.longitude, ride.last().longitude, 1e-6)
        assertTrue(ride.any { it.latitude > 51.4912 }, "the bend in the road is on it")
        assertEquals(route.legPath(1, null), ride)
        assertEquals(emptyList(), route.legPath(3, null))
        val whole = route.ridePath(1, 3, stopsBack = 8)
        assertEquals(route.stops.first().coordinate.longitude, whole.first().longitude, 1e-6)
        assertEquals(stopB.longitude, whole.last().longitude, 1e-6)
    }
}
