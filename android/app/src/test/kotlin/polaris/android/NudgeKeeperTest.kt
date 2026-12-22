package polaris.android

import polaris.android.trip.NudgeKeeper
import polaris.android.trip.NudgePort
import polaris.engine.TripAlert
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The timed nudges' alarms: one due is never cancelled before it fires, one due and never shown is
 * posted in the process (once), one taken out of the plan before its time is cancelled, and a trip
 * started before notifications were allowed gets its alarms when they are.
 */
class NudgeKeeperTest {
    private var now = Instant.parse("2026-11-16T06:30:00Z")
    private fun at(seconds: Long) = Instant.parse("2026-11-16T06:30:00Z").plusSeconds(seconds)
    private fun getOff(id: String, seconds: Long) = TripAlert(id, at(seconds), TripAlert.Kind.GetOff("Baker Street", TripAlert.Then.Walk("Canary Wharf")))

    private class Port : NudgePort {
        override var allowed = true
        val alarms = mutableMapOf<String, Instant>()
        val cancelled = mutableListOf<String>()
        val posted = mutableListOf<String>()
        val showing = mutableSetOf<String>()
        override fun setAlarm(alert: TripAlert) { alarms[alert.id] = alert.date }
        override fun cancelAlarm(id: String) { cancelled += id; alarms.remove(id) }
        override fun post(alert: TripAlert) { posted += alert.id; showing += alert.id }
        override fun takeBack(id: String) { showing -= id }
        override fun isShowing(id: String) = id in showing
    }

    private val port = Port()
    private val keeper = NudgeKeeper(port) { now }

    @Test fun aNudgeAtItsTimeIsNotCancelledButPostedOnce() {
        keeper.schedule(listOf(getOff("getoff.1", 60), getOff("getoff.3", 900)))
        assertEquals(setOf("getoff.1", "getoff.3"), port.alarms.keys)
        // Its time passes; the plan drops it (as TripAlerts.plan does) before the inexact alarm came.
        now = at(62)
        keeper.schedule(listOf(getOff("getoff.3", 900)))
        assertEquals(listOf("getoff.1"), port.posted)
        assertTrue("getoff.3" in port.alarms, "the later nudge's alarm was cancelled")
        // Looking again posts nothing more.
        now = at(64)
        keeper.schedule(listOf(getOff("getoff.3", 900)))
        assertEquals(listOf("getoff.1"), port.posted)
    }

    @Test fun aNudgeTakenOutBeforeItsTimeIsCancelledNotPosted() {
        keeper.schedule(listOf(getOff("getoff.1", 300)))
        now = at(100)
        keeper.schedule(emptyList())
        assertEquals(listOf("getoff.1"), port.cancelled)
        assertTrue(port.posted.isEmpty())
    }

    @Test fun aNudgeItsAlarmAlreadyShowedIsNotPostedAgain() {
        keeper.schedule(listOf(getOff("getoff.1", 60)))
        now = at(61)
        keeper.shown("getoff.1")
        keeper.schedule(emptyList())
        assertTrue(port.posted.isEmpty())
    }

    /** Seen near your stop before the timetable says: told now, and its timed one doesn't come as well. */
    @Test fun aNudgeOnSeeingYourStopTakesTheTimedOnesPlace() {
        keeper.schedule(listOf(getOff("getoff.1", 600)))
        now = at(300)
        keeper.now(getOff("getoff.now.1", 300).copy(replaces = "getoff.1"))
        assertEquals(listOf("getoff.now.1"), port.posted)
        assertTrue("getoff.1" !in port.alarms, "the timed one is still set")
        // The plan leaves it out from then on, and its time coming says nothing more.
        keeper.schedule(emptyList())
        now = at(601)
        keeper.schedule(emptyList())
        assertNull(keeper.fire("getoff.1"))
        assertEquals(listOf("getoff.now.1"), port.posted)
    }

    /** On time, the timed one has only just come: seeing the stop a moment later isn't said again. Long after it, it is. */
    @Test fun seeingYourStopJustAfterItsTimedNudgeSaysNothingMore() {
        keeper.schedule(listOf(getOff("getoff.1", 60)))
        now = at(60)
        assertEquals("getoff.1", keeper.fire("getoff.1")?.id)
        now = at(100)
        keeper.now(getOff("getoff.now.1", 100).copy(replaces = "getoff.1"))
        assertTrue(port.posted.isEmpty())
        // A bus that was held up: the first was minutes too early to act on.
        now = at(60 + 6 * 60)
        keeper.now(getOff("getoff.now.1", 420).copy(replaces = "getoff.1"))
        assertEquals(listOf("getoff.now.1"), port.posted)
    }

    @Test fun anAlarmForANudgeMovedOrTakenBackShowsNothing() {
        keeper.schedule(listOf(getOff("getoff.1", 60), getOff("getoff.3", 900)))
        now = at(60)
        // Held up: due five minutes later than its alarm was set for.
        keeper.schedule(listOf(getOff("getoff.1", 360), getOff("getoff.3", 900)))
        assertNull(keeper.fire("getoff.1"))
        assertEquals(at(360), port.alarms["getoff.1"])
        now = at(360)
        assertEquals(at(360), keeper.fire("getoff.1")?.date)
        assertNull(keeper.fire("getoff.1"), "shown twice")
        // Taken back (a step undone, say) with its alarm already on the way.
        keeper.schedule(emptyList())
        assertNull(keeper.fire("getoff.3"))
    }

