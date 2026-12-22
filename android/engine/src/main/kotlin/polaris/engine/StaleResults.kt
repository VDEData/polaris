package polaris.engine

import java.time.Instant

/**
 * What a card on the results page leads with as time passes, worked out from the clock and the
 * journeys already found: nothing here searches. Ported from Polaris/Engine/StaleResults.swift.
 */
object StaleResults {
    /** A route counts as gone this long after its time to set off, as Go counts a departure. */
    const val GRACE_SECONDS = 60L

    /** Its time to set off has passed, with the minute's grace. A walk all the way goes whenever you do. */
    fun isGone(journey: Journey, now: Instant): Boolean = !journey.isWalkOnly && isGone(journey.departure, now)

    private fun isGone(time: Instant, now: Instant) = now > time.plusSeconds(GRACE_SECONDS)

    /** The later times a card offers ("Or leave at"), less those that have gone. */
    fun stillToCome(times: List<Instant>, now: Instant): List<Instant> = times.filterNot { isGone(it, now) }

    /**
     * The departure a card leads with at [now]: its own while it can still be caught, then the
     * next one folded into it that can be and is running, and once none can, the last of those.
     * [journeys] are the ones the list was ranked from. A later one has its own arrival, so the
     * "+N min" worked out against the first is dropped; the reasons, about the lines, stay.
     */
    fun leading(option: RouteOption, journeys: List<Journey>, now: Instant): RouteOption {
        if (!isGone(option.journey, now)) return option
        val later = folded(option, journeys).drop(1).filterNot { it.isBlocked }
        val next = later.firstOrNull { !isGone(it, now) } ?: later.lastOrNull() ?: return option
        return option.copy(
            journey = copyAlternatives(option.journey, next),
            otherDepartures = option.otherDepartures.filter { it > next.departure },
            providers = next.providers,
            minutesLater = 0,
        )
    }

    /** The same card with its route at its live times. */
    fun moved(option: RouteOption, live: Journey): RouteOption =
        option.copy(journey = live, otherDepartures = option.otherDepartures.filter { it > live.departure })

    /** A card's own journey, then the later ones folded into it, in the order they leave. */
    fun folded(option: RouteOption, journeys: List<Journey>): List<Journey> {
        val signatures = option.foldedSignatures + option.journey.routeSignature
        val later = option.otherDepartures.filter { it > option.journey.departure }.sorted().mapNotNull { time ->
            val same = journeys.filter { it.departure == time && it.routeSignature in signatures }
            same.firstOrNull { !it.isBlocked } ?: same.firstOrNull()
        }
        return listOf(option.journey) + later
    }

    /**
     * [next] with every bus [previous] would have taken, its own included: once the 244 has gone and
     * the 380 leads, another 244 will still do, and stays on the card and the live map.
     */
    fun copyAlternatives(previous: Journey, next: Journey): Journey = next.withRides(previous) { mine, old ->
        if (mine.mode != LegMode.bus || old.mode != LegMode.bus) mine else mine.withAlternatives(listOfNotNull(old.asAlternative) + old.alternativeLines)
    }
}
