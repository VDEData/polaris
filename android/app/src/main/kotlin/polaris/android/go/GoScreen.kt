package polaris.android.go

import android.content.Intent
import android.provider.Settings
import polaris.android.ui.keepLastTwo
import polaris.android.ui.ButtonIcon
import polaris.android.ui.OutlineButton
import polaris.android.ui.PrimaryButton
import polaris.android.ui.TonalButton
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Button
import androidx.compose.material3.IconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import polaris.android.ui.QuietButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.isSpecified
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.navigation3.runtime.NavKey
import kotlinx.coroutines.delay
import polaris.android.R
import polaris.android.app.AppGraph
import polaris.android.journey.DeparturePicker
import polaris.android.journey.FilledText
import polaris.android.journey.LiveBusesCard
import polaris.android.journey.PickerPlaceholder
import polaris.android.journey.STACKED
import polaris.android.journey.RouteStep
import polaris.android.journey.StatusLine
import polaris.android.journey.reasonText
import polaris.android.shell.GoPage
import polaris.android.shell.Rest
import polaris.android.shell.LocalScene
import polaris.android.shell.LocalSheet
import polaris.android.shell.LocalWindowLayout
import polaris.android.shell.MapScene
import polaris.android.shell.SceneEffect
import polaris.android.shell.SheetPage
import polaris.android.shell.Waiting
import polaris.android.shell.framedAgainKey
import polaris.android.ui.FractalStar
import polaris.android.ui.HalfDialog
import polaris.android.ui.LegStrip
import polaris.android.ui.LinePill
import polaris.android.ui.Symbol
import polaris.android.ui.modeIcon
import polaris.android.ui.onLineColor
import polaris.android.ui.polaris
import polaris.android.ui.surface
import polaris.android.ui.lineColor
import polaris.android.trip.LocationProblem
import polaris.engine.BusReach
import polaris.engine.BusWatch
import polaris.engine.JourneyMap
import polaris.engine.Connection
import polaris.engine.ReplanMessage
import polaris.engine.RideStatus
import polaris.engine.Leg
import polaris.engine.LiveBusStore
import polaris.engine.LiveTrip
import polaris.engine.Loadable
import polaris.engine.stop
import java.time.Instant
import kotlin.math.roundToInt

/**
 * Go, the live trip (iOS's `LiveGuide` and `GuidanceBanner`): across the top of the map, the
 * instruction for now; in the sheet, when you'll arrive with End, what only you can say (did you
 * get on, have you gone past your stop), a faster way when there is one, the step button, whether
 * you'll make the next ride, its live departures, and the steps (tap one to jump to it). The trip
 * itself lives in [polaris.android.trip.TripSession], so leaving this page
 * (system back) doesn't stop it: the journey page and Home offer the way back, and End stops it.
 *
 * Its rest is the low bar (its own top row and the step button), so the map leads, as on iOS.
 */
