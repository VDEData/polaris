package polaris.android.shell

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.navigation3.runtime.NavKey
import polaris.engine.JourneyMap
import androidx.compose.ui.layout.layout
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.focus.focusProperties
import androidx.compose.runtime.getValue
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.padding

/**
 * What the map shows, set by each page for itself (iOS's `MapScene`). Every page on the stack
 * may write its own entry, but only the entry of the page on top reaches the map, so a page lower
 * in the stack (alive during a transition) never drives it.
 */
@Stable
class MapScene {
    data class Content(
        val drawing: JourneyMap.Drawing? = null,
        val others: List<JourneyMap.Drawing> = emptyList(),
        val frame: JourneyMap.Bounds? = drawing?.bounds,
        /** During Go on a ride with no fix: where it has got to by the clock. */
        val estimate: polaris.engine.Coordinate? = null,
        /** See `PolarisMap`'s fitKey: a route and Go are framed again when the window changes shape. */
        val fitKey: String? = null,
        /** Single-line live bus tracking (Journey, LineScreen, Go). */
        val busWatch: polaris.engine.BusWatch? = null,
        /** Which of those buses is the one you're going for, and which of the rest to draw. */
        val busMarks: polaris.engine.LiveBusStore.Marks? = null,
        /** Whether this view has room for the bus you're waiting for: not when a train or a walk is picked out. */
        val holdsBus: Boolean = false,
        /** During Go, the stop you're at for a bus: the map holds you both as it comes. */
        val waiting: Waiting? = null,
        /** During Go, the view is one of the buses you asked for. */
        val showsBuses: Boolean = false,
        /** Pressed bus stop live tracking (BusStopPage). */
        val busStopWatch: polaris.engine.BusStopWatch? = null,
        /** Prominent selected stop pin shown while viewing BusStopPage. */
        val selectedStop: polaris.engine.BusStop? = null,
        /** Whether nearby bus stop pins may appear on this page (Home and Journey). */
        val allowsBusStopLayer: Boolean = false,
        /** Mutes surrounding bus stop pins when a journey route leads (JourneyPage). */
        val muteBusStops: Boolean = false,
        /** Whether journey bus stop pins open live tracking on tap (false during Go). */
        val allowJourneyStopTap: Boolean = false,
    )

    private val contents = mutableStateMapOf<NavKey, Content>()
    private val docks = mutableStateMapOf<NavKey, @Composable () -> Unit>()
    private val banners = mutableStateMapOf<NavKey, @Composable () -> Unit>()

    fun set(key: NavKey, content: Content) {
        contents[key] = content
    }

    fun clear(key: NavKey) {
        contents.remove(key)
        docks.remove(key)
        banners.remove(key)
    }

    fun of(key: NavKey?): Content = key?.let { contents[it] } ?: Content()

    /** A card the page docks at the foot of the map half when the window is wide (a stop's departures). */
    fun dock(key: NavKey, card: (@Composable () -> Unit)?) {
        if (card == null) docks.remove(key) else docks[key] = card
    }

    fun dockOf(key: NavKey?): (@Composable () -> Unit)? = key?.let { docks[it] }

    /** A card across the top of the map (Go's instruction banner), below the status bar; on the map half when wide. */
    fun banner(key: NavKey, card: (@Composable () -> Unit)?) {
        if (card == null) banners.remove(key) else banners[key] = card
    }

    fun bannerOf(key: NavKey?): (@Composable () -> Unit)? = key?.let { banners[it] }
}

/** The sheet as a page sees it: its rest, whether the window is wide (no sheet: a card), and how to ask for a rest. */
@Stable
class SheetHost(
    val state: SheetState?,
    val wide: Boolean,
    private val requestRest: (Rest) -> Unit,
    private val restoreRest: () -> Unit,
    private val onBar: (NavKey, Int) -> Unit,
) {
    /** 0 at half or above, 1 at the low rest; always 0 when wide (no sheet). */
    val lowness: Float get() = if (wide) 0f else state?.lowness ?: 0f
    fun request(rest: Rest) = requestRest(rest)
    fun restore() = restoreRest()
    fun reportBar(key: NavKey, height: Int) = onBar(key, height)
}

val LocalScene = compositionLocalOf { MapScene() }
val LocalSheet = compositionLocalOf<SheetHost> { error("No sheet") }

/** Sets what the map shows while this page is on the stack. */
@Composable
fun SceneEffect(key: NavKey, content: MapScene.Content) {
    val scene = LocalScene.current
    LaunchedEffect(key, content) { scene.set(key, content) }
    DisposableEffect(key) { onDispose { scene.clear(key) } }
}

/**
 * A route's page and Go frame the map again whenever the screen is made anew (a fold, a turn, a
 * change of language, text size or appearance), where other pages keep their camera: the sheet then
 * covers another part of the map, and the route would be behind it or off the edge.
 */
