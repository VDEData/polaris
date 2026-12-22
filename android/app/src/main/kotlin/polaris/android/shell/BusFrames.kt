package polaris.android.shell

import androidx.compose.runtime.mutableStateMapOf
import polaris.engine.Coordinate
import polaris.engine.JourneyMap

/**
 * A planned route's view made wide enough to hold the bus it's going for (iOS's `MapScene.takeIn`):
 * once for each bus, when it's first on the map, and then left alone as the bus moves. Kept for the
 * window rather than a page, so a rotation or a fold frames what was framed before.
 */
class BusFrames {
    private data class Held(val bus: String, val frame: JourneyMap.Bounds)

    private val held = mutableStateMapOf<JourneyMap.Bounds, Held>()
    private var framed: JourneyMap.Bounds? = null
    private var isMovedByYou = false

    /** What to frame for a page asking for [frame]. */
    fun of(frame: JourneyMap.Bounds?): JourneyMap.Bounds? = frame?.let { held[it]?.frame ?: it }

    /** Another view is being framed: until you move this one, it's the page's to widen. */
    fun framing(frame: JourneyMap.Bounds?) {
        if (frame == framed) return
        framed = frame
        isMovedByYou = false
    }

    /** You've moved the map, so it stays where you put it. */
    fun moved() {
        isMovedByYou = true
    }

    fun holds(frame: JourneyMap.Bounds, bus: String): Boolean = held[frame]?.bus == bus

    /** [bus] is on the map, [at] there. */
    fun take(frame: JourneyMap.Bounds, bus: String, at: Coordinate) {
        if (!isMovedByYou) held[frame] = Held(bus, frame.takingIn(at))
    }
}
