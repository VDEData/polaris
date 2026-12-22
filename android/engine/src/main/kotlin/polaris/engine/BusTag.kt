package polaris.engine

import kotlin.math.cos
import kotlin.math.hypot

// What a bus on a route's map says and where on the screen it says it, all in dp (ported from `BusTag`
// and `BusRenderState.marks` in Polaris/Services/LiveBusStore.swift). The app draws to these same
// numbers, so what is kept clear here is what is drawn.

/** A place on the screen, or how far one is from another. */
data class ScreenPoint(val x: Double, val y: Double) {
    companion object {
        val zero = ScreenPoint(0.0, 0.0)
    }
}

data class ScreenRect(val left: Double, val top: Double, val right: Double, val bottom: Double) {
    val middle: ScreenPoint get() = ScreenPoint((left + right) / 2, (top + bottom) / 2)

    fun meets(other: ScreenRect): Boolean = left < other.right && other.left < right && top < other.bottom && other.top < bottom
    fun holds(other: ScreenRect): Boolean = other.left >= left && other.right <= right && other.top >= top && other.bottom <= bottom
    fun holds(point: ScreenPoint): Boolean = point.x >= left && point.x < right && point.y >= top && point.y < bottom
    fun grownBy(by: Double): ScreenRect = ScreenRect(left - by, top - by, right + by, bottom + by)

    companion object {
        fun around(x: Double, y: Double, width: Double, height: Double) = ScreenRect(x - width / 2, y - height / 2, x + width / 2, y + height / 2)
    }
}

/** What a bus on a route's map is drawn as. */
sealed interface BusMark {
    /** Its line and its minutes, which go over it where something's in the way under it. */
    data class Due(val isAbove: Boolean) : BusMark

    /**
     * Both in a tag beside the road, this far from it, where there's no room for them on it. Its line
     * starts at [from], the edge of whatever the bus is under, or at a dot where it's clear.
     */
    data class Aside(val by: ScreenPoint, val from: ScreenPoint, val hasDot: Boolean) : BusMark
    data object Line : BusMark
    data object Dot : BusMark
}

/** The room a bus's marks take, about where it is. A pill is as wide as its line's name, which only the app can measure. */
object BusTag {
    const val PILL_HEIGHT = 24.0
    /** The pill's white edge is drawn half outside it. */
    private const val PILL_EDGE = 1.0
    const val DOT_RADIUS = 7.0

    /** The size of the minutes, and how tall a line of them is, in sizes. */
    const val MINUTES_SIZE = 10.5
    const val MINUTES_LINE = 1.2
    /** "12 min", the widest they say, with its edge. */
    private const val MINUTES_WIDTH = 42.0
    /** How far from the bus's middle its minutes start, in sizes, clear of an arrow that points that way ([arrowTier]). */
    val MINUTES_FROM = doubleArrayOf(1.45, 2.05, 2.65)

    const val ASIDE_HEIGHT = 22.0
    /** What the minutes need beside the pill in a tag. */
    const val ASIDE_MINUTES = 50.0

    fun pill(width: Double, at: ScreenPoint): ScreenRect = ScreenRect.around(at.x, at.y, width + 2 * PILL_EDGE, PILL_HEIGHT + 2 * PILL_EDGE)

    fun minutes(at: ScreenPoint, isAbove: Boolean = false, heading: Double? = null): ScreenRect {
        val from = MINUTES_FROM[arrowTier(if (isAbove) heading?.plus(180.0) else heading)] * MINUTES_SIZE
        val middle = from + MINUTES_LINE * MINUTES_SIZE / 2
        return ScreenRect.around(at.x, at.y + if (isAbove) -middle else middle, MINUTES_WIDTH, MINUTES_LINE * MINUTES_SIZE)
    }

    fun dot(at: ScreenPoint): ScreenRect = ScreenRect.around(at.x, at.y, 2 * DOT_RADIUS, 2 * DOT_RADIUS)

