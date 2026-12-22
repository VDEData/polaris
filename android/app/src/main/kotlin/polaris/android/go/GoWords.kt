package polaris.android.go

import android.content.res.Resources
import polaris.android.R
import polaris.android.ui.Clock
import polaris.engine.Connection
import polaris.engine.Departure
import polaris.engine.IfMissed
import polaris.engine.Leg
import polaris.engine.LegMode
import polaris.engine.LiveTrip
import polaris.engine.Replan
import polaris.engine.ReplanMessage
import polaris.engine.Strip
import polaris.engine.TripAlert
import polaris.engine.TripAlerts
import polaris.engine.TripCard
import polaris.engine.Waited
import polaris.engine.otherStop
import polaris.android.ui.shortLineName
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max

/**
 * Go's words, from the app's resources, for the sheet, the banner and the notification alike, so
 * they never disagree (iOS keeps one source in `Replan.Message` for the same reason). Plain
 * functions of [Resources], so the notification uses them without a screen.
 */
class GoWords(private val r: Resources) {
    /** One message in each place it is said. [note] is a second sentence shown on its own line. */
    data class Said(val title: String, val detail: String, val short: String, val compact: String, val note: String? = null)

    fun clock(at: Instant) = Clock.of(at)
    fun line(raw: String) = shortLineName(raw)
    /** A number and its unit never split across lines ("7 min", "1 h 05", "230 m"). */
    private fun keep(text: String) = text.replace(' ', '\u00A0')

    fun minutes(seconds: Double): String = minuteCount(Math.round(seconds / 60).toInt())

    private fun minuteCount(m: Int): String =
        keep(if (m < 60) r.getString(R.string.duration_minutes, m) else r.getString(R.string.duration_hours_minutes, m / 60, m % 60))

    /** "platform 2", or for a bus "stop G". */
    fun standing(leg: Leg, platform: String): String =
        r.getString(if (leg.mode == LegMode.bus || leg.mode == LegMode.coach) R.string.go_stop else R.string.go_platform, platform)

    fun distance(metres: Double): String = keep(
        if (metres < 1000) r.getString(R.string.journey_metres, ((metres / 10).let { Math.round(it).toInt() } * 10))
        else r.getString(R.string.journey_kilometres, "%.1f".format(java.util.Locale.UK, metres / 1000)),
    )

    fun lineOf(leg: Leg) = line(leg.line ?: leg.mode.label)

    /** A departure by its time, and its [line] where the time alone wouldn't say which: "10:29", "10:29 73". */
    fun named(at: Instant, line: String?): String = if (line == null) clock(at) else r.getString(R.string.go_time_line, clock(at), line(line))

    /** What comes next instead: "10:29", or "the 10:29 73" when it's another line's than the one you're heading for. */
    private fun next(trip: LiveTrip, departure: Departure): String =
        trip.otherLine(departure)?.let { r.getString(R.string.go_the_ride, named(departure.expected, it)) } ?: clock(departure.expected)

    /** The ride by name, as you'd say it: "the Jubilee line", "the 277", "the DLR". */
    fun service(leg: Leg): String {
        val name = lineOf(leg)
        val isLine = leg.mode == LegMode.tube || leg.mode == LegMode.overground || leg.mode == LegMode.elizabeth
        val saysSo = name.endsWith("line", ignoreCase = true) || name.endsWith("overground", ignoreCase = true)
        return r.getString(if (isLine && !saysSo) R.string.go_the_line else R.string.go_the, name)
    }

    /** The day of [at] when it isn't today: "Tomorrow", "Thu", "10 Dec". */
    private fun day(at: Instant, now: Instant): String? {
        val zone = ZoneId.systemDefault()
        val date = at.atZone(zone).toLocalDate()
        return when (ChronoUnit.DAYS.between(now.atZone(zone).toLocalDate(), date)) {
            0L -> null
            1L -> r.getString(R.string.go_tomorrow)
            in 2L..6L -> DateTimeFormatter.ofPattern("EEE", Locale.UK).format(date)
            else -> DateTimeFormatter.ofPattern("d MMM", Locale.UK).format(date)
        }
    }

    /** The same inside a sentence: "tomorrow". */
    fun dayInside(at: Instant, now: Instant): String? = day(at, now)?.let { if (it == r.getString(R.string.go_tomorrow)) r.getString(R.string.go_tomorrow_in) else it }