@Composable
fun framedAgainKey(): String {
    val instance = androidx.compose.runtime.remember { java.util.UUID.randomUUID().toString() }
    return androidx.compose.ui.platform.LocalConfiguration.current.let { "${it.screenWidthDp}x${it.screenHeightDp}:$instance" }
}

/** Measures a page's low-rest bar for the sheet without drawing it or showing it to TalkBack. */
@Composable
fun MeasuredBar(onHeight: (Int) -> Unit, content: @Composable () -> Unit) {
    androidx.compose.foundation.layout.Box(
        androidx.compose.ui.Modifier
            .clearAndSetSemantics {}
            .layout { measurable, constraints ->
                val p = measurable.measure(constraints.copy(minHeight = 0))
                onHeight(p.height)
                layout(0, 0) {}
            },
    ) { content() }
}

/**
 * The window's shape, decided once for every page and the search over them: wide (a card on the
 * leading half, stopping 48 dp short of a fold, else 400 dp), short (under 480 dp tall: the sheet
 * has its low and half rests only), or the phone layout.
 */
data class WindowLayout(
    val wide: Boolean = false,
    val short: Boolean = false,
    /** The window's measured height, the figure [short] is decided from. */
    val height: androidx.compose.ui.unit.Dp = androidx.compose.ui.unit.Dp.Unspecified,
    val cardWidth: androidx.compose.ui.unit.Dp = androidx.compose.ui.unit.Dp.Unspecified,
    /** Wide: where the visible map half starts (past the fold when there is one), from the leading edge. */
    val mapStart: androidx.compose.ui.unit.Dp = androidx.compose.ui.unit.Dp.Unspecified,
    /** Wide: the leading safe inset the card starts after, so cover pages line up with the card. */
    val safeStart: androidx.compose.ui.unit.Dp = 0.dp,
    /** A fold running across the window (open tall): where its lower edge is, in pixels from the top. */
    val foldBottomPx: Float? = null,
) {
    /** Room for a ride's full departures beside its route, on the map half: not on a short landscape phone. */
    val docks: Boolean get() = wide && !short

    /** An unfolded phone held tall: the phone's layout with more room, its fold running across. */
    val isOpenTall: Boolean get() = !wide && foldBottomPx != null
}

val LocalWindowLayout = compositionLocalOf { WindowLayout() }

/**
 * A page in the sheet: its content, and its one-row bar for the low rest. The content stays
 * composed at every rest (its scroll position and open notices kept); the bar fades in over it as
 * the sheet nears the low rest, by where the sheet is, and takes the taps there.
 */
@Composable
fun SheetPage(key: NavKey, bar: @Composable () -> Unit, content: @Composable () -> Unit) {
    val sheet = LocalSheet.current
    val paper = polaris.android.ui.LocalPolaris.current.paper
    androidx.compose.foundation.layout.Box(androidx.compose.ui.Modifier.fillMaxSize()) {
        MeasuredBar({ sheet.reportBar(key, it) }) { bar() }
        // Read through derived state: the page recomposes when the sheet crosses half way or starts
        // to leave half, not on every frame of a drag (the fades themselves are read while drawing).
        val low by androidx.compose.runtime.remember(sheet) { androidx.compose.runtime.derivedStateOf { sheet.lowness >= 0.5f } }
        val leaving by androidx.compose.runtime.remember(sheet) { androidx.compose.runtime.derivedStateOf { sheet.lowness > 0f } }
        androidx.compose.foundation.layout.Box(
            androidx.compose.ui.Modifier.fillMaxSize()
                // The list fades out over the first half of the way down, the bar in over the second: never both.
                .graphicsLayer { alpha = (1f - sheet.lowness * 2f).coerceIn(0f, 1f) }
                // In the sheet, content stops above the navigation bar (the gesture handle draws on the
                // sheet's paper, never over a line of text); the wide card sits inside the safe area already.
                .then(if (sheet.wide) androidx.compose.ui.Modifier else androidx.compose.ui.Modifier.padding(bottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()))
                // Hidden at the low rest: not read by TalkBack, not reachable by keyboard or D-pad.
                .then(if (low) androidx.compose.ui.Modifier.clearAndSetSemantics {}.focusProperties { canFocus = false; onEnter = { cancelFocusChange() } } else androidx.compose.ui.Modifier),
        ) { content() }
        if (leaving) {
            androidx.compose.foundation.layout.Box(
                androidx.compose.ui.Modifier.fillMaxWidth()
                    .graphicsLayer { alpha = (sheet.lowness * 2f - 1f).coerceIn(0f, 1f) }
                    .background(paper)
                    // The bar takes taps only once it is the one showing; until then they reach the list.
                    .then(
                        if (low) androidx.compose.ui.Modifier.pointerInput(Unit) { detectTapGestures { } }
                        else androidx.compose.ui.Modifier.clearAndSetSemantics {}.focusProperties { canFocus = false; onEnter = { cancelFocusChange() } },
                    ),
            ) { if (low) bar() }
        }
    }
}
