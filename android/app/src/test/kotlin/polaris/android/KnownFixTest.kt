package polaris.android

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import polaris.android.app.KnownFix
import polaris.android.app.KnownFix.Fix
import polaris.engine.Coordinate
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Which position a search starts from without waiting for a new one. */
@OptIn(ExperimentalCoroutinesApi::class)
class KnownFixTest {
    private val there = Coordinate(51.5230, -0.1246)
    private val new = Coordinate(51.5300, -0.1200)
    private fun fix(secondsAgo: Long, accuracy: Float? = 15f, at: Coordinate = there) = Fix(at, secondsAgo * 1000, accuracy)

    @Test fun aFixUnderTwentySecondsOldNeedsNoWaiting() = runTest {
        assertEquals(fix(5), KnownFix.known(listOf(fix(15), fix(5))))
        assertNull(KnownFix.known(listOf(fix(25))))
        var asked = 0
        assertEquals(there, KnownFix.current(listOf(fix(15))) { asked++; fix(0, at = new) })
        assertEquals(0, asked)
    }

    /** When a new fix is slow, one from the last couple of minutes will do; an older or a rough one won't. */
    @Test fun whatASlowFixFallsBackOn() {
        assertEquals(fix(90), KnownFix.fallback(listOf(fix(400), fix(90))))
        assertNull(KnownFix.fallback(listOf(fix(400))))
        assertNull(KnownFix.fallback(listOf(fix(30, accuracy = 2000f), fix(40, accuracy = null))))
    }

    @Test fun aNewFixHasACoupleOfSecondsWhenARecentOneCouldDo() = runTest {
        val held = listOf(fix(90))
        assertEquals(new, KnownFix.current(held) { delay(2_000); fix(0, at = new) }, "it came in time")
        val before = currentTime
        assertEquals(there, KnownFix.current(held) { delay(60_000); fix(0, at = new) })
        assertEquals(KnownFix.WAIT_WITH_FALLBACK_MILLIS, currentTime - before)
        assertEquals(there, KnownFix.current(held) { null }, "nor when none can be had")
    }

    @Test fun withNothingRecentItWaitsLongerThenSaysSo() = runTest {
        assertEquals(new, KnownFix.current(listOf(fix(400))) { delay(8_000); fix(0, at = new) })
        assertNull(KnownFix.current(emptyList()) { delay(60_000); fix(0, at = new) })
        assertTrue(currentTime < 20_000)
    }

    /** Asked for a new fix it can't get, a phone can answer with its last one, however old: that is where you were. */
    @Test fun anOldAnswerIsWhereYouWereNotWhereYouAre() = runTest {
        assertNull(KnownFix.current(emptyList()) { fix(256, at = new) })
        assertEquals(there, KnownFix.current(listOf(fix(90))) { fix(256, at = new) })
    }
}
