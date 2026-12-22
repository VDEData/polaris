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
 * The page's cards as they stand at one moment: each leads with its next departure that can still
 * be caught. Nothing here searches.
 */
data class RouteCards(val top: List<Card>, val more: List<Card>) {
    /**
     * [option] is what the card shows now. [id] stays the ranked route's own, so the star, the pick
     * and the list keep hold of the card when its next departure takes over.
     */
    data class Card(val id: String, val option: RouteOption)

    /** The gold star: the first of the top routes. */
    val best: Card? get() = top.firstOrNull()

    /** What the map draws in colour: the picked route if it is still listed, else the best. */
    fun shown(selectedId: String?): Card? = (top + more).firstOrNull { it.id == selectedId } ?: best

    companion object {
        fun at(now: Instant, ranked: JourneyRanker.Ranked, journeys: List<Journey>): RouteCards {
            val card = { option: RouteOption -> Card(option.id, StaleResults.leading(option, journeys, now)) }
            return RouteCards(ranked.top.map(card), ranked.more.map(card))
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
