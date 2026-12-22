package polaris.android

import androidx.compose.ui.unit.dp
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import polaris.android.shell.Rest
import polaris.android.shell.SheetAnimator
import polaris.android.shell.SheetState
import polaris.android.shell.phoneWidth
import kotlin.test.Test
import kotlin.test.assertEquals

/** The sheet's rules, on the JVM: rests, memory, dragging, flicks and window changes. */
@OptIn(ExperimentalCoroutinesApi::class)
class SheetStateTest {
    private val instant = SheetAnimator { _, to, onValue -> onValue(to) }
    private val anchors = mapOf(Rest.Low to 1800f, Rest.Half to 1000f, Rest.Full to 0f)

    private fun kotlinx.coroutines.test.TestScope.sheet(rest: Rest = Rest.Half) =
        SheetState(rest, rest, instant).also { it.updateAnchors(this, anchors) }

    @Test fun theSheetFillsAnyPhoneAndKeepsAPhonesWidthInAWiderWindow() {
        // 443 is a fold's cover: capped at 440 it left a sliver of map down each side.
        for (phone in listOf(360.dp, 440.dp, 443.dp, 480.dp)) assertEquals(phone, phoneWidth(phone))
        assertEquals(440.dp, phoneWidth(673.dp))
    }

    @Test fun aDragMovesTheSheetAtOnceWithinItsRests() = runTest {
        val s = sheet()
        assertEquals(-300f, s.dragBy(-300f))
        assertEquals(700f, s.top, "moved in the same call, not later")
        assertEquals(-700f, s.dragBy(-5000f))
        assertEquals(0f, s.top)
    }

    @Test fun theRestPersonChoosesIsRememberedOneAPageAsksForIsNot() = runTest {
        val s = sheet()
        s.personChose(this, Rest.Low); advanceUntilIdle()
        s.request(this, Rest.Half); advanceUntilIdle()
        assertEquals(Rest.Half, s.rest)
        s.restore(this); advanceUntilIdle()
        assertEquals(Rest.Low, s.rest)
        assertEquals(1800f, s.top)
    }

    /** Go's map is framed in the room a rest leaves, which it isn't leaving until the sheet has stopped there. */
    @Test fun aRestIsSettledOnlyOnceTheSheetHasStoppedOnIt() = runTest {
        val arrives = kotlinx.coroutines.CompletableDeferred<Unit>()
        val s = SheetState(Rest.Low, Rest.Low) { _, to, onValue -> arrives.await(); onValue(to) }
        s.updateAnchors(this, anchors)
        assertEquals(Rest.Low, s.settled)
        s.personChose(this, Rest.Half); testScheduler.runCurrent()
        assertEquals(Rest.Half, s.rest)
        assertEquals(Rest.Low, s.settled, "still where it was")
        assertEquals(false, s.isStill)
        arrives.complete(Unit); advanceUntilIdle()
        assertEquals(Rest.Half, s.settled)
        assertEquals(1000f, s.top)
        assertEquals(true, s.isStill)
        s.dragBy(-40f)
        assertEquals(false, s.isStill, "under a finger")
        s.dragBy(40f)
        // A new window shape puts it on its rest at once, and a scroll can leave it on one.
        s.updateAnchors(this, anchors + (Rest.Half to 900f))
        assertEquals(Rest.Half, s.settled)
        s.dragBy(-5000f); s.landed()
        assertEquals(Rest.Full, s.settled)
    }

    @Test fun aSlowReleaseGoesToTheNearestRestAndAFlickToTheNext() = runTest {
        val s = sheet()
        s.dragBy(-300f)
        assertEquals(Rest.Half, s.targetFor(0f))
        assertEquals(Rest.Full, s.targetFor(-2000f))
        // Down from between full and half, the next rest along is half; from half, the bar.
        assertEquals(Rest.Half, s.targetFor(2000f))
        s.dragBy(300f)
        assertEquals(Rest.Low, s.targetFor(2000f))
    }

    @Test fun theBarFadesInByWhereTheSheetIsNotWhereItIsGoing() = runTest {
        val s = sheet()
        assertEquals(0f, s.lowness)
        s.dragBy(400f)
        assertEquals(0.5f, s.lowness)
        s.dragBy(400f)
        assertEquals(1f, s.lowness)
    }