    /** "Tomorrow 06:41", "Today 18:20": a time that isn't soon, with its day. */
    private fun dayAndTime(at: Instant, now: Instant): String = r.getString(R.string.go_day_time, day(at, now) ?: r.getString(R.string.go_today), clock(at))

    // The top row

    fun arrive(trip: LiveTrip): String {
        if (trip.arrived) return r.getString(R.string.go_arrived_here)
        val day = if (trip.isUpcoming) dayInside(trip.eta, trip.now) else null
        return if (day != null) r.getString(R.string.go_arrive_day, day, clock(trip.eta)) else r.getString(R.string.go_arrive, clock(trip.eta))
    }

    /** Under when you'll arrive: where, how long is left and the walking left, a part each. */
    fun headerDetail(trip: LiveTrip): List<String> {
        val name = trip.query.destination.name
        trip.arrivedAt?.let { return listOf(name, clock(it)) }
        if (trip.isUpcoming) {
            // How long till then is no use the day before: how long it takes is.
            val timed = trip.timeline.journey
            return listOf(name, r.getString(R.string.go_journey_long, minuteCount(Strip.shownMinutes(timed.departure, timed.arrival))))
        }
        // Beside "Arrive 12:54": the difference of the two clock times shown, as every count beside a time.
        val left = Strip.shownMinutes(trip.now, trip.eta)
        val time = if (left > 0) r.getString(R.string.go_to_go, minuteCount(left)) else r.getString(R.string.go_due_now)
        // Under 5 m it would read "0 m walk".
        val walk = trip.remainingWalk?.takeIf { it >= 5 && !trip.leg.mode.isTransit }
        return listOfNotNull(name, time, walk?.let { r.getString(R.string.go_walk_left, distance(it)) })
    }

    // The banner

    /** The ride the banner names for a trip set for later: its first. */
    private fun firstRide(trip: LiveTrip): Int = trip.journey.legs.indexOfFirst { it.mode.isTransit }

    /** The banner's big line: the countdown, "Get off at X", the distance, "Change here for the Jubilee line". */
    fun primary(trip: LiveTrip, now: Instant): String {
        val index = trip.legIndex
        val leg = trip.leg
        return when {
            trip.arrived -> r.getString(R.string.go_arrived_here)
            trip.isUpcoming -> dayAndTime(trip.timeline.steps[firstRide(trip)].departure, now)
            trip.isWaiting -> {
                val left = trip.rideDeparture.epochSecond - now.epochSecond
                when {
                    // Nobody knows when the next one is: a guess that keeps moving on isn't a countdown.
                    trip.timeline.steps[index].isEstimate -> r.getString(R.string.go_next_line, lineOf(trip.activeLeg(index)))
                    left <= 0 -> r.getString(R.string.go_now)
                    // The last two minutes count down in seconds; before that in minutes, as the boards say it.
                    left < 120 -> "%d:%02d".format(Locale.ROOT, left / 60, left % 60)
                    left < TripAlerts.FOLLOW_LEAD -> r.getString(R.string.go_minutes, Strip.minutesLeft(now, trip.rideDeparture).toString())
                    else -> dayAndTime(trip.rideDeparture, now)
                }
            }
            trip.isRiding -> r.getString(if (trip.overshot) R.string.go_passed_title else R.string.go_get_off_at, leg.toName)
            trip.isChange(index) -> r.getString(R.string.go_change_here, service(trip.activeLeg(index + 1)))
            trip.guidance != null -> distance(trip.guidance!!.second)
            else -> minutes(leg.duration)
        }
    }

