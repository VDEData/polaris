package polaris.engine

import polaris.engine.MultiBusFixture.after
import polaris.engine.MultiBusFixture.busJourney
import polaris.engine.MultiBusFixture.busLeg
import polaris.engine.MultiBusFixture.dest
import polaris.engine.MultiBusFixture.stopA
import polaris.engine.MultiBusFixture.stopANearby
import polaris.engine.MultiBusFixture.stopB
import polaris.engine.MultiBusFixture.t0
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/** A ride knows the other buses that would do, wherever they were heard of. From MultiBusTests.swift. */
class OtherBusesTest {
    private val planner = """
        {"journeys":[{"startDateTime":"2026-12-16T08:00:00","arrivalDateTime":"2026-12-16T08:15:00","legs":[
          {"departureTime":"2026-12-16T08:00:00","arrivalTime":"2026-12-16T08:15:00",
           "departurePoint":{"commonName":"Stop A","platformName":"K"},
           "arrivalPoint":{"commonName":"Stop B"},
           "mode":{"id":"MODE"},
           "path":{"lineString":"[[51.491,0.065],[51.491,0.085]]"},
           "routeOptions":[
             {"name":"244","directions":["Abbey Wood"],"lineIdentifier":{"id":"244","name":"244"}},
             {"name":"380","directions":["Belmarsh"],"lineIdentifier":{"id":"380","name":"380"}},
             {"name":"178","directions":["Woolwich"],"lineIdentifier":{"id":"178","name":"178"}},
             {"name":"380"},{"name":""},{"name":"96"},{"name":"422"},{"name":"161"}
           ]}
        ]}]}
    """

    @Test fun tflsOtherRouteOptionsAreKeptOnTheRide() {
        val ride = TfLProvider.parse(planner.replace("MODE", "bus").toByteArray(), "Fastest").single().legs.single()
        assertEquals(listOf("244", "380", "178", "96", "422"), ride.allLines, "each once, four at most beside the first")
        val other = ride.alternativeLines.first()
        assertEquals("Belmarsh", other.headsign)
        assertEquals("Stop A", other.fromName)
        assertEquals(stopA, other.start)
        assertEquals(stopB, other.end)
        assertEquals(LineColors.color("380", LegMode.bus), other.lineColor)
        assertEquals(listOf("244"), TfLProvider.parse(planner.replace("MODE", "tube").toByteArray(), "Fastest").single().legs.single().allLines)
    }

    @Test fun mergingACopyThatDoesNotKnowThemKeepsThem() {
        val tfl = TfLProvider.parse(planner.replace("MODE", "bus").toByteArray(), "Fastest").single()
        val google = tfl.copy(id = "google", sources = listOf(SourceTag(ProviderID.google, "Fastest")), legs = tfl.legs.map { it.copy(alternativeLines = emptyList()) })
        assertEquals(tfl.legs[0].allLines, JourneyMerger.merge(listOf(google, tfl)).single().legs[0].allLines)

        // The leading copy knows one, the copy folded into it another: both stay.
        val knows380 = busJourney("244").let { j -> j.copy(legs = j.legs.map { if (it.mode == LegMode.bus) it.withAlternatives(listOf(Leg.AlternativeLine("380"))) else it }) }
        val knows178 = busJourney("244").let { j ->
            j.copy(sources = listOf(SourceTag(ProviderID.google, "Fastest")), legs = j.legs.map { if (it.mode == LegMode.bus) it.withAlternatives(listOf(Leg.AlternativeLine("178"))) else it })
        }
        assertEquals(listOf("244", "380", "178"), JourneyMerger.merge(listOf(knows178, knows380)).single().transitLegs[0].allLines)
    }

    @Test fun theStopsBoardAddsTheOthersThatGoYourWay() {
        fun departure(id: String, line: String, seconds: Long, cancelled: Boolean = false, mode: LegMode = LegMode.bus) = Departure(
            id, line, mode, null, "Belmarsh", "Stop A", stopA, after(seconds), after(seconds),
            isRealtime = true, isCancelled = cancelled, arrivalThere = after(seconds + 720),
        )
        val board = DepartureBoard("Stop A", listOf(
            departure("d1", "380", 180), departure("d2", "244", 360), departure("d3", "999", 420, cancelled = true),
            departure("d4", "Jubilee", 430, mode = LegMode.tube), departure("d5", "380", 900),
        ), plannedId = "d2")
        val others = board.alternativeBusLines(busLeg())
        assertEquals(listOf("380"), others.map { it.line })
        assertEquals(stopA, others[0].start)
        assertEquals(stopB, others[0].end)
        assertEquals(emptyList(), board.alternativeBusLines(busLeg().copy(mode = LegMode.tube)))
    }

    @Test fun aSavedRouteKeepsThemAndAnOldFileStillLoads() {
        val other = Leg.AlternativeLine("380", RGB.hex("#E1251B"), "Belmarsh", "Stop B", stopANearby, stopB)
        val journey = busJourney("244").let { j -> j.copy(legs = j.legs.map { if (it.mode == LegMode.bus) it.withAlternatives(listOf(other, Leg.AlternativeLine("178"))) else it }) }
        val place = Place("p", "Home", null, dest)
        val text = Snapshot.encode(Snapshot.Search(JourneyQuery(place, place, TimeMode.LeaveNow), emptyMap(), listOf(journey), true, t0))
        assertEquals(journey, assertNotNull(Snapshot.decodeSearch(text)).journeys.single())

        // A file from before rides knew them: the same, without the field.
        val old = text.replace(Regex(""","alternatives":\[[^\]]*]"""), "")
        assertTrue("alternatives" !in old && old != text)
        assertEquals(listOf("244"), assertNotNull(Snapshot.decodeSearch(old)).journeys.single().transitLegs[0].allLines)
    }

