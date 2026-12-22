package polaris.engine

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.time.Duration
import java.time.Instant
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max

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
 *
 * Reading TfL's answers and placing the buses happen on [dispatcher], so callers may be on the main thread.
 */
class LiveBusStore(
    private val http: HTTP,
    private val budget: TfLRequestBudget = TfLRequestBudget.shared,
    private val clock: () -> Instant = Instant::now,
    private val sleeper: suspend (Long) -> Unit = { delay(it) },
    private val dispatcher: CoroutineDispatcher = Dispatchers.Default,
    /** Shared by whoever else follows buses, so TfL is asked once. */
    private val feed: TfLBusFeed = TfLBusFeed(http, budget, clock, dispatcher),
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
        /** Where it was when TfL's times ran out: it stays put, with no minutes, until TfL answers again. */
        val isStale: Boolean = false,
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
        /** 1 when your stop is its next, 0 when it's due there now. */
        val stopsAway: Int?,
        val isYours: Boolean,
        val lineColor: RGB? = null,
        /** The stop it leaves from, when that isn't the one the ride was planned from. */
        val otherStop: TfLBuses.Route.Stop? = null,
    ) {
        /** Its whole minutes left are fewer than the walk to the stop: it would take a run. */
        fun isTight(walkMinutes: Int, now: Instant): Boolean = maxOf(0, Duration.between(now, due).toMinutes()) < walkMinutes
    }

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

    /** The ride being watched and what's known of its buses. A new one each time something changes, so a frame never mixes two. */
    private data class Ride(
        val watch: BusWatch,
        /** The lines found on TfL's routes, by id. */
        val found: Map<String, BusSnapshot.Line> = emptyMap(),
        /** Lines TfL has no route for that does this ride, both ways asked: not looked for again. */
        val noMatch: Set<String> = emptySet(),
        /** Why a line isn't found yet, for those looked for without an answer. */
        val lookupProblems: Map<String, String> = emptyMap(),
        val answers: Map<String, TfLBusFeed.Answer> = emptyMap(),
        val timesProblem: String? = null,
        val heardBack: Boolean = false,
    ) {
        val snapshot: BusSnapshot? by lazy {
            val lines = watch.allLines.mapNotNull { line -> found[line.lineID]?.copy(line = line, answeredAt = answers[line.lineID]?.at) }
            val said = lines.mapNotNull { answers[it.line.lineID] }
            if (said.isEmpty()) null
            else BusSnapshot(watch, lines, said.flatMap { it.predictions }, said.minOf { it.at }, said.flatMap { it.passed })
        }

        val missing: List<BusWatch.WatchedLine> get() = watch.allLines.filter { it.lineID !in found && it.lineID !in noMatch }

        val problem: String?
            get() = timesProblem ?: missing.firstNotNullOfOrNull { lookupProblems[it.lineID] }
                ?: PROBLEM_NO_TIMES.takeIf { watch.allLines.all { it.lineID in noMatch } }

        /** Until every line has been looked for and TfL has said something: before that, no buses means nothing. */
        val isLoading: Boolean get() = !heardBack || missing.any { it.lineID !in lookupProblems }

        /** What still holds for [next], the same ride with other lines or another time. */
        fun continuing(next: BusWatch): Ride {
            val same = next.allLines.filter { line ->
                watch.allLines.any { it.lineID == line.lineID && it.boarding == line.boarding && it.alighting == line.alighting }
            }.map { it.lineID }.toSet()
            return Ride(next, found.filterKeys { it in same }, noMatch.intersect(same), lookupProblems.filterKeys { it in same },
                answers, timesProblem, heardBack)
        }
    }

    private val lock = Any()
    private val vehiclePredictionsCache = mutableMapOf<String, CachedPredictions>()
    private val stopArrivalsCache = mutableMapOf<String, CachedStopArrivals>()
    private val motion = BusMotionTracker()

    private var watchGeneration = 0L
    private var requestSequence = 0L
    private var reader: TfLBusFeed.Reader? = null
    private var activeStopID: String? = null
    private var selectedBusID: String? = null
    private var pinnedSelectionAcrossFilterSwitch = false
    /** Something the sheet shows has changed: the next motion tick tells it. */
    private var sheetIsBehind = false

    private var activeRide: Ride? = null
    /** The found lines whose roads are on the map. */
    private var drawnRoads: Map<String, BusSnapshot.Line>? = null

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

    private val _ride = MutableStateFlow<BusSnapshot?>(null)

    /** What TfL last said for the ride being watched, on every line that would do; null until it has. */
    val ride: StateFlow<BusSnapshot?> = _ride.asStateFlow()

    /** Selects or clears a focused bus on the map and sheet. One that isn't drawn yet is from the next motion tick. */
    fun selectBus(vehicleID: String?) = synchronized(lock) {
        selectedBusID = vehicleID
        pinnedSelectionAcrossFilterSwitch = false
        sheetIsBehind = true
        val drawn = marked(_rendered.value.buses)
        _rendered.value = _rendered.value.copy(buses = drawn)
        _sheet.value = _sheet.value.copy(selectedBusID = vehicleID, selectedBus = drawn.firstOrNull { it.isSelected })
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
            startOver()
            reader = null
            activeStopID = null
            selectedBusID = null
            pinnedSelectionAcrossFilterSwitch = false
            activeRide = null
            drawnRoads = null
            _ride.value = null
            stopWatch = null
            forgetStop()
            motion.reset()
            _rendered.value = RenderedState()
            _polylines.value = emptyList()
            _sheet.value = SheetState()
        }
    }

    /** Ends whatever was being watched: nothing it still has on the way will be shown. Call with the lock held. */
    private fun startOver(): Long {
        reader?.close()
        sheetIsBehind = false
        return ++watchGeneration
    }

    private fun forgetStop() {
        activeStopArrivals = emptyList()
        activeStopRoutes = emptyMap()
        activeStopPredictions = emptyMap()
        activeStopObservedAt = null
        activeStopProblem = null
    }

    /**
     * Runs live bus tracking for a ride (Journey, Line screen, or Go). Run again for the same ride
     * with more lines, it carries on: the buses on the map stay while the others are looked for.
     */
    suspend fun run(watch: BusWatch, appKey: () -> String?) {
        // Claimed before leaving the caller's thread, so a clear() called after this always comes after it.
        val listener = feed.reader()
        val gen = synchronized(lock) {
            val g = startOver()
            reader = listener
            activeStopID = null
            pinnedSelectionAcrossFilterSwitch = false
            stopWatch = null
            val before = activeRide?.takeIf { it.watch.samePrimary(watch) }
            val ride = before?.continuing(watch) ?: Ride(watch)
            activeRide = ride
            if (before == null) {
                selectedBusID = null
                motion.reset()
                drawnRoads = null
                _ride.value = null
                _polylines.value = emptyList()
                _rendered.value = RenderedState(isGoMode = watch.isGoMode, updatedAt = clock())
                _sheet.value = SheetState(isLoading = true, lineID = watch.lineID, countdownTick = clock())
            }
            g
        }
        follow(listener, gen, if (watch.isGoMode) GO_TICK_MS else BROWSE_TICK_MS, draw = { updateSheet, now ->
            republishRide(gen, updateSheet, now)
        }) {
            republishRide(gen, updateSheet = true, now = clock())
            val lookups = mutableMapOf<String, Job>()
            while (isCurrent(gen)) sleeper(pollLine(watch, appKey(), gen, listener, lookups))
        }
    }

    /** Runs live bus tracking for a pressed TfL bus stop (all approaching routes or one filtered line). */
    suspend fun runStop(watch: BusStopWatch, appKey: () -> String?) {
        if (!watch.stop.isTfL) {
            clear()
            return
        }
        val listener = feed.reader()
        val isCarryingOn: Boolean
        val gen = synchronized(lock) {
            val g = startOver()
            reader = listener
            val sameStop = activeStopID == watch.stop.id
            activeStopID = watch.stop.id
            if (!sameStop) {
                selectedBusID = null
                pinnedSelectionAcrossFilterSwitch = false
                forgetStop()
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
            activeRide = null
            drawnRoads = null
            _ride.value = null
            stopWatch = watch
            isCarryingOn = sameStop && activeStopArrivals.isNotEmpty()
            if (!isCarryingOn) {
                val now = clock()
                _polylines.value = emptyList()
                _rendered.value = RenderedState(updatedAt = now)
                _sheet.value = SheetState(
                    isLoading = true,
                    stopID = watch.stop.id,
                    lineFilter = watch.normalisedFilter,
                    selectedBusID = selectedBusID,
                    countdownTick = now,
                )
            }
            g
        }
        follow(listener, gen, BROWSE_TICK_MS, draw = { updateSheet, now ->
            republishStop(gen, updateSheet = updateSheet, updatePolylines = false, now = now)
        }) {
            // Immediately reflect the new filter from cached state while fresh poll runs concurrently.
            if (isCarryingOn) republishStop(gen, updateSheet = true, updatePolylines = true, now = clock(), isLoadingOverride = false)
            while (isCurrent(gen)) {
                pollStop(watch, appKey(), gen, listener)
                sleeper(POLL_INTERVAL_MS)
            }
        }
    }

    /** Runs [poll] with the markers moving alongside it, until it ends or another watch takes over. */
    private suspend fun follow(
        listener: TfLBusFeed.Reader,
        gen: Long,
        tickMs: Long,
        draw: (updateSheet: Boolean, now: Instant) -> Unit,
        poll: suspend CoroutineScope.() -> Unit,
    ) {
        try {
            withContext(dispatcher) {
                val ticker = launch {
                    var lastSheetTick = clock()
                    while (true) {
                        sleeper(tickMs)
                        if (!isCurrent(gen)) break
                        val now = clock()
                        val isBehind = synchronized(lock) { sheetIsBehind.also { sheetIsBehind = false } }
                        val bumpSheet = isBehind || (now since lastSheetTick) >= SHEET_COUNTDOWN_TICK_SECONDS
                        if (bumpSheet) lastSheetTick = now
                        draw(bumpSheet, now)
                    }
                }
                val poller = launch(block = poll)
                try {
                    poller.join()
                } finally {
                    poller.cancel()
                    ticker.cancel()
                }
            }
        } finally {
            listener.close()
        }
    }

    /**
     * Looks for the lines not found yet, asks for every line's times, and shows each as it comes.
     * The planned line's route goes first, then the times, then the other lines side by side:
     * if TfL's limit is reached part way, it's the others that wait.
     *
     * @return how long to wait before the next round, in milliseconds.
     */
    private suspend fun CoroutineScope.pollLine(
        watch: BusWatch, appKey: String?, gen: Long, reader: TfLBusFeed.Reader, lookups: MutableMap<String, Job>,
    ): Long {
        val ride = synchronized(lock) { activeRide.takeIf { watchGeneration == gen } } ?: return POLL_INTERVAL_MS
        val (planned, others) = ride.missing.filter { lookups[it.lineID]?.isActive != true }.partition { it.lineID == watch.lineID }
        fun lookFor(line: BusWatch.WatchedLine) {
            lookups[line.lineID] = launch(start = CoroutineStart.UNDISPATCHED) { findLine(line, watch, appKey, gen, reader) }
        }
        planned.forEach(::lookFor)
        val asking = async(start = CoroutineStart.UNDISPATCHED) {
            reader.times(watch.allLines.map { it.lineID }.filter { it !in ride.noMatch }, appKey)
        }
        others.forEach(::lookFor)
        val times = asking.await()
        change(gen) {
            it.copy(answers = it.answers + times.answers, timesProblem = times.problem?.let(::words), heardBack = true)
        }
        republishRide(gen, updateSheet = true, now = clock())
        return (times.nextInSeconds * 1000).toLong()
    }

    private suspend fun findLine(line: BusWatch.WatchedLine, watch: BusWatch, appKey: String?, gen: Long, reader: TfLBusFeed.Reader) {
        val known = reader.routes(line.lineID, appKey)
        val isHalfKnown = known.problem != null
        val match = if (line.lineID == watch.lineID) pickBestRoute(known.routes, line, requireAlightingMatch = isHalfKnown)
        else pickOtherRoute(known.routes, line, requireAlighting = isHalfKnown)
        change(gen) { ride ->
            when {
                match != null -> ride.copy(found = ride.found + (line.lineID to match), lookupProblems = ride.lookupProblems - line.lineID)
                known.problem != null -> ride.copy(lookupProblems = ride.lookupProblems + (line.lineID to words(known.problem)))
                else -> ride.copy(noMatch = ride.noMatch + line.lineID, lookupProblems = ride.lookupProblems - line.lineID)
            }
        }
        republishRide(gen, updateSheet = true, now = clock())
    }

    private fun change(gen: Long, change: (Ride) -> Ride) = synchronized(lock) {
        if (watchGeneration == gen) activeRide = activeRide?.let(change)
    }

    private fun words(problem: TfLBusFeed.Problem): String = when (problem) {
        TfLBusFeed.Problem.rateLimited -> PROBLEM_RATE_LIMITED
        TfLBusFeed.Problem.unreachable -> PROBLEM_UNREACHABLE
    }

    private suspend fun pollStop(watch: BusStopWatch, appKey: String?, gen: Long, reader: TfLBusFeed.Reader) {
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
        var observedAt: Instant? = null
        val predOutcome: FetchResult<Map<String, List<TfLBuses.Prediction>>> = when {
            filter != null -> {
                val times = reader.times(listOf(filter), appKey)
                val answer = times.answers[filter]
                if (times.problem != null) problem = words(times.problem)
                if (answer != null) {
                    observedAt = answer.at
                    val byVehicle = answer.predictions.groupBy { it.vehicleID }
                    remember(byVehicle, answer.at, gen)
                    val passed = answer.passed.groupBy { it.vehicleID }
                    FetchResult.Ok(byVehicle.mapValues { (id, list) -> list + passed[id].orEmpty() })
                } else FetchResult.Failed
            }
            tracked.isNotEmpty() -> fetchVehiclePredictions(tracked.map { it.vehicleID }.distinct(), appKey, gen = gen)
            // Nothing to ask about because the stop's own times ran out isn't news about any bus.
            arrivalResult is FetchResult.Ok -> FetchResult.Ok(emptyMap())
            else -> FetchResult.Failed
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
        coroutineScope {
            for (key in neededKeys) launch { reader.routes(key.lineID, appKey, listOf(key.direction)) }
            for (lineID in directionlessLines) launch { reader.routes(lineID, appKey) }
        }
        if (!isCurrent(gen)) return

        val resolvedRoutes = mutableMapOf<RouteKey, Pair<TfLBuses.Route, Int>>()
        for (key in neededKeys) {
            routeThrough(watch.stop, key.lineID, key.direction)?.let { resolvedRoutes[key] = it }
        }
        for (lineID in directionlessLines) {
            routeThrough(watch.stop, lineID, direction = null)?.let { resolvedRoutes[RouteKey.of(it.first.lineID, it.first.direction)] = it }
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
                    activeStopObservedAt = observedAt ?: finishedAt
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
        // Keep fresh entries from this successful fetch, with the stop each bus has just left.
        for ((vid, preds) in fresh) {
            if (preds.isNotEmpty()) merged[vid] = preds + TfLBuses.passed(previous[vid].orEmpty(), preds, now)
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
            if (!belongsToFetchedScope && preds.any { (it.expected since now) >= -ARRIVAL_GRACE_SECONDS }) {
                merged[vid] = preds.filter { (it.expected since now) >= -TfLBuses.PASSED_KEPT_SECONDS }
            }
        }
        return merged
    }

    /** [buses] with the selected one marked. Call with the lock held. */
    private fun marked(buses: List<DrawnBus>): List<DrawnBus> =
        buses.map { bus -> (bus.id == selectedBusID).let { if (it == bus.isSelected) bus else bus.copy(isSelected = it) } }

    /**
     * The moment to place buses for at [now]. TfL's times say nothing about where a bus is once
     * they're this old, so from then on every bus stays where it last was.
     */
    private fun placingAt(now: Instant, observedAt: Instant?): Instant =
        observedAt?.plusSeconds(BusSnapshot.FRESH_SECONDS)?.takeIf { it < now } ?: now

    private fun republishRide(gen: Long, updateSheet: Boolean, now: Instant) {
        val ride: Ride
        val selID: String?
        val hasNewRoads: Boolean
        synchronized(lock) {
            if (watchGeneration != gen) return
            ride = activeRide ?: return
            selID = selectedBusID
            hasNewRoads = ride.found !== drawnRoads
        }
        val roads = if (hasNewRoads) overlays(ride) else null
        val watch = ride.watch
        val snapshot = ride.snapshot
        val placedAt = placingAt(now, snapshot?.updatedAt)
        val isStale = placedAt < now
        val drawn = mutableListOf<DrawnBus>()
        val approaching = mutableListOf<ApproachingSummary>()
        if (snapshot != null) {
            val placed = snapshot.lines.map { line -> line to snapshot.buses(line, placedAt) }
            val yoursID = placed.firstOrNull { it.first.line.lineID == watch.lineID }
                ?.let { (line, buses) -> yours(watch, line.stop?.id, buses) }
            val shown = placed.map { (line, buses) -> line to if (watch.isMultiLine) worthDrawing(buses, line, placedAt, selID) else buses }

            val smoothed = synchronized(lock) {
                if (watchGeneration != gen) return
                motion.prune(shown.flatMap { (_, buses) -> buses.map { it.id } }.toSet())
                shown.map { (line, buses) ->
                    line to buses.map { motion.smooth(it, line.route, "${line.route.lineID}|${line.route.direction}", placedAt) }
                }
            }
            val seen = mutableSetOf<String>()
            for ((line, buses) in smoothed) {
                val stopIndex = line.stopIndex
                for (bus in buses) {
                    if (!seen.add(bus.id)) continue
                    drawn += DrawnBus(
                        id = bus.id,
                        lineID = line.line.lineID,
                        lineName = line.line.lineName,
                        coordinate = bus.coordinate,
                        heading = bus.heading,
                        destination = bus.destination,
                        dueAtBoarding = line.stop?.let { bus.due[it.id] }.takeIf { !isStale },
                        stopsAway = if (!isStale && stopIndex != null && bus.nextStop <= stopIndex) stopIndex - bus.nextStop + 1 else null,
                        isYours = bus.id == yoursID,
                        isSelected = false,
                        waiting = bus.waiting,
                        isStale = isStale,
                    )
                }
            }
            if (!isStale) {
                val colors = watch.alternatives.associate { it.lineID to it.lineColor }
                snapshot.approaching(now).mapTo(approaching) { bus ->
                    ApproachingSummary(
                        vehicleID = bus.vehicleID,
                        lineID = bus.lineID,
                        lineName = bus.lineName,
                        destination = bus.destination,
                        due = bus.due,
                        stopsAway = bus.stopsAway,
                        isYours = bus.vehicleID == yoursID,
                        lineColor = colors[bus.lineID],
                        otherStop = bus.stop.takeIf { stop ->
                            bus.lineID != watch.lineID && watch.boarding?.let { it.distance(stop.coordinate) > SAME_STOP_METRES } == true
                        },
                    )
                }
            }
        }

        synchronized(lock) {
            if (watchGeneration != gen) return
            // A line may have been found, or TfL may have answered, while this was being worked out:
            // what came of that has been shown already, and the next tick has it too.
            if (activeRide !== ride) return
            _ride.value = snapshot
            if (roads != null) {
                drawnRoads = ride.found
                _polylines.value = roads
            }
            val buses = marked(drawn)
            _rendered.value = RenderedState(buses = buses, isGoMode = watch.isGoMode, updatedAt = now)
            if (updateSheet) {
                _sheet.value = SheetState(
                    isLoading = ride.isLoading || (isStale && ride.problem == null),
                    problem = ride.problem,
                    lineID = watch.lineID,
                    approaching = approaching,
                    selectedBusID = selectedBusID,
                    selectedBus = buses.firstOrNull { it.isSelected },
                    lastPollAt = snapshot?.updatedAt,
                    countdownTick = now,
                )
            }
        }
    }

    /** The planned line's bus nearest the time the plan has, if there's one within a few minutes of it. */
    private fun yours(watch: BusWatch, stopID: String?, buses: List<TfLBuses.Bus>): String? {
        val planned = watch.plannedDeparture ?: return null
        return buses.mapNotNull { bus -> bus.due[stopID ?: return null]?.let { bus.id to abs(it since planned) } }
            .filter { it.second <= 8 * 60.0 }
            .minByOrNull { it.second }?.first
    }

    /**
     * With several lines on the map at once, only the buses that could matter to the ride: none
     * already past where you get off, and of those yet to start, only the next (the rest would
     * pile up at the first stop).
     */
    private fun worthDrawing(buses: List<TfLBuses.Bus>, line: BusSnapshot.Line, at: Instant, selectedID: String?): List<TfLBuses.Bus> {
        val last = (line.endIndex ?: line.stopIndex ?: line.route.stops.lastIndex) + 1
        val next = buses.filter { it.waiting }.mapNotNull { bus -> bus.due.values.minOrNull()?.let { bus.id to it } }
            .minByOrNull { it.second }?.takeIf { (it.second since at) < STARTING_SOON_SECONDS }?.first
        return buses.filter { it.id == selectedID || (it.nextStop <= last && (!it.waiting || it.id == next)) }
    }

    /** The road each line's bus comes in on and takes you along; dashed for the lines that weren't the plan. */
    private fun overlays(ride: Ride): List<RouteOverlay> = ride.watch.allLines.mapNotNull { watched ->
        val line = ride.found[watched.lineID] ?: return@mapNotNull null
        val isPlanned = watched.lineID == ride.watch.lineID
        val points = line.stopIndex?.let { line.route.ridePath(it, line.endIndex, stopsBack = if (isPlanned) 10 else 8) }
            ?.takeIf { it.size >= 2 } ?: line.route.path
        if (points.size < 2) return@mapNotNull null
        RouteOverlay("${line.route.lineID}|${line.route.direction}", line.route.lineID, line.route.direction, points, isDashed = !isPlanned)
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
        val placedAt = placingAt(now, observedAt)
        val isStale = placedAt < now
        val usable = arrivals.filter { (it.expected since placedAt) >= -ARRIVAL_GRACE_SECONDS }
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
            val rawBuses = TfLBuses.buses(route, routePredictions, at = placedAt, observedAt = observedAt)
            val wantedIDs = items.map { it.vehicleID }.toSet()
            val routeKeyStr = "${route.lineID}|${route.direction}"

            for (bus in rawBuses) {
                if (bus.id !in wantedIDs) continue
                keptIDs += bus.id
                val smoothed = synchronized(lock) { motion.smooth(bus, route, routeKeyStr, placedAt) }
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
                    dueAtBoarding = due.takeIf { !isStale },
                    stopsAway = stopsAway.takeIf { !isStale },
                    isYours = false,
                    isSelected = false,
                    waiting = smoothed.waiting,
                    isStale = isStale,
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
            val buses = marked(drawn)
            _rendered.value = RenderedState(buses = buses, isGoMode = false, updatedAt = now)
            if (updateSheet) {
                val currentLoading = isLoadingOverride ?: _sheet.value.isLoading
                _sheet.value = SheetState(
                    isLoading = currentLoading,
                    problem = problem,
                    stopID = watch.stop.id,
                    lineFilter = filter,
                    stopArrivals = arrivals,
                    selectedBusID = selectedBusID,
                    selectedBus = buses.firstOrNull { it.isSelected },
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

    /** Keeps a line's answer for its buses too, so going from one route back to all of them asks nothing again. */
    private fun remember(byVehicle: Map<String, List<TfLBuses.Prediction>>, at: Instant, gen: Long) = synchronized(lock) {
        if (watchGeneration != gen) return@synchronized
        val seq = ++requestSequence
        for ((vid, list) in byVehicle) {
            if (vehiclePredictionsCache[vid]?.let { it.fetchedAt <= at } != false) vehiclePredictionsCache[vid] = CachedPredictions(list, at, seq)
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

    /** The route of [lineID] that calls at [stop], going [direction] if one does, and which of its stops that is. */
    private fun routeThrough(stop: BusStop, lineID: String, direction: String?): Pair<TfLBuses.Route, Int>? {
        val (thisWay, others) = feed.knownRoutes(lineID).partition { it.direction.lowercase(Locale.ROOT) == direction }
        return listOf(thisWay, others).firstNotNullOfOrNull { routes ->
            routes.firstNotNullOfOrNull { route -> route.indexOf(stop.id)?.let { route to it } }
                ?: routes.firstNotNullOfOrNull { route -> route.nearestStop(stop.coordinate, within = 90.0)?.let { route to it.first } }
        }
    }

    private fun pickBestRoute(
        routes: List<TfLBuses.Route>,
        line: BusWatch.WatchedLine,
        requireAlightingMatch: Boolean = false,
    ): BusSnapshot.Line? {
        if (routes.isEmpty()) return null
        val boarding = line.boarding
        val alighting = line.alighting
        if (boarding != null) {
            val scored = routes.mapNotNull { r ->
                val b = r.nearestStop(boarding, within = 150.0) ?: return@mapNotNull null
                val a = alighting?.let { r.nearestStop(it, within = ALIGHTING_METRES, after = b.first) }
                // When the other direction hasn't been fetched yet due to rate limit/failure, don't
                // lock onto a route that doesn't reach alighting after boarding.
                if (requireAlightingMatch && alighting != null && a == null) return@mapNotNull null
                val score = b.second + (if (alighting != null && a == null) 500.0 else (a?.second ?: 0.0))
                BusSnapshot.Line(line, r, b.first, a?.first) to score
            }
            scored.minByOrNull { it.second }?.let { return it.first }
            if (requireAlightingMatch) return null
        }
        val hint = line.directionHint?.lowercase(Locale.ROOT)
        if (!hint.isNullOrBlank()) {
            routes.firstOrNull { r ->
                r.stops.lastOrNull()?.name?.lowercase(Locale.ROOT)?.contains(hint) == true ||
                    hint.contains(r.stops.lastOrNull()?.name?.lowercase(Locale.ROOT) ?: "")
            }?.let { return BusSnapshot.Line(line, it, null, null) }
            if (requireAlightingMatch) return null
        }
        return if (requireAlightingMatch) null else BusSnapshot.Line(line, routes.first(), null, null)
    }

    /**
     * A line that wasn't the plan has to do the ride to count: it calls by the stop you get on at,
     * then by the one you get off at. Its own stop may be another in the same cluster.
     */
    private fun pickOtherRoute(routes: List<TfLBuses.Route>, line: BusWatch.WatchedLine, requireAlighting: Boolean): BusSnapshot.Line? {
        val boarding = line.boarding ?: return null
        val alighting = line.alighting
        if (alighting == null && requireAlighting) return null
        return routes.mapNotNull { route ->
            val on = route.nearestStop(boarding, within = OTHER_BOARDING_METRES) ?: return@mapNotNull null
            val off = alighting?.let { route.nearestStop(it, within = ALIGHTING_METRES, after = on.first) ?: return@mapNotNull null }
            BusSnapshot.Line(line, route, on.first, off?.first) to on.second + (off?.second ?: 0.0)
        }.minByOrNull { it.second }?.first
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
        /** How far another line's stop can be from the ride's: the other side of a junction, not the next one along. */
        const val OTHER_BOARDING_METRES = 220.0
        const val ALIGHTING_METRES = 250.0
        /** Beyond this, a stop is worth naming: it isn't the one you'd be standing at. */
        const val SAME_STOP_METRES = 40.0
        const val STARTING_SOON_SECONDS = 600.0

        const val PROBLEM_UNREACHABLE = "Couldn't reach TfL for live buses."
        const val PROBLEM_RATE_LIMITED = "Live buses will show in a moment."
        const val PROBLEM_NO_TIMES = "TfL has no live times for this bus."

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
