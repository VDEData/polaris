package polaris.android

import polaris.android.results.ResultsViewModel
import polaris.engine.Journey
import polaris.engine.JourneyRanker
import polaris.engine.Leg
import polaris.engine.LegMode
import polaris.engine.ProviderID
import polaris.engine.SearchModel
import polaris.engine.ServiceNotice
import polaris.engine.SourceTag
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals

/** What the routes page says around its cards: the banner, the search's progress and why there is nothing. */
class RoutesPageTest {
    private val nine = Instant.parse("2026-11-24T09:00:00Z")

    private fun bus(line: String, words: String): Journey {
        val ride = Leg(
            mode = LegMode.bus, line = line, fromName = "King's Cross", toName = "Newington Green", departure = nine, arrival = nine.plusSeconds(1200),
            reports = listOf(Leg.Report("Planned work on the $line", words, isLine = true)),
        )
        return SearchModel.noticed(Journey(departure = nine, arrival = nine.plusSeconds(1200), legs = listOf(ride), sources = listOf(SourceTag(ProviderID.tfl, "Fastest"))), null, linesChecked = true)
    }

    /** What came with one ride is about that route alone: its card and page say it. The banner is for the network. */
    @Test fun theBannerLeavesARidesOwnWordsToTheCard() {
        val words = "ESSEX ROAD: Closed for gas main works. Route 73 is on diversion and misses four stops."
        val journey = bus("73", words)
        val delays = ServiceNotice("Minor delays on the Jubilee", "Signal failure.", ServiceNotice.Severity.delays, ProviderID.tfl, journey.legs[0].id)
        assertEquals("Planned work on the 73", journey.worstNotice?.title)
        assertEquals(emptyList(), ResultsViewModel.notices(JourneyRanker.rank(listOf(journey, bus("476", words)), arriveBy = false)))
        assertEquals(listOf(delays), ResultsViewModel.notices(JourneyRanker.rank(listOf(journey.copy(notices = journey.notices + delays)), arriveBy = false)))
    }
}