    @Test fun aNewWindowShapeKeepsTheRestAndAShortWindowHasNoFullRest() = runTest {
        val s = sheet(Rest.Full)
        s.updateAnchors(this, mapOf(Rest.Low to 700f, Rest.Half to 300f))
        assertEquals(Rest.Half, s.rest)
        assertEquals(300f, s.top)
        s.updateAnchors(this, mapOf(Rest.Low to 900f, Rest.Half to 400f))
        assertEquals(400f, s.top)
    }

    /**
     * A list scrolled up pulls the sheet to full height through the nested scroll, landing exactly
     * on the full rest with no fling to settle it. The rest it is saved with (and comes back at
     * after Android stops the app) must be full, not the half it started from.
     */
    @Test fun aScrollThatPullsTheSheetToFullHeightIsRememberedAsFull() = runTest {
        val s = sheet()
        val connection = polaris.android.shell.sheetNestedScroll(s, this)
        connection.onPreScroll(androidx.compose.ui.geometry.Offset(0f, -2000f), androidx.compose.ui.input.nestedscroll.NestedScrollSource.UserInput)
        assertEquals(0f, s.top)
        connection.onPreFling(androidx.compose.ui.unit.Velocity.Zero)
        connection.onPostFling(androidx.compose.ui.unit.Velocity.Zero, androidx.compose.ui.unit.Velocity.Zero)
        advanceUntilIdle()
        assertEquals(Rest.Full, s.rest)
        assertEquals(Rest.Full, s.remembered)
    }

    /** A flick up on a list part-way up the sheet: the sheet is on its way when the list's own fling ends, and carries on. */
    @Test fun aFlickOnTheListCarriesTheSheetToTheNextRest() = runTest {
        val arrives = kotlinx.coroutines.CompletableDeferred<Unit>()
        val s = SheetState(Rest.Half, Rest.Half) { _, to, onValue -> arrives.await(); onValue(to) }.also { it.updateAnchors(this, anchors) }
        val connection = polaris.android.shell.sheetNestedScroll(s, this)
        connection.onPreScroll(androidx.compose.ui.geometry.Offset(0f, -200f), androidx.compose.ui.input.nestedscroll.NestedScrollSource.UserInput)
        val flick = androidx.compose.ui.unit.Velocity(0f, -3000f)
        assertEquals(flick, connection.onPreFling(flick), "the sheet's, not the list's")
        connection.onPostFling(androidx.compose.ui.unit.Velocity.Zero, androidx.compose.ui.unit.Velocity.Zero)
        arrives.complete(Unit); advanceUntilIdle()
        assertEquals(Rest.Full, s.rest)
        assertEquals(0f, s.top)
        // The next gesture settles by itself, even when it cut a flick short: let go a little way down, it goes back up.
        s.dragBy(100f)
        connection.onPreFling(flick)
        connection.onPostScroll(androidx.compose.ui.geometry.Offset.Zero, androidx.compose.ui.geometry.Offset(0f, 200f), androidx.compose.ui.input.nestedscroll.NestedScrollSource.UserInput)
        connection.onPreFling(androidx.compose.ui.unit.Velocity.Zero)
        connection.onPostFling(androidx.compose.ui.unit.Velocity.Zero, androidx.compose.ui.unit.Velocity.Zero)
        advanceUntilIdle()
        assertEquals(0f, s.top)
    }

    /** A list flung inside a sheet a page asked for doesn't make that rest the person's own. */
    @Test fun aListFlungInsideTheSheetChoosesNoRest() = runTest {
        val s = SheetState(Rest.Low, Rest.Low, instant).also { it.updateAnchors(this, anchors) }
        s.request(this, Rest.Half); advanceUntilIdle()
        val connection = polaris.android.shell.sheetNestedScroll(s, this)
        connection.onPostFling(androidx.compose.ui.unit.Velocity.Zero, androidx.compose.ui.unit.Velocity.Zero)
        assertEquals(Rest.Half, s.rest)
        assertEquals(Rest.Low, s.remembered)
    }
}
