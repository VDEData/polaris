package polaris.android.ui

import org.junit.Assert.assertEquals
import org.junit.Test

class LineLimitTest {
    @Test
    fun `a row keeps its line limit at ordinary text sizes and loses it in large text`() {
        assertEquals(2, lineLimit(2, 0.85f))
        assertEquals(2, lineLimit(2, 1f))
        assertEquals(1, lineLimit(1, 1.15f))
        assertEquals(Int.MAX_VALUE, lineLimit(2, 1.3f))
        assertEquals(Int.MAX_VALUE, lineLimit(1, 2f))
    }
}
