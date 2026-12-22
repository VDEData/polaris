package polaris.android

import polaris.android.shell.BusFrames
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

    @Test fun noViewIsLeftAsNone() = assertEquals(null, BusFrames().of(null))
}