    fun secondary(trip: LiveTrip): String {
        val index = trip.legIndex
        if (trip.arrived) return trip.query.destination.name
        if (trip.isUpcoming) return leaves(trip, firstRide(trip))
        if (trip.isWaiting) {
            val ride = trip.activeLeg(index)
            if (trip.timeline.steps[index].isEstimate) return ride.headsign?.let { r.getString(R.string.go_card_towards, it) } ?: r.getString(R.string.go_card_from, ride.fromName)
            return leaves(trip, index, next = trip.gone?.leg == index)
        }
        if (trip.isRiding) {
            if (trip.overshot) return r.getString(R.string.go_passed_next)
            val arrival = trip.rideArrival
            val minutes = max(0, Strip.shownMinutes(trip.now, arrival)).toLong()
            val yours = trip.yourDeparture?.expected
            // "Next stop" only when something shows it is: by the clock alone it's due, which isn't the same.
            val next = trip.rideProgress?.approachingIsLive == true
            return when {
                yours != null && minutes == 0L -> r.getString(if (next) R.string.go_on_the_next_stop else R.string.go_on_the_due, clock(yours))
                yours != null -> r.getString(R.string.go_on_the_in, clock(yours), minutes.toString(), clock(arrival))
                minutes == 0L -> r.getString(if (next) R.string.go_next_stop else R.string.go_due_now)
                else -> r.getString(R.string.go_in_minutes_at, minutes.toString(), clock(arrival))
            }
        }
        val ride = trip.nextRide
        if (ride != null && trip.isChange(index)) {
            val step = trip.timeline.steps[index + 1]
            val platform = trip.platform(ride)?.let { standing(ride, it) }
            return when {
                step.isEstimate -> trip.activeLeg(index + 1).headsign?.let { r.getString(R.string.go_card_towards, it) } ?: r.getString(R.string.go_card_from, ride.fromName)
                platform != null -> r.getString(R.string.go_leaves_time_platform, clock(step.departure), platform)
                else -> r.getString(R.string.go_leaves_time, clock(step.departure))
            }
        }
        trip.guidance?.first?.let { return it }
        // The stop the bus leaves from, which may not be the plan's.
        return r.getString(R.string.go_walk_to, if (ride != null) trip.activeLeg(index + 1).fromName else trip.query.destination.name)
    }

    /** "Bakerloo leaves towards Elephant & Castle, platform 3"; [next]: "Next Bakerloo leaves …", after one has gone. */
    private fun leaves(trip: LiveTrip, index: Int, next: Boolean = false): String {
        val ride = trip.activeLeg(index)
        val name = lineOf(ride).let { if (next) r.getString(R.string.go_next_line, it) else it }
        val headsign = ride.headsign
        val via = headsign?.lowercase()?.startsWith("via") == true
        val platform = trip.platform(trip.journey.legs[index])?.let { standing(ride, it) }
        return when {
            headsign == null && platform == null -> r.getString(R.string.go_leaves, name)
            headsign == null -> r.getString(R.string.go_leaves_platform, name, platform)
            platform == null -> r.getString(if (via) R.string.go_leaves_via else R.string.go_leaves_towards, name, headsign)
            else -> r.getString(if (via) R.string.go_leaves_via_platform else R.string.go_leaves_towards_platform, name, headsign, platform)
        }
    }

    /** What comes after this step. */
    fun then(trip: LiveTrip): String? {
        // Past your stop, what the plan had next no longer follows.
        if (trip.arrived || trip.isUpcoming || trip.overshot) return null
        if (trip.isWaiting) return trip.soonerBus?.let { sooner(trip, it) }
        val index = trip.legIndex
        if (trip.isRiding) {
            val next = trip.journey.legs.getOrNull(index + 1) ?: return null
            // A change inside a station is on the way to the next ride, not a walk worth its own line.
            return if (next.mode.isTransit) thenRide(trip, index + 1)
            else if (next.isNoWalk && index + 1 == trip.journey.legs.lastIndex) null
            else if (next.isNoWalk || trip.isChange(index + 1)) thenRide(trip, index + 2)
            else r.getString(R.string.go_then_walk, minutes(next.duration))
        }
        if (trip.nextRide == null) return null
        // At the change the banner has the time and the platform already: which way it goes is what's left.
        if (trip.isChange(index)) return trip.activeLeg(index + 1).headsign?.takeUnless { trip.timeline.steps[index + 1].isEstimate }?.let { r.getString(R.string.go_card_towards, it) }
        return thenRide(trip, index + 1)
    }

    /** "205 in 1 min, 4 min sooner", "205 in 2 min from stop G, 3 min sooner" or "An earlier 73 due now, 8 min sooner". */
    private fun sooner(trip: LiveTrip, sooner: LiveTrip.Sooner): String {
        val bus = sooner.bus
        val name = soonerName(bus.line, isEarlier = trip.otherLine(bus) == null)
        val left = (bus.expected.epochSecond - trip.now.epochSecond) / 60
        val comes = if (left < 1) r.getString(R.string.go_comes_now, name) else r.getString(R.string.go_comes_in, name, left.toString())
        val from = if (bus.otherStop(trip.leg) == null) null else bus.platform?.let { standing(trip.leg, it) } ?: bus.stopName
        return soonerText(comes, from, sooner.minutes)
    }

