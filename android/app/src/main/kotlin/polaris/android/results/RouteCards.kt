package polaris.android.results

import polaris.engine.Journey
import polaris.engine.JourneyQuery
import polaris.engine.JourneyRanker
import polaris.engine.RouteOption
import polaris.engine.SortOrder
import polaris.engine.StaleResults
import polaris.engine.TimeMode
import java.time.Duration
import java.time.Instant
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap

/**
 * The page's cards as they stand at one moment: each by its live bus while TfL is following one, or
 * else with its next departure that can still be caught. Nothing here searches.
 */
data class RouteCards(val top: List<Card>, val more: List<Card>) {
    /**
     * [option] is what the card shows now. [id] stays the ranked route's own, so the star, the pick
     * and the list keep hold of the card when its next departure takes over. [planned] is the route
     * as it was found, for its page to work from the same way.
     */
    data class Card(val id: String, val option: RouteOption, val planned: Journey = option.journey)

    /** The gold star: the first of the top routes. */
    val best: Card? get() = top.firstOrNull()

    /** What the map draws in colour: the picked route if it is still listed, else the best. */
    fun shown(selectedId: String?): Card? = (top + more).firstOrNull { it.id == selectedId } ?: best

    /**
     * What each card's "+3 min" is measured against: of all the routes you can still take, the
     * soonest there (arriving by a time, the last to leave). Null when there are none.
     */
    fun reference(arriveBy: Boolean, now: Instant): Instant? {
        val open = (top + more).map { it.option.journey }.filter { canTake(it, now) }
        return if (arriveBy) open.maxOfOrNull { it.departure } else open.minOfOrNull { it.arrival }
    }

    /** The routes at the top whose time has gone, as they were found: the first few, whose next departures are worth asking for. */
    fun gone(now: Instant): List<Journey> =
        top.filter { StaleResults.isGone(it.option.journey, now) && !it.planned.isBlocked }.map { it.planned }.take(GONE_ASKED)

    companion object {
        /** How many routes that have gone are asked for again: each is a request for every ride of it. */
        private const val GONE_ASKED = 3

        private fun canTake(journey: Journey, now: Instant) = !journey.isBlocked && !StaleResults.isGone(journey, now)

        /** How far a card is behind [reference], in the minutes shown: none for a route you can't take any more, or ahead of it. */
        fun minutesLater(journey: Journey, reference: Instant, arriveBy: Boolean, now: Instant): Int =
            if (canTake(journey, now)) maxOf(0, minutesBehind(journey, reference, arriveBy)) else 0

        /** [live] is a route by TfL's buses (`TripPlanner.live`), or null where its own times stand. */
        fun at(now: Instant, ranked: JourneyRanker.Ranked, journeys: List<Journey>, live: (Journey) -> Journey? = { null }): RouteCards {
            fun card(option: RouteOption): Card {
                live(option.journey)?.let { return Card(option.id, StaleResults.moved(option, it), option.journey) }
                val leading = StaleResults.leading(option, journeys, now)
                val moved = if (leading.journey.id == option.journey.id) null else live(leading.journey)
                return Card(option.id, if (moved == null) leading else StaleResults.moved(leading, moved), leading.journey)
            }
            return RouteCards(ranked.top.map(::card), ranked.more.map(::card))
        }

        /**
         * A card's "+N min" against [reference] (the soonest there, or arriving by a time the last to
         * leave), between the clock times the cards show. Live times have seconds, which nobody sees.
         */
        fun minutesBehind(journey: Journey, reference: Instant, arriveBy: Boolean): Int {
            fun minute(time: Instant) = Math.floorDiv(time.epochSecond, 60L)
            return (if (arriveBy) minute(reference) - minute(journey.departure) else minute(journey.arrival) - minute(reference)).toInt()
        }
    }
}

/**
 * The route that led each recent search, by trip and order, so the next search a few minutes
 * later keeps it first unless something material changed (`JourneyRanker.rank`'s `keeping`).
 * Ported from SearchModel.swift; kept in memory only.
 */
class LastLeads {
    private data class Lead(val signature: String, val at: Instant)

    private val leads = ConcurrentHashMap<String, Lead>()

    fun of(query: JourneyQuery, sort: SortOrder, now: Instant): String? =
        leads[key(query, sort)]?.takeIf { it.isKept(now) }?.signature

    fun remember(signature: String, query: JourneyQuery, sort: SortOrder, now: Instant) {
        leads.values.removeIf { !it.isKept(now) }
        leads[key(query, sort)] = Lead(signature, now)
    }

    private fun Lead.isKept(now: Instant) = Duration.between(at, now) < KEPT_FOR

    /** The same trip to about 100 m, leaving within the same ten minutes. */
    private fun key(query: JourneyQuery, sort: SortOrder): String {
        val ends = listOf(query.origin, query.destination).map { String.format(Locale.ROOT, "%.3f,%.3f", it.coordinate.latitude, it.coordinate.longitude) }
        val time = when (val t = query.time) {
            TimeMode.LeaveNow -> "now"
            is TimeMode.DepartAt -> "d${t.at.epochSecond / 600}"
            is TimeMode.ArriveBy -> "a${t.at.epochSecond / 600}"
        }
        return (ends + time + sort.name).joinToString("|")
    }

    companion object {
        val KEPT_FOR: Duration = Duration.ofMinutes(15)
    }
}
