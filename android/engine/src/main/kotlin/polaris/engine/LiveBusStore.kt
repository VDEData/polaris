package polaris.engine

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.time.Instant
import java.util.Locale
import kotlin.coroutines.coroutineContext
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * What live bus tracking is watching for a ride (Journey, Line screen, or Go): the planned line,
 * and the other buses that would do just as well.
 */
data class BusWatch(
    val lineID: String,
    val lineName: String,
    val directionHint: String? = null,
    val boarding: Coordinate? = null,
    val alighting: Coordinate? = null,
    val boardingName: String? = null,
    val plannedDeparture: Instant? = null,
    val isGoMode: Boolean = false,
    /** At most [Leg.MAX_ALTERNATIVES], always in the same order, so a departure board listed another way is the same watch. */
    val alternatives: List<WatchedLine> = emptyList(),
) {
    /** One line to look out for, with its own stops when it leaves from one nearby. */
    data class WatchedLine(
        val lineID: String,
        val lineName: String,
        val lineColor: RGB? = null,
        val directionHint: String? = null,
        val boarding: Coordinate? = null,
        val alighting: Coordinate? = null,
    )

    /** The planned line, then the others. */
    val allLines: List<WatchedLine>
        get() = listOf(WatchedLine(lineID, lineName, null, directionHint, boarding, alighting)) + alternatives

    val isMultiLine: Boolean get() = alternatives.isNotEmpty()

    /** Whether [other] is the same ride, even if one of them knows more lines that would do. */
    fun samePrimary(other: BusWatch): Boolean =
        lineID == other.lineID && boarding == other.boarding && alighting == other.alighting

    companion object {
        /** [extraLines] are other buses known from elsewhere, such as the stop's departure board. */
        fun fromLeg(leg: Leg, isGoMode: Boolean = false, extraLines: List<Leg.AlternativeLine> = emptyList()): BusWatch? {
            if (leg.mode != LegMode.bus) return null
            val rawLine = leg.line?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            val id = TfLBuses.lineID(rawLine) ?: return null
            val start = leg.start ?: return null
            if (!TfLBusStops.isInLondon(start)) return null
            return BusWatch(
                lineID = id,
                lineName = rawLine,
                directionHint = leg.headsign,
                boarding = start,
                alighting = leg.end,
                boardingName = leg.fromName.takeIf { it.isNotBlank() },
                plannedDeparture = leg.departure,
                isGoMode = isGoMode,
                alternatives = (leg.alternativeLines + extraLines).mapNotNull { other ->
                    val otherID = TfLBuses.lineID(other.line)?.takeIf { it != id } ?: return@mapNotNull null
                    WatchedLine(
                        lineID = otherID,
                        lineName = other.line.trim(),
                        lineColor = other.lineColor,
                        directionHint = other.headsign,
                        boarding = other.start ?: start,
                        alighting = other.end ?: leg.end,
                    )
                }.distinctBy { it.lineID }.take(Leg.MAX_ALTERNATIVES)
                    .sortedWith { a, b -> TfLBusStops.naturalLineComparator.compare(a.lineName, b.lineName) },
            )
        }

        fun fromNearby(line: NearbyLine): BusWatch? {
            if (line.mode != LegMode.bus) return null
            val id = TfLBuses.lineID(line.line) ?: return null
            if (!TfLBusStops.isInLondon(line.stopCoordinate)) return null
            return BusWatch(
                lineID = id,
                lineName = line.line,
                directionHint = line.headsign.takeIf { it.isNotBlank() },
                boarding = line.stopCoordinate,
                boardingName = line.stopName.takeIf { it.isNotBlank() },
            )
        }
    }
}

/** What live bus tracking is watching for a pressed bus stop (all lines or one filtered line). */
data class BusStopWatch(
    val stop: BusStop,
    val lineFilter: String? = null,
) {
    val normalisedFilter: String? = TfLBuses.lineID(lineFilter)
}

/**
 * Polls TfL live bus arrivals and smoothly advances estimated bus positions along road geometry
 * (ported from Polaris/Services/LiveBusStore.swift).
 *
 * State is split into three independent [StateFlow]s:
 * - [rendered]: moving markers (updated on every 0.8 s / 1.6 s motion tick; observed only by the map).
 * - [polylines]: static approach/route corridors (updated only on watch or route changes).
 * - [sheet]: arrivals, approaching summary, selection, loading & error state for Compose sheets
 *   (updated on polls, filter/selection changes, or coarse 15 s ETA ticks — never on motion ticks).
 */