    /** The same by the clock, for the notification, which isn't shown again as the minutes go: "An earlier 25 at 10:05, 8 min sooner". */
    fun sooner(bus: TripCard.Sooner): String = soonerText(
        r.getString(R.string.go_comes_at, soonerName(bus.line, bus.isEarlier), clock(bus.at)),
        bus.platform?.let { r.getString(R.string.go_stop, it) } ?: bus.stop, bus.minutes,
    )

    private fun soonerName(raw: String, isEarlier: Boolean): String = line(raw).let { if (isEarlier) r.getString(R.string.go_earlier_line, it) else it }

    private fun soonerText(comes: String, from: String?, minutes: Int): String =
        r.getString(R.string.go_comes_sooner, if (from == null) comes else r.getString(R.string.go_comes_from, comes, from), minutes.toString())

    private fun thenRide(trip: LiveTrip, index: Int): String {
        val ride = trip.activeLeg(index)
        val step = trip.timeline.steps[index]
        val platform = trip.platform(trip.journey.legs[index])?.let { standing(ride, it) }
        return when {
            step.isEstimate && platform == null -> r.getString(R.string.go_then_ride, lineOf(ride))
            step.isEstimate -> r.getString(R.string.go_then_ride_platform, lineOf(ride), platform)
            platform == null -> r.getString(R.string.go_then_ride_at, lineOf(ride), clock(step.departure))
            else -> r.getString(R.string.go_then_ride_at_platform, lineOf(ride), clock(step.departure), platform)
        }
    }

    // The sheet

    /** "I'm on the H&C": the line of the train the timeline has you catching (another line can be the soonest there). */
    fun step(step: LiveTrip.Step, trip: LiveTrip? = null): String = when (step) {
        is LiveTrip.Step.Boarded -> {
            val index = trip?.journey?.legs?.indexOfFirst { it.id == step.ride.id } ?: -1
            val catching = trip?.timeline?.steps?.getOrNull(index)?.service?.line
            (catching ?: step.ride.line)?.let { r.getString(R.string.go_step_on, line(it)) } ?: r.getString(R.string.go_step_on_it)
        }
        is LiveTrip.Step.GotOff -> r.getString(R.string.go_step_off)
        LiveTrip.Step.Here -> r.getString(R.string.go_step_here)
    }

    /** What Undo would take back: "On the Bakerloo", "Missed the 06:41". */
    fun undo(change: LiveTrip.Change): String = when (change) {
        is LiveTrip.Change.Boarded -> r.getString(R.string.go_undo_on, line(change.line))
        is LiveTrip.Change.GotOff -> r.getString(R.string.go_undo_off, line(change.line))
        is LiveTrip.Change.GotOffEarly -> r.getString(R.string.go_undo_off_early, line(change.line))
        is LiveTrip.Change.Missed -> r.getString(R.string.go_undo_missed, clock(change.departure))
        LiveTrip.Change.Arrived -> r.getString(R.string.go_undo_arrived)
        LiveTrip.Change.Switched -> r.getString(R.string.go_undo_switched)
        LiveTrip.Change.Jumped -> r.getString(R.string.go_undo_jumped)
    }

    /** "Did you get on the 06:41?", and what the next one does if not. */
    fun question(trip: LiveTrip, left: Waited): Pair<String, String> {
        val there = clock(trip.eta)
        // The time alone doesn't say which bus, where more than one will do.
        val named = trip.namesLine(left)
        val detail = if (trip.timeline.steps[left.leg].isEstimate) r.getString(R.string.go_ask_detail_soon, there)
        else r.getString(R.string.go_ask_detail, named(trip.rideDeparture, if (named) Replan.ride(trip.activeLeg(left.leg)) else null), there)
        return r.getString(R.string.go_ask_title, named(left.departure, if (named) trip.lineOf(left) else null)) to detail
    }