@Composable
fun GoScreen(key: GoPage, graph: AppGraph, openSettings: () -> Unit, openBoard: (Leg) -> Unit, onLeave: () -> Unit) {
    val version by graph.trips.version.collectAsStateWithLifecycle()
    val live by graph.trips.trip.collectAsStateWithLifecycle()
    val trip = live
    val c = polaris
    val words = GoWords(LocalContext.current.resources)

    if (trip == null) {
        // Ended elsewhere, or past its time after Android stopped the app: nothing to follow.
        LaunchedEffect(Unit) { onLeave() }
        SheetPage(key, bar = {}) {
            Text(stringResource(R.string.go_ended), Modifier.padding(20.dp), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
        }
        return
    }
    // Read whenever the trip changes what's shown here (its own looks, a tap, a board coming in).
    @Suppress("UNUSED_EXPRESSION") version
    // A board being looked up, or failing, changes nothing in the trip but is shown here.
    val boards by graph.departures.version.collectAsStateWithLifecycle()
    @Suppress("UNUSED_EXPRESSION") boards
    val now = secondsWhenClose(trip, graph.clock)
    // Checked when the page comes back on screen (from the system settings, say).
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    val resumed by lifecycle.currentStateFlow.collectAsStateWithLifecycle()
    val notificationsOff = remember(resumed, version) { graph.notifier?.allowed == false }
    // Why Go can't follow you, if it can't, with the way to let it: whatever the step, but not before it means to or once there.
    val problem = remember(resumed, version) { graph.tracker.problem }.takeUnless { trip.isUpcoming || trip.arrived }
    val end: () -> Unit = {
        graph.trips.end()
        onLeave()
    }
    // Ending stops the alerts, and a step tapped by mistake moves the whole trip: each is asked first.
    var ending by rememberSaveable { mutableStateOf(false) }
    var jumping by rememberSaveable { mutableStateOf<Int?>(null) }
    if (ending && !trip.arrived) EndDialog(onEnd = { ending = false; end() }, onKeep = { ending = false })
    jumping?.let { index ->
        if (trip.arrived || index == trip.legIndex || index !in trip.journey.legs.indices) LaunchedEffect(index) { jumping = null }
        else JumpDialog(trip, index, words, onJump = { jumping = null; trip.select(index) }, onCancel = { jumping = null })
    }
    // Once there, there's nothing left to stop.
    val askEnd: () -> Unit = { if (trip.arrived) end() else ending = true }

    // On the way to a bus, which to go for is the thing to decide, so its departures lead; at the stop, or
    // where Go can't see you, the step you tap comes first.
    val ahead = trip.departuresAhead
    val isOnTheWay = ahead != null && trip.nextRide != null && trip.trustedPosition != null
    // The buses, asked for by a tap, until the step changes: on where yours is, with the next couple you
    // could catch, or on another's row.
    var busesShown by remember(trip.journey, trip.legIndex, trip.isWaiting) { mutableStateOf<BusesShown?>(null) }
    val sheet = LocalSheet.current
    val showBuses: (String?) -> Unit = show@{ tapped ->
        val stop = (trip.nextRide ?: trip.leg).path.firstOrNull() ?: return@show
        val buses = graph.liveBuses
        // Picked out, as on a route's page, which also draws one waiting behind another to start.
        buses.selectBus(tapped)
        val row = tapped?.let(buses::whereIs)
        val places = if (row != null) listOf(stop, row) else buses.rendered.value.around(stop, trip.busReach, trip.markedBus)
        if (places.isEmpty()) return@show
        val yours = trip.markedBus?.let(buses::whereIs)
        busesShown = BusesShown(
            JourneyMap.around(places, Waiting.STREET), (busesShown?.asked ?: 0) + 1,
            isFollowed = row == null && (yours == null || Waiting.step(JourneyMap.metres(yours, stop)) != null),
        )
        // At full height the sheet is over the map.
        if (sheet.state?.rest == Rest.Full) sheet.request(Rest.Half)
    }
    OnTheMap(key, graph, trip, words, now, busesShown)
    // A new faster way raises the sheet from its low rest so the card and its buttons are whole,
    // as iOS does (wide open the card already shows it). So does a question.
    val offered = trip.offer?.journey?.id ?: trip.asking?.let { "asking.${it.leg}.${it.departure}" } ?: if (trip.overshot) "past.${trip.legIndex}" else null
    // It raises the sheet so its card, with both its choices, is in view: to half, or at large text
    // (where the choices stack) to full.
    val largeText = LocalDensity.current.fontScale >= 1.5f
    // Never from under the person's finger (it waits for a drag to end), and back to their own rest
    // when the offer goes.
    var raisedForOffer by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(offered) {
        if (sheet.wide) return@LaunchedEffect
        if (offered == null) {
            if (raisedForOffer) sheet.restore()
            raisedForOffer = false
            return@LaunchedEffect
        }
        while (sheet.state?.beingDragged == true) kotlinx.coroutines.delay(150)
        val rest = sheet.state?.rest
        val to = if (largeText && rest != Rest.Full) Rest.Full else if (rest == Rest.Low) Rest.Half else null
        if (to != null) {
            sheet.request(to)
            raisedForOffer = true
        }
    }
    StepAnnouncement(trip, words, now)

    SheetPage(key, bar = {
        Column(Modifier.padding(horizontal = 16.dp).padding(bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Header(trip, words, openSettings, askEnd)
            UndoRow(trip, words)
            if (trip.asking != null || trip.overshot) Question(trip, words) else {
                // The next few buses too, where that leaves most of the window to the map.
                val height = LocalWindowLayout.current.height
                if (isOnTheWay && !largeText && height.isSpecified && height >= 640.dp) Departures(ahead.ride, trip, now, openBoard)
                StepButton(trip, words)
            }
        }
    }) {
        val list = rememberLazyListState()
        KeepRestoredPlace(list)
        // When you'll arrive and End stay put over the steps; at large text they'd take the whole
        // sheet, so they scroll with them.
        Column(Modifier.fillMaxSize()) {
            if (!largeText) {
                Box(Modifier.padding(horizontal = 16.dp).padding(top = if (sheet.wide) 16.dp else 4.dp, bottom = 10.dp)) { Header(trip, words, openSettings, askEnd) }
                HorizontalDivider(color = c.hairline)
            }
            LazyColumn(
                Modifier.fillMaxWidth().weight(1f),
                state = list,
                contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = if (!largeText) 12.dp else if (sheet.wide) 16.dp else 4.dp, bottom = 24.dp),
            ) {
                // Every slot is always there, empty when it has nothing to show, so a list restored
                // after the process was ended finds its place before the trip's later parts arrive.
                slot("header", if (largeText) ({ Header(trip, words, openSettings, askEnd) }) else null)
                slot("undo", if (trip.undo != null) ({ UndoRow(trip, words) }) else null)
                // What only you can say comes first, so a faster way never buries it.
                slot("question", if (trip.asking != null || trip.overshot) ({ Question(trip, words) }) else null)
                // A faster way leads, above the step: it's the decision to make now.
                val offer = trip.offerMessage
                val status = replanLine(trip)
                // No signal, asked by hand: asked again from the same place.
                val again = trip.canFindFaster && status is Line.Message && status.message is ReplanMessage.NoSignal
                slot("lead", if (offer != null || status != null) ({
                    if (offer != null) OfferCard(trip, words.said(offer), trip.offer)
                    else if (status != null) StatusCard(status, words, if (again) trip::findFaster else null)
                }) else null)
                slot("onTheWay", if (isOnTheWay) ({ DeparturesCard(ahead.ride, graph, trip, now, openBoard, showBuses) }) else null)
                slot("step", if (trip.manualStep != null && !trip.overshot) ({ StepButton(trip, words) }) else null)
                slot("atTheStop", if (ahead != null && !isOnTheWay) ({ DeparturesCard(ahead.ride, graph, trip, now, openBoard, showBuses) }) else null)
                slot("later", if (trip.isUpcoming) ({
                    val (title, detail) = words.leaveLater(trip)
                    Notice(R.drawable.sym_event, c.tint, title, detail)
                }) else null)
                slot("connection", connectionNotice(trip, words, now, problem))
                slot("ride", rideNotice(trip, words))
                slot("location", problem?.let { { LocationOff(it) } })
                slot("faster", if (trip.canFindFaster && !again) ({
                    QuietButton(onClick = trip::findFaster) {
                        ButtonIcon(R.drawable.go_branch)
                        Text(stringResource(R.string.go_find_faster), fontWeight = FontWeight.SemiBold, color = c.tint)
                    }
                }) else null)
                val ride = (trip.nextRide ?: trip.leg.takeIf { trip.isWaiting }).takeIf { ahead == null }
                slot("strip", if (ride != null) ({ DeparturesCard(ride, graph, trip, now, openBoard, showBuses) }) else null)
                // No departures to choose from yet: what's coming, from TfL alone.
                slot("buses", if (ride != null && !trip.isUpcoming && BusWatch.fromLeg(ride) != null) ({ ComingBuses(ride, graph, trip, now, showBuses) }) else null)
                slot("steps") { Steps(trip, words, onJump = { jumping = it }) }
                // Refused, or turned off: Go carries on here; the way to change it, never asked again unprompted.
                slot("notifications", if (notificationsOff && !trip.arrived) ({
                    val context = LocalContext.current
                    Fix(null, stringResource(R.string.go_notifications_off), stringResource(R.string.go_notifications_settings)) {
                        context.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName))
                    }
                }) else null)
            }
        }
    }
}