    @Test fun anotherBusIsSaidToLeaveFromElsewhereOnlyWhenItDoes() {
        fun ride(other: Leg.AlternativeLine) = busLeg().copy(alternativeLines = listOf(other)).fromOtherStops.map { it.line }
        val same = Leg.AlternativeLine("380", fromName = "Woolwich Stop A", start = stopA)
        assertEquals(emptyList(), ride(same))
        assertEquals(listOf("380"), ride(same.copy(start = stopANearby)), "80 m away, whatever it is called")
        assertEquals(listOf("380"), ride(same.copy(fromName = "Belmarsh Road")))
        assertEquals(emptyList(), ride(same.copy(fromName = null, start = stopANearby)), "nothing to call it")
    }

    @Test fun theWalkToTheFirstRide() {
        assertEquals(5, busJourney("244").walkToFirstRide)
        val bus = busJourney("244")
        assertEquals(1, busJourney("244", walkMin = 0.2).walkToFirstRide)
        assertEquals(null, bus.copy(legs = bus.legs.drop(1)).walkToFirstRide, "it starts at the stop")
        assertEquals(null, bus.copy(legs = bus.legs.take(1)).walkToFirstRide, "a walk all the way has no ride to be late for")
    }

    // One card for buses that do the same job.

    private fun cards(journeys: List<Journey>) = JourneyRanker.rank(journeys, arriveBy = false).let { it.top + it.more }

    @Test fun busesThatDoTheSameJobShareOneCard() {
        val j244 = busJourney("244", stopA, "Stop A")
        val j380 = busJourney("380", stopANearby, "Stop B", walkMin = 6.0, departOffsetMin = 8.0)
        val j178 = busJourney("178", stopA, "Stop A", departOffsetMin = 10.0, rideMin = 13.0)
        val ranked = JourneyRanker.rank(listOf(j178, j380, j244), arriveBy = false)
        assertEquals(1, ranked.top.size)
        assertTrue(ranked.more.isEmpty())
        val ride = ranked.top[0].journey.transitLegs[0]
        assertEquals(listOf("244", "380", "178"), ride.allLines)
        assertEquals(stopANearby, ride.alternativeLines.first { it.line == "380" }.start, "the 380's own stop, for its live times")
        assertEquals("Stop B", ride.alternativeLines.first { it.line == "380" }.fromName)
        // The 178 leaves four minutes later; the 380 leaves only one after the 244.
        assertEquals(listOf(j178.departure), ranked.top[0].otherDepartures)
        assertEquals(setOf(j244, j380, j178).map { it.routeSignature }.toSet(), ranked.top[0].foldedSignatures)
    }

    @Test fun aBusThenTheSameTubeSharesOneCard() {
        fun trip(bus: String, departs: Long): Journey {
            val b0 = after(departs * 60)
            val b1 = b0.plusSeconds(600)
            val t1 = b1.plusSeconds(180)
            val t2 = t1.plusSeconds(900)
            return Journey(departure = b0, arrival = t2, sources = listOf(SourceTag(ProviderID.tfl, "Fastest")), legs = listOf(
                Leg(mode = LegMode.bus, line = bus, fromName = "Stop A", toName = "North Greenwich", departure = b0, arrival = b1, path = listOf(stopA, stopB)),
                Leg(mode = LegMode.tube, line = "Jubilee", fromName = "North Greenwich", toName = "Canary Wharf", departure = t1, arrival = t2, path = listOf(stopB, dest)),
            ))
        }
        val card = cards(listOf(trip("244", 5), trip("380", 7))).single()
        assertEquals(listOf("244", "380"), card.journey.legs[0].allLines)
        assertEquals(listOf("Jubilee"), card.journey.legs[1].allLines)
    }

    @Test fun aDistantStopOrAClosedRouteKeepsItsOwnCard() {
        val cards = cards(listOf(busJourney("244"), busJourney("472", MultiBusFixture.stopFar, walkMin = 8.0, departOffsetMin = 7.0), busJourney("380", blocked = true)))
        assertEquals(3, cards.size)
        assertEquals(listOf("244"), cards[0].journey.transitLegs[0].allLines)
    }

    @Test fun aDelayedOrDisruptedBusIsNeverFoldedBehindACleanOne() {
        val cards = cards(listOf(busJourney("244"), busJourney("380", departOffsetMin = 8.0, delayed = true), busJourney("178", departOffsetMin = 9.0, disrupted = true)))
        assertEquals(3, cards.size)
        assertTrue(cards.all { it.journey.transitLegs[0].alternativeLines.isEmpty() })
    }

    @Test fun aSixthBusKeepsItsOwnCardRatherThanVanishing() {
        val cards = cards(listOf("244", "380", "178", "96", "422", "161").mapIndexed { i, line -> busJourney(line, departOffsetMin = 6 + i * 0.5) })
        assertEquals(2, cards.size)
        assertEquals(5, cards[0].journey.transitLegs[0].allLines.size)
        assertEquals(listOf("161"), cards[1].journey.transitLegs[0].allLines)
    }

    @Test fun rankingACardAgainFoldsTheSameWay() {
        val once = cards(listOf(busJourney("244"), busJourney("380", departOffsetMin = 8.0))).single()
        val again = cards(listOf(once.journey, busJourney("380", departOffsetMin = 8.0))).single()
        assertEquals(once.journey.transitLegs[0].allLines, again.journey.transitLegs[0].allLines)
        assertEquals(once.otherDepartures, again.otherDepartures)
    }
}
