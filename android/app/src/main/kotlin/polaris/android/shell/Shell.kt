package polaris.android.shell

import polaris.android.settings.SettingsScreen
import polaris.android.settings.LicencesScreen
import polaris.android.settings.SetupScreen
import polaris.android.settings.SettingsPage
import polaris.android.journey.JourneyScreen
import polaris.android.go.GoBoardScreen
import polaris.android.go.GoScreen
import polaris.android.journey.BoardScreen
import polaris.android.journey.LineScreen
import polaris.android.journey.StopScreen
import android.Manifest
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.tappableElement
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import polaris.android.ui.QuietButton
import androidx.compose.material3.adaptive.currentWindowAdaptiveInfo
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.movableContentOf
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.traversalIndex
import androidx.compose.ui.semantics.isTraversalGroup
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import polaris.android.map.CameraFocus
import polaris.android.map.CameraSnapshot
import polaris.engine.BusStop
import polaris.engine.BusStopVisibility
import polaris.engine.Coordinate
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.material3.IconButton
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.navigation3.rememberViewModelStoreNavEntryDecorator
import androidx.navigation3.runtime.NavKey
import androidx.navigation3.runtime.entryProvider
import androidx.navigation3.runtime.rememberNavBackStack
import androidx.navigation3.runtime.rememberSaveableStateHolderNavEntryDecorator
import androidx.navigation3.scene.DialogSceneStrategy
import androidx.navigation3.ui.NavDisplay
import kotlinx.serialization.Serializable
import androidx.compose.ui.res.stringResource
import polaris.android.R
import polaris.android.app.AppGraph
import polaris.android.alerts.AlertEditorScreen
import polaris.android.alerts.AlertEditorViewModel
import polaris.android.alerts.AlertsScreen
import polaris.android.alerts.LinePickerScreen
import polaris.android.alerts.StationPickerScreen
import polaris.android.home.HomeScreen
import polaris.android.home.canRefreshNearby
import polaris.android.map.PolarisMap
import polaris.android.results.ResultsScreen
import polaris.android.search.PlaceSearchScreen
import polaris.android.ui.HalfDialog
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.engine.RouteAlert
import polaris.engine.Snapshot
import polaris.engine.TfLLines

/** The window's pages: the map with its sheet, and a place search over it. */
@Serializable data object MainWindow : NavKey
@Serializable data class SearchWindow(val kind: SearchFor) : NavKey
/** Settings, the licences under it, and first-run setup: cover pages over the map (over the leading card when wide). */
@Serializable data object SettingsWindow : NavKey
@Serializable data object LicencesWindow : NavKey
@Serializable data object SetupWindow : NavKey
/** Alerts for your lines, an alert's editor over it, and the line and station pickers over that: cover pages too. */
@Serializable data object AlertsWindow : NavKey
/** [alert] is the alert as the editor opens with it (its JSON); [session] names this editor, for a picked line to find it. */
@Serializable data class AlertEditorWindow(val alert: String, val isNew: Boolean, val session: String = java.util.UUID.randomUUID().toString()) : NavKey
@Serializable data class LinePickerWindow(val session: String) : NavKey
/** A line's stations: where you get on ([fromId] null), then where you get off. */
@Serializable data class StationPickerWindow(val session: String, val lineId: String, val tflName: String, val mode: String, val fromId: String? = null, val fromName: String? = null) : NavKey

/** Builds the app's view models from the graph; every screen's model takes its dependencies directly. */
inline fun <reified T : androidx.lifecycle.ViewModel> factory(crossinline make: (androidx.lifecycle.SavedStateHandle) -> T) =
    viewModelFactory { initializer { make(createSavedStateHandle()) } }

/**
 * One map, one sheet, as on iOS (`RootView`): the map edge to edge under a sheet whose pages push
 * inside it (Home, then the routes, then a route). System back and predictive back return
 * through them. What the map shows is set by the page on top.
 *
 * Wide (an unfolded foldable held wide, a tablet in landscape) the sheet becomes a card on the
 * leading half, stopping short of the fold, with the map whole underneath; tall-open and phones
 * use the sheet.
 */
