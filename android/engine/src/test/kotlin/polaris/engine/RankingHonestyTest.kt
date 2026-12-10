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
        // The card below each one on its own list: a fare speaks only of that one.
        val next = listOf(ranked.top, ranked.more).flatMap { list -> list.zipWithNext { upper, lower -> upper.journey.id to lower.journey } }.toMap()
        running.forEachIndexed { i, card ->
            val sooner = running.drop(i + 1).filter { JourneyRanker.shownSooner(it.journey, card.journey, arriveBy) }
            if (sooner.isNotEmpty()) {
                assertTrue(card.reasons.isNotEmpty(), "$comment: ${card.journey.routeSignature} above a sooner route, no reason")
                assertNotNull(card.note, comment)
            }
            for (reason in card.reasons) {
                assertTrue(isTrue(reason, card.journey, sooner.map { it.journey }, next[card.journey.id], arriveBy), "$comment: ${card.journey.routeSignature} says \"${reason.text}\"")
            }
        }
        // Tied neighbours on a list go cheaper first.
        for (list in listOf(ranked.top, ranked.more)) for ((upper, lower) in list.zipWithNext()) {
            assertNull(saving(lower.journey, upper.journey, arriveBy), "$comment: ${upper.journey.routeSignature} above a tied, cheaper neighbour")
        }
        val reference = (if (arriveBy) running.maxOfOrNull { it.journey.departure } else running.minOfOrNull { it.journey.arrival }) ?: return
        for (card in running) {
            val shown = if (arriveBy) JourneyRanker.minute(reference) - JourneyRanker.minute(card.journey.departure)
            else JourneyRanker.minute(card.journey.arrival) - JourneyRanker.minute(reference)
            assertEquals(shown, card.minutesLater, comment)
        }
        for (card in order.filter { it.journey.isBlocked }) assertTrue(card.note == null && card.otherDepartures.isEmpty(), comment)
    }

    private fun delayedLines(journey: Journey): Set<String> = (JourneyRanker.delays(journey) as? RouteReason.Delays)?.lines?.toSet() ?: emptySet()

    /** Nothing on the cards tells them apart: both running, the same time shown, and no reason either way. (Routes that aren't running say nothing, a fare included.) */
    private fun isTied(a: Journey, b: Journey, arriveBy: Boolean): Boolean {
        fun shown(j: Journey) = JourneyRanker.minute(if (arriveBy) j.departure else j.arrival)
        return !a.isBlocked && !b.isBlocked && shown(a) == shown(b) && JourneyRanker.reasons(a, b, arriveBy).isEmpty() && JourneyRanker.reasons(b, a, arriveBy).isEmpty()
    }

    /** How much less `a` costs than `b` when they're tied and both fares are known. */
    private fun saving(a: Journey, b: Journey, arriveBy: Boolean): Int? {
        if (!isTied(a, b, arriveBy)) return null
        val mine = JourneyRanker.pence(a.fare) ?: return null
        val theirs = JourneyRanker.pence(b.fare) ?: return null
        return if (theirs > mine) theirs - mine else null
    }

    /**
     * A fare only swaps routes nothing else tells apart. Ranked again without fares, every route is
     * on the same list, and any two the fares put the other way round are tied, the cheaper first.
     */
    private fun checkFaresOnlyBreakTies(ranked: JourneyRanker.Ranked, journeys: List<Journey>, arriveBy: Boolean, sort: SortOrder, comment: String) {
        val fareless = JourneyRanker.rank(journeys.map { it.copy(fare = null) }, arriveBy, sort)
        for ((list, plain) in listOf(ranked.top to fareless.top, ranked.more to fareless.more)) {
            assertEquals(plain.map { it.journey.id }.toSet(), list.map { it.journey.id }.toSet(), comment)
            val place = plain.mapIndexed { i, option -> option.journey.id to i }.toMap()
            list.forEachIndexed { i, upper ->
                for (lower in list.drop(i + 1)) {
                    if ((place[upper.journey.id] ?: 0) <= (place[lower.journey.id] ?: 0)) continue
                    assertNotNull(saving(upper.journey, lower.journey, arriveBy), "$comment: a fare moved ${upper.journey.routeSignature} above ${lower.journey.routeSignature}")
                }
            }
        }
    }

    /** What a reason says holds: of the card itself, and against a route below it the clock shows sooner (for a fare, the next card on its list, which it's tied with). */
    private fun isTrue(reason: RouteReason, a: Journey, below: List<Journey>, next: Journey?, arriveBy: Boolean): Boolean = when (reason) {
        is RouteReason.Cheaper -> next?.let { saving(a, it, arriveBy) } == reason.pence
        is RouteReason.Delays -> delayedLines(a).containsAll(reason.lines)
        is RouteReason.Avoids -> delayedLines(a).none { it in reason.lines } && below.any { delayedLines(it).containsAll(reason.lines) }
        is RouteReason.LessOf -> delayedLines(a).containsAll(reason.lines) &&
            below.any { delayedLines(it).containsAll(reason.lines) && JourneyRanker.allowance(it) > JourneyRanker.allowance(a) }
        RouteReason.NoChange -> a.changes == 0 && below.any { it.changes > 0 }
        RouteReason.FewerChanges -> below.any { it.changes > a.changes }
        RouteReason.Free -> a.isWalkOnly && below.any { !it.isWalkOnly }
        RouteReason.LessWalking -> below.any { it.walkingTime - a.walkingTime >= JourneyRanker.timeTolerance }
        RouteReason.ShorterTrip -> !arriveBy && below.any { it.duration - a.duration > JourneyRanker.timeTolerance }
    }

    @Test fun neverAboveASoonerRouteWithoutAReason() {
        val random = Random(2026)
        val lines = listOf("Central", "Jubilee", "Victoria", "Northern", "DLR", "Elizabeth", "25", "Piccadilly")
        var fareTies = 0
        repeat(400) { round ->
            val fares = listOf(null, "£1.75", "£2.80", "£3.10", "£4.20")
            val journeys = mutableListOf<Journey>()
            repeat(random.nextInt(2, 7)) {
                if (random.nextInt(8) == 0) {
                    journeys += walkAll(random.nextInt(20, 61).toDouble())
                    return@repeat
                }
                val rides = (0 until random.nextInt(1, 4)).map {
                    Ride(lines[random.nextInt(lines.size)], random.nextInt(4, 31).toDouble(), delayed = random.nextInt(4) == 0, closed = random.nextInt(10) == 0)
                }
                // Seconds too: sources time to the second, the cards to the minute.
                val leaves = random.nextInt(0, 21) + random.nextInt(0, 60) / 60.0
                val walk = random.nextInt(0, 16).toDouble()
                journeys += journey(rides, leaves = leaves, walk = walk, fare = fares[random.nextInt(fares.size)])
                // Sometimes a twin on other lines, up to 40 seconds apart on the leave time or the walk:
                // usually a tie only a fare can break, scored a little differently so that other
                // routes can fall between the two.
                if (random.nextInt(4) == 0) {
                    val twin = rides.map { it.copy(line = it.line + " twin") }
                    val nudge = random.nextInt(0, 41) / 60.0
                    val onWalk = random.nextBoolean()
                    journeys += journey(twin, leaves = leaves + if (onWalk) 0.0 else nudge, walk = walk + if (onWalk) nudge else 0.0,
                        fare = fares[random.nextInt(fares.size)])
                }
            }
            for (sort in SortOrder.entries) for (arriveBy in listOf(false, true)) {
                val ranked = JourneyRanker.rank(journeys, arriveBy, sort)
                checkHonest(ranked, arriveBy, "round $round, $sort, arrive by $arriveBy")
                checkFaresOnlyBreakTies(ranked, journeys, arriveBy, sort, "round $round, $sort, arrive by $arriveBy")
                fareTies += (ranked.top + ranked.more).count { card -> card.reasons.any { it is RouteReason.Cheaper } }
            }
        }
        // The rounds include ties a fare breaks, so the fare rule is checked too.
        assertTrue(fareTies > 0)
    }

    @Test fun avoidsNamesOnlyLinesTheRouteDoesntRide() {
        val short = journey(listOf(Ride("Victoria", 30.0), Ride("Central", 15.0, delayed = true)), leaves = 3.0)
        val long = journey(listOf(Ride("Jubilee", 5.0), Ride("Central", 40.0, delayed = true)))
        val ranked = JourneyRanker.rank(listOf(long, short), false)
        val cards = ranked.top + ranked.more
        assertEquals(listOf(short.id, long.id), cards.map { it.journey.id })
        assertEquals("+3${nbsp}min, less of the Central delays", cards[0].note)
        checkHonest(ranked, false, "shared Central")
    }

    @Test fun aLaterTimeNeverSitsAboveASoonerOneWithoutAReason() {
        val later = journey(listOf(Ride("Victoria", 29.5)), walk = 9.5)
        val sooner = journey(listOf(Ride("Jubilee", 28.0)), walk = 10.0)
        for (sort in SortOrder.entries) {
            val ranked = JourneyRanker.rank(listOf(later, sooner), false, sort)
            val cards = ranked.top + ranked.more
            assertEquals(listOf(sooner.id, later.id), cards.map { it.journey.id }, "$sort")
            assertEquals("+1${nbsp}min", cards.last().note, "$sort")
            checkHonest(ranked, false, "tie, $sort")
        }
    }

    @Test fun aFareBreaksATieAndSaysSo() {
        val dear = journey(listOf(Ride("Victoria", 28.5)), walk = 9.5, fare = "£7.00")
        val cheap = journey(listOf(Ride("Jubilee", 28.0)), walk = 10.0, fare = "£2.80")
        for (sort in SortOrder.entries) {
            val ranked = JourneyRanker.rank(listOf(dear, cheap), false, sort)
            val cards = ranked.top + ranked.more
            assertEquals(listOf(cheap.id, dear.id), cards.map { it.journey.id }, "$sort")
            assertEquals("£4.20 cheaper", cards.first().note, "$sort")
            assertNull(cards.last().note, "$sort")
            checkHonest(ranked, false, "fare tie, $sort")
        }
    }

    @Test fun aFareNeverLiftsALaterRoute() {
        val sooner = journey(listOf(Ride("Victoria", 28.0)), walk = 10.0, fare = "£7.00")
        val cheaper = journey(listOf(Ride("Jubilee", 29.0)), walk = 10.0, fare = "£2.80")
        for (sort in SortOrder.entries) {
            val cards = JourneyRanker.rank(listOf(cheaper, sooner), false, sort).let { it.top + it.more }
            assertEquals(listOf(sooner.id, cheaper.id), cards.map { it.journey.id }, "$sort")
            assertEquals("+1${nbsp}min", cards.last().note, "$sort")
        }
    }

    @Test fun aFareNeverMovesARoutePastAnother() {
        // A and B are tied (12:38, 30 seconds' walking apart) and B is cheaper, but W sits between
        // them: it gets in at 12:40 and walks 2.5 minutes less. Putting B above A would mean moving
        // B past W, or W past A, and a fare decides only between routes nothing else tells apart.
        val a = journey(listOf(Ride("Jubilee", 28.0)), walk = 10.0, fare = "£7.00")
        val w = journey(listOf(Ride("Northern", 33.25)), walk = 7.5, fare = "£3.10")
        val b = journey(listOf(Ride("Victoria", 28.0)), walk = 10.5, fare = "£2.80")
        val ranked = JourneyRanker.rank(listOf(b, w, a), false)
        assertEquals(listOf(a.id, w.id, b.id), ranked.top.map { it.journey.id })
        assertEquals(listOf(null, "+2${nbsp}min, less walking", null), ranked.top.map { it.note })
        checkHonest(ranked, false, "a fare tie with a route between")
    }

    @Test fun anUnknownFareSaysNothing() {
        val dear = journey(listOf(Ride("Victoria", 28.5)), walk = 9.5)
        val cheap = journey(listOf(Ride("Jubilee", 28.0)), walk = 10.0, fare = "£2.80")
        val cards = JourneyRanker.rank(listOf(dear, cheap), false).let { it.top + it.more }
        assertEquals(listOf(dear.id, cheap.id), cards.map { it.journey.id })
        assertTrue(cards.all { it.note == null })
    }

    @Test fun faresReadAsBritishMoney() {
        assertEquals("£4.20 cheaper", RouteReason.Cheaper(420).text)
        assertEquals("£4 cheaper", RouteReason.Cheaper(400).text)
        assertEquals("50p cheaper", RouteReason.Cheaper(50).text)
        assertEquals("£1.05 cheaper", RouteReason.Cheaper(105).text)
        assertEquals(280, JourneyRanker.pence("£2.80"))
        assertEquals(1200, JourneyRanker.pence("£12"))
        assertEquals(310, JourneyRanker.pence(" £3.10 "))
        assertNull(JourneyRanker.pence("€3.00"))
        assertNull(JourneyRanker.pence("Free"))
        assertNull(JourneyRanker.pence(null))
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
        val b = journey(listOf(Ride("Northern", 23.0)), walk = 7.0)
        assertEquals(a.id, JourneyRanker.rank(listOf(a, b), false).top.first().journey.id)
        val kept = JourneyRanker.rank(listOf(a, b), false, keeping = b.routeSignature)
        assertEquals(b.id, kept.top.first().journey.id)
        checkHonest(kept, false, "kept")
        // A minute later on the clock with nothing to show for it, it gives way.
        val later = journey(listOf(Ride("Northern", 24.0)), walk = 7.0)
        val givesWay = JourneyRanker.rank(listOf(a, later), false, keeping = later.routeSignature)
        assertEquals(a.id, givesWay.top.first().journey.id)
        checkHonest(givesWay, false, "gives way")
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

    @Test fun aBracketDoesntEndTheStretchAndAllTerminalsMeansEveryOne() {
        val text = "ELIZABETH LINE: Sunday 27 to Wednesday 30 December, no service between Paddington and Heathrow (all terminals) / Reading. Use GWR services between Slough and Reading."
        assertTrue(NetworkStatus.ridesThrough(text, listOf("Paddington", "Hayes & Harlington", "Heathrow Terminal 4")))
        assertTrue(NetworkStatus.ridesThrough(text, listOf("Paddington", "Slough", "Reading")))
        assertTrue(!NetworkStatus.ridesThrough(text, listOf("Paddington", "Ealing Broadway")))
        val weekend = "ELIZABETH LINE: Saturday 28 and Sunday 29 November, no service between Maidenhead / Heathrow (all terminals) and Abbey Wood / Shenfield. Use PICCADILLY LINE services."
        assertTrue(NetworkStatus.ridesThrough(weekend, listOf("Heathrow Terminals 2 & 3", "Paddington", "Whitechapel", "Abbey Wood")))
        assertEquals(listOf("langley"), NetworkStatus.stretches("No service between West Drayton and Langley (for Iver) while we fix a fault.").first().to)
    }

    @Test fun stDoesntEndAStationsName() {
        val text = "CENTRAL LINE: No service between Bank and St. Paul's while we fix a signal failure."
        assertEquals(listOf("stpauls"), NetworkStatus.stretches(text).first().to.map(NetworkStatus::stationKey))
        assertTrue(NetworkStatus.ridesThrough(text, listOf("Bank", "St. Paul's")))
        assertEquals(listOf("stpancras"), NetworkStatus.stretches("No service between St. Pancras and Farringdon.").first().from.map(NetworkStatus::stationKey))
    }

    @Test fun theRecordedHeathrowClosureStopsAWestboundRide() {
        val status = NetworkStatus.parse(Fixtures.bytes("tfl-line-status-strikes.json"), "[]".toByteArray())
        val at = Instant.parse("2026-12-28T12:00:00Z")
        val west = Leg(mode = LegMode.elizabeth, line = "Elizabeth line", fromName = "Paddington", toName = "Heathrow Terminal 4", departure = at,
            arrival = at.plusSeconds(1800), intermediateStops = listOf("Ealing Broadway", "Hayes & Harlington", "Heathrow Terminals 2 & 3"))
        assertEquals(ServiceNotice.Severity.closed, status.closure(west)?.severity)
        val east = Leg(mode = LegMode.elizabeth, line = "Elizabeth line", fromName = "Farringdon", toName = "Canary Wharf", departure = at,
            arrival = at.plusSeconds(600), intermediateStops = listOf("Liverpool Street", "Whitechapel"))
        assertNull(status.closure(east))
    }

    private val throughStops = listOf("Ealing Common", "North Ealing", "Park Royal", "Alperton", "Sudbury Town", "Sudbury Hill", "South Harrow",
        "Rayners Lane", "Eastcote", "Ruislip Manor", "Ruislip", "Ickenham", "Hillingdon")

    private fun acton(provider: ProviderID, leaves: Double, stops: List<String>): Journey {
        val at = districtMorning.plusSeconds(leaves * 60)
        val leg = Leg(mode = LegMode.tube, line = "Piccadilly", fromName = "Acton Town", toName = "Uxbridge", departure = at,
            arrival = at.plusSeconds(2400), intermediateStops = stops)
        return Journey(departure = at, arrival = leg.arrival, legs = listOf(leg), sources = listOf(SourceTag(provider, "Fastest")))
    }

    @Test fun aMergedRideTakesItsStopsFromTheCopyThatHasThem() {
        val merged = JourneyMerger.merge(listOf(acton(ProviderID.transitous, 1.0, throughStops), acton(ProviderID.google, 0.0, emptyList())))
        assertEquals(1, merged.size)
        assertEquals(ProviderID.google, merged[0].sources.first().provider)
        assertEquals(throughStops, merged[0].transitLegs[0].intermediateStops)
    }

    @Test fun aRideNoCopyGaveStopsForBorrowsThemFromTheSameRideAnotherTime() {
        val merged = JourneyMerger.merge(listOf(acton(ProviderID.google, 0.0, emptyList()), acton(ProviderID.transitous, 20.0, throughStops)))
        assertEquals(2, merged.size)
        assertTrue(merged.all { it.transitLegs[0].intermediateStops == throughStops })
    }

    @Test fun stopsComeOnlyFromARideThatCallsAsOftenAndTakesAsLong() {
        val google = acton(ProviderID.google, 0.0, emptyList())
        val counted = google.copy(legs = listOf(google.legs[0].copy(stopCount = throughStops.size + 1)))
        assertEquals(throughStops, JourneyMerger.merge(listOf(counted, acton(ProviderID.transitous, 1.0, throughStops)))[0].transitLegs[0].intermediateStops)
        val other = google.copy(legs = listOf(google.legs[0].copy(stopCount = 9)))
        assertTrue(JourneyMerger.merge(listOf(other, acton(ProviderID.transitous, 1.0, throughStops)))[0].transitLegs[0].intermediateStops.isEmpty())
        val later = acton(ProviderID.transitous, 20.0, throughStops)
        val slower = later.copy(arrival = later.arrival.plusSeconds(300), legs = listOf(later.legs[0].copy(arrival = later.legs[0].arrival.plusSeconds(300))))
        val apart = JourneyMerger.merge(listOf(google, slower))
        assertTrue(apart.first { it.sources.first().provider == ProviderID.google }.transitLegs[0].intermediateStops.isEmpty())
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