    /** "Missed the 06:41 Bakerloo", and "Next at 06:44, platform 3: arrive 07:24, 4 min later." */
    fun missed(trip: LiveTrip, left: Waited): Pair<String, String> {
        val leg = trip.journey.legs[left.leg]
        // The one that left, by its own line: at a stop several lines share, the next can be another.
        val title = r.getString(R.string.go_missed_title, clock(left.departure), line(trip.lineOf(left)))
        val at = when {
            trip.timeline.steps[left.leg].isEstimate -> r.getString(R.string.go_missed_next_soon)
            trip.namesLine(left) -> r.getString(R.string.go_missed_next_line_at, lineOf(trip.activeLeg(left.leg)), clock(trip.rideDeparture))
            else -> r.getString(R.string.go_missed_next_at, clock(trip.rideDeparture))
        }
        val platform = trip.platform(leg)?.let { standing(leg, it) }
        val next = if (platform != null) r.getString(R.string.go_with_platform, at, platform) else at
        val late = Strip.shownMinutes(trip.journey.arrival, trip.eta)
        return title to if (late > 0) r.getString(R.string.go_missed_arrive_late, next, clock(trip.eta), late.toString()) else r.getString(R.string.go_missed_arrive, next, clock(trip.eta))
    }

    /** "About 5 stops left to Baker Street", and what that goes by; null when there's nothing to count. */
    fun progress(trip: LiveTrip, progress: LiveTrip.RideProgress): Pair<String, String?>? {
        val left = progress.stopsLeft ?: return null
        val to = trip.leg.toName
        val title = when {
            left == 0 -> r.getString(if (progress.isEstimated) R.string.go_progress_due else R.string.go_progress_arriving, to)
            else -> r.getQuantityString(if (progress.isEstimated) R.plurals.go_progress_about else R.plurals.go_progress, left, left.toString(), to)
        }
        val detail = when {
            progress.isEstimated -> r.getString(if (progress.byTimetable) R.string.go_progress_timetable else R.string.go_progress_route)
            else -> progress.nextStop?.takeIf { it.isNotEmpty() && it != to }?.let { r.getString(R.string.go_progress_next, it) }
        }
        return title to detail
    }

    /** Set for later: "Leave tomorrow at 06:34", and the walk and the ride it is for. */
    fun leaveLater(trip: LiveTrip): Pair<String, String?> {
        val timed = trip.timeline.journey
        val day = dayInside(timed.departure, trip.now)
        val title = if (day != null) r.getString(R.string.go_leave_day, day, clock(timed.departure)) else r.getString(R.string.go_leave_at, clock(timed.departure))
        val index = firstRide(trip)
        if (index < 0) return title to null
        val ride = trip.activeLeg(index)
        val leaves = clock(trip.timeline.steps[index].departure)
        val walk = trip.journey.legs.first().takeUnless { it.mode.isTransit }
        return title to if (walk != null) r.getString(R.string.go_alert_leave_body, minutes(walk.duration), ride.fromName, leaves, lineOf(ride))
        else r.getString(R.string.go_leave_ride, leaves, lineOf(ride), ride.fromName)
    }

    /** An earlier or later ride, said on the card about whether you'll make it: "Running late. Arrive 07:24, 4 min later." */
    fun timing(message: ReplanMessage.OtherRide): String = r.getString(if (message.early) R.string.go_early_and else R.string.go_late_and, said(message).detail)

    /** Will you make it: the walk against the departure you're going for. [ride] is as it's really being travelled, so the line is that one's. */
    fun connection(connection: Connection, ride: Leg, departure: Instant, platform: String?, isARun: Boolean): String {
        val train = r.getString(R.string.go_time_line, clock(departure), lineOf(ride))
        val spare = Strip.roundAway(abs(connection.spare) / 60)
        val where = platform?.let { standing(ride, it) }
        return when (connection.verdict) {
            Connection.Verdict.comfortable -> if (where != null) r.getString(R.string.go_spare_platform, spare.toString(), train, where) else r.getString(R.string.go_spare, spare.toString(), train)
            Connection.Verdict.tight -> if (where != null) r.getString(R.string.go_tight_platform, train, where) else r.getString(R.string.go_tight, train)
            Connection.Verdict.missing -> when {
                isARun -> if (where != null) r.getString(R.string.go_run_platform, train, where) else r.getString(R.string.go_run, train)
                where != null -> r.getString(R.string.go_missing_platform, train, where)
                else -> r.getString(R.string.go_missing, train)
            }
        }
    }

