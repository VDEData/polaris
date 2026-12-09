package polaris.engine

import java.time.Instant
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The list never puts a route above one that gets you there sooner without saying why, its
 * "+N min" is what the clock times say, delays count against a route, a route that isn't running
 * goes last, and the top pick holds still. Mirrors RankingHonestyTests.swift and NotRunningTests.swift.
 */
class RankingHonestyTest {
    private val t0: Instant = Instant.ofEpochSecond(1_800_000_000)
    private val nbsp = " "

    private data class Ride(val line: String, val minutes: Double, val mode: LegMode = LegMode.tube, val delayed: Boolean = false, val closed: Boolean = false)

    private fun journey(rides: List<Ride>, leaves: Double = 0.0, walk: Double = 0.0, fare: String? = null): Journey {
        val start = t0.plusSeconds(leaves * 60)
        val legs = mutableListOf(Leg(mode = LegMode.walk, fromName = "A", toName = "B", departure = start, arrival = start.plusSeconds(walk * 60)))
        val notices = mutableListOf<ServiceNotice>()
        var at = start.plusSeconds(walk * 60)
        for (ride in rides) {
            val leg = Leg(mode = ride.mode, line = ride.line, fromName = "B", toName = "C", departure = at, arrival = at.plusSeconds(ride.minutes * 60))
            if (ride.delayed) notices += ServiceNotice("Severe delays on the ${ride.line}", "", ServiceNotice.Severity.delays, ProviderID.tfl, leg.id)
            if (ride.closed) notices += ServiceNotice("Part closure on the ${ride.line}", "No service.", ServiceNotice.Severity.closed, ProviderID.tfl, leg.id)
            legs += leg
            at = leg.arrival
        }
        return Journey(departure = start, arrival = at, legs = legs, sources = listOf(SourceTag(ProviderID.tfl, "Fastest")), fare = fare, notices = notices)
    }

    private fun walkAll(minutes: Double): Journey {
        val end = t0.plusSeconds(minutes * 60)
        return Journey(departure = t0, arrival = end, legs = listOf(Leg(mode = LegMode.walk, fromName = "A", toName = "D", departure = t0, arrival = end)),
            sources = listOf(SourceTag(ProviderID.google, "Walk")))
    }

    private fun checkHonest(ranked: JourneyRanker.Ranked, arriveBy: Boolean, comment: String) {
        val order = ranked.top + ranked.more
        val firstStopped = order.indexOfFirst { it.journey.isBlocked }
        if (firstStopped >= 0) assertTrue(order.drop(firstStopped).all { it.journey.isBlocked }, comment)
        val running = order.filter { !it.journey.isBlocked }
        running.forEachIndexed { i, card ->
            if (running.drop(i + 1).any { JourneyRanker.sooner(it.journey, card.journey, arriveBy) }) {
                assertTrue(card.reasons.isNotEmpty(), "$comment: ${card.journey.routeSignature} above a sooner route, no reason")
                assertNotNull(card.note, comment)
            }
        }
        val reference = (if (arriveBy) running.maxOfOrNull { it.journey.departure } else running.minOfOrNull { it.journey.arrival }) ?: return
        for (card in running) {
            val shown = if (arriveBy) JourneyRanker.minute(reference) - JourneyRanker.minute(card.journey.departure)
            else JourneyRanker.minute(card.journey.arrival) - JourneyRanker.minute(reference)
            assertEquals(shown, card.minutesLater, comment)
        }
        for (card in order.filter { it.journey.isBlocked }) assertTrue(card.note == null && card.otherDepartures.isEmpty(), comment)
    }

    @Test fun neverAboveASoonerRouteWithoutAReason() {
        val random = Random(2026)
        val lines = listOf("Central", "Jubilee", "Victoria", "Northern", "DLR", "Elizabeth", "25", "Piccadilly")
        repeat(400) { round ->
            val journeys = (0 until random.nextInt(2, 7)).map {
                if (random.nextInt(8) == 0) return@map walkAll(random.nextInt(20, 61).toDouble())
                val rides = (0 until random.nextInt(1, 4)).map {
                    Ride(lines[random.nextInt(lines.size)], random.nextInt(4, 31).toDouble(), delayed = random.nextInt(4) == 0, closed = random.nextInt(10) == 0)
                }
                journey(rides, leaves = random.nextInt(0, 21).toDouble(), walk = random.nextInt(0, 16).toDouble())
            }
            for (sort in SortOrder.entries) for (arriveBy in listOf(false, true)) {
                checkHonest(JourneyRanker.rank(journeys, arriveBy, sort), arriveBy, "round $round, $sort, arrive by $arriveBy")
            }
        }
    }

