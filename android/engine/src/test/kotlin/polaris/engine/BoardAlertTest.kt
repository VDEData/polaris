package polaris.engine

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** A board's own line status, as Transitous relays TfL's, shows only on a ride it's about (Swift's `DepartureHintTests`). */
class BoardAlertTest {
    private val sixPm = Instant.parse("2026-10-31T18:00:00Z")

    /** A stop's departures as Transitous gives them, carrying one line status alert. */
    private fun stopTimes(leg: Leg, description: String): ByteArray {
        val leaves = "2026-10-31T18:00:00Z"
        val stops = (leg.intermediateStops + leg.toName).joinToString(",") {
            """{"name":"$it","lat":0,"lon":0,"arrival":"$leaves"}"""
        }
        return """
            {"stopTimes":[{"place":{"name":"${leg.fromName}","lat":51.5,"lon":-0.1,"departure":"$leaves","scheduledDeparture":"$leaves",
              "alerts":[{"headerText":"Severe Delays","descriptionText":"$description"}]},
             "mode":"SUBWAY","realTime":false,"headsign":"","tripId":"trip-1","routeShortName":"${leg.line}",
             "agencyName":"London Underground","nextStops":[$stops]}]}
        """.trimIndent().toByteArray()
    }

    private fun ride(from: String, to: String, via: List<String>) =
        Leg(mode = LegMode.tube, line = "Central", fromName = from, toName = to, departure = sixPm,
            arrival = sixPm.plusSeconds(600), intermediateStops = via)

    @Test fun aStatusForAnotherStretchIsntOnTheBoard() {
        val words = "Central Line: Severe delays between White City and Ealing Broadway while we fix a signal failure. GOOD SERVICE on the rest of the line."
        val holborn = ride("Holborn", "Oxford Circus", listOf("Tottenham Court Road"))
        val west = ride("White City", "Ealing Broadway", listOf("East Acton", "North Acton", "West Acton"))
        // On the part TfL says is running well, the stretch's status isn't this ride's.
        assertTrue(DepartureProvider.parseBoard(stopTimes(holborn, words), holborn).alerts.isEmpty())
        assertEquals(1, DepartureProvider.parseBoard(stopTimes(west, words), west).alerts.size)
        // Without the rest of the line described, it can't be placed: it stays.
        val unplaced = "Central Line: Severe delays between White City and Ealing Broadway while we fix a signal failure."
        assertEquals(1, DepartureProvider.parseBoard(stopTimes(holborn, unplaced), holborn).alerts.size)
    }
}
