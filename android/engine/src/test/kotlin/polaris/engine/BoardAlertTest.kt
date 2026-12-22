package polaris.engine

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals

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

    @Test fun aStatusForAStretchItCantPlaceStaysOnTheBoard() {
        val words = "Central Line: Severe delays between White City and Ealing Broadway while we fix a signal failure. GOOD SERVICE on the rest of the line."
        // Through the stretch, and inside it without touching either end: without the line's station
        // order the two can't be told from a ride elsewhere, so the alert stays on all three.
        for (leg in listOf(
            ride("White City", "Ealing Broadway", listOf("East Acton", "North Acton", "West Acton")),
            ride("North Acton", "West Acton", emptyList()),
            ride("Holborn", "Oxford Circus", listOf("Tottenham Court Road")),
        )) {
            assertEquals(1, DepartureProvider.parseBoard(stopTimes(leg, words), leg).alerts.size, leg.fromName)
        }
    }

    /** A closed stop is not the line's status, so TfL's word on the line doesn't hide it. */
    @Test fun aStopsOwnAlertShowsBesideTheLinesStatus() {
        val delays = ServiceNotice(title = "Minor delays on the Jubilee", detail = "Train cancellations.",
            severity = ServiceNotice.Severity.delays, source = ProviderID.tfl, leg = "ride")
        val board = DepartureBoard("Stop", emptyList(), alerts = listOf(
            ServiceAlert("Jubilee line: minor delays"), ServiceAlert("Train cancellations"), ServiceAlert("No lift to platform 3"),
        ))
        assertEquals("Jubilee line: minor delays", board.alert(emptyList(), "Jubilee")?.header)
        assertEquals("No lift to platform 3", board.alert(listOf(delays), "Jubilee")?.header)
        // A bus's number is a word, not any digit in one.
        val bus = DepartureBoard("Stop", emptyList(), alerts = listOf(ServiceAlert("Stop closed until 17 March")))
        assertEquals("Stop closed until 17 March", bus.alert(listOf(delays), "7")?.header)
    }
}
