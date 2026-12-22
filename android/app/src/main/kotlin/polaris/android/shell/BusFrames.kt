package polaris.android.shell

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import polaris.engine.Coordinate
import polaris.engine.JourneyMap
import kotlin.math.ceil
import kotlin.math.log2

/** Waiting for a bus during Go: at [stop], with [you] where you stood when you got there. */
data class Waiting(val stop: Coordinate, val you: Coordinate?) {
    /** You, the stop and the buses [at] those places, with a street's width round each. */
    fun holding(at: List<Coordinate>): JourneyMap.Bounds = JourneyMap.around(listOfNotNull(stop, you) + at, metres = STREET)

    companion object {
        /** A street's width round each place, in metres. */
        const val STREET = 120.0

        /**
         * How far off a bus is, in steps that halve: the map closes in once a step, not with every
         * move it makes. Null too far off to be worth leaving your street for.
         */
        fun step(metres: Double): Int? = if (metres > 3_200) null else ceil(log2(maxOf(metres, 200.0) / 200)).toInt()
    }
}

/**
 * The view a page asks for, made to hold the bus it's going for and any you could get on before it:
 * they may be on another road. A planned route's is made wide enough (iOS's `MapScene.takeIn`) once
 * for each bus it goes for, when that's first on the map, and then left alone as they move; waiting
 * at a stop during Go, it holds you and them and closes in as they come (`MapScene.keepInView`).
 * Kept for the window rather than a page, so a rotation or a fold frames what was framed before.
 */
class BusFrames {
    private data class Held(val bus: String, val frame: JourneyMap.Bounds)
    private data class Coming(val page: JourneyMap.Bounds, val buses: List<String>, val step: Int, val frame: JourneyMap.Bounds)

    private val held = mutableStateMapOf<JourneyMap.Bounds, Held>()
    private var coming by mutableStateOf<Coming?>(null)
    private var framed: Pair<JourneyMap.Bounds?, Boolean>? = null
    private var isMovedByYou = false

    /** What to frame for a page asking for [frame]. */
    fun of(frame: JourneyMap.Bounds?): JourneyMap.Bounds? = frame?.let { page -> coming?.takeIf { it.page == page }?.frame ?: held[page]?.frame ?: page }

    /**
     * Another view is being framed, or you've got to the stop or on the bus: until you move the
     * map, it's the page's to change.
     */
    fun framing(frame: JourneyMap.Bounds?, isWaiting: Boolean = false) {
        if (framed == frame to isWaiting) return
        framed = frame to isWaiting
        isMovedByYou = false
        coming = null
    }

    /** You've moved the map, so it stays where you put it. */
    fun moved() {
        isMovedByYou = true
    }

    fun holds(frame: JourneyMap.Bounds, bus: String): Boolean = held[frame]?.bus == bus

    /** [bus] is on the map, [at] there, with those you could get on [sooner]. */
    fun take(frame: JourneyMap.Bounds, bus: String, at: Coordinate, sooner: List<Coordinate> = emptyList()) {
        if (!isMovedByYou) held[frame] = Held(bus, frame.takingIn(at, *sooner.toTypedArray()))
    }

    /** The bus you're waiting for and those you could get on before it, by id, and where they are; none that isn't on the map. */
    fun keep(frame: JourneyMap.Bounds, waiting: Waiting, buses: List<Pair<String, Coordinate>>) {
        if (isMovedByYou) return
        val near = buses.mapNotNull { (id, at) -> Waiting.step(JourneyMap.metres(at, waiting.stop))?.let { Triple(id, at, it) } }
        if (near.isEmpty()) { coming = null; return }
        val step = near.maxOf { it.third }
        val ids = near.map { it.first }
        if (coming?.page != frame || coming?.buses != ids || coming?.step != step) coming = Coming(frame, ids, step, waiting.holding(near.map { it.second }))
    }
}