/** The control the route's page has, for the whole trip from here: tap one to go for it, "All" for the list. Nothing with no departures. */
@Composable
private fun Departures(ride: Leg, trip: LiveTrip, now: Instant, openBoard: (Leg) -> Unit) {
    val board = trip.board(ride)?.asOf(now)?.takeIf { it.departures.isNotEmpty() } ?: return
    DeparturePicker(
        board, ride, trip.reach(ride) ?: BusReach.of(now, now = now, at = ride.stop), now, trip.differences(ride), onPick = { trip.pick(it, ride) }, onAll = { openBoard(ride) },
        isShared = RouteStep.isShared(ride, board),
    )
}

/** The next ride's line and stop, its departures, and where yours is, which shows the buses on the map. */
@Composable
private fun DeparturesCard(ride: Leg, graph: AppGraph, trip: LiveTrip, now: Instant, openBoard: (Leg) -> Unit, showBuses: (String?) -> Unit) {
    val c = polaris
    Column(Modifier.fillMaxWidth().surface(c).padding(horizontal = 14.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            // The line and stop you're going for, which another line's bus may have made different.
            val active = trip.activeLeg(if (trip.nextRide == null) trip.legIndex else trip.legIndex + 1)
            LinePill(active)
            Text(active.fromName, style = MaterialTheme.typography.titleSmall, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        val board = trip.board(ride)?.asOf(now)
        val state = graph.departures.board(ride)
        when {
            board != null && board.departures.isNotEmpty() -> Departures(ride, trip, now, openBoard)
            state is Loadable.Failed -> Text(reasonText(state.reason), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
            board != null || state is Loadable.Loaded -> Text(stringResource(R.string.strip_none), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
            else -> PickerPlaceholder(isShared = RouteStep.isShared(ride, board))
        }
        // Whether you'll make it is said by the card on the walk, so here only where it is.
        RideStatus.make(board?.planned, graph.planner.bus(board?.planned, ride, now), lost = null, state = null, ready = now, now = now)
            ?.let { StatusLine(it, show = { showBuses(null) }.takeIf { _ -> it is RideStatus.Coming && !trip.isUpcoming }) }
    }
}

/** The buses TfL has on their way to [ride]'s stop that you could catch, where the stop's own departures aren't to be had. */
@Composable
private fun ComingBuses(ride: Leg, graph: AppGraph, trip: LiveTrip, now: Instant, showBuses: (String?) -> Unit) {
    val coming by graph.liveBuses.sheet.collectAsStateWithLifecycle()
    if (coming.approaching.isEmpty()) return
    val walk = trip.remainingWalk?.takeIf { trip.nextRide != null }
    LiveBusesCard(
        coming.approaching, isLoading = false, problem = null, now = now, onTapBus = showBuses, line = ride.line,
        reach = trip.busReach, walkMinutes = walk?.let { maxOf(1, (it / Connection.walkingSpeed / 60).roundToInt()) },
    )
}

/** The trip's clock, every second inside the last two minutes before a ride leaves (the seconds countdown), else at Go's own looks. */
@Composable
private fun secondsWhenClose(trip: LiveTrip, clock: () -> Instant): Instant {
    // A guess at the next one isn't counted down to.
    val close = trip.isWaiting && !trip.isUpcoming && !trip.timeline.steps[trip.legIndex].isEstimate &&
        trip.rideDeparture.epochSecond - trip.now.epochSecond < LiveTrip.SECONDS_FROM
    val now by produceState(trip.now, close, trip.now) {
        value = clock()
        while (close) {
            delay(1_000)
            value = clock()
        }
    }
    return if (close) now else trip.now
}

/** What re-planning has to say when there's no offer: looking, a hand-asked answer, or what the timeline did. */
private sealed interface Line {
    data class Looking(val origin: String) : Line
    data class Message(val message: ReplanMessage) : Line
}

private fun replanLine(trip: LiveTrip): Line? = when (val state = trip.replan) {
    is LiveTrip.ReplanState.Looking -> Line.Looking(state.origin.name)
    is LiveTrip.ReplanState.Said -> Line.Message(state.message)
    // Walking to the ride it is about, the card on whether you'll make it says it; missing one says its own.
    else -> trip.replanStatus?.takeIf { trip.connection == null && trip.gone == null }?.let(Line::Message)
}

/**
 * The stop and its buses, framed because you [asked]: once more for each time you do. Waiting at the
 * stop the map goes on closing in as they come ([isFollowed]), but not on one asked for by its row, or
 * with yours still too far off for that.
 */
internal data class BusesShown(val frame: JourneyMap.Bounds, val asked: Int, val isFollowed: Boolean)

/** What the map shows during Go, whichever of its pages is on top: the way to go, with its instruction across the top. */
@Composable
internal fun OnTheMap(key: NavKey, graph: AppGraph, trip: LiveTrip, words: GoWords, now: Instant, busesShown: BusesShown? = null) {
    // The trip is one object that changes inside, so each part is handed what it shows (Compose
    // skips a part whose arguments haven't changed, and doesn't count an argument it never reads).
    // The timetable at the stop knows more buses that would do than the plan may: the map follows those too.
    val busRide = trip.leg.takeIf { BusWatch.fromLeg(it) != null } ?: trip.nextRide
    val otherBuses = busRide?.let { graph.departures.board(it)?.value?.alternativeBusLines(it) }.orEmpty()
    GoMap(key, trip, trip.journey, trip.legIndex, trip.estimatedPosition, busRide, otherBuses, LiveBusStore.Marks(trip.markedBus, trip.heldBus, trip.busReach, trip.isOnBus), busesShown)
    Banner(key, trip, words, now)
}

/** The route on the map, framed on the leg you're on (and the stop you're walking to); the underground estimate as a ring. */
@Composable
private fun GoMap(
    key: NavKey, trip: LiveTrip, journey: polaris.engine.Journey, index: Int, estimate: polaris.engine.Coordinate?,
    busRide: Leg?, otherBuses: List<Leg.AlternativeLine>, marks: LiveBusStore.Marks, busesShown: BusesShown?,
) {
    val night = polaris.isNight
    val drawing = remember(journey, night) {
        JourneyMap.drawing(journey, night, trip.query.origin.takeUnless { it.isCurrentLocation }?.coordinate, trip.query.destination.coordinate)
    }
    // Framed once per step, not on every fix: the dot moves inside the frame, and a pan isn't undone every two seconds.
    val frame = remember(journey, index) {
        val points = trip.leg.path + (trip.nextRide?.path?.take(1) ?: emptyList()) + listOfNotNull(trip.position?.takeIf { p -> trip.leg.path.any { JourneyMap.metres(it, p) < 3_000 } })
        if (points.isEmpty()) drawing.bounds else JourneyMap.Bounds(points.minOf { it.latitude }, points.minOf { it.longitude }, points.maxOf { it.latitude }, points.maxOf { it.longitude })
    }
    // At the stop for a bus: where you both are, taken once, as the dot moves inside the frame.
    val isWaiting = trip.isWaiting && !trip.isUpcoming
    val waiting = remember(journey, index, isWaiting) {
        trip.leg.path.firstOrNull()?.takeIf { isWaiting && busRide?.id == trip.leg.id }
            ?.let { stop -> Waiting(stop, trip.position?.takeIf { JourneyMap.metres(it, stop) < 3_000 }) }
    }
    val busWatch = remember(busRide, otherBuses) { busRide?.let { BusWatch.fromLeg(it, isGoMode = true, extraLines = otherBuses) } }
    val window = framedAgainKey()
    SceneEffect(
        key,
        MapScene.Content(
            drawing = drawing,
            frame = busesShown?.frame ?: frame,
            estimate = estimate,
            fitKey = if (busesShown != null) "$window buses ${busesShown.asked}" else window,
            busWatch = busWatch,
            busMarks = marks,
            waiting = waiting.takeIf { busesShown?.isFollowed != false },
            showsBuses = busesShown != null,
            allowsBusStopLayer = false,
            allowJourneyStopTap = false,
        ),
    )
}

/** A sign over the map: past this text size it would cover the map it describes, sooner in a short window. */
internal fun bannerScale(fontScale: Float, height: Dp): Float = minOf(fontScale, if (height.isSpecified && height < 600.dp) 1.3f else 1.6f)

/** The instruction across the top of the map, in the banner navy (iOS's `GuidanceBanner`). */
@Composable
private fun Banner(key: NavKey, trip: LiveTrip, words: GoWords, now: Instant) {
    val scene = LocalScene.current
    val primary = words.primary(trip, now)
    val secondary = words.secondary(trip)
    val offer = trip.offerMessage?.let { words.said(it) }
    val then = words.then(trip)
    val leg = trip.leg
    val arrived = trip.arrived
    // Set for later, the banner names the first ride rather than the walk to it.
    val named = if (trip.isUpcoming) trip.journey.legs.firstOrNull { it.mode.isTransit } ?: leg else leg
    val night = polaris.isNight
    val content: @Composable () -> Unit = {
        val c = polaris
        val density = LocalDensity.current
        val isLarge = density.fontScale >= STACKED
        CompositionLocalProvider(LocalDensity provides Density(density.density, bannerScale(density.fontScale, LocalWindowLayout.current.height))) { Row(
            Modifier.fillMaxWidth()
                .background(c.banner, MaterialTheme.shapes.extraLarge)
                .border(0.5.dp, Color.White.copy(alpha = 0.18f), MaterialTheme.shapes.extraLarge)
                .padding(horizontal = 16.dp, vertical = 12.dp)
                .semantics(mergeDescendants = true) {},
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            if (arrived) {
                // The star marks the destination, as it does on the map.
                Box(Modifier.size(44.dp), contentAlignment = Alignment.Center) { FractalStar(36.dp, color = c.gold) }
            } else if (named.mode.isTransit) {
                Box(Modifier.size(44.dp).background(lineColor(named.lineColor, night), CircleShape).border(1.5.dp, Color.White.copy(alpha = 0.6f), CircleShape), contentAlignment = Alignment.Center) {
                    Symbol(modeIcon(named.mode), null, Modifier.size(24.dp), tint = onLineColor(named.lineColor, night))
                }
            } else {
                Box(Modifier.size(44.dp), contentAlignment = Alignment.Center) {
                    Symbol(if (trip.isLastLeg) R.drawable.sym_location_on else R.drawable.sym_directions_walk, null, Modifier.size(28.dp), tint = Color.White)
                }
            }
            // Lines wrap rather than being cut, so no time or stop is lost; the sheet's half rest sits
            // below the whole banner. At large text what comes after this step keeps to one line, as
            // the steps have it whole.
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(primary, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 3, overflow = TextOverflow.Ellipsis)
                Text(secondary, style = MaterialTheme.typography.titleSmall, color = Color.White)
                if (trip.isWaiting && then != null) {
                    // A bus to get on now comes before a faster way, which the sheet offers if it's faster still.
                    Text(then, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold, color = Color.White)
                } else if (offer != null) {
                    // A faster way takes the last line, in gold.
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        FractalStar(14.dp, color = c.gold)
                        Text(offer.short, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold, color = c.gold)
                    }
                } else if (then != null) {
                    Text(then, style = MaterialTheme.typography.bodyMedium, color = Color.White.copy(alpha = 0.8f), maxLines = if (isLarge) 1 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
                }
            }
        } }
    }
    DisposableEffect(key, primary, secondary, offer, then, named.id, arrived, night) {
        scene.banner(key, content)
        onDispose { scene.banner(key, null) }
    }
}

/**
 * TalkBack hears the instruction when the step changes (and when a faster way is offered or Go
 * asks something), not every tick or second; a rotation or fold, which keeps the saved step, says
 * nothing again.
 */
@Composable
private fun StepAnnouncement(trip: LiveTrip, words: GoWords, now: Instant) {
    val view = LocalView.current
    var spoken by rememberSaveable { mutableStateOf<String?>(null) }
    val stepKey = "${trip.journey.id}:${trip.legIndex}:${trip.offer != null}:${trip.asking?.departure}:${trip.overshot}:${trip.arrived}"
    LaunchedEffect(stepKey) {
        if (spoken != null && spoken != stepKey) {
            val text = trip.asking?.let { words.question(trip, it).first }
                ?: trip.offerMessage?.let { words.said(it).title }
                ?: view.context.getString(R.string.go_announce_step, words.primary(trip, now), words.secondary(trip))
            @Suppress("DEPRECATION") view.announceForAccessibility(text)
        }
        spoken = stepKey
    }
}

/** Go's own top row: when you'll arrive, where to and how long is left, with Settings and End. */
@Composable
private fun Header(trip: LiveTrip, words: GoWords, openSettings: () -> Unit, end: () -> Unit) {
    val c = polaris
    val endHint = stringResource(R.string.go_end_hint)
    val large = LocalDensity.current.fontScale >= 1.5f
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        Column(Modifier.weight(1f)) {
            Text(words.arrive(trip), Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmall, color = c.ink, maxLines = 2)
            FilledText(words.headerDetail(trip), MaterialTheme.typography.bodyMedium, c.inkSoft)
        }
        val gear = if (large) 30.dp else 24.dp
        IconButton(onClick = openSettings, modifier = Modifier.size(48.dp)) { Symbol(R.drawable.sym_settings, stringResource(R.string.settings_title), Modifier.size(gear), tint = c.inkSoft) }
        // Once there it only puts the trip away. Before that an outline, not a wash: the warning
        // colour needs the plain page behind it to stay readable.
        if (trip.arrived) PrimaryButton(onClick = end) { Text(stringResource(R.string.common_done), maxLines = 1) }
        else OutlineButton(onClick = end, modifier = Modifier.semantics { onClick(label = endHint) { end(); true } }, tone = c.warning) {
            Text(stringResource(R.string.go_end), maxLines = 1)
        }
    }
}

/** What Go or a tap has just changed, for as long as it can be taken back. */
@Composable
private fun UndoRow(trip: LiveTrip, words: GoWords) {
    val change = trip.undo ?: return
    val c = polaris
    val hint = stringResource(R.string.go_undo_hint)
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(words.undo(change), Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
        QuietButton(onClick = trip::undoLast, modifier = Modifier.semantics { onClick(label = hint) { trip.undoLast(); true } }) {
            Text(stringResource(R.string.go_undo), maxLines = 1)
        }
    }
}

/** What Go can't see for itself, with its answers: did you get on the one that left, have you gone past your stop. */
@Composable
private fun Question(trip: LiveTrip, words: GoWords) {
    val c = polaris
    val asking = trip.asking
    val (title, detail) = when {
        asking != null -> words.question(trip, asking)
        trip.overshot -> stringResource(R.string.go_passed_title, trip.leg.toName) to stringResource(R.string.go_passed_detail)
        else -> return
    }
    Column(Modifier.fillMaxWidth().surface(c, highlighted = true).padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Column(Modifier.semantics(mergeDescendants = true) {}, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium, color = c.ink)
            Text(keepLastTwo(detail), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
        }
        if (asking != null) Choices(
            { m -> TonalButton(onClick = { trip.take(LiveTrip.Step.Boarded(trip.leg)) }, modifier = m) { Text(stringResource(R.string.go_step_on_it)) } },
            { m -> OutlineButton(onClick = trip::missedIt, modifier = m, tone = c.ink) { Text(stringResource(R.string.go_ask_no)) } },
        ) else {
            val find: @Composable (Modifier) -> Unit = { m ->
                OutlineButton(onClick = trip::findWayFromHere, modifier = m, enabled = !trip.isSearching, tone = c.ink) { Text(stringResource(R.string.go_passed_find), textAlign = TextAlign.Center) }
            }
            // Off the last ride somewhere else isn't there yet: only a way from here helps.
            if (trip.isLastLeg) find(Modifier.fillMaxWidth())
            else Choices({ m -> TonalButton(onClick = { trip.take(LiveTrip.Step.GotOff(trip.leg)) }, modifier = m) { Text(stringResource(R.string.go_step_off)) } }, find)
        }
    }
}

/** Two choices side by side, or one above the other at large text. */
@Composable
private fun Choices(first: @Composable (Modifier) -> Unit, second: @Composable (Modifier) -> Unit) {
    if (LocalDensity.current.fontScale >= 1.5f) Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        first(Modifier.fillMaxWidth())
        second(Modifier.fillMaxWidth())
    } else Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        first(Modifier.weight(1f))
        second(Modifier.weight(1f))
    }
}

