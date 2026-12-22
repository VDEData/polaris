package polaris.engine

import java.time.Instant

/**
 * When you can be at a ride's stop at the soonest. Kept as a rule rather than a time, so a page
 * works it out against its own clock: for a first ride the answer moves on with the minutes.
 *
 * The soonest is `max(now, notBefore) + leadIn`. Ported from Polaris/Models/Reach.swift.
 */
data class Reach(
    /**
     * A time it can't be before. For a change, when the ride before gets in and you've walked
     * across; for a first ride, the time you asked to leave at. Null: now.
     */
    val notBefore: Instant? = null,
    /**
     * Seconds on foot still to come from then: for a first ride, the walk to the stop. Zero for a
     * change, whose walk is already in [notBefore].
     */
    val leadIn: Double = 0.0,
) {
    fun earliest(now: Instant): Instant = maxOf(now, notBefore ?: now).plusSeconds(leadIn)

    companion object {
        /**
         * The rule for the leg at [index] of [journey]. Of what the search asked for ([leaving]) only
         * a leave time moves a first ride: leaving now or arriving by a time says nothing about when
         * you set off. [underWay] is during Go, when the journey's times are the trip's as it's going:
         * the walk to the first ride may be half done, so that ride is reached when the walk ends, as
         * a change is.
         */
        fun forRide(index: Int, journey: Journey, leaving: TimeMode, underWay: Boolean = false): Reach {
            val asked = (leaving as? TimeMode.DepartAt)?.at
            val before = journey.legs.take(index)
            val previous = before.indexOfLast { it.mode.isTransit }
            if (previous >= 0) {
                // A change: the ride before gets in, then the walk across.
                val walk = before.drop(previous + 1).sumOf { it.duration }
                return Reach(notBefore = before[previous].arrival.plusSeconds(walk))
            }
            if (underWay && before.isNotEmpty()) return Reach(notBefore = before.last().arrival)
            // The first ride: the walk there, from now or from the time you asked to leave.
            return Reach(notBefore = asked, leadIn = before.sumOf { it.duration })
        }
    }
}