@Composable
fun PolarisApp(
    graph: AppGraph,
    night: Boolean,
    startTrip: polaris.engine.JourneyQuery? = null,
    showSetup: Boolean = false,
    goRequest: polaris.android.GoRequest? = null,
    goRequestTaken: () -> Unit = {},
    /** A line alert's notification tapped (a new value each tap): Alerts opens. */
    alertsRequest: Long? = null,
    alertsRequestTaken: () -> Unit = {},
) {
    val shell: ShellViewModel = viewModel(factory = factory { ShellViewModel(graph) })
    // First-run setup is over everything on a fresh start; after that the saved stack decides.
    val window = rememberNavBackStack(*(if (showSetup) arrayOf<NavKey>(MainWindow, SetupWindow) else arrayOf<NavKey>(MainWindow)))
    val pages = rememberNavBackStack(HomePage)
    val scene = remember { MapScene() }

    LaunchedEffect(shell) {
        shell.navigation.collect { page ->
            // Never the same trip twice on top of itself.
            val top = pages.lastOrNull()
            if (!(page is ResultsPage && top is ResultsPage && top.query == page.query)) pages.add(page)
        }
    }
    LaunchedEffect(pages.lastOrNull()) { shell.topChanged(pages.lastOrNull() is HomePage) }
    // A debug check's trip, opened once on a fresh start (never in release builds).
    var startedTrip by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(startTrip) {
        if (startTrip != null && !startedTrip && pages.size == 1) pages.add(ResultsPage(startTrip))
        startedTrip = true
    }
    // A trip the app was stopped during: back in Go, on top of whatever the saved stack had.
    val tripOpens by graph.trips.opens.collectAsStateLifecycle()
    // Before any page is composed: a Go page restored with the stack finds its trip already back,
    // rather than closing itself for want of one (and losing its sheet height and scroll place).
    remember(graph) { graph.trips.resumePending() }
    // Go's notification tapped: Go on top, and Switch taken there (after a cold launch the trip is
    // the resumed one, whose offer wasn't kept: it says the faster way has gone).
    LaunchedEffect(goRequest) {
        val request = goRequest ?: return@LaunchedEffect
        goRequestTaken()
        graph.trips.resumePending()
        val trip = graph.trips.trip.value ?: return@LaunchedEffect
        // A verified tap takes the offer; an unverified one (after a cold launch the token is new)
        // only reaches a trip with no live offer, which then says the faster way has gone.
        if (request.switch && (request.verified || trip.offer == null)) trip.acceptOffer()
        if (pages.lastOrNull() != GoPage) {
            pages.removeAll { it.isGo }
            pages.add(GoPage)
        }
    }
    // A trip that ended by itself (arrived, or past its time): the trip's page goes, and with it
    // the page of the route it was (which would only offer Go for the trip just made). Whatever
    // else was open (the routes, a board, Home) stays, and is where the message shows.
    val endedItself by graph.trips.endedItself.collectAsStateLifecycle()
    var endingsSeen by rememberSaveable { mutableStateOf(endedItself) }
    LaunchedEffect(endedItself) {
        if (endedItself == endingsSeen) return@LaunchedEffect
        endingsSeen = endedItself
        val ended = graph.trips.endedJourney
        pages.removeAll { it.isGo || (it is JourneyPage && it.journeyId == ended) || (it is BoardPage && it.journeyId == ended) }
    }
    LaunchedEffect(tripOpens) {
        if (!tripOpens) return@LaunchedEffect
        graph.trips.opened()
        if (pages.lastOrNull() != GoPage) {
            pages.removeAll { it.isGo }
            pages.add(GoPage)
        }
    }
    LaunchedEffect(shell) {
        shell.closedSearches.collect { kind -> window.removeAll { it is SearchWindow && it.kind == kind } }
    }
    // Pages' archived searches that are no longer on the stack are deleted.
    LaunchedEffect(pages.toList()) {
        val keep = pages.filterIsInstance<ResultsPage>().map { it.id }.toSet()
        kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { graph.archive.keepOnly(keep) }
    }

    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
        shell.permissionResult(granted = result.values.any { it } || graph.locator.hasPermission, answered = result.isNotEmpty())
    }
    val need by shell.need.collectAsStateLifecycle()
    LaunchedEffect(need) {
        if (need?.ask == true) {
            shell.asking()
            ask.launch(arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION))
        }
    }

    /** Each open alert editor's "may I be left?", by its session. */
    val editorGuards = remember { HashMap<String, () -> Boolean>() }
    val openSearch: (SearchFor) -> Unit = { kind -> if (window.lastOrNull() !is SearchWindow) window.add(SearchWindow(kind)) }
    val openSettings: () -> Unit = { if (window.lastOrNull() == MainWindow) window.add(SettingsWindow) }
    // Alerts opens over the map or over Settings (its row there); never twice.
    val openAlerts: () -> Unit = { if (window.none { it == AlertsWindow } && window.lastOrNull().let { it == MainWindow || it == SettingsWindow }) window.add(AlertsWindow) }
    val openAlertEditor: (polaris.engine.RouteAlert, Boolean) -> Unit = { alert, isNew ->
        if (window.none { it is AlertEditorWindow }) window.add(AlertEditorWindow(RouteAlert.encodeOne(alert), isNew))
    }
    // A notice tapped: Alerts on top of the map, whatever cover page was open (an alert being edited is left alone).
    LaunchedEffect(alertsRequest) {
        if (alertsRequest == null) return@LaunchedEffect
        alertsRequestTaken()
        if (window.any { it is AlertEditorWindow }) return@LaunchedEffect
        window.removeAll { it != MainWindow }
        window.add(AlertsWindow)
    }
    // On launch: a new push address is picked up, and the alerts resent in case the last change didn't reach the server.
    LaunchedEffect(graph) { graph.alerts.resume() }
    // Back in front: whatever the alerts server is still owed (a change it never got, a phone to forget) is tried again.
    androidx.lifecycle.compose.LifecycleResumeEffect(graph) {
        graph.alerts.retryIfOwed()
        onPauseOrDispose { }
    }
    val cover = DialogSceneStrategy.dialog(DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false))

    val density = LocalDensity.current
    val direction = LocalLayoutDirection.current
    val hinges = currentWindowAdaptiveInfo().windowPosture.hingeList
    // A flat fold reports isSeparating false; the card still stops short of it.
    val hinge = hinges.firstOrNull { it.isVertical }
    // A fold running across the window (an unfolded book-style phone turned tall): the phone
    // layout with more room, as the proposal decides for tall-open, not a card above the fold.
    // With no hinge reported, the window's shape decides: a book-style foldable open and turned on
    // its side is near-square and wider than tall (its fold now runs across), so it is open tall.
    val foldAcross = hinges.any { !it.isVertical }
    val foldBottom = hinges.firstOrNull { !it.isVertical }?.bounds?.bottom
    BoxWithConstraints(Modifier.fillMaxSize()) {
    // Wide: an unfolded phone held wide, a tablet in landscape, and a phone in landscape (under
    // 480 dp tall a sheet leaves no room for a route card; a card beside the map does).
    val turnedOpen = hinges.isEmpty() && maxWidth >= 840.dp && maxHeight >= 840.dp && maxWidth > maxHeight && maxHeight >= maxWidth * 0.8f
    val wide = !foldAcross && !turnedOpen && ((maxWidth >= 840.dp && maxHeight >= 480.dp) || (maxHeight < 480.dp && maxWidth >= 600.dp))
    val widthPx = constraints.maxWidth.toFloat()
    // Up to the fold, 48 dp short of it; with no fold, 400 dp (less on a short landscape phone). The card starts 16 dp in.
    // A book-style foldable held open wide whose fold WindowManager didn't report (it can be late
    // or silent): a near-square wide window up to 1000 dp is laid out as if the fold were in the
    // middle, so the card's width and the map half are the same whether or not it was reported.
    val unreportedFold = hinge == null && maxWidth >= 840.dp && maxWidth <= 1000.dp && maxHeight >= maxWidth * 0.8f
    val foldStart = hinge?.bounds?.let { if (direction == LayoutDirection.Ltr) it.left else widthPx - it.right }
        ?: if (unreportedFold) widthPx / 2 else null
    val foldEnd = hinge?.bounds?.let { if (direction == LayoutDirection.Ltr) it.right else widthPx - it.left }
        ?: if (unreportedFold) widthPx / 2 else null
    val cardWidth: Dp = if (!wide) Dp.Unspecified else with(density) {
        if (foldStart != null) (foldStart.toDp() - 48.dp - 16.dp).coerceIn(320.dp, 560.dp) else minOf(400.dp, maxWidth * 0.45f)
    }
    // The map's own half starts past the fold, so its credit and framed routes never straddle it.
    // The card sits inside the safe area (a camera cutout on the leading side in landscape), so the map half starts past both.
    val safeStart = WindowInsets.safeDrawing.asPaddingValues().calculateStartPadding(direction)
    val besideCard: Dp = if (!wide) 0.dp else with(density) { maxOf(safeStart + 16.dp + cardWidth + 16.dp, (foldEnd?.toDp() ?: 0.dp) + 16.dp) }
    // A wide window whose fold wasn't reported (WindowManager can be late or silent): the map half
    // still never starts within 24 dp of the middle, where a book-style fold would be, so its credit
    // and what it frames stay clear of a hinge there. On a tablet this only nudges the map's start.
    val middle = maxWidth / 2
    val mapStart: Dp = if (wide && hinge == null && besideCard > middle - 24.dp && besideCard < middle + 24.dp) middle + 24.dp else besideCard
    val layout = WindowLayout(wide = wide, short = maxHeight < 480.dp, height = maxHeight, cardWidth = cardWidth, mapStart = mapStart, safeStart = safeStart, foldBottomPx = foldBottom ?: if (turnedOpen) constraints.maxHeight / 2f else null)
    CompositionLocalProvider(LocalWindowLayout provides layout) {
    NavDisplay(
        backStack = window,
        // An alert being edited is asked first: with changes unsaved it stays and asks whether to discard them.
        onBack = {
            val top = window.lastOrNull()
            if (!(top is AlertEditorWindow && editorGuards[top.session]?.invoke() == false)) window.removeLastOrNull()
        },
        sceneStrategies = listOf(DialogSceneStrategy()),
        entryDecorators = listOf(rememberSaveableStateHolderNavEntryDecorator(), rememberViewModelStoreNavEntryDecorator()),
        entryProvider = entryProvider {
            entry<MainWindow> {
                CompositionLocalProvider(LocalScene provides scene) {
                    MapAndSheet(graph, shell, pages, night, openSearch, openSettings, openAlerts) { openAlertEditor(it, true) }
                }
            }
            entry<SearchWindow>(metadata = DialogSceneStrategy.dialog(DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false))) { key ->
                PlaceSearchScreen(
                    graph = graph,
                    shell = shell,
                    kind = key.kind,
                    pages = pages,
                    night = night,
                    onClose = { window.removeAll { it == key } },
                )
            }
            entry<SettingsWindow>(metadata = cover) {
                SettingsScreen(
                    graph, shell, night, openSearch,
                    openLicences = { if (window.lastOrNull() == SettingsWindow) window.add(LicencesWindow) },
                    openAlerts = openAlerts,
                    onTop = window.lastOrNull() == SettingsWindow,
                    onClose = { window.removeAll { it == SettingsWindow || it == LicencesWindow } },
                )
            }
            entry<AlertsWindow>(metadata = cover) {
                AlertsScreen(
                    graph, night, openEditor = openAlertEditor,
                    // Settings is under Alerts when it was opened from there; from Home, it opens in its place.
                    // Either way it opens on the Alerts server page, the one thing Alerts sends people there for.
                    openSettings = {
                        shell.askSettingsPage(SettingsPage.server)
                        window.removeAll { it == AlertsWindow }
                        if (window.none { it == SettingsWindow }) window.add(SettingsWindow)
                    },
                    onClose = { window.removeAll { it == AlertsWindow } },
                )
            }
            entry<AlertEditorWindow>(metadata = cover) { key ->
                val original = remember(key) { RouteAlert.decodeOne(key.alert) ?: RouteAlert() }
                val model: AlertEditorViewModel = viewModel(factory = factory { AlertEditorViewModel(it, graph.alerts, graph.segmentPicks, original, key.isNew, key.session) })
                val alertsState by graph.alerts.state.collectAsStateLifecycle()
                AlertEditorScreen(
                    model, alertsState, night,
                    guardBack = { guard -> if (guard == null) editorGuards.remove(key.session) else editorGuards[key.session] = guard },
                    addLine = { if (window.lastOrNull() == key) window.add(LinePickerWindow(key.session)) },
                    onClose = { window.removeAll { it == key || (it is LinePickerWindow && it.session == key.session) || (it is StationPickerWindow && it.session == key.session) } },
                )
            }
            entry<LinePickerWindow>(metadata = cover) { key ->
                LinePickerScreen(
                    graph.lines, night,
                    onPick = { line -> if (window.lastOrNull() == key) window.add(StationPickerWindow(key.session, line.id, line.tflName, line.mode)) },
                    onBack = { window.removeAll { it == key } },
                )
            }
            entry<StationPickerWindow>(metadata = cover) { key ->
                StationPickerScreen(
                    graph.lines, TfLLines.Line(key.lineId, key.tflName, key.mode), key.fromId, key.fromName, night,
                    onFrom = { station -> if (window.lastOrNull() == key) window.add(key.copy(fromId = station.id, fromName = station.name)) },
                    // Picked: back to the editor, which takes the line from the graph's hand-over.
                    onPick = { segment ->
                        graph.segmentPicks.tryEmit(key.session to segment)
                        window.removeAll { (it is LinePickerWindow && it.session == key.session) || (it is StationPickerWindow && it.session == key.session) }
                    },
                    onBack = { window.removeAll { it == key } },
                )
            }
            entry<LicencesWindow>(metadata = cover) {
                LicencesScreen(night) { window.removeAll { it == LicencesWindow } }
            }
            entry<SetupWindow>(metadata = cover) {
                SetupScreen(graph, night) { window.removeAll { it == SetupWindow } }
            }
        },
    )
    when (val n = need) {
        is ShellViewModel.Need.Stranded -> CompositionLocalProvider(LocalWindowLayout provides layout) {
            HalfDialog(
                onDismissRequest = shell::dismissNeed,
                title = stringResource(R.string.location_no_fix_title),
                confirmButton = { QuietButton({ openSearch(shell.chooseStart(n.destination)) }) { Text(stringResource(R.string.location_choose_start)) } },
                dismissButton = { QuietButton(shell::dismissNeed) { Text(stringResource(R.string.common_cancel)) } },
            ) { Text(if (n.locationOff) stringResource(R.string.location_off_pick_start) else stringResource(R.string.location_pick_start)) }
        }
        ShellViewModel.Need.LocationOff -> {
            val context = androidx.compose.ui.platform.LocalContext.current
            CompositionLocalProvider(LocalWindowLayout provides layout) {
            HalfDialog(
                onDismissRequest = shell::dismissNeed,
                title = stringResource(R.string.location_off_title),
                confirmButton = {
                    QuietButton({
                        shell.dismissNeed()
                        runCatching {
                            context.startActivity(
                                android.content.Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.fromParts("package", context.packageName, null)),
                            )
                        }
                    }) { Text(stringResource(R.string.location_open_settings)) }
                },
                dismissButton = { QuietButton(shell::dismissNeed) { Text(stringResource(R.string.location_not_now)) } },
            ) { Text(stringResource(R.string.location_off_body)) }
            }
        }
        else -> Unit
    }
    }
    }

}

