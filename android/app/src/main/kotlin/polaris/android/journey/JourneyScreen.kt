package polaris.android.journey

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.PlainTooltip
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import kotlinx.coroutines.launch
import polaris.android.R
import polaris.android.app.AppGraph
import polaris.android.shell.JourneyPage
import polaris.android.shell.LocalScene
import polaris.android.shell.LocalSheet
import polaris.android.shell.LocalWindowLayout
import polaris.android.shell.MapScene
import polaris.android.shell.Rest
import polaris.android.shell.SceneEffect
import polaris.android.shell.SheetPage
import polaris.android.shell.factory
import polaris.android.shell.framedAgainKey
import polaris.android.shell.nightEdge
import polaris.android.ui.Dimens
import polaris.android.ui.QuietButton
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.android.ui.surface
import polaris.engine.BusSnapshot
import polaris.engine.BusWatch
import polaris.engine.Coordinate
import polaris.engine.JourneyMap
import polaris.engine.Leg
import polaris.engine.LiveBusStore
import polaris.engine.Loadable
import polaris.engine.RouteAlert
import polaris.engine.TfLLines
import polaris.engine.TripPlanner

/**
 * One route (iOS's `JourneySheet`): when to leave, when you're there and Go, held above one line
 * down the page with every place, walk and ride on it, and each ride's departures as one control. A
 * tap on another departure re-times the whole route. Go starts the live trip and opens its page;
 * while that trip runs the button returns to it.
 *
 * On a phone a ride's full list opens as a page; wide, it docks at the foot of the map half beside
 * the route, as iOS does on the Duo.
 */