    @Test fun aLaterDirectRouteSaysWhyItsFirst() {
        val direct = journey(listOf(Ride("Central", 40.0)), leaves = 8.0)
        val twoChanges = journey(listOf(Ride("Victoria", 12.0), Ride("District", 12.0), Ride("Hammersmith & City", 12.0)), leaves = 6.0)
        val ranked = JourneyRanker.rank(listOf(twoChanges, direct), false)
        assertEquals(direct.id, ranked.top.first().journey.id)
        assertEquals("+6${nbsp}min, no change", ranked.top.first().note)
        assertNull(ranked.top[1].note)
    }

    @Test fun delaysPutARouteBelowAndSaySo() {
        val direct = journey(listOf(Ride("Central", 40.0, delayed = true)), leaves = 8.0)
        val oneChange = journey(listOf(Ride("Victoria", 18.0), Ride("Elizabeth", 18.0)), leaves = 6.0)
        val order = JourneyRanker.rank(listOf(direct, oneChange), false).let { it.top + it.more }
        assertEquals(listOf(oneChange.id, direct.id), order.map { it.journey.id })
        assertEquals("+6${nbsp}min, Central delays", order[1].note)
        assertEquals("6 min later than the quickest, Central delays", order[1].spokenNote)
    }

    @Test fun theRouteAboveADelayedOneNamesWhatItAvoids() {
        val met = journey(listOf(Ride("Metropolitan", 47.0)), leaves = 3.0)
        val central = journey(listOf(Ride("U1", 10.0, LegMode.bus), Ride("Central", 28.0, delayed = true), Ride("Victoria", 5.0)), walk = 1.0)
        val ranked = JourneyRanker.rank(listOf(central, met), false)
        assertEquals(listOf(met.id, central.id), ranked.top.map { it.journey.id })
        assertEquals("+6${nbsp}min, avoids Central delays", ranked.top[0].note)
        assertEquals("Central delays", ranked.top[1].note)
    }

    @Test fun aFreeWalkThatsClearlySoonerLeadsAPaidBoat() {
        val walk = walkAll(25.0)
        val boat = journey(listOf(Ride("RB1", 22.0, LegMode.ferry)), leaves = 3.0, walk = 8.0, fare = "£9.90")
        val ranked = JourneyRanker.rank(listOf(boat, walk), false)
        assertEquals(walk.id, ranked.top.first().journey.id)
        assertEquals("+8${nbsp}min", (ranked.top + ranked.more).first { it.journey.id == boat.id }.note)
    }

    @Test fun aPaidBoatAboveASoonerWalkSaysWhy() {
        val walk = walkAll(30.0)
        val boat = journey(listOf(Ride("RB1", 22.0, LegMode.ferry)), leaves = 3.0, walk = 8.0, fare = "£9.90")
        val ranked = JourneyRanker.rank(listOf(boat, walk), false)
        assertEquals(listOf(boat.id, walk.id), ranked.top.map { it.journey.id })
        assertEquals("+3${nbsp}min, less walking", ranked.top[0].note)
    }

    @Test fun aSoonerRouteIsNeverFiledUnderSlower() {
        val direct = journey(listOf(Ride("Piccadilly", 40.0)), walk = 4.0)
        val quicker = journey(listOf(Ride("Victoria", 6.0), Ride("Northern", 8.0), Ride("Jubilee", 10.0)), leaves = 2.0, walk = 14.0)
        val ranked = JourneyRanker.rank(listOf(direct, quicker), false)
        assertEquals(listOf(direct.id, quicker.id), ranked.top.map { it.journey.id })
        assertTrue(ranked.more.isEmpty())
        assertEquals("+4${nbsp}min, no change", ranked.top[0].note)
    }

    @Test fun plusMinutesMatchTheClocks() {
        val base = journey(listOf(Ride("Elizabeth", 26.0)))
        val arrival = t0.plusSeconds(28 * 60 + 40.0)
        val early = base.copy(arrival = arrival, legs = base.legs.mapIndexed { i, leg -> if (i == 1) leg.copy(arrival = arrival) else leg })
        val late = journey(listOf(Ride("Jubilee", 35.0)))
        val card = JourneyRanker.rank(listOf(early, late), false).let { it.top + it.more }.first { it.journey.id == late.id }
        assertEquals(7, card.minutesLater)
        assertEquals("+7${nbsp}min", card.note)
    }

    @Test fun aRouteThatIsntRunningGoesLast() {
        val closed = journey(listOf(Ride("Piccadilly", 20.0, closed = true)))
        val running = journey(listOf(Ride("Metropolitan", 40.0)))
        for (sort in SortOrder.entries) {
            val ranked = JourneyRanker.rank(listOf(closed, running), false, sort)
            assertEquals(listOf(running.id), ranked.top.map { it.journey.id })
            assertEquals(listOf(closed.id), ranked.more.map { it.journey.id })
            assertNull(ranked.more[0].note)
            assertNotNull(ranked.more[0].journey.notRunning)
        }
    }