class LiveBusStore(
    private val http: HTTP,
    private val budget: TfLRequestBudget = TfLRequestBudget.shared,
    private val clock: () -> Instant = Instant::now,
    private val sleeper: suspend (Long) -> Unit = { delay(it) },
) {
    data class RouteOverlay(
        val id: String,
        val lineID: String,
        val direction: String,
        val points: List<Coordinate>,
        val isDashed: Boolean,
    )

    data class DrawnBus(
        val id: String,
        val lineID: String,
        val lineName: String,
        val coordinate: Coordinate,
        val heading: Double?,
        val destination: String,
        val dueAtBoarding: Instant?,
        val stopsAway: Int?,
        val isYours: Boolean,
        val isSelected: Boolean,
        val waiting: Boolean,
    ) {
        fun etaSeconds(at: Instant): Double? = dueAtBoarding?.let { it since at }
    }

    data class RenderedState(
        val buses: List<DrawnBus> = emptyList(),
        val isGoMode: Boolean = false,
        val updatedAt: Instant = Instant.EPOCH,
    )

    data class ApproachingSummary(
        val vehicleID: String,
        val lineID: String,
        val lineName: String,
        val destination: String,
        val due: Instant,
        val stopsAway: Int?,
        val isYours: Boolean,
    )

    data class SheetState(
        val isLoading: Boolean = false,
        val problem: String? = null,
        val stopID: String? = null,
        val lineID: String? = null,
        val lineFilter: String? = null,
        val stopArrivals: List<TfLBusStops.StopArrival> = emptyList(),
        val approaching: List<ApproachingSummary> = emptyList(),
        val selectedBusID: String? = null,
        val selectedBus: DrawnBus? = null,
        val lastPollAt: Instant? = null,
        /** Coarse timestamp bumped every ~15 s so countdown labels stay fresh without per-tick churn. */
        val countdownTick: Instant = Instant.EPOCH,
    ) {
        /** Usable non-expired arrivals at [now] (with a 60 s grace window past expected arrival). */
        fun usableArrivals(now: Instant): List<TfLBusStops.StopArrival> =
            stopArrivals.filter { (it.expected since now) >= -ARRIVAL_GRACE_SECONDS }
                .filter { arrival ->
                    val filter = lineFilter ?: return@filter true
                    arrival.lineID == filter
                }
                .sortedBy { it.expected }

        /** Filtered routes currently serving or arriving at the watched stop. */
        fun availableLines(stop: BusStop, now: Instant): List<String> {
            val fromStop = stop.lines
            val fromArrivals = stopArrivals
                .filter { (it.expected since now) >= -ARRIVAL_GRACE_SECONDS }
                .map { it.lineName }
            return (fromStop + fromArrivals).distinctBy { TfLBuses.lineID(it) ?: it.lowercase(Locale.ROOT) }
                .sortedWith(TfLBusStops.naturalLineComparator)
        }
    }

    private sealed interface FetchResult<out T> {
        data class Ok<T>(val value: T) : FetchResult<T>
        data object RateLimited : FetchResult<Nothing>
        data object Failed : FetchResult<Nothing>
    }

    private data class RouteKey(val lineID: String, val direction: String) {
        companion object {
            fun of(lineID: String, direction: String) =
                RouteKey(TfLBuses.lineID(lineID) ?: lineID.lowercase(Locale.ROOT), direction.lowercase(Locale.ROOT))
        }
    }
    private data class CachedPredictions(val predictions: List<TfLBuses.Prediction>, val fetchedAt: Instant, val sequence: Long)
    private data class CachedStopArrivals(val arrivals: List<TfLBusStops.StopArrival>, val fetchedAt: Instant, val sequence: Long)
    private data class LineRoutesResult(
        val routes: List<TfLBuses.Route>,
        val missingRateLimited: Boolean = false,
        val missingFailed: Boolean = false,
    )

    private val lock = Any()
    private val routesCache = mutableMapOf<RouteKey, TfLBuses.Route>()
    /** Directions ("inbound" / "outbound") confirmed fetched for each normalised line ID. */
    private val fetchedDirections = mutableMapOf<String, MutableSet<String>>()
    private val linePredictionsCache = mutableMapOf<String, CachedPredictions>()
    private val vehiclePredictionsCache = mutableMapOf<String, CachedPredictions>()
    private val stopArrivalsCache = mutableMapOf<String, CachedStopArrivals>()
    private val motion = BusMotionTracker()

    private var watchGeneration = 0L
    private var requestSequence = 0L
    private var activeStopID: String? = null
    private var selectedBusID: String? = null
    private var pinnedSelectionAcrossFilterSwitch = false

    // Active line-mode snapshot
    private var lineWatch: BusWatch? = null
    private var activeRoute: TfLBuses.Route? = null
    private var activeBoardingIndex: Int? = null
    private var activeLinePredictions: List<TfLBuses.Prediction> = emptyList()
    private var activeLineObservedAt: Instant? = null
    private var activeLineProblem: String? = null

    // Active stop-mode snapshot
    private var stopWatch: BusStopWatch? = null
    private var activeStopArrivals: List<TfLBusStops.StopArrival> = emptyList()
    private var activeStopRoutes: Map<RouteKey, Pair<TfLBuses.Route, Int>> = emptyMap()
    private var activeStopPredictions: Map<String, List<TfLBuses.Prediction>> = emptyMap() // keyed by vehicleID
    private var activeStopObservedAt: Instant? = null
    private var activeStopProblem: String? = null

    private val _rendered = MutableStateFlow(RenderedState())
    val rendered: StateFlow<RenderedState> = _rendered.asStateFlow()

    private val _polylines = MutableStateFlow<List<RouteOverlay>>(emptyList())
    val polylines: StateFlow<List<RouteOverlay>> = _polylines.asStateFlow()

    private val _sheet = MutableStateFlow(SheetState())
    val sheet: StateFlow<SheetState> = _sheet.asStateFlow()

    /** Selects or clears a focused bus on the map and sheet. */
    fun selectBus(vehicleID: String?) {
        val gen: Long
        synchronized(lock) {
            selectedBusID = vehicleID
            pinnedSelectionAcrossFilterSwitch = false
            gen = watchGeneration
        }
        republishCurrent(gen, updateSheet = true)
    }

    /**
     * Pins [vehicleID] as selected across an immediate route filter change on the same stop
     * (used when tapping an arrival row that wasn't tracked under "All").
     */
    fun focusVehicleOnRouteSwitch(vehicleID: String) {
        synchronized(lock) {
            selectedBusID = vehicleID
            pinnedSelectionAcrossFilterSwitch = true
        }
    }

    /** Clears all live bus state when leaving every live bus screen. */
    fun clear() {
        synchronized(lock) {
            watchGeneration += 1
            activeStopID = null
            selectedBusID = null
            pinnedSelectionAcrossFilterSwitch = false
            lineWatch = null
            activeRoute = null
            activeBoardingIndex = null
            activeLinePredictions = emptyList()
            activeLineObservedAt = null
            activeLineProblem = null
            stopWatch = null
            activeStopArrivals = emptyList()
            activeStopRoutes = emptyMap()
            activeStopPredictions = emptyMap()
            activeStopObservedAt = null
            activeStopProblem = null
            motion.reset()
            _rendered.value = RenderedState()
            _polylines.value = emptyList()
            _sheet.value = SheetState()
        }
    }

    /** Runs live bus tracking for a single line (Journey, Line screen, or Go). */
    suspend fun run(watch: BusWatch, appKey: () -> String?) = coroutineScope {
        val gen = synchronized(lock) {
            watchGeneration += 1
            val g = watchGeneration
            activeStopID = null
            selectedBusID = null
            pinnedSelectionAcrossFilterSwitch = false
            stopWatch = null
            lineWatch = watch
            activeRoute = null
            activeBoardingIndex = null
            activeLinePredictions = emptyList()
            activeLineObservedAt = null
            activeLineProblem = null
            motion.reset()
            g
        }
        _polylines.value = emptyList()
        _rendered.value = RenderedState(isGoMode = watch.isGoMode, updatedAt = clock())
        _sheet.value = SheetState(
            isLoading = true,
            lineID = watch.lineID,
            countdownTick = clock(),
        )

        val poller = launch {
            while (true) {
                coroutineContext.ensureActive()
                pollLine(watch, appKey(), gen)
                sleeper(POLL_INTERVAL_MS)
            }
        }

        val ticker = launch {
            val tickMs = if (watch.isGoMode) GO_TICK_MS else BROWSE_TICK_MS
            var lastSheetTick = clock()
            while (true) {
                sleeper(tickMs)
                coroutineContext.ensureActive()
                val now = clock()
                val bumpSheet = (now since lastSheetTick) >= SHEET_COUNTDOWN_TICK_SECONDS
                if (bumpSheet) lastSheetTick = now
                republishLine(gen, updateSheet = bumpSheet, now = now)
            }
        }

        try {
            poller.join()
        } finally {
            poller.cancel()
            ticker.cancel()
        }
    }

    /** Runs live bus tracking for a pressed TfL bus stop (all approaching routes or one filtered line). */
    suspend fun runStop(watch: BusStopWatch, appKey: () -> String?) = coroutineScope {
        if (!watch.stop.isTfL) {
            clear()
            return@coroutineScope
        }
        val sameStop: Boolean
        val gen = synchronized(lock) {
            watchGeneration += 1
            val g = watchGeneration
            sameStop = activeStopID == watch.stop.id
            activeStopID = watch.stop.id
            if (!sameStop) {
                selectedBusID = null
                pinnedSelectionAcrossFilterSwitch = false
                activeStopArrivals = emptyList()
                activeStopRoutes = emptyMap()
                activeStopPredictions = emptyMap()
                activeStopObservedAt = null
                activeStopProblem = null
                motion.reset()
            } else if (!pinnedSelectionAcrossFilterSwitch) {
                // Keep selected bus if it matches the new filter; otherwise clear it.
                val filter = watch.normalisedFilter
                val currentSel = selectedBusID
                if (filter != null && currentSel != null) {
                    val matchesFilter = activeStopArrivals.any { it.vehicleID == currentSel && it.lineID == filter }
                    if (!matchesFilter) selectedBusID = null
                }
            } else {
                pinnedSelectionAcrossFilterSwitch = false
            }
            lineWatch = null
            stopWatch = watch
            g
        }

        val now = clock()
        if (sameStop && activeStopArrivals.isNotEmpty()) {
            // Immediately reflect the new filter from cached state while fresh poll runs concurrently.
            republishStop(gen, updateSheet = true, updatePolylines = true, now = now, isLoadingOverride = false)
        } else {
            _polylines.value = emptyList()
            _rendered.value = RenderedState(updatedAt = now)
            _sheet.value = SheetState(
                isLoading = true,
                stopID = watch.stop.id,
                lineFilter = watch.normalisedFilter,
                selectedBusID = synchronized(lock) { selectedBusID },
                countdownTick = now,
            )
        }

        val poller = launch {
            while (true) {
                coroutineContext.ensureActive()
                pollStop(watch, appKey(), gen)
                sleeper(POLL_INTERVAL_MS)
            }
        }

        val ticker = launch {
            var lastSheetTick = clock()
            while (true) {
                sleeper(BROWSE_TICK_MS)
                coroutineContext.ensureActive()
                val tickNow = clock()
                val bumpSheet = (tickNow since lastSheetTick) >= SHEET_COUNTDOWN_TICK_SECONDS
                if (bumpSheet) lastSheetTick = tickNow
                republishStop(gen, updateSheet = bumpSheet, updatePolylines = false, now = tickNow)
            }
        }

        try {
            poller.join()
        } finally {
            poller.cancel()
            ticker.cancel()
        }
    }

    private suspend fun pollLine(watch: BusWatch, appKey: String?, gen: Long) {
        if (!isCurrent(gen)) return
        val routesRes = ensureLineRoutes(watch.lineID, appKey)
        if (!isCurrent(gen)) return

        val missingDirection = routesRes.missingRateLimited || routesRes.missingFailed
        val picked = pickBestRoute(routesRes.routes, watch, requireAlightingMatch = missingDirection)
        val route = picked?.first
        val boardingIdx = picked?.second

        val predsResult = fetchLinePredictions(watch.lineID, appKey, forceRefresh = false, gen = gen)
        if (!isCurrent(gen)) return

        val now = clock()
        val overlays = synchronized(lock) {
            if (watchGeneration != gen) return
            if (route != null) {
                activeRoute = route
                activeBoardingIndex = boardingIdx
            }
            val routeProblem = when {
                activeRoute != null -> null
                routesRes.missingRateLimited -> PROBLEM_RATE_LIMITED
                routesRes.missingFailed -> PROBLEM_UNREACHABLE
                else -> PROBLEM_UNREACHABLE
            }
            when (predsResult) {
                is FetchResult.Ok -> {
                    activeLinePredictions = predsResult.value
                    activeLineObservedAt = now
                    activeLineProblem = routeProblem
                }
                FetchResult.RateLimited -> {
                    activeLineProblem = PROBLEM_RATE_LIMITED
                }
                FetchResult.Failed -> {
                    activeLineProblem = routeProblem ?: PROBLEM_UNREACHABLE
                }
            }
            val r = activeRoute
            val idx = activeBoardingIndex
            if (r != null) {
                val pts = if (idx != null && idx > 0) r.approachPath(idx, stopsBack = 10) else r.path
                if (pts.size >= 2) {
                    listOf(RouteOverlay("${r.lineID}|${r.direction}", r.lineID, r.direction, pts, isDashed = false))
                } else emptyList()
            } else emptyList()
        }
        republishLine(gen, updateSheet = true, now = now, isLoadingOverride = false, overlays = overlays)
    }

    private suspend fun pollStop(watch: BusStopWatch, appKey: String?, gen: Long) {
        if (!isCurrent(gen)) return
        val now = clock()

        // 1. Fetch or reuse fresh stop arrivals (reused across route filter switches within 25 s;
        // cache hits preserve the original HTTP fetchedAt timestamp so refreshes cannot be postponed).
        val cachedStop = synchronized(lock) { stopArrivalsCache[watch.stop.id] }
        val fromCache = cachedStop != null && (now since cachedStop.fetchedAt) < CACHE_FRESH_SECONDS
        val arrivalSeq = if (fromCache) cachedStop!!.sequence else synchronized(lock) { ++requestSequence }
        val arrivalResult: FetchResult<List<TfLBusStops.StopArrival>> =
            if (fromCache) FetchResult.Ok(cachedStop!!.arrivals)
            else fetchStopArrivals(watch.stop.id, appKey)
        if (!isCurrent(gen)) return

        var problem: String? = null
        val arrivals: List<TfLBusStops.StopArrival> = when (arrivalResult) {
            is FetchResult.Ok -> {
                val fetchedAt = if (fromCache) cachedStop!!.fetchedAt else clock()
                synchronized(lock) {
                    if (watchGeneration != gen) return
                    if (!fromCache) {
                        val existing = stopArrivalsCache[watch.stop.id]
                        if (existing == null || arrivalSeq >= existing.sequence) {
                            stopArrivalsCache[watch.stop.id] = CachedStopArrivals(arrivalResult.value, fetchedAt, arrivalSeq)
                        }
                    }
                    activeStopArrivals = arrivalResult.value
                }
                arrivalResult.value
            }
            FetchResult.RateLimited -> {
                problem = PROBLEM_RATE_LIMITED
                synchronized(lock) { activeStopArrivals }
            }
            FetchResult.Failed -> {
                problem = PROBLEM_UNREACHABLE
                synchronized(lock) { activeStopArrivals }
            }
        }

        val currentNow = clock()
        val filter = watch.normalisedFilter
        val usable = arrivals.filter { (it.expected since currentNow) >= -ARRIVAL_GRACE_SECONDS }
            .filter { filter == null || it.lineID == filter }
            .sortedBy { it.expected }

        // 2. Select vehicles to track on the map (giving every approaching line representation first).
        val pinnedVehicleID = synchronized(lock) { selectedBusID }
        val tracked = selectTrackedVehicles(usable, pinnedVehicleID)

        // 3. Fetch predictions (single Line/Arrivals when filtered, or batched Vehicle/Arrivals for All).
        val predOutcome: FetchResult<Map<String, List<TfLBuses.Prediction>>> = when {
            filter != null -> {
                when (val res = fetchLinePredictions(filter, appKey, forceRefresh = false, gen = gen)) {
                    is FetchResult.Ok -> FetchResult.Ok(res.value.groupBy { it.vehicleID })
                    FetchResult.RateLimited -> FetchResult.RateLimited
                    FetchResult.Failed -> FetchResult.Failed
                }
            }
            tracked.isEmpty() -> FetchResult.Ok(emptyMap())
            else -> fetchVehiclePredictions(tracked.map { it.vehicleID }.distinct(), appKey, gen = gen)
        }
        if (!isCurrent(gen)) return

        // 4. Ensure route geometry for each tracked (lineID, direction) pair (cached for session).
        // Fetch only the known direction ("inbound"/"outbound") when present so a cold hub uses half the quota.
        val neededKeys = linkedSetOf<RouteKey>()
        val directionlessLines = linkedSetOf<String>()
        for (item in tracked) {
            if (item.direction.isNotEmpty()) {
                neededKeys += RouteKey.of(item.lineID, item.direction)
            } else {
                directionlessLines += item.lineID
            }
        }
        if (filter != null && neededKeys.isEmpty() && directionlessLines.isEmpty()) {
            directionlessLines += filter
        }

        val missingDirected = neededKeys.filter { key -> synchronized(lock) { !routesCache.containsKey(key) } }
        val missingDirectionless = directionlessLines.filter { lineID ->
            val normLine = TfLBuses.lineID(lineID) ?: lineID.lowercase(Locale.ROOT)
            synchronized(lock) {
                val done = fetchedDirections[normLine].orEmpty()
                !("inbound" in done && "outbound" in done)
            }
        }
        if (missingDirected.isNotEmpty() || missingDirectionless.isNotEmpty()) {
            coroutineScope {
                val jobs = missingDirected.map { key ->
                    async { ensureRouteDirection(key.lineID, key.direction, appKey) }
                } + missingDirectionless.map { lineID ->
                    async { ensureLineRoutes(lineID, appKey) }
                }
                jobs.awaitAll()
            }
        }
        if (!isCurrent(gen)) return

        val resolvedRoutes = mutableMapOf<RouteKey, Pair<TfLBuses.Route, Int>>()
        for (key in neededKeys) {
            val route = synchronized(lock) {
                routesCache[key] ?: cachedRoutesForLineLocked(key.lineID).firstOrNull { r ->
                    r.indexOf(watch.stop.id) != null || r.nearestStop(watch.stop.coordinate, within = 90.0) != null
                }
            } ?: continue
            val stopIdx = route.indexOf(watch.stop.id)
                ?: route.nearestStop(watch.stop.coordinate, within = 90.0)?.first
                ?: continue
            resolvedRoutes[key] = route to stopIdx
        }
        for (lineID in directionlessLines) {
            val route = synchronized(lock) {
                cachedRoutesForLineLocked(lineID).firstOrNull { r ->
                    r.indexOf(watch.stop.id) != null || r.nearestStop(watch.stop.coordinate, within = 90.0) != null
                }
            } ?: continue
            val stopIdx = route.indexOf(watch.stop.id)
                ?: route.nearestStop(watch.stop.coordinate, within = 90.0)?.first
                ?: continue
            resolvedRoutes[RouteKey.of(route.lineID, route.direction)] = route to stopIdx
        }

        val finishedAt = clock()
        synchronized(lock) {
            if (watchGeneration != gen) return
            if (resolvedRoutes.isNotEmpty()) {
                activeStopRoutes = activeStopRoutes + resolvedRoutes
            }
            when (predOutcome) {
                is FetchResult.Ok -> {
                    activeStopPredictions = mergeStopPredictions(
                        previous = activeStopPredictions,
                        fresh = predOutcome.value,
                        filter = filter,
                        trackedIDs = tracked.map { it.vehicleID }.toSet(),
                        now = finishedAt,
                    )
                    activeStopObservedAt = finishedAt
                    activeStopProblem = problem
                }
                FetchResult.RateLimited -> {
                    activeStopProblem = PROBLEM_RATE_LIMITED
                }
                FetchResult.Failed -> {
                    activeStopProblem = problem ?: PROBLEM_UNREACHABLE
                }
            }
        }

        republishStop(gen, updateSheet = true, updatePolylines = true, now = finishedAt, isLoadingOverride = false)
    }

    private fun mergeStopPredictions(
        previous: Map<String, List<TfLBuses.Prediction>>,
        fresh: Map<String, List<TfLBuses.Prediction>>,
        filter: String?,
        trackedIDs: Set<String>,
        now: Instant,
    ): Map<String, List<TfLBuses.Prediction>> {
        val merged = mutableMapOf<String, List<TfLBuses.Prediction>>()
        // Keep fresh entries from this successful fetch.
        for ((vid, preds) in fresh) {
            if (preds.isNotEmpty()) merged[vid] = preds
        }
        // When switching filter or refreshing a subset, retain non-expired predictions for vehicles
        // not part of this fetch's scope so switching back to "All" stays instant.
        for ((vid, preds) in previous) {
            if (vid in merged) continue
            val belongsToFetchedScope = if (filter != null) {
                preds.any { it.lineID == filter }
            } else {
                vid in trackedIDs
            }
            if (!belongsToFetchedScope) {
                val stillFuture = preds.filter { (it.expected since now) >= -ARRIVAL_GRACE_SECONDS }
                if (stillFuture.isNotEmpty()) merged[vid] = stillFuture
            }
        }
        return merged
    }

    private fun republishCurrent(gen: Long, updateSheet: Boolean) {
        val isLine = synchronized(lock) { lineWatch != null }
        val now = clock()
        if (isLine) {
            republishLine(gen, updateSheet = updateSheet, now = now)
        } else {
            republishStop(gen, updateSheet = updateSheet, updatePolylines = false, now = now)
        }
    }

    private fun republishLine(
        gen: Long,
        updateSheet: Boolean,
        now: Instant,
        isLoadingOverride: Boolean? = null,
        overlays: List<RouteOverlay>? = null,
    ) {
        val watch: BusWatch
        val route: TfLBuses.Route?
        val boardingIdx: Int?
        val preds: List<TfLBuses.Prediction>
        val observedAt: Instant?
        val selID: String?
        val problem: String?
        synchronized(lock) {
            if (watchGeneration != gen) return
            watch = lineWatch ?: return
            route = activeRoute
            boardingIdx = activeBoardingIndex
            preds = activeLinePredictions
            observedAt = activeLineObservedAt
            selID = selectedBusID
            problem = activeLineProblem
        }

        val drawn = mutableListOf<DrawnBus>()
        val approaching = mutableListOf<ApproachingSummary>()
        if (route != null) {
            val raw = TfLBuses.buses(route, preds, at = now, observedAt = observedAt)
            val routeKey = "${route.lineID}|${route.direction}"
            val boardingStopID = boardingIdx?.let { route.stops.getOrNull(it)?.id }

            // Identify "yours" — closest bus to plannedDeparture arriving at boarding stop.
            val yoursID: String? = if (watch.plannedDeparture != null && boardingStopID != null) {
                raw.mapNotNull { bus ->
                    val due = bus.due[boardingStopID] ?: return@mapNotNull null
                    bus.id to abs(due since watch.plannedDeparture)
                }.filter { it.second <= 8 * 60.0 }
                    .minByOrNull { it.second }?.first
            } else null

            val smoothed = synchronized(lock) {
                if (watchGeneration != gen) return
                motion.prune(raw.map { it.id }.toSet())
                raw.map { motion.smooth(it, route, routeKey, now) }
            }

            for (bus in smoothed) {
                val due = boardingStopID?.let { bus.due[it] }
                val stopsAway = if (boardingIdx != null && bus.nextStop <= boardingIdx) {
                    max(0, boardingIdx - bus.nextStop + 1)
                } else null
                val isYours = bus.id == yoursID
                drawn += DrawnBus(
                    id = bus.id,
                    lineID = watch.lineID,
                    lineName = watch.lineName,
                    coordinate = bus.coordinate,
                    heading = bus.heading,
                    destination = bus.destination,
                    dueAtBoarding = due,
                    stopsAway = stopsAway,
                    isYours = isYours,
                    isSelected = bus.id == selID,
                    waiting = bus.waiting,
                )
                if (due != null && (due since now) >= -ARRIVAL_GRACE_SECONDS) {
                    approaching += ApproachingSummary(
                        vehicleID = bus.id,
                        lineID = watch.lineID,
                        lineName = watch.lineName,
                        destination = bus.destination,
                        due = due,
                        stopsAway = stopsAway,
                        isYours = isYours,
                    )
                }
            }
            approaching.sortBy { it.due }
        }

        synchronized(lock) {
            if (watchGeneration != gen) return
            if (overlays != null) _polylines.value = overlays
            _rendered.value = RenderedState(buses = drawn, isGoMode = watch.isGoMode, updatedAt = now)
            if (updateSheet) {
                val selected = selID?.let { id -> drawn.firstOrNull { it.id == id } }
                val currentLoading = isLoadingOverride ?: _sheet.value.isLoading
                _sheet.value = SheetState(
                    isLoading = currentLoading,
                    problem = problem,
                    lineID = watch.lineID,
                    approaching = approaching,
                    selectedBusID = selID,
                    selectedBus = selected,
                    lastPollAt = observedAt,
                    countdownTick = now,
                )
            }
        }
    }

    private fun republishStop(
        gen: Long,
        updateSheet: Boolean,
        updatePolylines: Boolean,
        now: Instant,
        isLoadingOverride: Boolean? = null,
    ) {
        val watch: BusStopWatch
        val arrivals: List<TfLBusStops.StopArrival>
        val routes: Map<RouteKey, Pair<TfLBuses.Route, Int>>
        val predMap: Map<String, List<TfLBuses.Prediction>>
        val observedAt: Instant?
        val selID: String?
        val problem: String?
        synchronized(lock) {
            if (watchGeneration != gen) return
            watch = stopWatch ?: return
            arrivals = activeStopArrivals
            routes = activeStopRoutes
            predMap = activeStopPredictions
            observedAt = activeStopObservedAt
            selID = selectedBusID
            problem = activeStopProblem
        }

        val filter = watch.normalisedFilter
        val usable = arrivals.filter { (it.expected since now) >= -ARRIVAL_GRACE_SECONDS }
            .filter { filter == null || it.lineID == filter }
            .sortedBy { it.expected }

        val tracked = selectTrackedVehicles(usable, selID)
        val trackedByVehicle = tracked.associateBy { it.vehicleID }

        val drawn = mutableListOf<DrawnBus>()
        val overlays = mutableListOf<RouteOverlay>()
        val overlayKeys = mutableSetOf<RouteKey>()

        // Group tracked vehicles by (lineID, direction) so TfLBuses.buses computes each route once.
        val byRoute = tracked.groupBy { RouteKey.of(it.lineID, it.direction) }
        val keptIDs = mutableSetOf<String>()

        for ((key, items) in byRoute) {
            val pair = routes[key]
                ?: routes.entries.firstOrNull { it.key.lineID == key.lineID }?.value
                ?: continue
            val (route, stopIdx) = pair
            val routePredictions = items.flatMap { predMap[it.vehicleID].orEmpty() }
            val rawBuses = TfLBuses.buses(route, routePredictions, at = now, observedAt = observedAt)
            val wantedIDs = items.map { it.vehicleID }.toSet()
            val routeKeyStr = "${route.lineID}|${route.direction}"

            for (bus in rawBuses) {
                if (bus.id !in wantedIDs) continue
                keptIDs += bus.id
                val smoothed = synchronized(lock) { motion.smooth(bus, route, routeKeyStr, now) }
                val arrival = trackedByVehicle[bus.id]
                val due = bus.due[watch.stop.id] ?: arrival?.expected
                val stopsAway = if (bus.nextStop <= stopIdx) max(0, stopIdx - bus.nextStop + 1) else null
                drawn += DrawnBus(
                    id = smoothed.id,
                    lineID = arrival?.lineID ?: key.lineID,
                    lineName = arrival?.lineName ?: key.lineID.uppercase(Locale.ROOT),
                    coordinate = smoothed.coordinate,
                    heading = smoothed.heading,
                    destination = smoothed.destination.ifEmpty { arrival?.destination.orEmpty() },
                    dueAtBoarding = due,
                    stopsAway = stopsAway,
                    isYours = false,
                    isSelected = smoothed.id == selID,
                    waiting = smoothed.waiting,
                )
            }

            if (updatePolylines && overlayKeys.add(key)) {
                val pts = route.approachPath(stopIdx, stopsBack = 8)
                if (pts.size >= 2) {
                    overlays += RouteOverlay(
                        id = "${route.lineID}|${route.direction}",
                        lineID = route.lineID,
                        direction = route.direction,
                        points = pts,
                        isDashed = filter == null,
                    )
                }
            }
        }

        // If filtered to a single line with no approaching vehicles yet, still draw its approach corridor.
        if (updatePolylines && filter != null && overlays.isEmpty()) {
            routes.entries.firstOrNull { it.key.lineID == filter }?.let { (_, pair) ->
                val (route, stopIdx) = pair
                val pts = route.approachPath(stopIdx, stopsBack = 8)
                if (pts.size >= 2) {
                    overlays += RouteOverlay(
                        id = "${route.lineID}|${route.direction}",
                        lineID = route.lineID,
                        direction = route.direction,
                        points = pts,
                        isDashed = false,
                    )
                }
            }
        }

        synchronized(lock) {
            if (watchGeneration != gen) return
            motion.prune(keptIDs)
            if (updatePolylines) _polylines.value = overlays
            _rendered.value = RenderedState(buses = drawn, isGoMode = false, updatedAt = now)
            if (updateSheet) {
                val selected = selID?.let { id -> drawn.firstOrNull { it.id == id } }
                val currentLoading = isLoadingOverride ?: _sheet.value.isLoading
                _sheet.value = SheetState(
                    isLoading = currentLoading,
                    problem = problem,
                    stopID = watch.stop.id,
                    lineFilter = filter,
                    stopArrivals = arrivals,
                    selectedBusID = selID,
                    selectedBus = selected,
                    lastPollAt = observedAt,
                    countdownTick = now,
                )
            }
        }
    }

    private suspend fun fetchStopArrivals(stopID: String, appKey: String?): FetchResult<List<TfLBusStops.StopArrival>> {
        if (!budget.take(appKey, clock())) return FetchResult.RateLimited
        return try {
            val req = TfLBusStops.stopArrivalsRequest(stopID, appKey)
            FetchResult.Ok(TfLBusStops.parseStopArrivals(http.data(req)))
        } catch (e: CancellationException) {
            throw e
        } catch (e: ProviderError.Http) {
            if (e.code == 429) FetchResult.RateLimited else FetchResult.Failed
        } catch (_: Exception) {
            FetchResult.Failed
        }
    }

    private suspend fun fetchLinePredictions(
        lineID: String,
        appKey: String?,
        forceRefresh: Boolean,
        gen: Long,
    ): FetchResult<List<TfLBuses.Prediction>> {
        val now = clock()
        if (!forceRefresh) {
            val cached = synchronized(lock) { linePredictionsCache[lineID] }
            if (cached != null && (now since cached.fetchedAt) < CACHE_FRESH_SECONDS) {
                return FetchResult.Ok(cached.predictions)
            }
        }
        val seq = synchronized(lock) { ++requestSequence }
        if (!budget.take(appKey, clock())) return FetchResult.RateLimited
        return try {
            val req = TfLBuses.arrivalsRequest(lineID, appKey)
            val preds = TfLBuses.parseArrivals(http.data(req))
            val at = clock()
            synchronized(lock) {
                // Only commit when still the active watch and newer than any already-cached response.
                if (watchGeneration == gen) {
                    val existingLine = linePredictionsCache[lineID]
                    if (existingLine == null || seq >= existingLine.sequence) {
                        linePredictionsCache[lineID] = CachedPredictions(preds, at, seq)
                    }
                    for ((vid, list) in preds.groupBy { it.vehicleID }) {
                        val existingVeh = vehiclePredictionsCache[vid]
                        if (existingVeh == null || seq >= existingVeh.sequence) {
                            vehiclePredictionsCache[vid] = CachedPredictions(list, at, seq)
                        }
                    }
                }
            }
            FetchResult.Ok(preds)
        } catch (e: CancellationException) {
            throw e
        } catch (e: ProviderError.Http) {
            if (e.code == 429) FetchResult.RateLimited else FetchResult.Failed
        } catch (_: Exception) {
            FetchResult.Failed
        }
    }

    private suspend fun fetchVehiclePredictions(
        vehicleIDs: List<String>,
        appKey: String?,
        gen: Long,
    ): FetchResult<Map<String, List<TfLBuses.Prediction>>> {
        val now = clock()
        val result = mutableMapOf<String, List<TfLBuses.Prediction>>()
        val stale = mutableListOf<String>()
        synchronized(lock) {
            for (vid in vehicleIDs) {
                val cached = vehiclePredictionsCache[vid]
                if (cached != null && (now since cached.fetchedAt) < CACHE_FRESH_SECONDS) {
                    result[vid] = cached.predictions
                } else {
                    stale += vid
                }
            }
        }
        if (stale.isEmpty()) return FetchResult.Ok(result)
        val seq = synchronized(lock) { ++requestSequence }
        if (!budget.take(appKey, clock())) return FetchResult.RateLimited
        val req = TfLBusStops.vehicleArrivalsRequest(stale, appKey) ?: return FetchResult.Ok(result)
        return try {
            val preds = TfLBuses.parseArrivals(http.data(req))
            val grouped = preds.groupBy { it.vehicleID }
            val at = clock()
            synchronized(lock) {
                if (watchGeneration == gen) {
                    for (vid in stale) {
                        val list = grouped[vid].orEmpty()
                        val existing = vehiclePredictionsCache[vid]
                        if (existing == null || seq >= existing.sequence) {
                            vehiclePredictionsCache[vid] = CachedPredictions(list, at, seq)
                        }
                        result[vid] = list
                    }
                }
            }
            FetchResult.Ok(result)
        } catch (e: CancellationException) {
            throw e
        } catch (e: ProviderError.Http) {
            if (e.code == 429) FetchResult.RateLimited else FetchResult.Failed
        } catch (_: Exception) {
            FetchResult.Failed
        }
    }

    private fun cachedRoutesForLineLocked(lineID: String): List<TfLBuses.Route> {
        val normLine = TfLBuses.lineID(lineID) ?: lineID.lowercase(Locale.ROOT)
        return routesCache.entries.filter { it.key.lineID == normLine }.map { it.value }
    }

    private suspend fun ensureRouteDirection(lineID: String, direction: String, appKey: String?): FetchResult<List<TfLBuses.Route>> {
        val normLine = TfLBuses.lineID(lineID) ?: lineID.lowercase(Locale.ROOT)
        val normDir = direction.lowercase(Locale.ROOT)
        val key = RouteKey(normLine, normDir)
        synchronized(lock) {
            if (normDir in fetchedDirections[normLine].orEmpty()) {
                return FetchResult.Ok(listOfNotNull(routesCache[key]))
            }
        }
        if (!budget.take(appKey, clock())) return FetchResult.RateLimited
        return try {
            val parsed = TfLBuses.parseRoutes(http.data(TfLBuses.routeRequest(normLine, normDir, appKey)))
            synchronized(lock) {
                fetchedDirections.getOrPut(normLine) { mutableSetOf() }.add(normDir)
                for (r in parsed) {
                    routesCache[RouteKey.of(r.lineID, r.direction)] = r
                }
            }
            FetchResult.Ok(parsed)
        } catch (e: CancellationException) {
            throw e
        } catch (e: ProviderError.Http) {
            if (e.code == 429) FetchResult.RateLimited else FetchResult.Failed
        } catch (_: Exception) {
            FetchResult.Failed
        }
    }

    private suspend fun ensureLineRoutes(lineID: String, appKey: String?): LineRoutesResult {
        val normLine = TfLBuses.lineID(lineID) ?: lineID.lowercase(Locale.ROOT)
        val outcomes = coroutineScope {
            listOf("inbound", "outbound").map { dir ->
                async { ensureRouteDirection(normLine, dir, appKey) }
            }.awaitAll()
        }
        val missingRateLimited = outcomes.any { it is FetchResult.RateLimited }
        val missingFailed = outcomes.any { it is FetchResult.Failed }
        val routes = synchronized(lock) { cachedRoutesForLineLocked(normLine) }
        return LineRoutesResult(routes = routes, missingRateLimited = missingRateLimited, missingFailed = missingFailed)
    }

    private fun pickBestRoute(
        routes: List<TfLBuses.Route>,
        watch: BusWatch,
        requireAlightingMatch: Boolean = false,
    ): Pair<TfLBuses.Route, Int?>? {
        if (routes.isEmpty()) return null
        val boarding = watch.boarding
        val alighting = watch.alighting
        if (boarding != null) {
            val scored = routes.mapNotNull { r ->
                val b = r.nearestStop(boarding, within = 150.0) ?: return@mapNotNull null
                val a = alighting?.let { r.nearestStop(it, within = 150.0, after = b.first) }
                // When the other direction hasn't been fetched yet due to rate limit/failure, don't
                // lock onto a route that doesn't reach alighting after boarding.
                if (requireAlightingMatch && alighting != null && a == null) return@mapNotNull null
                val score = b.second + (if (alighting != null && a == null) 500.0 else (a?.second ?: 0.0))
                Triple(r, b.first, score)
            }
            scored.minByOrNull { it.third }?.let { return it.first to it.second }
            if (requireAlightingMatch) return null
        }
        val hint = watch.directionHint?.lowercase(Locale.ROOT)
        if (!hint.isNullOrBlank()) {
            routes.firstOrNull { r ->
                r.stops.lastOrNull()?.name?.lowercase(Locale.ROOT)?.contains(hint) == true ||
                    hint.contains(r.stops.lastOrNull()?.name?.lowercase(Locale.ROOT) ?: "")
            }?.let { return it to null }
            if (requireAlightingMatch) return null
        }
        return if (requireAlightingMatch) null else routes.first() to null
    }

    private fun isCurrent(gen: Long): Boolean = synchronized(lock) { watchGeneration == gen }

    companion object {
        const val MAX_TRACKED_VEHICLES = 10
        const val MAX_PER_LINE_IN_ALL = 2
        const val POLL_INTERVAL_MS = 30_000L
        const val CACHE_FRESH_SECONDS = 25.0
        const val BROWSE_TICK_MS = 800L
        const val GO_TICK_MS = 1_600L
        const val SHEET_COUNTDOWN_TICK_SECONDS = 15.0
        const val ARRIVAL_GRACE_SECONDS = 60.0

        const val PROBLEM_UNREACHABLE = "Couldn't reach TfL for live buses."
        const val PROBLEM_RATE_LIMITED = "Live buses will show in a moment."

        /**
         * Selects up to [MAX_TRACKED_VEHICLES] vehicles to draw on the map:
         * Pass 0: if [pinnedVehicleID] is present in [arrivals], always keep it.
         * Pass 1: give every distinct approaching `(lineID, direction)` pair its soonest bus first
         *         so a 7+ route interchange never drops a line while slots remain.
         * Pass 2: fill remaining slots with additional approaching buses (up to [MAX_PER_LINE_IN_ALL]
         *         per route/direction).
         */
        fun selectTrackedVehicles(
            arrivals: List<TfLBusStops.StopArrival>,
            pinnedVehicleID: String? = null,
            maxVehicles: Int = MAX_TRACKED_VEHICLES,
        ): List<TfLBusStops.StopArrival> {
            if (arrivals.isEmpty() || maxVehicles <= 0) return emptyList()
            val chosen = mutableListOf<TfLBusStops.StopArrival>()
            val seenVehicles = mutableSetOf<String>()
            val perLineCount = mutableMapOf<String, Int>()
            val perRouteCount = mutableMapOf<Pair<String, String>, Int>()

            fun add(a: TfLBusStops.StopArrival): Boolean {
                if (chosen.size >= maxVehicles || !seenVehicles.add(a.vehicleID)) return false
                chosen += a
                perLineCount[a.lineID] = (perLineCount[a.lineID] ?: 0) + 1
                val key = a.lineID to a.direction
                perRouteCount[key] = (perRouteCount[key] ?: 0) + 1
                return true
            }

            // Pass 0: keep explicitly selected bus even if beyond the top 10.
            if (pinnedVehicleID != null) {
                arrivals.firstOrNull { it.vehicleID == pinnedVehicleID }?.let(::add)
            }

            // Pass 1: one soonest vehicle per distinct normalised line ID first so 10 distinct
            // approaching lines never lose a slot to two directions of one line.
            for (arrival in arrivals) {
                if (chosen.size >= maxVehicles) break
                if ((perLineCount[arrival.lineID] ?: 0) == 0) {
                    add(arrival)
                }
            }

            // Pass 2: cover any distinct (lineID, direction) not yet represented.
            for (arrival in arrivals) {
                if (chosen.size >= maxVehicles) break
                val key = arrival.lineID to arrival.direction
                if ((perRouteCount[key] ?: 0) == 0) {
                    add(arrival)
                }
            }

            // Pass 3: fill remaining vehicle slots with second buses per route/direction.
            for (arrival in arrivals) {
                if (chosen.size >= maxVehicles) break
                val key = arrival.lineID to arrival.direction
                if ((perRouteCount[key] ?: 0) < MAX_PER_LINE_IN_ALL) {
                    add(arrival)
                }
            }

            // Pass 4: if still under max (e.g., single filtered line with 3+ buses), include more soonest buses.
            for (arrival in arrivals) {
                if (chosen.size >= maxVehicles) break
                add(arrival)
            }

            return chosen.sortedBy { it.expected }
        }
    }
}