@Composable
fun JourneyScreen(
    key: JourneyPage,
    graph: AppGraph,
    shell: polaris.android.shell.ShellViewModel,
    onBack: () -> Unit,
    openGo: () -> Unit,
    /** An alert drafted from this route's TfL lines, to check and save (the bell). */
    openAlert: (RouteAlert) -> Unit = {},
    onFocusCoordinate: (Coordinate) -> Unit = {},
    openBoard: (Leg) -> Unit,
) {
    val model: JourneyViewModel = viewModel(factory = factory { JourneyViewModel(graph, key.searchId, key.journeyId) })
    val ui by model.ui.collectAsStateWithLifecycle()
    val sheet = LocalSheet.current
    val scene = LocalScene.current
    val layout = LocalWindowLayout.current
    val c = polaris
    val night = c.isNight
    val journey = ui.journey
    val query = ui.query
    val planner = graph.planner

    // Go follows this route already: the page then shows it as the trip has it.
    val tripVersion by graph.trips.version.collectAsStateWithLifecycle()
    val following = remember(tripVersion, journey?.id) { journey?.let { graph.trips.following(it.id) } }

    val now = clockTicking(graph.clock)
    val plan = rememberPlan(graph, journey, query, now, enabled = following == null)

    // Wide (not a short landscape window): a ride's full list docks on the map half.
    val docks = sheet.wide && !layout.short
    var docked by rememberSaveable { mutableStateOf<String?>(null) }
    val dockedLeg = journey?.legs?.firstOrNull { it.id == docked }
    var focused by rememberSaveable { mutableStateOf<String?>(null) }
    if (docks && dockedLeg != null && query != null) {
        DisposableEffect(key, dockedLeg, ui.boards[dockedLeg.id], dockedLeg.id in ui.refreshing) {
            scene.dock(key) {
                Surface(shape = MaterialTheme.shapes.extraLarge, color = c.paper, shadowElevation = 6.dp, border = nightEdge()) {
                    // Both are on show, so taking one leaves the list open.
                    RideBoard(
                        graph, journey, query, dockedLeg, ui.boards[dockedLeg.id], dockedLeg.id in ui.refreshing, refresh = { model.refresh(dockedLeg) },
                        onTaken = {}, modifier = Modifier.heightIn(max = 480.dp), close = { docked = null },
                    )
                }
            }
            onDispose { scene.dock(key, null) }
        }
    }
    // Back from the list the map holds the whole route again.
    val openAll: (Leg) -> Unit = { leg ->
        focused = null
        if (docks) docked = leg.id else openBoard(leg)
    }
    // Folded or turned tall with a list docked: keep it in view as a page, as iOS does.
    androidx.compose.runtime.LaunchedEffect(docks, dockedLeg) {
        if (!docks && dockedLeg != null) {
            docked = null
            openBoard(dockedLeg)
        }
    }
    FollowRoute(graph, journey, query, showing = dockedLeg.takeIf { docks }, enabled = following == null)

    // The map: this route alone, framed; a step tapped is framed on its own. The buses are the ones
    // coming for the ride picked out, or the first soon enough for TfL to have any.
    val busRide = when {
        journey == null -> null
        docks && dockedLeg != null -> dockedLeg.takeIf { TripPlanner.isSoon(it, now) }
        else -> journey.legs.filter { BusWatch.fromLeg(it) != null && TripPlanner.isSoon(it, now) }.let { rides -> rides.firstOrNull { it.id == focused } ?: rides.firstOrNull() }
    }
    val busWatch = busRide?.let(planner::watch)
    val yours = busRide?.let { if (following != null) following.board(it)?.planned else plan?.service(it) }?.let { BusSnapshot.vehicle(it.id) }
    val atStop = dockedLeg?.takeIf { docks }
    val window = framedAgainKey()
    // A step tapped again is framed again: the map may have been moved since.
    var asked by rememberSaveable { mutableIntStateOf(0) }
    val content = remember(journey, query, night, focused, busWatch, yours, atStop, window, asked) {
        journey?.let { j ->
            val drawing = JourneyMap.drawing(j, night, query?.origin?.takeUnless { it.isCurrentLocation }?.coordinate, query?.destination?.takeUnless { it.isCurrentLocation }?.coordinate)
            val leg = j.legs.firstOrNull { it.id == focused }
            val frame = atStop?.start?.let { JourneyMap.around(it) }
                ?: leg?.path?.takeIf { it.size > 1 }?.let { p -> JourneyMap.Bounds(p.minOf { it.latitude }, p.minOf { it.longitude }, p.maxOf { it.latitude }, p.maxOf { it.longitude }) }
            MapScene.Content(
                drawing = drawing, frame = frame ?: drawing.bounds, fitKey = "$window:$asked",
                busWatch = busWatch, busMarks = LiveBusStore.Marks(yours, onlyComing = true, isWholeRoute = atStop == null),
                holdsBus = atStop != null || leg == null || BusWatch.fromLeg(leg) != null,
                allowsBusStopLayer = true, muteBusStops = true, allowJourneyStopTap = true,
            )
        } ?: MapScene.Content()
    }
    SceneEffect(key, content)

    // Go: starts the live trip for this route (or goes back to it), asking for location on the tap
    // if it hasn't been allowed (Go still runs on the timetable without it).
    // Then notifications, for the trip in the shade and its alerts (Android 13 and later ask).
    val askNotifications = androidx.activity.compose.rememberLauncherForActivityResult(androidx.activity.result.contract.ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) graph.trips.trip.value?.let { trip -> graph.notifier?.let { n -> n.start(trip.query.destination.name, trip.card(), adopt = true) } }
    }
    val notificationsNeeded = { android.os.Build.VERSION.SDK_INT >= 33 && graph.notifier?.allowed == false }
    val askLocation = androidx.activity.compose.rememberLauncherForActivityResult(androidx.activity.result.contract.ActivityResultContracts.RequestMultiplePermissions()) { result ->
        if (result.values.any { it }) {
            shell.locationAllowed()
            graph.notifier?.startService()
        }
        if (notificationsNeeded()) askNotifications.launch(android.Manifest.permission.POST_NOTIFICATIONS)
    }
    val go: () -> Unit = go@{
        val j = journey ?: return@go
        val q = query ?: return@go
        if (following == null) {
            // As the page has it this moment: the departures you're going for, and when you'd set off.
            val start = planner.plan(j, q.time, graph.clock())
            graph.trips.start(j, q, start.picks, start.journey)
            docked = null
            // Asked here, on the tap that needs them, never at launch: location first, then notifications.
            if (!graph.locator.hasPermission) askLocation.launch(arrayOf(android.Manifest.permission.ACCESS_FINE_LOCATION, android.Manifest.permission.ACCESS_COARSE_LOCATION))
            else if (notificationsNeeded()) askNotifications.launch(android.Manifest.permission.POST_NOTIFICATIONS)
        }
        openGo()
    }

    val notRunning = if (journey == null || following != null) null else RouteStep.notRunning(journey, journey.transitLegs.map { graph.departures.board(it)?.value }, now)
    val heading = journey?.let { RouteHeading.of(it, plan, following, notRunning, now) }
    // Once for the page, whichever layout shows the countdown (a fold or a turn changes it).
    if (heading?.kind is RouteHeading.Kind.Leave) UrgencyAnnouncement(heading.title(now), heading.isUrgent)

    // The bell: an alert for this route's TfL lines, each from where you get on to where you get
    // off. Only with an alerts server, a line TfL may report on, and no trip running on this route.
    val alertsState by graph.alerts.state.collectAsStateWithLifecycle()
    var draftingAlert by remember { mutableStateOf(false) }
    val alertScope = androidx.compose.runtime.rememberCoroutineScope()
    val alertContext = LocalContext.current
    val bell: (() -> Unit)? = if (journey == null || following != null || !alertsState.configured || !TfLLines.mayHaveLines(journey)) null else ({
        // At the most alerts a phone can have, no draft is offered (it couldn't be saved): said instead.
        if (alertsState.isFull) android.widget.Toast.makeText(alertContext, alertContext.getString(R.string.alerts_full, RouteAlert.MAX_ALERTS.toString()), android.widget.Toast.LENGTH_LONG).show()
        else if (!draftingAlert) alertScope.launch {
            draftingAlert = true
            try {
                val draft = graph.lines.draft(journey)
                if (draft != null) openAlert(draft)
                else android.widget.Toast.makeText(alertContext, R.string.journey_alert_none, android.widget.Toast.LENGTH_LONG).show()
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                android.widget.Toast.makeText(alertContext, R.string.journey_alert_failed, android.widget.Toast.LENGTH_LONG).show()
            } finally {
                draftingAlert = false
            }
        }
    })

    val share = if (journey == null || query == null || heading?.hasGo != true) null else {
        val timeline = following?.timeline ?: plan?.timeline
        timeline?.let { shareAction(shareText(query, it, plan?.isArrivalCertain ?: true, now)) }
    }
    val title = query?.destination?.name ?: ""
    val from = query?.let { stringResource(R.string.journey_from, it.origin.name) }
    val top: @Composable (String?) -> Unit = { subtitle -> TopRow(title, subtitle, onBack, bell, draftingAlert, share) }
    // At large text the header would take the whole sheet, so it scrolls with the route.
    val stacked = LocalDensity.current.fontScale >= STACKED
    val actions = RouteActions(
        show = { leg ->
            docked = null
            focused = leg.id
            asked += 1
            // At full height the map is behind the sheet.
            if (sheet.state?.rest == Rest.Full) sheet.request(Rest.Half)
        },
        pick = { departure, leg ->
            if (following != null) following.pick(departure, leg)
            else if (journey != null && query != null) planner.take(departure, leg, journey, query.time)
        },
        all = openAll,
        showBus = { vehicle ->
            graph.liveBuses.selectBus(vehicle)
            graph.liveBuses.rendered.value.buses.firstOrNull { it.id == vehicle }?.let {
                if (sheet.state?.rest == Rest.Full) sheet.request(Rest.Half)
                onFocusCoordinate(it.coordinate)
            }
        },
    )

    SheetPage(key, bar = { top(heading?.bar(now)) }) {
        val list = rememberLazyListState()
        // After Android stopped the app the list comes back before its route does (read from the
        // archive), so the saved place would be clamped to the top: keep it, and go there once
        // the route is in.
        var savedPlace by rememberSaveable { mutableStateOf<List<Int>?>(null) }
        val loaded by androidx.compose.runtime.rememberUpdatedState(journey != null)
        androidx.compose.runtime.LaunchedEffect(list) {
            androidx.compose.runtime.snapshotFlow { listOf(list.firstVisibleItemIndex, list.firstVisibleItemScrollOffset) }
                .collect { if (loaded) savedPlace = it }
        }
        // Restored once every ride's board has answered (or after 3 s), so the strips have their
        // full height and the same offset lands on the same place.
        val boardsIn = journey != null && journey.transitLegs.all { ui.boards[it.id] is Loadable.Loaded || ui.boards[it.id] is Loadable.Failed }
        var restored by rememberSaveable { mutableStateOf(false) }
        androidx.compose.runtime.LaunchedEffect(journey != null, boardsIn) {
            val place = savedPlace
            if (journey == null || restored || place == null || place[0] == 0) return@LaunchedEffect
            if (!boardsIn) kotlinx.coroutines.delay(3_000)
            if (!restored && list.firstVisibleItemIndex == 0) list.scrollToItem(place[0], place[1])
            restored = true
        }
        Column(Modifier.fillMaxSize()) {
            if (!stacked) {
                top(from)
                if (heading != null) RouteHeader(heading, now, go, Modifier.padding(horizontal = Dimens.page).padding(bottom = if (layout.short) 6.dp else 10.dp))
                HorizontalDivider(color = c.hairline)
            }
            LazyColumn(Modifier.fillMaxWidth().weight(1f), state = list, contentPadding = PaddingValues(top = 2.dp, bottom = 24.dp)) { // the sheet stops its pages above the navigation bar
                if (stacked) item(key = "top") {
                    top(from)
                    if (heading != null) RouteHeader(heading, now, go, Modifier.padding(horizontal = Dimens.page).padding(top = 4.dp, bottom = 12.dp))
                }
                when {
                    ui.loading -> item(key = "loading") {
                        Text(stringResource(R.string.journey_loading), Modifier.padding(horizontal = 20.dp, vertical = 12.dp), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
                    }
                    journey == null || query == null -> item(key = "gone") {
                        Column(Modifier.padding(horizontal = 16.dp, vertical = 12.dp).fillMaxWidth().surface(c).padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(stringResource(R.string.journey_gone), style = MaterialTheme.typography.titleSmall, color = c.ink)
                            Text(stringResource(R.string.journey_gone_body), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
                            QuietButton(onClick = onBack) { Text(stringResource(R.string.journey_back_to_routes)) }
                        }
                    }
                    else -> {
                        routeSteps(RouteStep.all(journey, query, plan, following, planner, now, notRunningShown = notRunning != null), journey, query, ui.boards, now, actions)
                        item(key = "foot") { RouteFoot(journey, query) }
                    }
                }
            }
        }
    }
}

/** The page's top row (and its bar at the low rest): up, where to and where from, the bell and Share. */
@Composable
private fun TopRow(title: String, subtitle: String?, onBack: () -> Unit, bell: (() -> Unit)?, bellBusy: Boolean, share: (() -> Unit)?) {
    val c = polaris
    Row(Modifier.fillMaxWidth().padding(start = 4.dp, end = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = onBack) { Symbol(R.drawable.sym_arrow_back, stringResource(R.string.journey_back_to_routes)) }
        Column(Modifier.weight(1f).semantics(mergeDescendants = true) { heading() }) {
            Text(title, style = MaterialTheme.typography.titleMedium, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis)
            subtitle?.let { Text(it, style = MaterialTheme.typography.bodySmall.tabular, color = c.inkSoft, maxLines = 2, overflow = TextOverflow.Ellipsis) }
        }
        bell?.let { make ->
            // One 48 dp slot, whether it holds the bell or the wait for TfL's lines.
            Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) {
                if (bellBusy) androidx.compose.material3.CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                else BellButton(make)
            }
        }
        share?.let { IconButton(onClick = it) { Symbol(R.drawable.sym_share, stringResource(R.string.journey_share), tint = c.inkSoft) } }
    }
}