    @Test fun theLastLeadKeepsItsPlaceWhileNearlyAsGood() {
        val a = journey(listOf(Ride("Jubilee", 25.0)), walk = 5.0)
        val b = journey(listOf(Ride("Northern", 24.0)), walk = 7.0)
        assertEquals(a.id, JourneyRanker.rank(listOf(a, b), false).top.first().journey.id)
        val kept = JourneyRanker.rank(listOf(a, b), false, keeping = b.routeSignature)
        assertEquals(b.id, kept.top.first().journey.id)
        checkHonest(kept, false, "kept")
    }

    @Test fun theLastLeadGivesWayWhenClearlyBeaten() {
        val a = journey(listOf(Ride("Jubilee", 20.0)), walk = 5.0)
        val b = journey(listOf(Ride("Northern", 24.0)), walk = 7.0)
        assertEquals(a.id, JourneyRanker.rank(listOf(a, b), false, keeping = b.routeSignature).top.first().journey.id)
    }

    @Test fun theLastLeadNeverJumpsASoonerRouteItCantExplain() {
        val a = journey(listOf(Ride("Jubilee", 25.0)), walk = 5.0)
        val b = journey(listOf(Ride("Northern", 27.0)), walk = 5.0)
        assertEquals(a.id, JourneyRanker.rank(listOf(a, b), false, keeping = b.routeSignature).top.first().journey.id)
    }

    // MARK: Not running, from TfL's own words

    private val districtMorning = iso("2026-11-09T12:00:00Z")

    private fun ride(line: String, from: String, to: String, via: List<String>, at: Instant) =
        Leg(mode = LegMode.tube, line = line, fromName = from, toName = to, departure = at, arrival = at.plusSeconds(600), intermediateStops = via)

    @Test fun theLineStatusAloneMarksARideThroughTheStretch() {
        val status = NetworkStatus.parse(Fixtures.bytes("tfl-line-status-detail.json"), "[]".toByteArray())
        val through = ride("District", "Earl's Court", "Edgware Road", listOf("High Street Kensington", "Notting Hill Gate", "Bayswater", "Paddington"), districtMorning)
        assertEquals(ServiceNotice.Severity.closed, status.closure(through)?.severity)
        val away = ride("District", "Earl's Court", "Wimbledon", listOf("West Brompton", "Fulham Broadway", "Parsons Green", "Putney Bridge"), districtMorning)
        assertNull(status.closure(away))
        val notices = status.notices(away)
        assertTrue(notices.any { it.title == "Part suspended on the District" })
        assertTrue(notices.all { it.severity == ServiceNotice.Severity.minor })
    }

    @Test fun readsTheStretchFromTfLsWording() {
        val stretches = NetworkStatus.stretches("PICCADILLY LINE: No service between Rayners Lane and Uxbridge while we fix a signal failure.")
        assertEquals(listOf(NetworkStatus.Stretch(listOf("rayners lane"), listOf("uxbridge"))), stretches)
        assertTrue(NetworkStatus.stretches("Replacement buses operate between Rayners Lane and Uxbridge.").isEmpty())
        assertTrue(NetworkStatus.ridesThrough("No service between Rayners Lane and Uxbridge.", listOf("Uxbridge", "Hillingdon", "Rayners Lane")))
        assertTrue(!NetworkStatus.ridesThrough("No service between Rayners Lane and Uxbridge.", listOf("Rayners Lane", "South Harrow")))
    }

    @Test fun aStationInsideTheStretchIsEnough() {
        val description = "PICCADILLY LINE: No service between Rayners Lane and Uxbridge while we fix a signal failure."
        val stops = listOf("Uxbridge", "Hillingdon", "Ickenham", "Ruislip", "Ruislip Manor", "Eastcote").map {
            NetworkStatus.Stop(it, NetworkStatus.stationKey(it), LegMode.tube, false, description, null, "piccadilly")
        }
        val status = NetworkStatus(emptyList(), stops)
        assertNotNull(status.closure(ride("Piccadilly", "Eastcote", "Acton Town", listOf("Rayners Lane", "South Harrow"), districtMorning)))
        assertNull(status.closure(ride("Piccadilly", "Rayners Lane", "Acton Town", listOf("South Harrow"), districtMorning)))
        assertNull(status.closure(ride("Metropolitan", "Uxbridge", "Baker Street", listOf("Hillingdon", "Ickenham", "Rayners Lane"), districtMorning)))
    }

    @Test fun tfLNamesARiverBusAsItsLine() {
        val boat = TfLProvider.parse(Fixtures.bytes("tfl-journeys-river-bus.json"), "Fastest").first().transitLegs.first()
        assertEquals(LegMode.ferry, boat.mode)
        assertEquals("RB1", boat.line)
    }
}