/** End, asked first: it stops the alerts too. */
@Composable
private fun EndDialog(onEnd: () -> Unit, onKeep: () -> Unit) {
    HalfDialog(
        onDismissRequest = onKeep,
        title = stringResource(R.string.go_end_title),
        confirmButton = { QuietButton(onClick = onEnd, tone = MaterialTheme.colorScheme.error) { Text(stringResource(R.string.go_end_confirm)) } },
        dismissButton = { QuietButton(onClick = onKeep) { Text(stringResource(R.string.go_end_keep)) } },
    ) { Text(stringResource(R.string.go_end_body)) }
}

/** A tap on another step, asked first: it moves the whole trip there. */
@Composable
private fun JumpDialog(trip: LiveTrip, index: Int, words: GoWords, onJump: () -> Unit, onCancel: () -> Unit) {
    val leg = trip.journey.legs[index]
    val title = when {
        leg.mode.isTransit -> stringResource(R.string.go_jump_ride, words.service(trip.activeLeg(index)))
        index == trip.journey.legs.lastIndex -> stringResource(R.string.go_jump_walk, trip.query.destination.name)
        // Named as its row is.
        trip.isChange(index) -> stringResource(R.string.go_jump_change, words.lineOf(trip.activeLeg(index + 1)))
        else -> stringResource(R.string.go_jump_walk, leg.toName)
    }
    HalfDialog(
        onDismissRequest = onCancel,
        title = title,
        confirmButton = { QuietButton(onClick = onJump) { Text(stringResource(R.string.go_jump_confirm)) } },
        dismissButton = { QuietButton(onClick = onCancel) { Text(stringResource(R.string.common_cancel)) } },
    ) { Text(stringResource(if (index < trip.legIndex) R.string.go_jump_back_body else R.string.go_jump_body)) }
}

