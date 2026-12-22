package polaris.engine

import polaris.engine.MultiBusFixture.after
import polaris.engine.MultiBusFixture.busJourney
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertSame
import kotlin.test.assertTrue

/** A card moves on to its next departure once its own has gone. From MultiBusTests.swift. */
class StaleResultsTest {
    /** Sets off at t0 + 1 min. */
    private val j244 = busJourney("244")
    /** Sets off at t0 + 3 min. */
    private val j380 = busJourney("380", departOffsetMin = 8.0)

    @Test fun theFoldedBusTakesOverWithTheOldOneStillListed() {
        val journeys = listOf(j244, j380)
        val card = JourneyRanker.rank(journeys, arriveBy = false).top.single()
        assertEquals(listOf("244", "380"), card.journey.transitLegs[0].allLines)
        assertEquals(listOf(j380.departure), card.otherDepartures)

        // Still within the minute's grace: the card is as it was.
        assertSame(card, StaleResults.leading(card, journeys, after(120)))

        val moved = StaleResults.leading(card, journeys, after(135))
        assertEquals(j380.id, moved.id)
        assertEquals(listOf("380", "244"), moved.journey.transitLegs[0].allLines)
        assertFalse(StaleResults.isGone(moved.journey, after(135)))
        assertTrue(moved.otherDepartures.isEmpty())
        assertEquals(0, moved.minutesLater)

        // None left: the last one, greyed, rather than one that went before it.
        assertEquals(j380.id, StaleResults.leading(card, journeys, after(3600)).id)
    }

    @Test fun theCardIsKnownByAnyOfItsBusesInTheNextSearch() {
        val next = JourneyRanker.rank(listOf(j380, busJourney("244", departOffsetMin = 10.0)), arriveBy = false, keeping = j244.routeSignature)
        assertTrue(j244.routeSignature in next.top.single().foldedSignatures)
    }

    @Test fun theLastSearchsPickLeadsAgainThoughAnotherOfItsBusesDoesNow() {
        // The Jubilee is half a minute's walk better, so it leads; the bus card led last time as
        // the 244 and now leads with the 380.
        val bus = listOf(j380, busJourney("244", departOffsetMin = 9.0))
        val later = j380.departure.plusSeconds(30)
        val tube = j380.copy(id = "tube", departure = later, legs = j380.legs.mapIndexed { i, leg ->
            when (i) {
                0 -> leg.copy(departure = later)
                1 -> leg.copy(id = "tube-ride", mode = LegMode.tube, line = "Jubilee")
                else -> leg
            }
        })
        assertEquals("tube", JourneyRanker.rank(bus + tube, arriveBy = false).top.first().id)
        assertEquals(j380.id, JourneyRanker.rank(bus + tube, arriveBy = false, keeping = j244.routeSignature).top.first().id)
    }

    @Test fun aWalkIsNeverGoneAndLaterTimesThatWentAreDropped() {
        val walk = j244.copy(legs = j244.legs.filter { it.mode == LegMode.walk })
        assertFalse(StaleResults.isGone(walk, after(36_000)))
        assertEquals(listOf(after(180)), StaleResults.stillToCome(listOf(after(60), after(180)), after(130)))
    }

    @Test fun aBlockedDepartureIsNotMovedOnTo() {
        val closed = j380.copy(notices = listOf(ServiceNotice("No service", "", ServiceNotice.Severity.closed, ProviderID.tfl, "x")))
        val card = RouteOption(j244, listOf(closed.departure), foldedSignatures = setOf(j380.routeSignature))
        assertSame(card, StaleResults.leading(card, listOf(j244, closed), after(600)))
    }
}
