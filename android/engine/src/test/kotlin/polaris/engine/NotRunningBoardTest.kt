package polaris.engine

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Trains through a stretch TfL reports with no service, struck from a ride's departures while that
 * report is fresh. The report is the recorded one: the District between Earl's Court and Edgware
 * Road. From NotRunningTests.swift.
 */
class NotRunningBoardTest {
    private val morning = Instant.parse("2026-11-09T12:00:00Z")
    private val status = NetworkStatus.parse(Fixtures.bytes("tfl-line-status-detail.json"), "[]".toByteArray())
    private val through = listOf("High Street Kensington", "Notting Hill Gate", "Bayswater", "Paddington")
    private val leg = Leg(mode = LegMode.tube, line = "District", fromName = "Earl's Court", toName = "Edgware Road",
        departure = morning, arrival = morning.plusSeconds(900), path = listOf(Coordinate(51.4914, -0.1934), Coordinate(51.5199, -0.1679)))

    private fun stopTime(line: String, minutes: Long, via: List<String>): String {
        val at = morning.plusSeconds(minutes * 60)
        val calls = via.map { it to Coordinate(51.5000, -0.1900) } + ("Edgware Road" to leg.path.last())
        val stops = calls.joinToString(",") { (name, at) -> """{"name":"$name","lat":${at.latitude},"lon":${at.longitude},"arrival":"${morning.plusSeconds(minutes * 60 + 900)}"}""" }
        return """{"tripId":"$line-$minutes","routeShortName":"$line","mode":"SUBWAY","headsign":"Edgware Road","realTime":false,
            "place":{"name":"Earl's Court","lat":51.4914,"lon":-0.1934,"departure":"$at","scheduledDeparture":"$at"},"nextStops":[$stops]}"""
    }

    /** Two District trains through the stretch, and another line on its own way there. */
    private val answer = """{"stopTimes":[${stopTime("District", 0, through)},${stopTime("Circle", 5, listOf("Victoria"))},${stopTime("District", 10, through)}]}""".toByteArray()

    private fun board(network: NetworkStatus?, checked: Instant? = null, now: Instant = morning) = DepartureProvider.parseBoard(answer, leg, network, checked, now)

    @Test fun trainsThroughTheStretchAreStruck() {
        val board = board(status)
        assertEquals(listOf(true, false, true), board.departures.map { it.isCancelled })
        assertEquals("No service between Earl's Court and Edgware Road while we fix a points failure in the High Street Kensington area", board.planned?.notRunning)
        assertNull(board.departures[1].notRunning)
        // So the page goes for the one that runs.
        val journey = Journey("j", leg.departure, leg.arrival, listOf(leg), emptyList())
        assertEquals("Circle", PlannedTrip.make(journey, TimeMode.LeaveNow, now = morning) { board }.service(leg)?.line)
    }

    @Test fun withoutTfLsStatusTheBoardIsAsBefore() {
        assertTrue(board(null).departures.none { it.isCancelled || it.notRunning != null })
    }

    @Test fun anOldReportIsOnlySaidAndNothingIsStruck() {
        val checked = morning.minusSeconds(60)
        val later = morning.plusSeconds(600)
        val stale = board(status, checked, later)
        // Parsed late, or parsed fresh and left open: the same words.
        for (planned in listOf(stale.departures[0], board(status, checked).asOf(later).departures[0])) {
            assertNull(planned.notRunning)
            assertFalse(planned.isCancelled)
            assertEquals(checked, planned.reportedClosed)
        }
        assertNotNull(board(status, checked).asOf(morning).departures[0].notRunning)
    }

    @Test fun tfLsReasonReadsAsASentence() {
        assertEquals("No service between Rayners Lane and Uxbridge while we fix a signal failure", ServiceNotice.reason(
            "PICCADILLY LINE: No service between Rayners Lane and Uxbridge while we fix a signal failure. Use the Metropolitan line.", firstSentence = true))
        assertEquals("Severe delays at St. Pancras", ServiceNotice.reason("Severe delays at St. Pancras. Use the Northern line.", firstSentence = true), "\"St.\" isn't the end of a sentence")
        assertEquals("No service on this stretch", ServiceNotice.reason("no service on this stretch", firstSentence = false))
    }
}
