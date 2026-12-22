package polaris.android.app

import kotlinx.coroutines.withTimeoutOrNull
import polaris.engine.Coordinate

/**
 * Which position a search starts from (iOS's `LocationService.current`): one already known to
 * hold, at once; else a new one, with a recent one standing in when it is slow to come or doesn't.
 * Plain, so it is tested on the JVM; [AndroidLocator] brings the phone's own fixes.
 */
object KnownFix {
    /** A position the phone has heard: how long ago, and how sure, in metres (null when it didn't say). */
    data class Fix(val coordinate: Coordinate, val ageMillis: Long, val accuracy: Float?)

    /** A fix this new needs no waiting for another. */
    const val FRESH_MILLIS = 20_000L
    /** Past this a fix is where the person was, not where they are. */
    const val RECENT_MILLIS = 120_000L
    /** A fix less sure than this isn't used in place of a new one. */
    const val GOOD_METRES = 100f
    /** How long a new fix has when a recent one could do, and when nothing else can. */
    const val WAIT_WITH_FALLBACK_MILLIS = 2_500L
    const val WAIT_MILLIS = 10_000L

    /** The newest of [fixes] that needs no waiting. */
    fun known(fixes: List<Fix>): Fix? = fixes.filter { it.ageMillis in 0 until FRESH_MILLIS }.minByOrNull { it.ageMillis }

    /** The newest of [fixes] that is good and no more than two minutes old, for when a new one is slow to come or doesn't. */
    fun fallback(fixes: List<Fix>): Fix? =
        fixes.filter { it.isRecent && it.accuracy != null && it.accuracy >= 0 && it.accuracy < GOOD_METRES }.minByOrNull { it.ageMillis }

    /** Where the person is, given the fixes [held] and a way to [ask] for a new one; null when none can be had. */
    suspend fun current(held: List<Fix>, ask: suspend () -> Fix?): Coordinate? {
        known(held)?.let { return it.coordinate }
        val fallback = fallback(held)
        // The answer to a request can itself be an old fix: that isn't where they are.
        val new = withTimeoutOrNull(if (fallback != null) WAIT_WITH_FALLBACK_MILLIS else WAIT_MILLIS) { ask() }?.takeIf { it.isRecent }
        return (new ?: fallback)?.coordinate
    }

    private val Fix.isRecent get() = ageMillis in 0 until RECENT_MILLIS
}
