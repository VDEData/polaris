package polaris.android.trip

import polaris.engine.ReplanMessage
import polaris.engine.SavedTrip
import polaris.engine.TripCard
import java.time.Duration
import java.time.Instant

/** The notification's decisions, apart from its words, so they are tested on the JVM. */
object TripNoticePlan {
    data class Plan(val offerActions: Boolean, val endAction: Boolean, val timeoutMillis: Long)

    /**
     * Switch and Keep my route only with a faster way, and then no End beside them (End isn't one
     * tap from Switch). The notification times out when the trip would be stale (half an hour
     * past its arrival), so with the process gone it doesn't sit counting below zero.
     */
    fun of(card: TripCard, now: Instant): Plan {
        val offer = card.replan is ReplanMessage.Faster
        val stale = card.arrival.plusSeconds(SavedTrip.STALE_AFTER.toLong())
        return Plan(offer, !offer, Duration.between(now, stale).toMillis().coerceAtLeast(60_000))
    }

    /** Post again only when what's shown changes (the card is already to the minute and to the distance shown). */
    fun changed(shown: TripCard?, card: TripCard): Boolean = shown != card

    /**
     * When to ask for a nudge's alarm. Android delivers an inexact alarm anywhere in a window of
     * 75% of the time to it, after the time asked, so asking at the time itself could bring it
     * many minutes late. Asked this early the window ends at the nudge; delivered early, it is asked
     * again for what is left. Null within a minute of it: post it.
     */
    fun alarmAsk(now: Instant, due: Instant): Instant? {
        val left = Duration.between(now, due).toMillis()
        if (left <= 60_000) return null
        return now.plusMillis((left / 1.75).toLong())
    }

    enum class AlarmAction { Rearm, Post, Drop }

    /**
     * What a nudge's alarm does when it comes: asked again while more than a minute early; dropped
     * when more than [NudgeKeeper.LATE_SECONDS] late (as the keeper drops one), when it is already
     * showing, or when it was already shown in this process; otherwise posted.
     */
    fun onAlarm(now: Instant, due: Instant, shownHere: Boolean, showing: Boolean): AlarmAction = when {
        shownHere -> AlarmAction.Drop
        alarmAsk(now, due) != null -> AlarmAction.Rearm
        Duration.between(due, now).seconds > NudgeKeeper.LATE_SECONDS -> AlarmAction.Drop
        showing -> AlarmAction.Drop
        else -> AlarmAction.Post
    }

    /** Each nudge's own alarm, so a re-plan replaces exactly the ones it moves. */
    fun alarmRequest(alertId: String): Int = 1000 + (alertId.hashCode() and 0xFFFF)
}

/** What the nudge keeper needs from Android: alarms, the alerts channel, and whether it may post. */
interface NudgePort {
    val allowed: Boolean
    fun setAlarm(alert: polaris.engine.TripAlert)
    fun cancelAlarm(id: String)
    fun post(alert: polaris.engine.TripAlert)
    fun takeBack(id: String)
    fun isShowing(id: String): Boolean
}

/**
 * The timed nudges' alarms. The trip hands over its plan each time it changes; a nudge leaves the
 * plan once its time has come (TripAlerts.plan keeps one only while it is ahead). So:
 * - one leaving the plan before its time is cancelled;
 * - one leaving it at or after its time is due: its alarm is left to fire, and if it hasn't shown
 *   it is posted here, once (the inexact alarm may come minutes later, or not while the app runs);
 * - the rest get their alarms (re-set in place when their time moves).
 * A plan handed over before notifications were allowed is kept, and [apply] sets it once they are.
 */
class NudgeKeeper(private val port: NudgePort, private val clock: () -> java.time.Instant) {
    private var planned: List<polaris.engine.TripAlert> = emptyList()
    private var set: Map<String, polaris.engine.TripAlert> = emptyMap()
    /** The ones shown (or too late to be), and when. */
    private val done = mutableMapOf<String, java.time.Instant>()

    fun schedule(alerts: List<polaris.engine.TripAlert>) {
        // A nudge that was set and has dropped out stays in view until it is settled here.
        val dropped = set.values.filter { old -> alerts.none { it.id == old.id } }
        planned = alerts
        apply(dropped)
    }

    fun apply(dropped: List<polaris.engine.TripAlert> = emptyList()) {
        if (!port.allowed) return
        val now = clock()
        for (old in dropped) {
            if (old.date > now) port.cancelAlarm(old.id) else postIfDue(old, now)
        }
        planned.filter { it.date <= now.plusSeconds(1) }.forEach { postIfDue(it, now) }
        val ahead = planned.filter { it.date > now.plusSeconds(1) }
        // Planned again well ahead (a step back): shown again at its new time. Not one within two
        // minutes, which its alarm may already have shown a little early.
        ahead.filter { java.time.Duration.between(now, it.date).seconds > 120 }.forEach { done.remove(it.id) }
        ahead.forEach(port::setAlarm)
        set = ahead.associateBy { it.id }
    }

    /**
     * Said now, on something seen rather than at a time: near your stop, or past it. The timed one it
     * [polaris.engine.TripAlert.replaces] doesn't come as well, and if that one has only just shown,
     * this would be the same words twice.
     */
    fun now(alert: polaris.engine.TripAlert) {
        if (!port.allowed) return
        val now = clock()
        val timed = alert.replaces
        if (timed != null) {
            port.cancelAlarm(timed)
            val said = done[timed]
            if (said != null && java.time.Duration.between(said, now).seconds <= JUST_SAID_SECONDS) return
            done[timed] = now
        }
        // Not true any more: gone from the shade, and not to come back on a later look or by its alarm.
        alert.ends?.let { over ->
            port.cancelAlarm(over)
            port.takeBack(over)
            done[over] = now
        }
        port.post(alert)
    }

    /**
     * An alarm for [id] has come: the nudge to show, as it is planned now, or null when there is none.
     * It may have shown already, been taken back, or moved later (a bus held up), in which case its
     * alarm is set again for its new time.
     */
    fun fire(id: String): polaris.engine.TripAlert? {
        if (id in done) return null
        val now = clock()
        val alert = planned.firstOrNull { it.id == id } ?: return null
        if (java.time.Duration.between(now, alert.date).seconds > 60) return null
        shown(id)
        return alert
    }

    /** Its alarm showed it. */
    fun shown(id: String) { done[id] = clock() }

    private fun postIfDue(alert: polaris.engine.TripAlert, now: java.time.Instant) {
        if (alert.id in done) return
        done[alert.id] = now
        // Long past (the phone was off, the process stopped): saying it now would mislead.
        if (java.time.Duration.between(alert.date, now).seconds > LATE_SECONDS) return
        if (!port.isShowing(alert.id)) port.post(alert)
        // Shown here: its alarm, still pending or not, would only show it again.
        port.cancelAlarm(alert.id)
    }

    fun wasShown(id: String) = id in done

    fun cancelAll() {
        (set.keys + planned.map { it.id }).forEach(port::cancelAlarm)
        set = emptyMap()
        planned = emptyList()
        done.clear()
    }

    companion object {
        /** A nudge more than this late isn't shown. */
        const val LATE_SECONDS = 5 * 60L
        /** Seeing your stop this soon after its timed nudge needs no second one. */
        const val JUST_SAID_SECONDS = 2 * 60L
    }
}
