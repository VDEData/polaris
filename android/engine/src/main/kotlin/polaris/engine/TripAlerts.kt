package polaris.engine

import java.time.Instant
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

// Ported from Polaris/Services/TripAlerts.swift (the plan, not the delivery) and the Live
// Activity's state in Polaris/Engine/LiveTrip.swift. iOS words both in Swift; on Android each is
// the facts it says, worded by the app.

/**
 * One nudge during a trip. [replaces] is the timed one it says sooner, which then needn't come;
 * [ends] is the timed one that isn't true any more once this is said.
 */
data class TripAlert(val id: String, val date: Instant, val kind: Kind, val replaces: String? = null, val ends: String? = null) {
    sealed interface Kind {
        /** "Get off at [stop] next", then [then]. */
        data class GetOff(val stop: String, val then: Then) : Kind
        /** "Passed [stop]?": get off at the next one, and Go finds a way from there. */
        data class Passed(val stop: String) : Kind
        /** A trip set for later is coming up: open Polaris for Go to follow it, the [departure] [line] first. */
        data class Follow(val departure: Instant, val line: String, val from: String) : Kind
        /** "Time to leave": walk [walkSeconds] to [from] for the [departure] [line]. [platform] is the stop's letter where it isn't the ride's own stop. */
        data class Leave(val walkSeconds: Double, val from: String, val departure: Instant, val line: String, val platform: String? = null) : Kind
    }

    sealed interface Then {
        /** "Then the [line] at [at] from [from]." ([at] is null past what the boards know.) */
        data class Ride(val line: String, val at: Instant?, val from: String) : Then
        /** "Then it's a short walk to [destination]", or its minutes where it's a longer one ([seconds]). */
        data class Walk(val destination: String, val seconds: Double? = null) : Then
        /** "You'll be at [destination]": the ride ends there. */
        data class There(val destination: String) : Then
    }
}

/** Where a trip's alerts go: the system's notifications, or a test's list. */
interface TripAlertScheduling {
    /** Makes these the trip's pending alerts, in place of any before. */
    fun schedule(alerts: List<TripAlert>)
    /** Removes every pending trip alert. */
    fun cancel()
    /** Shows a faster way now, with Switch and Keep my route; null takes it back. */
    fun offer(message: ReplanMessage?)
    /** Shows this one now. [schedule] never takes it back; [cancel] does. */
    fun notifyNow(alert: TripAlert)

    /** Nowhere: the trip keeps its alerts to itself. */
    object None : TripAlertScheduling {
        override fun schedule(alerts: List<TripAlert>) {}
        override fun cancel() {}
        override fun offer(message: ReplanMessage?) {}
        override fun notifyNow(alert: TripAlert) {}
    }
}

/**
 * Timed nudges while a trip is live: when to leave, and when to get off. Timed from the trip's
 * re-timed timeline rather than GPS, because there is no fix underground.
 */