    @Test fun aNudgeLongPastIsNotPosted() {
        keeper.schedule(listOf(getOff("getoff.1", 60)))
        now = at(60 + 20 * 60)
        keeper.schedule(emptyList())
        assertTrue(port.posted.isEmpty())
    }

    /** Carried past the stop: "get off next" goes from the shade, and neither its alarm nor a later look brings it back. */
    @Test fun passedTheStopTakesBackItsGetOffNudge() {
        val passed = TripAlert("overshot.1", at(0), TripAlert.Kind.Passed("Baker Street"), ends = "getoff.1")
        keeper.schedule(listOf(getOff("getoff.1", 60)))
        now = at(62)
        keeper.schedule(emptyList())
        assertEquals(setOf("getoff.1"), port.showing)
        keeper.now(passed)
        assertEquals(setOf("overshot.1"), port.showing)
        keeper.apply()
        assertEquals(listOf("getoff.1", "overshot.1"), port.posted)
        // Past it before the nudge was due: its alarm goes, and leaving the plan late doesn't post it.
        keeper.cancelAll()
        port.showing.clear()
        port.posted.clear()
        keeper.schedule(listOf(getOff("getoff.1", 100)))
        keeper.now(passed)
        assertTrue(port.alarms.isEmpty())
        now = at(103)
        keeper.schedule(emptyList())
        assertNull(keeper.fire("getoff.1"))
        assertEquals(listOf("overshot.1"), port.posted)
    }

    @Test fun startedRefusedThenAllowedTheAlarmsAreSet() {
        port.allowed = false
        keeper.schedule(listOf(getOff("getoff.1", 600), getOff("leave", 120)))
        assertTrue(port.alarms.isEmpty())
        port.allowed = true
        keeper.apply()
        assertEquals(setOf("getoff.1", "leave"), port.alarms.keys)
    }

    @Test fun endingCancelsEveryAlarmSet() {
        keeper.schedule(listOf(getOff("getoff.1", 600), getOff("leave", 120)))
        keeper.cancelAll()
        assertTrue(port.alarms.isEmpty())
    }

    /**
     * Android delivers an inexact alarm anywhere in a window of 75% of the time to it, after the
     * time asked. Asked early enough, the window ends at the nudge's time; each early delivery asks
     * again for what is left, so it closes in on the time and never comes late.
     */
    @Test fun alarmsAreAskedEarlySoTheirWindowEndsAtTheNudge() {
        val due = at(25 * 60)
        var t = at(0)
        var steps = 0
        while (true) {
            val ask = polaris.android.trip.TripNoticePlan.alarmAsk(t, due) ?: break
            // The latest Android may deliver it is never after the nudge.
            val latest = ask.plusMillis((java.time.Duration.between(t, ask).toMillis() * 0.75).toLong())
            assertTrue(!latest.isAfter(due.plusSeconds(1)), "could come at $latest, after $due")
            // The earliest it may come: asked again from there.
            t = ask
            steps += 1
            assertTrue(steps < 12, "never closes in")
        }
        // Within a minute of it: posted, not asked again.
        assertTrue(java.time.Duration.between(t, due).seconds <= 60)
    }

    /** A nudge shown, then planned again for later (a tap back to an earlier step): it is shown again at its new time. */
    @Test fun aNudgePlannedAgainAfterItShowedComesAgain() {
        keeper.schedule(listOf(getOff("getoff.1", 60)))
        now = at(62)
        keeper.schedule(emptyList())
        assertEquals(listOf("getoff.1"), port.posted)
        port.showing.clear()
        keeper.schedule(listOf(getOff("getoff.1", 600)))
        assertTrue("getoff.1" in port.alarms, "not set again")
        now = at(602)
        keeper.schedule(emptyList())
        assertEquals(listOf("getoff.1", "getoff.1"), port.posted)
    }

    /** What an alarm does when it comes: asked again while early, dropped when long late or already shown, otherwise posted. */
    @Test fun anAlarmLateOrAlreadyShownPostsNothing() {
        val plan = polaris.android.trip.TripNoticePlan
        val now = at(0)
        // Six minutes late (the process was gone, the phone asleep): nothing.
        assertEquals(polaris.android.trip.TripNoticePlan.AlarmAction.Drop, plan.onAlarm(now, at(-6 * 60), shownHere = false, showing = false))
        assertEquals(polaris.android.trip.TripNoticePlan.AlarmAction.Post, plan.onAlarm(now, at(-30), shownHere = false, showing = false))
        // Already up, or already shown in this process: not again.
        assertEquals(polaris.android.trip.TripNoticePlan.AlarmAction.Drop, plan.onAlarm(now, at(-30), shownHere = false, showing = true))
        assertEquals(polaris.android.trip.TripNoticePlan.AlarmAction.Drop, plan.onAlarm(now, at(-30), shownHere = true, showing = false))
        // Early: asked again, unless it was already shown here.
        assertEquals(polaris.android.trip.TripNoticePlan.AlarmAction.Rearm, plan.onAlarm(now, at(10 * 60), shownHere = false, showing = false))
        assertEquals(polaris.android.trip.TripNoticePlan.AlarmAction.Drop, plan.onAlarm(now, at(10 * 60), shownHere = true, showing = false))
    }
}