    /** How far down a bus's arrow reaches, in three steps: it goes round the pill, 25.5 dp out at its tip. */
    fun arrowTier(heading: Double?): Int {
        heading ?: return 0
        val down = -cos(Math.toRadians(heading)) * 25.5
        return if (down >= 21.0) 2 else if (down >= 12.0) 1 else 0
    }

    // Beside the road

    fun asideWidth(pill: Double): Double = pill + ASIDE_MINUTES

    /** Its line and minutes in one, on the end of a line from where the bus is. */
    fun aside(pill: Double, at: ScreenPoint, by: ScreenPoint): ScreenRect = ScreenRect.around(at.x + by.x, at.y + by.y, asideWidth(pill), ASIDE_HEIGHT)

    /** Where it can go, the nearest first: over and under the bus, and off to each side. */
    fun asides(pill: Double): List<ScreenPoint> {
        val across = asideWidth(pill) / 2 + 4
        val places = listOf(-36.0, 34.0, -62.0, 60.0, -88.0, 86.0).flatMap { y -> listOf(0.0, across, -across, across * 1.7, -across * 1.7).map { ScreenPoint(it, y) } } +
            listOf(across + 22, -across - 22).map { ScreenPoint(it, 0.0) }
        return places.sortedBy { hypot(it.x, it.y) }
    }

    /** More tags than this beside the road and they hide the map. */
    const val MOST_ASIDE = 3

