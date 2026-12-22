package polaris.engine

import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/** What TfL says about a ride in the journey reply itself: a bus has nothing else to say it. */
class ReportedWorkTest {
    private val roadClosed = "ESSEX ROAD: Closed for gas main works. Route 73 is on diversion and misses four stops."
    private val work = """, "disruptions":[{"category":"PlannedWork","type":"lineInfo","description":"$roadClosed"}]"""

    /** One bus journey as TfL sends it, its ride disrupted with [disruptions]. */
    private fun reply(disruptions: String, mode: String = "bus", line: String = "73") = """
        {"journeys":[{"startDateTime":"2026-11-24T09:00:00","arrivalDateTime":"2026-11-24T09:25:00","legs":[
          {"departureTime":"2026-11-24T09:03:00","arrivalTime":"2026-11-24T09:25:00","mode":{"id":"$mode"},
           "departurePoint":{"commonName":"King's Cross Station"},"arrivalPoint":{"commonName":"Newington Green"},
           "routeOptions":[{"name":"$line","directions":["Stoke Newington"],"lineIdentifier":{"id":"$line","name":"$line"}}],
           "isDisrupted":true$disruptions}]}]}
        """

    private fun bus(disruptions: String, mode: String = "bus", line: String = "73"): Journey =
        TfLProvider.parse(reply(disruptions, mode, line).encodeToByteArray(), "Fastest").first()

    private fun noticed(journey: Journey, network: NetworkStatus? = null, linesChecked: Boolean = true) = SearchModel.noticed(journey, network, linesChecked)

    @Test fun aBusSaysWhatIsWrong() {
        val journey = noticed(bus(work))
        val notice = assertNotNull(journey.worstNotice)
        assertEquals("Planned work on the 73", notice.title)
        assertEquals(roadClosed, notice.detail)
        assertEquals(ProviderID.tfl, notice.source)
        assertEquals(journey.legs[0].id, notice.leg, "the ride's own row on the route's page says it")
        // Worth knowing: it changes neither the order nor whether the route counts as running.
        assertEquals(ServiceNotice.Severity.minor, notice.severity)
        assertTrue(!journey.isBlocked)
    }

    @Test fun aRecordedStationWorkNamesTheStation() {
        val status = NetworkStatus.parse(Fixtures.bytes("tfl-line-status.json"), Fixtures.bytes("tfl-stop-disruptions.json"))
        val journey = noticed(TfLProvider.parse(Fixtures.bytes("tfl-journeys.json"), "Fastest").first { it.hasDisruption }, status)
        val notice = assertNotNull(journey.notices.firstOrNull { it.title == "Planned work at Bank" })
        assertTrue("From Monday 20 October 2025" in notice.detail)
        assertTrue(journey.legs.any { it.id == notice.leg && it.line == "Northern" })
    }

    /** Flagged, with nothing said: no notice, and still not folded in with other buses. */
    @Test fun noWordsNoNotice() {
        for (nothing in listOf("", """, "disruptions":[]""", """, "disruptions":[{"category":"PlannedWork","type":"lineInfo","description":" "}]""")) {
            val journey = noticed(bus(nothing))
            assertTrue(journey.notices.isEmpty())
            assertTrue(journey.hasDisruption)
        }
    }

    @Test fun otherKindsAreNamedForWhatTheyAre() {
        fun title(category: String) =
            noticed(bus(""", "disruptions":[{"category":"$category","type":"lineInfo","description":"Buses are on diversion."}]""")).notices.firstOrNull()?.title
        assertEquals("Disruption on the 73", title("RealTime"))
        assertEquals("Notice for the 73", title("Information"))
    }

    /** TfL sends one message several times, once for each stop it touches. */
    @Test fun oneMessageOnce() {
        val entry = """{"category":"PlannedWork","type":"lineInfo","description":"$roadClosed"}"""
        assertEquals(1, noticed(bus(""", "disruptions":[$entry,$entry]""")).notices.size)
    }

    /**
     * The network's status knows which stretch of a tube line is hit. Its silence about this ride
     * stands; without it, the journey's own words are all there is.
     */
    @Test fun theNetworkStatusSpeaksForTheTube() {
        val tube = bus(""", "disruptions":[{"category":"RealTime","type":"lineInfo","description":"Jubilee Line: Minor delays between Wembley Park and Stanmore."}]""", "tube", "Jubilee")
        assertTrue(noticed(tube, NetworkStatus(emptyList(), emptyList())).notices.isEmpty())
        assertTrue(noticed(tube, linesChecked = false).notices.isEmpty(), "still on its way")
        assertEquals(listOf("Disruption on the Jubilee"), noticed(tube).notices.map { it.title })
    }

    /** The search says it as soon as TfL's routes are in, and what TfL says of a tube line once the status never comes. */
    @Test fun aSearchSaysWhatCameWithItsRoutes() = runTest {
        val query = JourneyQuery(Place(name = "King's Cross", coordinate = Coordinate(51.53, -0.12)), Place(name = "Newington Green", coordinate = Coordinate(51.55, -0.08)), TimeMode.LeaveNow)
        suspend fun titles(mode: String, line: String): List<String> {
            val http = HTTP({ request ->
                if ("/Journey/" in request.url) HttpResponse(200, reply(work, mode, line).encodeToByteArray()) else HttpResponse(500, ByteArray(0))
            }, "test")
            val settings = AppSettings(build = BuildDefaults()).apply { disabledProviders = setOf(ProviderID.transitous) }
            val model = SearchModel(http, GoogleUsage(InMemoryKeyValueStore()), NetworkStatusCache())
            model.search(query, settings)
            return model.state.value.journeys.flatMap { it.notices }.map { it.title }
        }
        assertEquals(listOf("Planned work on the 73"), titles("bus", "73"))
        assertEquals(listOf("Planned work on the Jubilee"), titles("tube", "Jubilee"))
    }

    /** Two sources' copies of one ride: whichever leads, what TfL said about it stays. */
    @Test fun mergingKeepsTheWords() {
        val first = bus("").copy(hasDisruption = false)
        val second = bus(work).copy(sources = listOf(SourceTag(ProviderID.tfl, "Less walking")))
        val merged = JourneyMerger.merge(listOf(second, first)).single()
        assertTrue(merged.hasDisruption)
        assertEquals(listOf(roadClosed), merged.legs.first().reports.map { it.detail })
    }

    /** A kept copy of a search has them, and one written before rides carried them still opens. */
    @Test fun aKeptCopyHasTheWordsAndOlderCopiesOpen() {
        val query = JourneyQuery(Place(name = "a", coordinate = Coordinate(51.5, -0.1)), Place(name = "b", coordinate = Coordinate(51.6, -0.1)), TimeMode.LeaveNow)
        val journey = bus(work)
        val text = Snapshot.encode(Snapshot.Search(query, emptyMap(), listOf(journey), false, journey.departure))
        assertEquals(journey.legs[0].reports, Snapshot.decodeSearch(text)!!.journeys[0].legs[0].reports)
        val older = text.replace(Regex(""","reports":\[[^\]]*]"""), "")
        assertTrue("reports" !in older)
        assertEquals(emptyList(), Snapshot.decodeSearch(older)!!.journeys[0].legs[0].reports)
    }
}