/** Go's main action: tell it you're on the ride (an earlier one, say, or underground where it can't see), or that you're off. */
@Composable
private fun StepButton(trip: LiveTrip, words: GoWords) {
    val step = trip.manualStep ?: return
    val c = polaris
    val hint = stringResource(R.string.go_step_hint)
    TonalButton(
        onClick = { trip.take(step) },
        modifier = Modifier.fillMaxWidth().semantics { onClick(label = hint) { trip.take(step); true } },
    ) {
        val icon = when (step) {
            is LiveTrip.Step.Boarded -> modeIcon(step.ride.mode)
            is LiveTrip.Step.GotOff -> R.drawable.sym_directions_walk
            LiveTrip.Step.Here -> R.drawable.sym_location_on
        }
        Symbol(icon, null, Modifier.size(18.dp), tint = c.tint)
        Spacer(Modifier.width(8.dp))
        Text(words.step(step, trip), fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
    }
}

/** Will you make it? Your walk against the departure, and what to do if not; or missed; or no fix yet. */
private fun connectionNotice(trip: LiveTrip, words: GoWords, now: Instant, problem: LocationProblem?): (@Composable () -> Unit)? {
    val connection = trip.connection
    val ride = trip.nextRide
    val gone = trip.gone
    return when {
        trip.arrived || trip.isUpcoming -> null
        connection != null && ride != null -> ({
            val c = polaris
            // Easily made, so what the timing means for it is the news: a long wait there, or an earlier or later one.
            val status = trip.replanStatus.takeIf { connection.verdict == Connection.Verdict.comfortable }
            if (status is ReplanMessage.LongWait) StatusCard(Line.Message(status), words, null) else {
                val departure = trip.nextRideDeparture ?: ride.departure
                val isARun = trip.isARun
                val (icon, tint) = when (connection.verdict) {
                    Connection.Verdict.comfortable -> R.drawable.go_check to c.live
                    Connection.Verdict.tight -> R.drawable.sym_directions_walk to c.warning
                    Connection.Verdict.missing -> (if (isARun) R.drawable.sym_directions_run else R.drawable.sym_warning) to c.warning
                }
                val detail = (status as? ReplanMessage.OtherRide)?.let(words::timing)
                    ?: words.advice(trip, connection, ride)
                Notice(icon, tint, words.connection(connection, trip.activeLeg(trip.legIndex + 1), departure, trip.platform(ride), isARun), detail)
            }
        })
        trip.missedRide && gone != null -> ({
            val (title, detail) = words.missed(trip, gone)
            Notice(R.drawable.sym_refresh, polaris.warning, title, detail)
        })
        trip.position == null && problem == null -> ({ Notice(R.drawable.sym_location_on, polaris.inkSoft, stringResource(R.string.go_no_fix), null) })
        else -> null
    }
}

/** On the ride: how many stops are left, or that yours is next. */
private fun rideNotice(trip: LiveTrip, words: GoWords): (@Composable () -> Unit)? {
    val progress = trip.rideProgress ?: return null
    if (trip.overshot) return null
    if (progress.approachingIsLive) return { Notice(R.drawable.sym_location_on, polaris.warning, stringResource(R.string.go_get_off_next, trip.leg.toName), null) }
    val (title, detail) = words.progress(trip, progress) ?: return null
    // A clock for what is worked out, the ride's own picture for what the vehicle says.
    return { Notice(if (progress.isEstimated) R.drawable.sym_schedule else modeIcon(trip.leg.mode), if (progress.isEstimated) polaris.inkSoft else polaris.live, title, detail) }
}

/** Why Go can't follow you, and the settings page that lets it. */
@Composable
private fun LocationOff(problem: LocationProblem) {
    val context = LocalContext.current
    val app = { context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.fromParts("package", context.packageName, null)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
    val off = stringResource(R.string.go_location_off)
    when (problem) {
        LocationProblem.Approximate -> Fix(null, stringResource(R.string.go_precise_needed), stringResource(R.string.go_precise_settings), app)
        LocationProblem.Denied -> Fix(off, stringResource(R.string.go_location_denied), stringResource(R.string.go_location_allow), app)
        LocationProblem.PhoneOff -> Fix(off, stringResource(R.string.go_location_phone_off), stringResource(R.string.go_location_turn_on)) {
            context.startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
        }
    }
}

/** Something turned off that Go needs, and the way to the settings page that turns it on. */
@Composable
private fun Fix(title: String?, detail: String, action: String, open: () -> Unit) {
    val c = polaris
    Column(Modifier.fillMaxWidth().surface(c).padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        title?.let { Text(it, style = MaterialTheme.typography.titleSmall, color = c.ink) }
        Text(detail, style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
        QuietButton(onClick = { runCatching(open) }) { Text(action) }
    }
}

@Composable
private fun Notice(icon: Int, tint: Color, title: String, detail: String?, action: (@Composable () -> Unit)? = null) {
    val c = polaris
    Row(Modifier.fillMaxWidth().surface(c).padding(14.dp).semantics(mergeDescendants = true) {}, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Symbol(icon, null, Modifier.size(20.dp), tint = tint)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(title, style = MaterialTheme.typography.titleSmall, color = c.ink)
            detail?.let { Text(keepLastTwo(it), style = MaterialTheme.typography.bodySmall, color = c.inkSoft) }
        }
        action?.invoke()
    }
}

@Composable
private fun StatusCard(line: Line, words: GoWords, again: (() -> Unit)?) {
    val c = polaris
    when (line) {
        is Line.Looking -> Row(Modifier.fillMaxWidth().surface(c).padding(14.dp).semantics(mergeDescendants = true) {}, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            FractalStar(20.dp, lit = listOf(true, false, true, false))
            Text(words.looking(line.origin), style = MaterialTheme.typography.titleSmall, color = c.ink)
        }
        is Line.Message -> {
            val said = words.said(line.message)
            val icon = when (line.message) {
                is ReplanMessage.NoSignal -> R.drawable.sym_wifi_off
                is ReplanMessage.LongWait -> R.drawable.go_hourglass
                is ReplanMessage.OtherRide, ReplanMessage.StillLooking, is ReplanMessage.NoMoreSearches -> R.drawable.sym_schedule
                ReplanMessage.OfferGone, ReplanMessage.NoWayFromHere -> R.drawable.sym_info
                else -> R.drawable.go_check
            }
            Notice(icon, c.goldInk, said.title, said.detail) {
                again?.let { QuietButton(onClick = it) { Text(stringResource(R.string.go_try_again)) } }
            }
        }
    }
}

/** A faster way, with Switch and Keep my route (iOS's `ReplanCard`). */
@Composable
private fun OfferCard(trip: LiveTrip, said: GoWords.Said, offer: polaris.engine.Replan.Offer?) {
    val c = polaris
    offer ?: return
    val switchHint = stringResource(R.string.go_switch_hint, offer.journey.legs.firstOrNull()?.fromName ?: offer.origin.name)
    Column(Modifier.fillMaxWidth().surface(c, highlighted = true).padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Row(Modifier.semantics(mergeDescendants = true) {}, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            FractalStar(20.dp)
            Text(said.title, style = MaterialTheme.typography.titleMedium, color = c.ink)
        }
        LegStrip(offer.journey.legs)
        Text(said.detail, style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
        said.note?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = c.warning) }
        Choices(
            { m ->
                PrimaryButton(onClick = trip::acceptOffer, modifier = m.semantics { onClick(label = switchHint) { trip.acceptOffer(); true } }) {
                    Text(stringResource(R.string.go_switch))
                }
            },
            { m ->
                OutlineButton(onClick = trip::keepRoute, modifier = m, tone = c.ink) {
                    Text(stringResource(R.string.go_keep), fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center, maxLines = 2)
                }
            },
        )
    }
}

/** The steps, done, now and to come, as the trip is going; tap another to jump to it. */
@Composable
private fun Steps(trip: LiveTrip, words: GoWords, onJump: (Int) -> Unit) {
    val c = polaris
    val timed = trip.timeline.journey
    Column(Modifier.fillMaxWidth().surface(c).padding(vertical = 6.dp)) {
        Text(stringResource(R.string.go_steps), Modifier.padding(horizontal = 14.dp, vertical = 6.dp).semantics { heading() }, style = MaterialTheme.typography.titleSmall, color = c.inkSoft)
        trip.journey.steps.forEach { index ->
            val leg = trip.journey.legs[index]
            val state = when {
                index < trip.legIndex || trip.arrived -> stringResource(R.string.go_step_done)
                index == trip.legIndex -> stringResource(R.string.go_step_now)
                else -> null
            }
            val current = index == trip.legIndex && !trip.arrived
            val done = index < trip.legIndex || trip.arrived
            // The line you're on or due to catch, which can be another the plan's stops share.
            val active = trip.activeLeg(index)
            val title = when {
                leg.mode.isTransit -> stringResource(R.string.go_step_ride, words.lineOf(active), leg.toName)
                index == trip.journey.legs.lastIndex -> stringResource(R.string.go_walk_to, trip.query.destination.name)
                trip.isChange(index) -> stringResource(R.string.go_change_to, words.lineOf(trip.activeLeg(index + 1)))
                else -> stringResource(R.string.go_walk_to, leg.toName)
            }
            val jump = stringResource(R.string.go_jump_hint)
            Row(
                Modifier.fillMaxWidth()
                    .heightIn(min = 48.dp)
                    .background(if (current) c.tint.copy(alpha = 0.08f) else Color.Transparent)
                    .then(if (current || trip.arrived) Modifier else Modifier.clickable(role = Role.Button, onClickLabel = jump) { onJump(index) })
                    .padding(horizontal = 14.dp, vertical = 8.dp)
                    .semantics(mergeDescendants = true) { state?.let { stateDescription = it } },
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                // A step done shows its tick, not a time: jumping past steps ends them all at the same moment.
                Text(
                    if (done) "" else words.clock(timed.legs[index].departure),
                    Modifier.widthIn(min = 44.dp),
                    style = MaterialTheme.typography.labelLarge, color = if (done) c.inkFaint else c.ink,
                    fontWeight = if (current) FontWeight.Bold else FontWeight.Normal,
                )
                if (done) Symbol(R.drawable.go_check, null, Modifier.size(18.dp), tint = c.live)
                else if (leg.mode.isTransit) LinePill(active)
                else Symbol(R.drawable.sym_directions_walk, null, Modifier.size(18.dp), tint = if (current) c.tint else c.inkSoft)
                Text(
                    title, Modifier.weight(1f),
                    style = MaterialTheme.typography.bodyMedium, color = if (done) c.inkFaint else c.ink,
                    fontWeight = if (current) FontWeight.SemiBold else FontWeight.Normal, maxLines = 3, overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

/** One of Go's list slots: always present under its key, with the gap below it only when it shows something. */
private fun androidx.compose.foundation.lazy.LazyListScope.slot(key: String, content: (@Composable () -> Unit)?) {
    item(key = key) {
        if (content != null) Box(Modifier.padding(bottom = 12.dp)) { content() }
    }
}

/**
 * Brought back after the process was ended, the list's saved place can be further down than the
 * list first reaches: the departure board isn't loaded yet, so the list is shorter and stops
 * short. For a few seconds, as the late parts arrive, it goes back to the saved place, unless the
 * person scrolls first.
 */
@Composable
private fun KeepRestoredPlace(list: androidx.compose.foundation.lazy.LazyListState) {
    val saved = remember { list.firstVisibleItemIndex to list.firstVisibleItemScrollOffset }
    LaunchedEffect(list) {
        if (saved.first == 0 && saved.second == 0) return@LaunchedEffect
        var placed: Pair<Int, Int>? = null
        kotlinx.coroutines.withTimeoutOrNull(5_000) {
            androidx.compose.runtime.snapshotFlow { list.layoutInfo.visibleItemsInfo.map { it.key to it.size } }.collect {
                val at = list.firstVisibleItemIndex to list.firstVisibleItemScrollOffset
                if (list.isScrollInProgress || (placed != null && at != placed)) throw kotlinx.coroutines.CancellationException("moved by the person")
                if (at != saved) list.scrollToItem(saved.first, saved.second)
                placed = list.firstVisibleItemIndex to list.firstVisibleItemScrollOffset
            }
        }
    }
}