    /**
     * What each bus on a route's map is drawn as, by its id, so that no two run into each other and
     * none is cut off at the edge. Yours comes first and one you've tapped next, and both always say
     * when they're due; then the soonest, while there's room: with its minutes, on the road or in a tag
     * beside it, or its line's name alone, or a dot. One whose dot would sit on another's words isn't
     * drawn until you're nearer in.
     *
     * @param at where each is on the screen.
     * @param width how wide the pill with this line's name is.
     * @param view the part of the map that shows, where that's known.
     * @param covered what sits over it: the map's own buttons and credit, a docked card.
     * @param keepingOff the stop, and you, which minutes keep off.
     * @param before what each was last drawn as: a tag stays put while it can, not hopping about as the buses move.
     * @param saysDue false aboard, when the minutes to the stop behind you say nothing.
     */
    fun marks(
        buses: List<LiveBusStore.DrawnBus>, at: Map<String, ScreenPoint>, yours: String?, selected: String?, width: (String) -> Double,
        view: ScreenRect? = null, covered: List<ScreenRect> = emptyList(), keepingOff: List<ScreenPoint> = emptyList(),
        before: Map<String, BusMark> = emptyMap(), saysDue: Boolean = true,
    ): Map<String, BusMark> {
        val marks = mutableMapOf<String, BusMark>()
        val taken = mutableListOf<ScreenRect>()
        val rings = keepingOff.map { ScreenRect.around(it.x, it.y, 18.0, 18.0) }
        fun isOffPlaces(rect: ScreenRect) = rings.none { it.meets(rect) }
        fun isFree(rect: ScreenRect) = taken.none { it.meets(rect) }
        // Whole, or so far off that none of it shows.
        fun isWhole(rect: ScreenRect) = (view == null || view.holds(rect) || !view.meets(rect)) && covered.none { it.meets(rect) }
        // One waiting to start has no arrow.
        fun minutesOf(bus: LiveBusStore.DrawnBus, point: ScreenPoint, isAbove: Boolean) = minutes(point, isAbove, bus.heading.takeUnless { bus.waiting })

        // On the road whatever's in the way, its minutes on the better side.
        fun due(bus: LiveBusStore.DrawnBus, point: ScreenPoint) {
            val under = minutesOf(bus, point, isAbove = false)
            val over = minutesOf(bus, point, isAbove = true)
            val isAbove = !(isOffPlaces(under) && isWhole(under)) && isWhole(over)
            marks[bus.id] = BusMark.Due(isAbove)
            taken += listOf(pill(width(bus.lineName), point), if (isAbove) over else under)
        }

        // On the road where there's room for its line and its minutes.
        fun isDueWithRoom(bus: LiveBusStore.DrawnBus, point: ScreenPoint): Boolean {
            val pill = pill(width(bus.lineName), point)
            if (!isFree(pill) || !isWhole(pill)) return false
            val isAbove = listOf(false, true).firstOrNull { minutesOf(bus, point, it).let { rect -> isFree(rect) && isWhole(rect) && isOffPlaces(rect) } } ?: return false
            marks[bus.id] = BusMark.Due(isAbove)
            taken += listOf(pill, minutesOf(bus, point, isAbove))
            return true
        }

        val dots = mutableListOf<ScreenRect>()
        // Where a line out from the bus comes clear of what it's under; null where it would cross
        // another's words. It can pass a dot.
        fun start(from: ScreenPoint, to: ScreenPoint): ScreenPoint? {
            val (under, over) = taken.filter { it !in dots }.partition { it.holds(from) }
            var start: ScreenPoint? = null
            for (step in 0..24) {
                val by = ScreenPoint(to.x * step / 24, to.y * step / 24)
                val here = ScreenPoint(from.x + by.x, from.y + by.y)
                if (over.any { it.holds(here) }) return null
                if (start == null && under.none { it.holds(here) }) start = by
            }
            return start
        }

        // In a tag beside the road, where there's room for one.
        fun isAside(bus: LiveBusStore.DrawnBus, point: ScreenPoint): Boolean {
            if (view != null && !view.holds(point)) return false
            val wide = width(bus.lineName)
            val last = (before[bus.id] as? BusMark.Aside)?.by
            val (by, from) = (listOfNotNull(last) + asides(wide)).firstNotNullOfOrNull { by ->
                val rect = aside(wide, point, by)
                if ((view == null || view.holds(rect)) && isFree(rect) && isWhole(rect) && isOffPlaces(rect)) start(point, by)?.let { by to it } else null
            } ?: return false
            val hasDot = isFree(dot(point))
            marks[bus.id] = BusMark.Aside(by, from, hasDot)
            taken += aside(wide, point, by)
            if (hasDot) {
                dots += dot(point)
                taken += dot(point)
            }
            return true
        }

        fun says(bus: LiveBusStore.DrawnBus) = saysDue && bus.dueAtBoarding != null
        buses.firstOrNull { it.id == yours }?.let { bus ->
            at[bus.id]?.let { due(bus, it) } ?: run { marks[bus.id] = BusMark.Due(isAbove = false) }
        }
        // Tapped with yours beside it: off to the side, not over yours. With no minutes to say there's
        // nothing to put there, so it's a dot, or under yours, until they're apart.
        buses.firstOrNull { it.id == selected && it.id != yours }?.let { bus ->
            val point = at[bus.id]
            when {
                point == null -> marks[bus.id] = BusMark.Due(isAbove = false)
                isDueWithRoom(bus, point) || (says(bus) && isAside(bus, point)) -> {}
                says(bus) || isFree(pill(width(bus.lineName), point)) -> due(bus, point)
                isFree(dot(point)) -> {
                    marks[bus.id] = BusMark.Dot
                    taken += dot(point)
                }
            }
        }
        val yoursAndTapped = taken.toList()

        var aside = 0
        for (bus in buses.filter { it.id !in marks }.sortedWith(LiveBusStore.soonestDue)) {
            val point = at[bus.id] ?: continue
            if (says(bus) && isDueWithRoom(bus, point)) continue
            if (says(bus) && aside < MOST_ASIDE && isAside(bus, point)) {
                aside += 1
                continue
            }
            val pill = pill(width(bus.lineName), point)
            if (isFree(pill) && isWhole(pill)) {
                marks[bus.id] = BusMark.Line
                taken += pill
                continue
            }
            // It can lap the end of another's pill, but not its words, and nothing of yours.
            val dot = dot(point)
            if (!isFree(dot.grownBy(-4.0)) || yoursAndTapped.any { it.meets(dot) }) continue
            marks[bus.id] = BusMark.Dot
            taken += dot
        }
        return marks
    }
}
