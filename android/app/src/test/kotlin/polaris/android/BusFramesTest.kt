package polaris.android

import androidx.compose.ui.unit.dp
import polaris.android.go.bannerScale
import polaris.android.shell.BusFrames
import polaris.android.shell.Waiting
import polaris.engine.Coordinate
import polaris.engine.JourneyMap
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** A route's view opens wide enough for the bus it's going for, once, and is yours after that. */
class BusFramesTest {
    private val route = JourneyMap.around(Coordinate(51.5304, -0.1222), metres = 900.0)
    private val stop = JourneyMap.around(Coordinate(51.5304, -0.1222))
    private val bus = Coordinate(51.5272, -0.1370)

    @Test fun theViewTakesTheBusInOnceAndStaysAsItMoves() {
        val frames = BusFrames()
        frames.framing(route)
        assertEquals(route, frames.of(route))
        frames.take(route, "LTZ1", bus)
        val held = frames.of(route)!!
        assertEquals(route.takingIn(bus), held)
        assertTrue(held.west < route.west)
        assertTrue(frames.holds(route, "LTZ1"))
        // Another bus picked is another view; the same page back again is the one it had.
        assertFalse(frames.holds(route, "LTZ2"))
        frames.framing(stop)
        assertEquals(stop, frames.of(stop))
        frames.framing(route)
        assertEquals(held, frames.of(route))
    }

    @Test fun aMapYouMovedStaysWhereYouPutItUntilAnotherViewIsFramed() {
        val frames = BusFrames()
        frames.framing(route)
        frames.moved()
        frames.take(route, "LTZ1", bus)
        assertEquals(route, frames.of(route))
        // The same page asking again isn't another view.
        frames.framing(route)
        frames.take(route, "LTZ1", bus)
        assertEquals(route, frames.of(route))
        frames.framing(stop)
        frames.take(stop, "LTZ1", bus)
        assertEquals(stop.takingIn(bus), frames.of(stop))
    }

    @Test fun aBusIsFollowedInStepsThatHalve() {
        assertEquals(listOf(4, 3, 2, 1, 0, 0), listOf(3_000.0, 1_500.0, 700.0, 350.0, 150.0, 0.0).map { Waiting.step(it) })
        assertEquals(listOf(0, 1, 1, 2, 4), listOf(200.0, 201.0, 400.0, 401.0, 3_200.0).map { Waiting.step(it) })
        assertEquals(null, Waiting.step(3_201.0), "too far off to be worth leaving your street for")
    }

    /** Metres west of where you're waiting, along the road the bus comes by. */
    private fun off(metres: Double) = Coordinate(51.5304, -0.1222 - metres / 69_270)
    private val waiting = Waiting(stop = off(0.0), you = Coordinate(51.5306, -0.1220))
    private fun JourneyMap.Bounds.holds(at: Coordinate) = at.latitude in south..north && at.longitude in west..east

    @Test fun atTheStopTheMapHoldsYouAndYourBusAndClosesInAsItComes() {
        val frames = BusFrames()
        frames.framing(route, isWaiting = true)
        frames.keep(route, waiting, off(5_000.0))
        assertEquals(route, frames.of(route))
        val views = listOf(1_500.0, 700.0, 350.0, 150.0).map { away ->
            frames.keep(route, waiting, off(away))
            val view = frames.of(route)!!
            listOf(waiting.stop, waiting.you!!, off(away)).forEach { assertTrue(view.holds(it), "$it at $away") }
            // It stays while the bus moves inside its step.
            frames.keep(route, waiting, off(away - 20))
            assertEquals(view, frames.of(route))
            view.east - view.west
        }
        assertEquals(views.sortedDescending(), views)
        assertEquals(4, views.toSet().size)
        // Off the map again, and it's the step's own view.
        frames.keep(route, waiting, null)
        assertEquals(route, frames.of(route))
    }

    @Test fun waitingAMapYouMovedStaysWhereYouPutItUntilYouGetOn() {
        val frames = BusFrames()
        frames.framing(route, isWaiting = true)
        frames.keep(route, waiting, off(700.0))
        val view = frames.of(route)
        frames.moved()
        frames.keep(route, waiting, off(150.0))
        frames.keep(route, waiting, null)
        assertEquals(view, frames.of(route))
        // A rotation asks for the same again.
        frames.framing(route, isWaiting = true)
        frames.keep(route, waiting, off(150.0))
        assertEquals(view, frames.of(route))
        frames.framing(route, isWaiting = false)
        assertEquals(route, frames.of(route))
    }

    /** Go's instruction stays a sign over the map at the largest text, smaller where the window is short. */
    @Test fun theInstructionStopsGrowingBeforeItCoversTheMap() {
        assertEquals(listOf(1f, 1.3f, 1.6f, 1.6f), listOf(1f, 1.3f, 1.6f, 2f).map { bannerScale(it, 914.dp) })
        assertEquals(1.3f, bannerScale(2f, 570.dp))
        assertEquals(0.85f, bannerScale(0.85f, 570.dp))
    }

    @Test fun noViewIsLeftAsNone() = assertEquals(null, BusFrames().of(null))
}
