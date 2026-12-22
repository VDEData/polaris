package polaris.android.shell

import androidx.compose.runtime.mutableFloatStateOf
import kotlinx.coroutines.Job
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.annotation.StringRes
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.layout.layout
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import polaris.android.R
import polaris.android.ui.polaris
import kotlin.math.abs
import kotlin.math.roundToInt

/** The sheet's rests, as on iOS: a one-row bar, half the window, and full height. */
enum class Rest(@StringRes val spoken: Int) { Low(R.string.sheet_collapsed), Half(R.string.sheet_half_open), Full(R.string.sheet_expanded) }

/** Moves the sheet between two offsets; a spring on a device, instant in tests. */
fun interface SheetAnimator {
    suspend fun animate(from: Float, to: Float, onValue: (Float) -> Unit)

    companion object {
        val Spring = SheetAnimator { from, to, onValue ->
            if (from.isNaN()) onValue(to)
            else androidx.compose.animation.core.animate(from, to, animationSpec = spring(dampingRatio = 0.9f, stiffness = 500f)) { v, _ -> onValue(v) }
        }
    }
}

/**
 * Where the sheet rests and is. A rest the person drags to is remembered ([remembered]); one a
 * page asks for is not (iOS's rule), so going back to Home returns to the person's own rest.
 * Offsets are the sheet's top edge in pixels from the window's top. A drag moves the sheet at
 * once (the offset is plain state, not an animation), and a new shape (a rotation, a fold)
 * retargets a running animation rather than jumping over it.
 */
@Stable
class SheetState(initial: Rest, remembered: Rest, private val animator: SheetAnimator = SheetAnimator.Spring) {
    /** Where it is going or rests. Saved. */
    var rest by mutableStateOf(initial)
        private set
    var remembered by mutableStateOf(remembered)
        private set
    /** The rest it last came to a stop on: what the map is framed above, once there is no more room to come or go. */
    var settled by mutableStateOf(initial)
        private set

    private var offset by mutableFloatStateOf(Float.NaN)
    internal var anchors by mutableStateOf<Map<Rest, Float>>(emptyMap())
    private var animation: Job? = null

    /** The sheet's top edge, for the map's padding and its credit. */
    val top: Float get() = offset

    /** Stopped on its rest: not under a finger, nor on its way to another. */
    val isStill: Boolean get() = rest == settled && (offset.isNaN() || anchors[rest]?.let { abs(it - offset) < 1 } ?: true)

    val rests: List<Rest> get() = Rest.entries.filter { it in anchors }

    /**
     * How far the sheet is toward its low rest: 0 at half or above, 1 at the bar. Pages fade
     * their bar in by this, from where the sheet is rather than where it is going.
     */
    val lowness: Float
        get() {
            val low = anchors[Rest.Low]
            val half = anchors[Rest.Half]
            if (low == null || half == null || offset.isNaN() || low <= half) return if (rest == Rest.Low) 1f else 0f
            return ((offset - half) / (low - half)).coerceIn(0f, 1f)
        }

    /** A page's own wish: not remembered. */
    fun request(scope: CoroutineScope, target: Rest) = moveTo(scope, nearestAvailable(target))

    /** Back to the rest the person last chose. */
    fun restore(scope: CoroutineScope) = request(scope, remembered)

    fun personChose(scope: CoroutineScope, target: Rest) {
        val to = nearestAvailable(target)
        remembered = to
        moveTo(scope, to)
    }

    private fun moveTo(scope: CoroutineScope, to: Rest) {
        rest = to
        val y = anchors[to] ?: return
        animation?.cancel()
        animation = scope.launch {
            animator.animate(offset, y) { offset = it }
            settled = to
        }
    }

    private fun nearestAvailable(target: Rest): Rest = when {
        target in anchors || anchors.isEmpty() -> target
        target == Rest.Full -> rests.lastOrNull() ?: target
        else -> rests.firstOrNull() ?: target
    }

    /** New rests for a new window shape: the sheet keeps its rest, retargeting any animation under way. */
    fun updateAnchors(scope: CoroutineScope, new: Map<Rest, Float>) {
        anchors = new
        val target = nearestAvailable(rest)
        val y = new[target] ?: return
        if (animation?.isActive == true) moveTo(scope, target) else {
            rest = target
            settled = target
            offset = y
        }
    }