@Composable
private fun <T> kotlinx.coroutines.flow.StateFlow<T>.collectAsStateLifecycle(): androidx.compose.runtime.State<T> = collectAsStateWithLifecycle()

/** The edge of a card over the map at night: a shadow doesn't show on the dark map, a hairline does. */
@Composable
internal fun nightEdge(): BorderStroke? = if (polaris.isNight) BorderStroke(1.dp, androidx.compose.ui.graphics.Color.White.copy(alpha = 0.16f)) else null

/** The card of departures beside a route, kept as its page's three names. */
private val DockedSaver = androidx.compose.runtime.saveable.listSaver<androidx.compose.runtime.MutableState<BoardPage?>, String>(
    save = { it.value?.run { listOf(searchId, journeyId, legId) } ?: emptyList() },
    restore = { saved -> mutableStateOf(if (saved.size == 3) BoardPage(saved[0], saved[1], saved[2]) else null) },
)

/** Which rest a page asks for when it comes on top: Home goes back to the person's own, the others to half. */
private fun preferredRest(key: NavKey?): Rest? = when (key) {
    null, is HomePage -> null
    // Go's rest is the low bar (its header and the step button), as iOS's Go rest is: the map leads.
    is GoPage -> Rest.Low
    else -> Rest.Half
}

