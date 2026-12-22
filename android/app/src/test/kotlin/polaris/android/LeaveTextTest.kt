package polaris.android

import polaris.android.journey.LeaveKind
import polaris.android.journey.leaveState
import polaris.engine.Strip
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals

/** "Leave in N min" on the journey page agrees with the waits beside it: the strip's, the list's and the bus's on the map. */
class LeaveTextTest {
    private fun at(time: String) = Instant.parse("2026-11-09T${time}Z")

    @Test fun minutesAreTheOnesLeftAsTheBusBesideItSays() {
        // At the stop, "Leave" is when the bus goes: both say the same number.
        for ((now, due) in listOf("12:00:50" to "12:04:00", "12:00:10" to "12:04:50", "12:02:59" to "12:04:00")) {
            assertEquals(Strip.minutesLeft(at(now), at(due)), leaveState(at(now), at(due)).minutes)
        }
        assertEquals(3, leaveState(at("12:00:50"), at("12:04:00")).minutes)
        assertEquals(LeaveKind.inMinutes, leaveState(at("12:00:50"), at("12:04:00")).kind)
    }

    @Test fun theLastMinuteIsNowAndAnHourIsAClockTime() {
        assertEquals(LeaveKind.now, leaveState(at("12:04:05"), at("12:04:55")).kind)
        assertEquals(LeaveKind.now, leaveState(at("12:05:30"), at("12:04:55")).kind)
        assertEquals(LeaveKind.wasDue, leaveState(at("12:07:00"), at("12:04:55")).kind)
        assertEquals(LeaveKind.at, leaveState(at("12:00:00"), at("13:00:00")).kind)
        assertEquals(LeaveKind.inMinutes, leaveState(at("12:00:59"), at("12:59:00")).kind)
    }

    @Test fun theWarningColourStillGoesBySeconds() {
        assertEquals(true, leaveState(at("12:02:30"), at("12:04:00")).urgent)
        assertEquals(false, leaveState(at("12:01:30"), at("12:04:00")).urgent)
    }
}