    /** When the person last moved it by hand (System.nanoTime), so a page doesn't move it from under their finger. */
    var lastDragNanos = 0L
        private set

    /** Moved by hand in the last half second. */
    val beingDragged: Boolean get() = System.nanoTime() - lastDragNanos < 500_000_000L

    /** Moves the sheet by [delta] at once, within its rests; returns what it used. */
    fun dragBy(delta: Float): Float {
        if (anchors.isEmpty() || offset.isNaN()) return 0f
        lastDragNanos = System.nanoTime()
        animation?.cancel()
        val now = offset
        val to = (now + delta).coerceIn(anchors.values.min(), anchors.values.max())
        offset = to
        return to - now
    }

    /** Where a drag ends up: the nearest rest, or the next one along on a quick flick. */
    fun targetFor(velocity: Float): Rest? {
        val ordered = anchors.entries.sortedBy { it.value }
        if (ordered.isEmpty() || offset.isNaN()) return null
        val now = offset
        return if (abs(velocity) > 1200f) {
            if (velocity < 0) ordered.lastOrNull { it.value < now - 1 }?.key ?: ordered.first().key
            else ordered.firstOrNull { it.value > now + 1 }?.key ?: ordered.last().key
        } else ordered.minBy { abs(it.value - now) }.key
    }

    fun settle(scope: CoroutineScope, velocity: Float) {
        targetFor(velocity)?.let { personChose(scope, it) }
    }

    /**
     * The person's own scroll or drag left the sheet exactly on a rest without a fling to settle it
     * (a list pulling it to full height): that rest is theirs, so it is the one saved and restored.
     */
    fun landed() {
        if (offset.isNaN()) return
        val at = anchors.entries.firstOrNull { abs(it.value - offset) < 1 }?.key ?: return
        if (at != rest || at != remembered) {
            animation?.cancel()
            rest = at
            remembered = at
        }
        settled = at
    }

    companion object {
        val Saver: Saver<SheetState, *> = listSaver(
            save = { listOf(it.rest.name, it.remembered.name) },
            restore = { SheetState(Rest.valueOf(it[0]), Rest.valueOf(it[1])) },
        )
    }
}

/**
 * Lets a list inside the sheet drag the sheet first: scrolling up grows the sheet to full height
 * before the list moves, and pulling down at the list's top shrinks it, as Material's bottom
 * sheet does.
 */
fun sheetNestedScroll(state: SheetState, scope: CoroutineScope) = object : NestedScrollConnection {
    /** This gesture moved the sheet (not only the list inside it). */
    private var moved = false

    /** This gesture's flick has sent the sheet on its way to a rest. */
    private var flicked = false

    override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
        val dy = available.y
        // Up: grow the sheet before scrolling the list.
        return if (dy < 0 && source == NestedScrollSource.UserInput) Offset(0f, state.dragBy(dy).also { if (it != 0f) moved = true }) else Offset.Zero
    }

    override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
        val dy = available.y
        // Down, with the list at its top: shrink the sheet.
        return if (dy > 0 && source == NestedScrollSource.UserInput) Offset(0f, state.dragBy(dy).also { if (it != 0f) moved = true }) else Offset.Zero
    }

    override suspend fun onPreFling(available: Velocity): Velocity {
        val anchors = state.anchors.values
        if (anchors.isEmpty()) return Velocity.Zero
        val top = anchors.min()
        // Mid-way between rests: the fling settles the sheet rather than the list.
        flicked = state.top > top + 1 && available.y < 0
        if (!flicked) return Velocity.Zero
        state.settle(scope, available.y)
        return available
    }

    override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
        // Part-way because it's on its way: settling it again, with no speed left, would take it back.
        if (flicked) Unit
        else if (state.anchors.values.none { abs(it - state.top) < 1 }) state.settle(scope, available.y)
        // Only a gesture that moved the sheet chooses a rest: a list flung inside a sheet a page
        // asked for leaves the person's own rest as it was.
        else if (moved) state.landed()
        moved = false
        return available
    }
}

