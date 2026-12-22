package polaris.engine

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals

/** "N min sooner" is the difference between the two times shown beside it (each to the minute, as the clock shows them), never a rounding of the seconds between. */
class ShownMinutesTest {
    private fun iso(s: String) = Instant.parse("2026-11-16T${s}Z")

    private fun journeyArriving(at: Instant): Journey {
        val leg = Leg(mode = LegMode.tube, line = "Jubilee", fromName = "A", toName = "B", departure = at.plusSeconds(-1200), arrival = at,
            path = listOf(Coordinate(51.5, -0.1), Coordinate(51.51, -0.09)))
        return Journey(departure = leg.departure, arrival = at, legs = listOf(leg), sources = emptyList())
    }

    @Test fun shownMinutesCountWholeClockMinutes() {
        assertEquals(12, Strip.shownMinutes(iso("11:17:10"), iso("11:29:50")))
        assertEquals(13, Strip.shownMinutes(iso("11:17:50"), iso("11:30:10")))
    }

    @Test fun aFasterWaysMinutesMatchTheTwoArrivalsShown() {
        // Arrive 11:29 shown in the header, 11:17 on the offer: 12 min sooner (the seconds give 12.7).
        val timeline = TripTimeline.plan(journeyArriving(iso("11:29:50")))
        val offer = Replan.Offer(journeyArriving(iso("11:17:10")), Replan.Origin(0, "A", Coordinate(51.5, -0.1), iso("11:00:00")), gain = 760.0)
        assertEquals(12, Replan.message(offer, Replan.Reason.Asked, timeline).minutes)
    }

    @Test fun earlyMinutesMatchThePlannedAndNewArrivalsShown() {
        // Planned 11:18 (seconds 11:18:46), now 11:11: 7 min sooner (the seconds give 7.6).
        val timeline = TripTimeline.plan(journeyArriving(iso("11:11:10")))
        val service = Departure(id = "j", line = "Jubilee", mode = LegMode.tube, lineColor = null, headsign = "Stratford", stopName = "A",
            stopCoordinate = Coordinate(51.5, -0.1), scheduled = iso("10:51:10"), expected = iso("10:51:10"), isRealtime = true, isCancelled = false)
        val message = Replan.message(Replan.Status.OtherRide(0, service, by = -456.0), timeline, false) as ReplanMessage.OtherRide
        assertEquals(7, message.minutes)
    }

    /** Beside no clock time it's whole minutes left, as the stop's own board has it: the sign, the control and the bus on the map alike. */
    @Test fun minutesLeftAreWholeOnes() {
        assertEquals(6, Strip.minutesLeft(iso("12:31:50"), iso("12:38:10")))
        assertEquals(1, Strip.minutesLeft(iso("12:31:50"), iso("12:33:49")))
        assertEquals(0, Strip.minutesLeft(iso("12:31:50"), iso("12:32:49")))
        assertEquals(-1, Strip.minutesLeft(iso("12:31:50"), iso("12:31:49")))
    }

    /** Counts beside a time: "27 min to go" with Arrive 12:54 at 12:26 is 28; "in 3 min, at 12:34" at 12:30 is 4. */
    @Test fun countsBesideAClockTimeUseTheShownMinutes() {
        assertEquals(28, Strip.shownMinutes(iso("12:26:40"), iso("12:54:10")))
        assertEquals(4, Strip.shownMinutes(iso("12:30:50"), iso("12:34:00")))
        assertEquals(10, Strip.shownMinutes(iso("13:10:30"), iso("13:20:00")))
    }
}