    /** What to do about it: what missing it costs the whole trip, or a sooner one worth running for. */
    fun advice(trip: LiveTrip, connection: Connection, ride: Leg): String? {
        val board = trip.board ?: return null
        return when (connection.verdict) {
            Connection.Verdict.missing, Connection.Verdict.tight -> {
                trip.ifMissed?.let { return cost(trip, it) }
                val next = board.nextAfterPlanned ?: return null
                val later = board.arrivalMinutes(next)
                if (later != null) r.getString(R.string.go_next_is_later, next(trip, next), later.toString(), ride.toName)
                else r.getString(R.string.go_next_is, next(trip, next))
            }
            Connection.Verdict.comfortable -> trip.earlier(connection)?.let { earlier ->
                r.getString(
                    if (earlier.isRun) R.string.go_could_run else R.string.go_could_make,
                    named(earlier.departure.expected, trip.otherLine(earlier.departure)), earlier.minutes.toString(), ride.toName,
                )
            }
        }
    }

    /** What missing it does to the whole trip, not just this ride. */
    private fun cost(trip: LiveTrip, missed: IfMissed): String {
        val next = next(trip, missed.next)
        val destination = trip.query.destination.name
        val change = missed.connection?.let { r.getString(R.string.go_time_line, clock(it.departure), lineOf(it)) }
        val later = missed.cost?.let { minutes ->
            when {
                missed.costIsFloor -> r.getString(R.string.go_later_at_least, max(minutes, 1).toString(), destination)
                minutes == 0 -> r.getString(R.string.go_later_none, destination)
                minutes > 0 -> r.getString(R.string.go_later, minutes.toString(), destination)
                else -> r.getString(R.string.go_sooner, (-minutes).toString(), destination)
            }
        }
        return when {
            change != null && missed.losesConnection && later != null -> r.getString(R.string.go_cost_loses_later, next, change, later)
            change != null && missed.losesConnection -> r.getString(R.string.go_cost_loses, next, change)
            change != null && (missed.cost ?: 0) == 0 -> r.getString(R.string.go_cost_still_makes, next, change)
            later != null -> r.getString(R.string.go_cost_later, next, later)
            else -> r.getString(R.string.go_next_is, next)
        }
    }

    // Re-planning

    fun looking(origin: String): String = if (origin == Replan.HERE) r.getString(R.string.go_looking_here) else r.getString(R.string.go_looking, origin)

    fun summary(rides: List<String>, to: String?): String {
        if (rides.isEmpty() || to == null) return r.getString(R.string.go_summary_walk)
        var text = r.getString(R.string.go_summary_first, line(rides.first()))
        for (ride in rides.drop(1)) text = r.getString(R.string.go_summary_then, text, line(ride))
        return r.getString(R.string.go_summary_to, text, to)
    }