object TripAlerts {
    /**
     * The alerts still to come, from the leg you're on. A new one needs a little notice; one
     * already pending ([pending]) stays until its time, since dropping it moments early would mean
     * it never fires.
     */
    fun plan(timeline: TripTimeline, index: Int, log: TripLog, destination: String, now: Instant, pending: Set<String> = emptySet()): List<TripAlert> {
        val due = { id: String, date: Instant, lead: Double -> date > now.plusSeconds(if (id in pending) 0.0 else lead) }
        val journey = timeline.journey
        val alerts = mutableListOf<TripAlert>()
        for ((offset, leg) in journey.legs.withIndex()) {
            if (offset < index || !leg.mode.isTransit || log.ended[offset] != null) continue
            // A ride you aren't on, past what its departures cover: there's no saying when it gets in.
            if (timeline.steps.getOrNull(offset)?.isEstimate == true && log.boardings[offset] == null) continue
            val getOff = leg.arrival.plusSeconds(-lead(leg.duration))
            if (due("getoff.$offset", getOff, 30.0) && leg.duration >= SHORTEST_RIDE) {
                alerts += TripAlert("getoff.$offset", getOff, TripAlert.Kind.GetOff(leg.toName, then(timeline, offset, destination)))
            }
        }
        // Set for later: Go follows you from an hour before the first ride. A sleeping phone can't start
        // following by itself, so it says it's time to open Polaris.
        val first = journey.legs.indexOfFirst { it.mode.isTransit }
        val service = timeline.steps.getOrNull(first)?.service
        // Its own stop's name and line: another of your lines may leave from the next stop along.
        val elsewhere = first >= 0 && service?.otherStop(journey.legs[first]) != null
        val from = service?.stopName?.takeIf { elsewhere && it.isNotEmpty() } ?: journey.legs.getOrNull(first)?.fromName.orEmpty()
        if (first >= 0 && index <= first && log.boardings.isEmpty() && log.ended.isEmpty()) {
            val leaves = timeline.steps[first].departure
            val follow = leaves.plusSeconds(-FOLLOW_LEAD)
            if (due("follow", follow, 0.0)) alerts += TripAlert("follow", follow, TripAlert.Kind.Follow(leaves, line(timeline, first), from))
        }
        // Started early: say when to set off for the first ride. Not for a guess at one, past what its
        // departures cover: there's nothing at that time to leave for.
        val walk = journey.legs.firstOrNull()
        val ride = journey.legs.getOrNull(first)?.takeUnless { timeline.steps[first].isEstimate }
        // A minute's notice before you must set off: the walk and the platform time before the train,
        // or the plan's own start if that's sooner.
        val mustLeave = ride?.let { r -> walk?.let { w -> r.departure.plusSeconds(-(w.duration + Connection.platformTime(r.mode))) } }
        val leaveAt = minOf(journey.departure, mustLeave ?: journey.departure).plusSeconds(-60.0)
        if (index == 0 && log.ended[0] == null && walk != null && walk.mode == LegMode.walk && ride != null && due("leave", leaveAt, 2 * 60.0)) {
            alerts += TripAlert("leave", leaveAt, TripAlert.Kind.Leave(walk.duration, from, ride.departure, line(timeline, first), service?.platform?.takeIf { elsewhere }))
        }
        return alerts
    }

    /** The line of the ride at [index], by the one you'll really catch. */
    private fun line(timeline: TripTimeline, index: Int): String =
        timeline.steps[index].service?.line?.ifEmpty { null } ?: Replan.ride(timeline.journey.legs[index])

    /** How long before a ride gets in to say so: long enough to get up and to the doors, and less on a ride of a stop or two. */
    fun lead(ride: Double): Double = min(90.0, max(45.0, ride * 0.4))

    /** What comes after the ride at [index]: the next ride (by the line you'll really catch), a walk, or being there. */
    fun then(timeline: TripTimeline, index: Int, destination: String): TripAlert.Then {
        val legs = timeline.journey.legs
        val next = legs.indices.drop(index + 1).firstOrNull { legs[it].mode.isTransit }
        if (next != null) {
            val step = timeline.steps[next]
            return TripAlert.Then.Ride(line(timeline, next), if (step.isEstimate) null else step.departure, legs[next].fromName)
        }
        val walk = legs.getOrNull(index + 1) ?: return TripAlert.Then.There(destination)
        return TripAlert.Then.Walk(destination, walk.duration.takeIf { it >= LONG_WALK })
    }

    /** Worth sending again: a different set, or one moved by a minute or more. */
    fun differ(a: List<TripAlert>, b: List<TripAlert>): Boolean {
        if (a.size != b.size) return true
        return a.zip(b).any { (x, y) -> x.id != y.id || x.kind != y.kind || abs(x.date since y.date) >= 60 }
    }

    /** What to hand over: alerts still more than a second away. One due by then has been shown, or is about to be. */
    fun toAdd(alerts: List<TripAlert>, now: Instant): List<TripAlert> = alerts.filter { (it.date since now) > 1 }

    /** Every id a trip's timed alerts can have, for taking them all back. */
    val allIds: List<String> get() = listOf("leave", "follow") + (0 until 40).map { "getoff.$it" }
    /** The ones shown at once. Their own ids, so a new plan of the timed ones never takes back a nudge just shown. */
    val immediateIds: List<String> get() = (0 until 40).flatMap { listOf("getoff.now.$it", "overshot.$it") }

    /** Go follows a trip from this long before its first ride. */
    const val FOLLOW_LEAD = 3600.0
    /** A ride shorter than this is over before a nudge could help. */
    const val SHORTEST_RIDE = 90.0
    /** A walk this long at the end is worth its minutes. */
    const val LONG_WALK = 5 * 60.0
}