/**
 * TalkBack hears the countdown once, when it crosses into the last two minutes, not every
 * minute (the text itself is read when the person reaches it).
 */
@Composable
private fun UrgencyAnnouncement(leave: String, urgent: Boolean) {
    val view = androidx.compose.ui.platform.LocalView.current
    // What it was when the page last looked: only a change from not urgent to urgent speaks, so a
    // journey opened inside two minutes says nothing extra (its text is read as usual), and a
    // rotation or fold, which keeps this saved value, doesn't speak again.
    var wasUrgent by rememberSaveable { mutableStateOf<Boolean?>(null) }
    androidx.compose.runtime.LaunchedEffect(urgent) {
        if (wasUrgent == false && urgent) {
            @Suppress("DEPRECATION") view.announceForAccessibility(leave)
        }
        wasUrgent = urgent
    }
}

@Composable
private fun shareAction(text: String): () -> Unit {
    val context = LocalContext.current
    val chooser = stringResource(R.string.journey_share_with)
    return { launchIntent(context, Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text), chooser)) }
}

internal fun launch(context: android.content.Context, url: String) = launchIntent(context, Intent(Intent.ACTION_VIEW, Uri.parse(url)))

/** Hands off to another app; when none can take it, says so rather than doing nothing. */
internal fun launchIntent(context: android.content.Context, intent: Intent) {
    try {
        context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    } catch (e: android.content.ActivityNotFoundException) {
        android.widget.Toast.makeText(context, context.getString(R.string.journey_no_app), android.widget.Toast.LENGTH_SHORT).show()
    } catch (e: SecurityException) {
        android.widget.Toast.makeText(context, context.getString(R.string.journey_no_app), android.widget.Toast.LENGTH_SHORT).show()
    }
}

/** The bell: what it does is its description for TalkBack and, on a long press or a pointer over it, a tooltip in words. */
@OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
@Composable
private fun BellButton(onClick: () -> Unit) {
    val label = stringResource(R.string.journey_alert)
    androidx.compose.material3.TooltipBox(
        positionProvider = androidx.compose.material3.TooltipDefaults.rememberPlainTooltipPositionProvider(),
        tooltip = { PlainTooltip { Text(label) } },
        state = androidx.compose.material3.rememberTooltipState(),
    ) {
        IconButton(onClick = onClick) { Symbol(R.drawable.sym_notifications, label, tint = polaris.inkSoft) }
    }
}