@Composable
private fun MapAndSheet(
    graph: AppGraph,
    shell: ShellViewModel,
    pages: androidx.navigation3.runtime.NavBackStack<NavKey>,
    night: Boolean,
    openSearch: (SearchFor) -> Unit,
    openSettings: () -> Unit,
    openAlerts: () -> Unit,
    openAlert: (polaris.engine.RouteAlert) -> Unit,
) {
    val scene = LocalScene.current
    val context = LocalContext.current
    val density = LocalDensity.current
    val direction = LocalLayoutDirection.current
    val scope = rememberCoroutineScope()
    val layout = LocalWindowLayout.current
    // Folded, unfolded or turned with a ride's departures open, they stay open where this shape has them.
    val docked = rememberSaveable(saver = DockedSaver) { mutableStateOf(null) }
    val docks = layout.docks
    remember(docks) {
        val open = OpenDepartures(pages.toList(), docked.value).placed(docks)
        docked.value = open.docked
        if (open.pages.size < pages.size) pages.removeLastOrNull() else open.pages.drop(pages.size).forEach(pages::add)
    }
    val top = pages.lastOrNull()
    // A route left takes its card with it.
    LaunchedEffect(top) { docked.value = docked.value?.takeIf { it.route in pages } }
    val content = scene.of(top)
    val showsLocation by shell.showsLocation.collectAsStateLifecycle()
    val recentre by shell.recentre.collectAsStateLifecycle()
    val showBusStops by graph.showBusStops.collectAsStateLifecycle()
    val busStopsVersion by graph.busStops.version.collectAsStateLifecycle()
    val nearbyVersion by graph.departures.version.collectAsStateLifecycle()
    val lifecycleState by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsStateLifecycle()
    val isResumed = lifecycleState.isAtLeast(Lifecycle.State.RESUMED)

    var visibleRegion by remember { mutableStateOf<BusStopVisibility.VisibleRegion?>(null) }
    var lastCameraSnapshot by remember { mutableStateOf<CameraSnapshot?>(null) }
    var isCameraMoving by remember { mutableStateOf(false) }
    var shownStopIDs by remember { mutableStateOf<Set<String>>(emptySet()) }
    var cameraFocus by remember { mutableStateOf<CameraFocus?>(null) }
    // Kept in-memory only so a cold restart after process death still frames Home normally.
    var keepHomeCamera by remember { mutableStateOf(false) }
    var savedHomeCamera by remember { mutableStateOf<CameraSnapshot?>(null) }
    var resolvingStopJob by remember { mutableStateOf<Job?>(null) }

    val focusCoordinate: (Coordinate) -> Unit = { coord ->
        shell.busFrames.moved()
        cameraFocus = CameraFocus(coordinate = coord, minZoom = 15.0)
    }
    val openBusStop: (BusStop, String?) -> Unit = { stop, line ->
        graph.busStops.register(stop)
        val currentTop = pages.lastOrNull()
        if (currentTop is HomePage) {
            savedHomeCamera = lastCameraSnapshot
            keepHomeCamera = true
        }
        if (currentTop is BusStopPage) {
            if (currentTop.stop?.id != stop.id || currentTop.initialLine != line) {
                pages[pages.lastIndex] = BusStopPage(stop, line)
            }
        } else {
            pages.add(BusStopPage(stop, line))
        }
    }

    val fallbackNearby = remember(nearbyVersion) { graph.departures.nearby?.value.orEmpty() }
    val fallbackStops = remember(nearbyVersion) { graph.departures.nearbyBusStops.map { it.stop } }
    val stopResult = remember(busStopsVersion, nearbyVersion, visibleRegion, showBusStops, content.allowsBusStopLayer) {
        val region = visibleRegion
        if (region == null || !content.allowsBusStopLayer) {
            BusStopVisibility.Result(emptyList(), showsLetters = false, isZoomedOut = false)
        } else {
            graph.busStops.visibleStops(
                region = region,
                enabled = showBusStops,
                fallbackNearby = fallbackNearby,
                fallbackStops = fallbackStops,
                previouslyShownIDs = shownStopIDs,
            )
        }
    }
    LaunchedEffect(stopResult.stops) {
        shownStopIDs = stopResult.stops.map { it.id }.toSet()
    }
    // Cancel in-flight journey-stop lookups on any navigation or backgrounding so a slow lookup
    // can never push a stop sheet over Go or another page.
    LaunchedEffect(top, isResumed) {
        resolvingStopJob?.cancel()
        resolvingStopJob = null
    }
    LaunchedEffect(isResumed, isCameraMoving, visibleRegion, showBusStops, content.allowsBusStopLayer) {
        val region = visibleRegion ?: return@LaunchedEffect
        if (!isResumed || isCameraMoving || !showBusStops || !content.allowsBusStopLayer) return@LaunchedEffect
        delay(250)
        graph.busStops.loadIfNeeded(region, enabled = true, appKey = graph.settings.tflKey)
    }
    LaunchedEffect(isResumed, content.busStopWatch, content.busWatch) {
        if (!isResumed) return@LaunchedEffect
        val stopWatch = content.busStopWatch
        val lineWatch = content.busWatch
        when {
            stopWatch != null -> graph.liveBuses.runStop(stopWatch) { graph.settings.tflKey }
            lineWatch != null -> graph.liveBuses.run(lineWatch) { graph.settings.tflKey }
            else -> graph.liveBuses.clear()
        }
    }
    // Apart from the watch, so taking another bus marks it at once and asks TfL for nothing.
    LaunchedEffect(content.busMarks) { graph.liveBuses.mark(content.busMarks) }
    LaunchedEffect(content.frame, content.waiting != null) { shell.busFrames.framing(content.frame, isWaiting = content.waiting != null) }
    // Asked for when a bus comes into view: it moves on every half minute.
    val busReach by rememberUpdatedState(content.busMarks?.reach)
    LaunchedEffect(content.frame, content.holdsBus, content.busMarks?.yours) {
        val frame = content.frame ?: return@LaunchedEffect
        val yours = content.busMarks?.yours?.takeIf { content.holdsBus } ?: return@LaunchedEffect
        val found = { graph.liveBuses.ride.value?.lines.orEmpty().map { it.line.lineID }.toSet() }
        shell.busFrames.open(frame, yours, graph.liveBuses.rendered, graph.liveBuses.sheet, found) { busReach }
    }
    LaunchedEffect(content.frame, content.waiting, content.busMarks?.yours) {
        val frame = content.frame ?: return@LaunchedEffect
        val waiting = content.waiting ?: return@LaunchedEffect
        val yours = content.busMarks?.yours
        graph.liveBuses.rendered.map { state ->
            val bus = state.buses.firstOrNull { it.id == yours }
            (state.sooner(bus, busReach) + listOfNotNull(bus)).map { it.id to it.coordinate }
        }.distinctUntilChanged().collect { shell.busFrames.keep(frame, waiting, it) }
    }

    val sheet = rememberSaveable(saver = SheetState.Saver) { SheetState(Rest.Half, Rest.Half) }
    val bars = remember { mutableStateMapOf<NavKey, Int>() }
    val movablePages = remember(graph, shell, pages) {
        movableContentOf { host: SheetHost ->
            CompositionLocalProvider(LocalSheet provides host) {
                SheetPages(
                    graph = graph,
                    shell = shell,
                    pages = pages,
                    docked = docked,
                    openSearch = openSearch,
                    openSettings = openSettings,
                    openAlerts = openAlerts,
                    openAlert = openAlert,
                    openBusStop = openBusStop,
                    onFocusCoordinate = focusCoordinate,
                )
            }
        }
    }
    var dockHeight by remember { mutableStateOf(0) }
    var bannerHeight by remember { mutableStateOf(0) }
    val banner = scene.bannerOf(top)

    // A page coming on top asks for its rest; switching opposite/sibling bus stops keeps the sheet height,
    // and returning from BusStopPage to Home restores the exact camera where the rider was browsing.
    var lastTop by rememberSaveable { mutableStateOf<String?>(null) }
    var lastTopWasBusStop by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(top) {
        if (top != null && top !is HomePage && top !is BusStopPage) {
            keepHomeCamera = false
            savedHomeCamera = null
        }
        val name = top.toString()
        val isBusStop = top is BusStopPage
        if (lastTop == null) {
            lastTop = name
            lastTopWasBusStop = isBusStop
            return@LaunchedEffect
        }
        if (name == lastTop) return@LaunchedEffect
        val switchedBetweenStops = lastTopWasBusStop && isBusStop
        val returnedFromStopToHome = lastTopWasBusStop && top is HomePage
        lastTop = name
        lastTopWasBusStop = isBusStop
        if (returnedFromStopToHome) {
            savedHomeCamera?.let { snap ->
                cameraFocus = CameraFocus(coordinate = snap.center, exactZoom = snap.zoom)
                savedHomeCamera = null
            }
        }
        if (switchedBetweenStops) return@LaunchedEffect
        val rest = preferredRest(top)
        if (rest == null) sheet.restore(scope) else sheet.request(scope, rest)
    }

    BoxWithConstraints(Modifier.fillMaxSize().background(polaris.paper)) {
        val heightPx = constraints.maxHeight.toFloat()
        val wide = layout.wide
        val short = layout.short
        val statusTop = WindowInsets.statusBars.asPaddingValues().calculateTopPadding()
        val navBottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
        // The three buttons, where the phone has them: nothing for a gesture bar, which text can run under.
        val navButtons = WindowInsets.tappableElement.asPaddingValues().calculateBottomPadding()

        val cardStart = 16.dp
        val cardWidth = layout.cardWidth

        if (!wide) {
            val barPx = bars[top] ?: with(density) { (72.dp).roundToPx() }
            val handlePx = with(density) { 28.dp.toPx() }
            val anchors = buildMap {
                put(Rest.Low, heightPx - (barPx + handlePx + with(density) { navBottom.toPx() }))
                // At the largest text the half rest sits higher (70% of the window), so the first route card
                // fits whole under the page's two-row trip and wrapped controls.
                // Open tall, the half rest is 48 dp below the fold, so neither the sheet's edge nor the map's
                // credit sits on it.
                val foldRest = layout.foldBottomPx?.let { it + with(density) { 48.dp.toPx() } }?.takeIf { it < heightPx * 0.7f }
                val half = foldRest ?: (heightPx * if (short) 0.42f else if (density.fontScale >= 1.5f) 0.30f else 0.52f)
                // Go's banner, however many lines it grows to, stays whole above the half rest, with the
                // credit and a strip of map under it, so the credit never sits on the banner.
                // 176 dp: the map fits only with 120 dp clear inside its padding (24 dp under the
                // banner, 32 dp over the credit), so your dot is framed above the credit.
                val underBanner = if (banner != null && bannerHeight > 0) with(density) { statusTop.toPx() + 12.dp.toPx() + bannerHeight + 176.dp.toPx() } else 0f
                // The buttons take their height off the foot, so the sheet rests that much higher.
                put(Rest.Half, maxOf(half - with(density) { navButtons.toPx() }, underBanner).coerceAtMost(heightPx * 0.6f))
                // Full height covers the map (and with it the credit): the sheet runs under the status bar.
                if (!short) put(Rest.Full, 0f)
            }
            LaunchedEffect(anchors) { sheet.updateAnchors(scope, anchors) }
        }

        val host = remember(wide, sheet) {
            SheetHost(
                state = if (wide) null else sheet,
                wide = wide,
                requestRest = { sheet.request(scope, it) },
                restoreRest = { sheet.restore(scope) },
                onBar = { key, h -> bars[key] = h },
            )
        }

        // What covers the map, for its credit and for fitting routes into the part left showing.
        val bannerDp = if (banner != null) with(density) { bannerHeight.toDp() } + 8.dp else 0.dp
        val endControlGutter = when {
            short && content.allowsBusStopLayer -> 124.dp
            wide -> 72.dp
            else -> 64.dp
        }
        val covered = if (wide) {
            PaddingValues(start = layout.mapStart, top = statusTop + 16.dp + bannerDp, end = endControlGutter, bottom = navBottom)
        } else {
            val sheetTop = if (sheet.top.isNaN()) heightPx else sheet.top
            PaddingValues(top = statusTop + 8.dp + bannerDp, end = endControlGutter, bottom = with(density) { (heightPx - sheetTop).coerceAtLeast(0f).toDp() })
        }
        // Bus stop discovery covers the full visible map edge-to-edge (excluding sheet/card, fold, and bars only).
        val busStopPadding = if (wide) {
            PaddingValues(start = layout.mapStart, top = statusTop + bannerDp, end = 0.dp, bottom = navBottom)
        } else {
            val sheetTop = if (sheet.top.isNaN()) heightPx else sheet.top
            PaddingValues(top = statusTop + bannerDp, end = 0.dp, bottom = with(density) { (heightPx - sheetTop).coerceAtLeast(0f).toDp() })
        }

        // Where the controls and the docked card are over the map, for its buses to keep clear of.
        val overMap = remember { mutableMapOf<String, Rect>() }
        // Turned on its side, a phone has its buttons or its camera down one edge, over the map: nothing to read goes under them.
        val sides = WindowInsets.safeDrawing.let { insets ->
            val (left, right) = insets.getLeft(density, direction).toFloat() to insets.getRight(density, direction).toFloat()
            val width = constraints.maxWidth.toFloat()
            listOf(Rect(0f, 0f, left, heightPx), Rect(width - right, 0f, width, heightPx)).filter { it.width > 0 }
        }
        // A bus has its minutes under it.
        val underBus = if (content.holdsBus || content.waiting != null || content.showsBuses) 16.dp else 0.dp
        PolarisMap(
            drawing = content.drawing,
            others = content.others,
            frame = if (top is HomePage && keepHomeCamera) null else shell.busFrames.of(content.frame),
            night = night,
            modifier = Modifier.fillMaxSize().semantics { isTraversalGroup = true; traversalIndex = 1f },
            contentPadding = covered,
            busStopPadding = busStopPadding,
            overMap = { overMap.values + sides },
            // Wide, routes are fitted above the docked card too (the credit stays at the foot).
            // Routes are framed above the credit too, so it never covers the start of a walk or your dot.
            fitPadding = if (wide && scene.dockOf(top) != null) PaddingValues(
                start = covered.calculateStartPadding(direction), top = covered.calculateTopPadding(), end = covered.calculateEndPadding(direction),
                // The card stands above the credit.
                bottom = with(density) { dockHeight.toDp() } + navBottom + 64.dp + underBus,
            ) else PaddingValues(
                start = covered.calculateStartPadding(direction), top = covered.calculateTopPadding(), end = covered.calculateEndPadding(direction),
                bottom = covered.calculateBottomPadding() + 32.dp + underBus,
            ),
            // The docked card (wide) and Go's banner are measured after the routes come: a change
            // in either fits the frame again inside the room left.
            // On Go the step is framed again in whatever the sheet's rest leaves showing, so your dot and
            // the next point stay above the credit when the sheet rises (an offer raises it). Once it has
            // stopped there: on the way, the room left is still the old rest's.
            refitOn = listOf(if (wide) dockHeight else null, if (banner != null) bannerHeight else null, if (banner != null && !wide) sheet.settled else null),
            holdFit = !wide && !sheet.isStill,
            showLocation = showsLocation,
            recentre = recentre,
            estimate = content.estimate,
            fitKey = content.fitKey,
            busStops = stopResult.stops,
            selectedStop = content.selectedStop,
            showsStopLetters = stopResult.showsLetters,
            muteBusStops = content.muteBusStops,
            liveBuses = graph.liveBuses,
            clock = graph.clock,
            cameraFocus = cameraFocus,
            allowJourneyStopTap = content.allowJourneyStopTap,
            onCameraMoveStarted = {
                isCameraMoving = true
                shell.busFrames.moved()
            },
            onRegionChanged = { region, snapshot ->
                isCameraMoving = false
                visibleRegion = region
                if (snapshot != null) lastCameraSnapshot = snapshot
            },
            onTapBus = { vehicleID ->
                graph.liveBuses.selectBus(vehicleID)
                // During Go the map stays with you. On BusStopPage, StopScreen focuses the selected bus cleanly once via LaunchedEffect.
                if (top?.isGo != true && top !is BusStopPage) {
                    graph.liveBuses.rendered.value.buses.firstOrNull { it.id == vehicleID }
                        ?.let { focusCoordinate(it.coordinate) }
                }
            },
            onTapBusStop = { stopID ->
                val currentTop = pages.lastOrNull()
                if (currentTop is BusStopPage && currentTop.stop?.id == stopID) return@PolarisMap
                val hit = stopResult.stops.firstOrNull { it.id == stopID }
                    ?: content.selectedStop?.takeIf { it.id == stopID }
                if (hit != null) openBusStop(hit, null)
            },
            onTapJourneyBusStop = { coord, name, busLine ->
                val originPage = pages.lastOrNull()
                resolvingStopJob?.cancel()
                resolvingStopJob = scope.launch {
                    val resolved = graph.busStops.resolveStop(
                        coordinate = coord,
                        name = name,
                        line = busLine,
                        appKey = graph.settings.tflKey,
                        fallbackNearby = fallbackNearby,
                        fallbackStops = fallbackStops,
                    )
                    if (!isResumed || pages.lastOrNull() != originPage) return@launch
                    if (resolved != null) {
                        openBusStop(resolved, null)
                    } else {
                        Toast.makeText(context, R.string.bus_stop_unavailable, Toast.LENGTH_SHORT).show()
                    }
                }
            },
            overlay = {
                // The status bar's clock and icons sit on a soft band of paper, not straight on map labels.
                // Opaque behind the bar itself, fading out over 16 dp below it, at every rest.
                val band = polaris.paper
                Box(
                    Modifier.align(Alignment.TopCenter).fillMaxWidth().height(statusTop + 16.dp)
                        .background(
                            androidx.compose.ui.graphics.Brush.verticalGradient(
                                0f to band.copy(alpha = 0.96f),
                                (statusTop / (statusTop + 16.dp)) to band.copy(alpha = 0.96f),
                                1f to band.copy(alpha = 0f),
                            ),
                        ),
                )
                banner?.let { card ->
                    // Go's instruction, across the top of the map (of the map half when wide), below the status bar.
                    Box(
                        Modifier.align(if (wide) Alignment.TopStart else Alignment.TopCenter)
                            .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal))
                            .padding(start = if (wide) layout.mapStart - layout.safeStart else 10.dp, end = 10.dp, top = 8.dp)
                            // A phone's width, centred, in a very wide phone layout (open tall), not a bar with its words in a third of it.
                            .then(if (wide) Modifier.widthIn(max = 520.dp) else Modifier.phoneWidth())
                            .onSizeChanged { bannerHeight = it.height },
                    ) { card() }
                }
                val controlsModifier = Modifier.align(Alignment.TopEnd)
                    .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.End))
                    .padding(top = 12.dp + bannerDp, end = 12.dp)
                    .onGloballyPositioned { overMap["controls"] = it.boundsInRoot() }
                val toggleBusStops: () -> Unit = {
                    val isZoomedOut = stopResult.isZoomedOut || ((visibleRegion?.metersPerDp ?: 0.0) > BusStopVisibility.MAX_AUTO_METERS_PER_DP)
                    if (isZoomedOut) shell.busFrames.moved()
                    when {
                        !showBusStops -> {
                            graph.setShowBusStops(true)
                            if (isZoomedOut) cameraFocus = CameraFocus(coordinate = null, minZoom = 15.2)
                        }
                        isZoomedOut -> {
                            cameraFocus = CameraFocus(coordinate = null, minZoom = 15.2)
                        }
                        else -> graph.setShowBusStops(false)
                    }
                }
                if (short) {
                    Row(controlsModifier, horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (content.allowsBusStopLayer) {
                            BusStopsButton(
                                enabled = showBusStops,
                                zoomedOut = stopResult.isZoomedOut,
                                visibleStops = stopResult.stops,
                                onClick = toggleBusStops,
                                onHide = { graph.setShowBusStops(false) },
                                onSelectStop = { openBusStop(it, null) },
                            )
                        }
                        LocationButton(Modifier) {
                            keepHomeCamera = false
                            savedHomeCamera = null
                            shell.locateMe()
                        }
                    }
                } else {
                    Column(controlsModifier, verticalArrangement = Arrangement.spacedBy(10.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                        LocationButton(Modifier) {
                            keepHomeCamera = false
                            savedHomeCamera = null
                            shell.locateMe()
                        }
                        if (content.allowsBusStopLayer) {
                            BusStopsButton(
                                enabled = showBusStops,
                                zoomedOut = stopResult.isZoomedOut,
                                visibleStops = stopResult.stops,
                                onClick = toggleBusStops,
                                onHide = { graph.setShowBusStops(false) },
                                onSelectStop = { openBusStop(it, null) },
                            )
                        }
                    }
                }
                if (wide) {
                    scene.dockOf(top)?.let { dock ->
                        // At the foot of the map half, above the map's credit.
                        Box(
                            Modifier.align(Alignment.BottomEnd)
                                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.End))
                                .padding(end = 16.dp, bottom = 64.dp, top = statusTop + 80.dp)
                                .widthIn(max = 380.dp),
                        ) { Box(Modifier.onSizeChanged { dockHeight = it.height }.onGloballyPositioned { overMap["dock"] = it.boundsInRoot() }) { dock() } }
                        DisposableEffect(Unit) { onDispose { overMap.remove("dock") } }
                    }
                }
            },
        )

        // One set of pages that moves between the sheet and the wide card when the phone folds or
        // turns, so each page keeps its state (its scroll position included) rather than starting again.
        val sheetContent: @Composable () -> Unit = { movablePages(host) }

        if (wide) {
            Surface(
                Modifier
                    .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Vertical + WindowInsetsSides.Start))
                    .padding(start = cardStart, top = if (short) 4.dp else 12.dp, bottom = if (short) 4.dp else 12.dp)
                    .width(cardWidth)
                    .fillMaxHeight()
                    .semantics { isTraversalGroup = true; traversalIndex = 0f },
                shape = MaterialTheme.shapes.extraLarge,
                color = polaris.paper,
                shadowElevation = 6.dp,
                border = nightEdge(),
            ) { sheetContent() }
        } else {
            val fullHeight = with(density) { (heightPx - (sheet.anchors[Rest.Full] ?: sheet.anchors[Rest.Half] ?: 0f)).toDp() }
            BottomSheet(
                sheet,
                Modifier.align(Alignment.TopCenter).height(fullHeight).semantics { isTraversalGroup = true; traversalIndex = 0f },
            ) { sheetContent() }
            // A list runs on under the buttons: unseen, so they never sit on a time.
            if (navButtons > 0.dp) Box(Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(navButtons).background(polaris.paper))
        }
    }
}

