package polaris.android

import polaris.android.alerts.unknownStatus
import kotlin.test.Test
import kotlin.test.assertEquals

/** What an alert's row says while nothing is known: that TfL is being asked only while it is. */
class AlertWordsTest {
    @Test fun aRowWithNoStatusSaysWhy() {
        assertEquals(R.string.alerts_checking, unknownStatus(configured = true, failed = false, compact = true))
        assertEquals(R.string.alerts_status_failed, unknownStatus(configured = true, failed = true, compact = true), "Home has no other line to say so")
        assertEquals(R.string.alerts_row_not_checked, unknownStatus(configured = true, failed = true, compact = false), "why is under the list")
        assertEquals(R.string.alerts_not_checked, unknownStatus(configured = false, failed = true, compact = true))
    }
}