    fun said(message: ReplanMessage): Said = when (message) {
        is ReplanMessage.OtherRide -> {
            val time = clock(message.departure)
            val name = line(message.line)
            val arrive = clock(message.arrival)
            if (message.early) Said(
                r.getString(R.string.go_early_title, time, name), r.getString(R.string.go_early_detail, arrive, message.minutes.toString()),
                r.getString(R.string.go_early_short, time, name, arrive), r.getString(R.string.go_early_compact, arrive),
            ) else Said(
                r.getString(R.string.go_late_title, time, name), r.getString(R.string.go_late_detail, arrive, message.minutes.toString()),
                r.getString(R.string.go_late_short, time, name, arrive), r.getString(R.string.go_late_compact, arrive),
            )
        }
        is ReplanMessage.LongWait -> {
            val at = clock(message.leaves)
            val name = line(message.line)
            Said(
                r.getString(R.string.go_wait_title, message.minutes.toString(), name),
                r.getString(if (message.checked) R.string.go_wait_detail_checked else R.string.go_wait_detail, message.stop, at),
                r.getString(R.string.go_wait_short, message.minutes.toString(), at, name),
                r.getString(R.string.go_wait_compact, message.minutes.toString(), at),
            )
        }
        is ReplanMessage.Faster -> {
            val take = summary(message.rides, message.to)
            val arrive = clock(message.arrival)
            val minutes = message.minutes.toString()
            // Past your stop there's no route left to beat, so there's nothing to compare it with.
            if (message.than == ReplanMessage.Than.Lost) return Said(
                r.getString(R.string.go_way_title), r.getString(R.string.go_way_detail, take, arrive),
                r.getString(R.string.go_way_short, arrive), r.getString(R.string.go_way_compact, arrive),
                note = if (message.statusChecked) null else r.getString(R.string.go_faster_unchecked),
            )
            val detail = when (val than = message.than) {
                is ReplanMessage.Than.Waiting -> r.getString(R.string.go_faster_detail_waiting, take, arrive, minutes, than.minutes.toString(), line(than.line))
                is ReplanMessage.Than.ThisWay -> r.getString(R.string.go_faster_detail_this_way, take, arrive, minutes, clock(than.arrival))
                is ReplanMessage.Than.Cancelled -> r.getString(R.string.go_faster_detail_cancelled, take, arrive, minutes, line(than.line))
                ReplanMessage.Than.Nothing, ReplanMessage.Than.Lost -> r.getString(R.string.go_faster_detail, take, arrive, minutes)
            }
            Said(
                r.getString(R.string.go_faster_title, message.origin), detail,
                r.getString(R.string.go_faster_short, minutes, arrive), r.getString(R.string.go_faster_compact, minutes, arrive),
                note = if (message.statusChecked) null else r.getString(R.string.go_faster_unchecked),
            )
        }
        is ReplanMessage.NoSignal -> {
            val title = r.getString(R.string.go_no_signal_title)
            val detail = if (message.origin == Replan.HERE) r.getString(R.string.go_no_signal_here) else r.getString(R.string.go_no_signal_detail, message.origin)
            Said(title, detail, title, title)
        }
        ReplanMessage.StillLooking -> {
            val title = r.getString(R.string.go_still_looking_title)
            Said(title, r.getString(R.string.go_still_looking_detail), title, title)
        }
        is ReplanMessage.NoMoreSearches -> {
            val title = r.getString(if (message.spent) R.string.go_no_more_spent_title else R.string.go_no_more_soon_title)
            val detail = if (message.spent) r.getString(R.string.go_no_more_spent_detail, Replan.searchesPerTrip.toString()) else r.getString(R.string.go_no_more_soon_detail)
            Said(title, detail, title, title)
        }
        ReplanMessage.NoWayFromHere -> {
            val title = r.getString(R.string.go_no_way_title)
            Said(title, r.getString(R.string.go_no_way_detail), title, title)
        }
        is ReplanMessage.NothingBetter -> {
            val arrive = clock(message.arrival)
            Said(
                r.getString(R.string.go_quickest_title), r.getString(R.string.go_quickest_detail, message.origin, arrive),
                r.getString(R.string.go_quickest_short, arrive), r.getString(R.string.go_quickest_compact),
            )
        }
        ReplanMessage.OfferGone -> {
            val title = r.getString(R.string.go_offer_gone_title)
            Said(title, r.getString(R.string.go_offer_gone_detail), title, r.getString(R.string.go_offer_gone_compact))
        }
    }

    /** A nudge's title and body. */
    fun alert(alert: TripAlert): Pair<String, String> = when (val kind = alert.kind) {
        is TripAlert.Kind.GetOff -> r.getString(R.string.go_alert_get_off, kind.stop) to when (val then = kind.then) {
            is TripAlert.Then.Ride -> then.at?.let { r.getString(R.string.go_alert_then_ride_at, line(then.line), clock(it), then.from) }
                ?: r.getString(R.string.go_alert_then_ride, line(then.line), then.from)
            is TripAlert.Then.Walk -> then.seconds?.let { r.getString(R.string.go_alert_then_walk_long, minutes(it), then.destination) }
                ?: r.getString(R.string.go_alert_then_walk, then.destination)
            is TripAlert.Then.There -> r.getString(R.string.go_alert_there, then.destination)
        }
        is TripAlert.Kind.Passed -> r.getString(R.string.go_passed_title, kind.stop) to r.getString(R.string.go_alert_passed_body)
        is TripAlert.Kind.Follow -> r.getString(R.string.go_alert_follow) to
            r.getString(R.string.go_alert_follow_body, clock(kind.departure), line(kind.line), kind.from)
        is TripAlert.Kind.Leave -> r.getString(R.string.go_alert_leave) to
            r.getString(R.string.go_alert_leave_body, minutes(kind.walkSeconds),
                // The letter too, as the next stop along can go by the same name.
                kind.platform?.let { r.getString(R.string.go_with_platform, kind.from, r.getString(R.string.go_stop, it)) } ?: kind.from,
                clock(kind.departure), line(kind.line))
    }
}

/** "platform 2", or for a bus "stop G", from the app's resources (the engine leaves wording to the app). */
@androidx.compose.runtime.Composable
fun standingText(leg: Leg, platform: String): String =
    androidx.compose.ui.res.stringResource(if (leg.mode == LegMode.bus || leg.mode == LegMode.coach) R.string.go_stop else R.string.go_platform, platform)