@Composable
private fun SheetPages(
    graph: AppGraph,
    shell: ShellViewModel,
    pages: androidx.navigation3.runtime.NavBackStack<NavKey>,
    docked: androidx.compose.runtime.MutableState<BoardPage?>,
    openSearch: (SearchFor) -> Unit,
    openSettings: () -> Unit,
    openAlerts: () -> Unit,
    openAlert: (polaris.engine.RouteAlert) -> Unit,
    openBusStop: (BusStop, String?) -> Unit,
    onFocusCoordinate: (Coordinate) -> Unit,
) {
    // Pages slide in from the end; going back, the page on top slides away over the one under it
    // (and follows the finger during predictive back). Each page is opaque, so they never overlap.
    val paper = polaris.paper
    val end = if (LocalLayoutDirection.current == LayoutDirection.Rtl) -1 else 1
    val page: @Composable (@Composable () -> Unit) -> Unit = { content -> Box(Modifier.fillMaxSize().background(paper)) { content() } }
    NavDisplay(
        backStack = pages,
        onBack = { if (pages.size > 1) pages.removeLastOrNull() },
        entryDecorators = listOf(rememberSaveableStateHolderNavEntryDecorator(), rememberViewModelStoreNavEntryDecorator()),
        // From the end edge: the right, or the left in a right-to-left language.
        transitionSpec = { slideInHorizontally { it * end } togetherWith ExitTransition.KeepUntilTransitionsFinished },
        popTransitionSpec = { (EnterTransition.None togetherWith slideOutHorizontally { it * end }).apply { targetContentZIndex = -1f } },
        predictivePopTransitionSpec = { (EnterTransition.None togetherWith slideOutHorizontally { it * end }).apply { targetContentZIndex = -1f } },
        entryProvider = entryProvider {
            entry<HomePage> { key -> page { HomeScreen(key, graph, shell, openSearch, openSettings, openAlerts = openAlerts, openLine = { line -> if (pages.lastOrNull() == key) pages.add(LinePage(line.id, line.stopName)) }, openGo = { if (pages.lastOrNull() == key) pages.add(GoPage) }) } }
            entry<ResultsPage> { key ->
                page {
                    ResultsScreen(key, graph, shell, openSearch, onBack = { pages.removeLastOrNull() }) { journeyId, ride ->
                        pages.add(JourneyPage(key.id, journeyId))
                        if (ride != null) pages.add(BoardPage(key.id, journeyId, ride.id))
                    }
                }
            }
            entry<JourneyPage> { key ->
                page {
                    JourneyScreen(
                        key, graph, shell, onBack = { pages.removeLastOrNull() },
                        openGo = { if (pages.lastOrNull() == key) pages.add(GoPage) },
                        openAlert = openAlert,
                        onFocusCoordinate = onFocusCoordinate,
                        docked = docked.value?.takeIf { it.route == key }?.legId,
                        dock = { leg -> docked.value = leg?.let { BoardPage(key.searchId, key.journeyId, it.id) } },
                    ) { leg ->
                        if (pages.lastOrNull() == key) pages.add(BoardPage(key.searchId, key.journeyId, leg.id))
                    }
                }
            }
            entry<GoPage> { key ->
                page {
                    GoScreen(
                        key, graph, openSettings,
                        openBoard = { leg -> if (pages.lastOrNull() == key) pages.add(GoBoardPage(leg.id)) },
                        onLeave = { pages.removeAll { it.isGo } },
                    )
                }
            }
            entry<GoBoardPage> { key -> page { GoBoardScreen(key, graph, onBack = { pages.removeLastOrNull() }) } }
            entry<BoardPage> { key -> page { BoardScreen(key, graph, onBack = { pages.removeLastOrNull() }) } }
            entry<LinePage> { key ->
                page {
                    LineScreen(
                        key, graph, shell,
                        onBack = { pages.removeLastOrNull() },
                        onFocusCoordinate = onFocusCoordinate,
                    )
                }
            }
            entry<BusStopPage> { key ->
                page {
                    StopScreen(
                        key = key,
                        graph = graph,
                        onBack = { pages.removeLastOrNull() },
                        onSwitchStop = openBusStop,
                        onFocusCoordinate = onFocusCoordinate,
                        onRefreshNearby = shell::refreshNearby,
                        nearbyAsking = shell.nearbyLoading.collectAsStateWithLifecycle().value,
                        nearbyReady = canRefreshNearby(shell),
                    )
                }
            }
        },
    )
}