/**
 * The drag handle: Material's look, and the actions TalkBack offers on Material's own sheet
 * (expand, collapse), with the rest spoken as its state.
 */
@Composable
fun DragHandle(state: SheetState, modifier: Modifier = Modifier) {
    val scope = rememberCoroutineScope()
    val rests = state.rests
    val index = rests.indexOf(state.rest)
    val expand = stringResource(R.string.sheet_expand)
    val collapse = stringResource(R.string.sheet_collapse)
    val handle = stringResource(R.string.sheet_drag_handle)
    val spoken = stringResource(state.rest.spoken)
    Box(
        modifier
            .fillMaxWidth()
            .height(28.dp)
            // A tap moves up a rest (from full, back to half), as Material's own handle does.
            .clickable(role = Role.Button, onClickLabel = if (index == rests.lastIndex) collapse else expand) {
                val next = if (index in 0 until rests.lastIndex) rests[index + 1] else rests.getOrNull(rests.lastIndex - 1)
                next?.let { state.personChose(scope, it) }
            }
            .semantics {
                contentDescription = handle
                stateDescription = spoken
                customActions = buildList {
                    if (index in 0 until rests.lastIndex) add(CustomAccessibilityAction(expand) { state.personChose(scope, rests[index + 1]); true })
                    if (index > 0) add(CustomAccessibilityAction(collapse) { state.personChose(scope, rests[index - 1]); true })
                }
            },
        contentAlignment = Alignment.Center,
    ) {
        Box(Modifier.size(width = 36.dp, height = 4.dp).background(polaris.inkFaint.copy(alpha = 0.5f), RoundedCornerShape(2.dp)))
    }
}

/**
 * How wide the sheet, and Go's sign over the map, are: the whole of a phone, however big, so no
 * sliver of map shows down each side; in a wider window (open tall) a phone's width, centred.
 */
internal fun phoneWidth(available: Dp): Dp = if (available < 600.dp) available else 440.dp

internal fun Modifier.phoneWidth(): Modifier = layout { measurable, constraints ->
    val width = phoneWidth(constraints.maxWidth.toDp()).roundToPx().coerceAtMost(constraints.maxWidth)
    val placeable = measurable.measure(constraints.copy(minWidth = width, maxWidth = width))
    layout(placeable.width, placeable.height) { placeable.place(0, 0) }
}

/**
 * The sheet itself, over the map. [anchorsFor] gives each rest's top edge for the window's
 * height; [bar] is the page's one-row bar shown at the low rest instead of a slice of its list.
 */
@Composable
fun BottomSheet(
    state: SheetState,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val c = polaris
    val drag = rememberDraggableState { delta -> state.dragBy(delta) }
    // Kept for the whole of a gesture: it knows whether that gesture has moved the sheet, and every frame of one draws this anew.
    val nested = remember(state, scope) { sheetNestedScroll(state, scope) }
    val density = androidx.compose.ui.platform.LocalDensity.current
    val statusTop = androidx.compose.foundation.layout.WindowInsets.statusBars.getTop(density)
    val corner = (28f * ((if (state.top.isNaN()) 1f else state.top / statusTop.coerceAtLeast(1)).coerceIn(0f, 1f))).dp
    Column(
        modifier
            .offset { IntOffset(0, if (state.top.isNaN()) 0 else state.top.roundToInt()) }
            .phoneWidth()
            // Square at full height, where the top edge meets the screen's.
            .background(c.paper, RoundedCornerShape(topStart = corner, topEnd = corner))
            .draggable(drag, Orientation.Vertical, onDragStopped = { v -> state.settle(scope, v) })
            .nestedScroll(nested)
            // Under the status bar at full height, the content starts below it.
            .padding(top = with(density) { (statusTop - (if (state.top.isNaN()) statusTop.toFloat() else state.top)).coerceAtLeast(0f).toDp() }),
    ) {
        // Not a Material Surface, so icons and text get the ink colour here (black at night otherwise).
        androidx.compose.runtime.CompositionLocalProvider(androidx.compose.material3.LocalContentColor provides c.ink) {
            DragHandle(state)
            content()
        }
    }
}