/**
 * The trip at a glance, where iOS shows its Live Activity (on Android, the ongoing notification):
 * what you're doing, the countdown that matters, and what missing the next ride costs. Kept to
 * what changes by the minute, so a walk's moving estimate doesn't update it every tick.
 */
data class TripCard(
    val step: Step,
    val mode: LegMode,
    /** The line on show (the ride you're on, at, or walking to), raw: the app shortens it. */
    val line: String?,
    val lineColor: RGB?,
    val countdown: Countdown,
    val countdownTo: Instant,
    /** To the minute. */
    val arrival: Instant,
    /** 1-based. */
    val stepNumber: Int,
    val stepCount: Int,
    /** In place of the step's own detail: a faster way, or a long wait for the next ride. */
    val replan: ReplanMessage? = null,
    val miss: Miss? = null,
) {
    sealed interface Step {
        /**
         * "[line] from [from]", "towards [headsign] · platform 2". [platform] is as the source gives it
         * ("2", "C"); [bus] says it's a stop. [gone]: that one left and Go is asking whether you got on
         * it; [missed]: it left without you. [leftLine]: that one's line, raw, where its time alone wouldn't say which.
         * [sooner]: a bus to take before this one.
         */
        data class Waiting(
            val from: String, val headsign: String?, val platform: String?, val bus: Boolean = false,
            val gone: Instant? = null, val missed: Instant? = null, val leftLine: String? = null, val sooner: Sooner? = null,
        ) : Step
        /**
         * "[line] to [to]", "On the 06:30, get off at [to]" or "[stops] stops, get off at [to]". [stops] is
         * a guess when [estimated]. [next]: a fix or the vehicle itself shows your stop is the next one.
         * [passed]: it has carried on past your stop with you.
         */
        data class Riding(
            val to: String, val yours: Instant?, val stops: Int?,
            val estimated: Boolean = false, val next: Boolean = false, val passed: Boolean = false,
        ) : Step
        /** "Walk to [stop]", "[line] from platform 2" or "[line] towards [towards]"; [change] when it's all inside one station. */
        data class WalkToRide(val stop: String, val platform: String?, val towards: String, val bus: Boolean = false, val change: Boolean = false) : Step
        /** "Walk to [destination]", with the distance left (or the walk's minutes when there's no fix). */
        data class WalkToEnd(val destination: String, val metres: Double?, val minutes: Double) : Step
        /** "You've arrived" at [destination]. */
        data class There(val destination: String) : Step
    }

    /** A bus that comes before yours and gets there [minutes] sooner. [at] is to the minute, so a second either way isn't a new card. */
    data class Sooner(
        val line: String,
        /** One of your own line's, sooner than the one you were going for. */
        val isEarlier: Boolean,
        val at: Instant,
        val minutes: Int,
        /** The other stop it leaves from, by its letter where it has one; both null at the one you're at. */
        val platform: String? = null,
        val stop: String? = null,
    )

    /** [next] counts to the one after a ride that left without you, or that you may be on. */
    @Suppress("EnumEntryName")
    enum class Countdown { leaves, next, getOff, arrive }

    /** If you miss the ride you're heading for. */
    data class Miss(
        val nextDeparture: Instant,
        /** Its line when it isn't yours. */
        val nextLine: String?,
        val cost: Int?,
        val costIsFloor: Boolean,
        /** "11:52 GWR": the later change it costs you, or the next one you'd still make. */
        val connection: Pair<Instant, String>?,
        val losesConnection: Boolean,
    ) {
        /** Worth running for: it costs you a change, or a lot of time. */
        val isCostly: Boolean get() = losesConnection || costIsFloor || (cost ?: 0) >= 10
    }
}

/** Where the trip at a glance goes: the ongoing notification, or a test's record. */
interface TripPresenter {
    /** Shows the trip. [adopt]: a trip picked up after the app was stopped, whose card may still be up. */
    fun start(destination: String, card: TripCard, adopt: Boolean)
    fun update(card: TripCard)
    fun end()

    object None : TripPresenter {
        override fun start(destination: String, card: TripCard, adopt: Boolean) {}
        override fun update(card: TripCard) {}
        override fun end() {}
    }
}