/** Floating Locate control, top right, clear of the sheet at every rest. */
@Composable
private fun LocationButton(modifier: Modifier, onClick: () -> Unit) {
    val description = stringResource(R.string.location_show_mine)
    Surface(modifier.size(48.dp), shape = CircleShape, color = polaris.surface, shadowElevation = 3.dp) {
        IconButton(onClick = onClick, modifier = Modifier.semantics { contentDescription = description }) {
            Symbol(R.drawable.sym_my_location, null, tint = polaris.tint)
        }
    }
}

/**
 * Floating Bus stops layer toggle with 3 distinct visual & TalkBack states (active, zoomed-out, off),
 * plus TalkBack custom actions and long-press access to browse visible bus stops in view without needing
 * to tap individual MapLibre canvas pins.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun BusStopsButton(
    enabled: Boolean,
    zoomedOut: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    visibleStops: List<BusStop> = emptyList(),
    onHide: (() -> Unit)? = null,
    onSelectStop: ((BusStop) -> Unit)? = null,
) {
    val c = polaris
    var browseMenuOpen by remember { mutableStateOf(false) }
    val actionDesc = when {
        !enabled -> stringResource(R.string.bus_stops_show)
        zoomedOut -> stringResource(R.string.bus_stops_zoom_in)
        else -> stringResource(R.string.bus_stops_hide)
    }
    val stateDesc = when {
        !enabled -> stringResource(R.string.bus_stops_state_off)
        zoomedOut -> stringResource(R.string.bus_stops_state_zoom_in)
        else -> stringResource(R.string.bus_stops_state_on)
    }
    val browseLabel = stringResource(R.string.bus_stops_browse_in_view)
    val hideLabel = stringResource(R.string.bus_stops_hide)

    val active = enabled && !zoomedOut
    val fill = if (active) c.tint else c.surface
    val iconTint = when {
        active -> if (c.isNight) c.navy else androidx.compose.ui.graphics.Color.White
        enabled && zoomedOut -> c.tint
        else -> c.inkSoft
    }
    val border = if (enabled && zoomedOut) BorderStroke(1.5.dp, c.tint) else null

    val actions = buildList {
        if (visibleStops.isNotEmpty() && onSelectStop != null) {
            add(CustomAccessibilityAction(browseLabel) { browseMenuOpen = true; true })
        }
        if (enabled && zoomedOut && onHide != null) {
            add(CustomAccessibilityAction(hideLabel) { onHide(); true })
        }
    }

    Box(modifier) {
        Surface(
            modifier = Modifier
                .size(48.dp)
                .combinedClickable(
                    role = Role.Button,
                    onClick = onClick,
                    onLongClick = if (visibleStops.isNotEmpty() && onSelectStop != null) {
                        { browseMenuOpen = true }
                    } else null,
                )
                .semantics {
                    contentDescription = actionDesc
                    stateDescription = stateDesc
                    if (actions.isNotEmpty()) customActions = actions
                },
            shape = CircleShape,
            color = fill,
            border = border,
            shadowElevation = 3.dp,
        ) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Symbol(R.drawable.sym_directions_bus, null, tint = iconTint)
            }
        }
        if (visibleStops.isNotEmpty() && onSelectStop != null) {
            DropdownMenu(expanded = browseMenuOpen, onDismissRequest = { browseMenuOpen = false }) {
                visibleStops.take(12).forEach { stop ->
                    val flagPrefix = stop.letter?.let { stringResource(R.string.bus_stop_flag, it) + " · " }.orEmpty()
                    val routes = stop.lines.take(6).joinToString(", ")
                    DropdownMenuItem(
                        text = {
                            Column {
                                Text("$flagPrefix${stop.name}", style = MaterialTheme.typography.bodyMedium, color = c.ink)
                                if (routes.isNotEmpty()) {
                                    Text(routes, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
                                }
                            }
                        },
                        onClick = {
                            browseMenuOpen = false
                            onSelectStop(stop)
                        },
                    )
                }
            }
        }
    }
}
