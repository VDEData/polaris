package polaris.engine

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.time.Instant
import kotlin.coroutines.coroutineContext
import kotlin.math.min

/**
 * Tile-backed cache and smart viewport loader for London TfL bus stops, with Transitous
 * fallback outside London (ported from Polaris/Services/BusStopStore.swift).
 *
 * Tiles are ~1.1 km squares fetched with TfL's 820 m radius (100% corner coverage). Coverage
 * records and cached stops live in the same tile-keyed LRU store so eviction can never leave
 * a "fresh but empty" area on the map.
 */
class BusStopStore(
    private val http: HTTP,
    private val budget: TfLRequestBudget = TfLRequestBudget.shared,
    private val clock: () -> Instant = Instant::now,
    private val sleeper: suspend (Long) -> Unit = { delay(it) },
) {
    /** Opposite and sibling stands near a stop, ordered so the opposite direction comes first. */
    data class StopAlternatives(
        /** Set only when there is a single unambiguous opposite stand (1-tap swap). */
        val opposite: BusStop?,
        /** All nearby alternative stands (opposite first, then same-name, then closest). */
        val all: List<BusStop>,
    ) {
        val isEmpty: Boolean get() = opposite == null && all.isEmpty()
    }

    private data class CachedTile(
        val stops: Map<String, BusStop>,
        val fetchedAt: Instant,
        var lastUsedAt: Instant,
    )

    private val lock = Any()
    private val tiles = linkedMapOf<BusStopVisibility.GridTile, CachedTile>()
    private val registered = linkedMapOf<String, BusStop>()

    private val _version = MutableStateFlow(0)
    /** Increments whenever cached or registered stops change so map layers refresh. */
    val version: StateFlow<Int> = _version.asStateFlow()

    /** Registers stops resolved outside viewport tiling (e.g. from a journey stop tap). */
    fun register(stops: List<BusStop>) {
        if (stops.isEmpty()) return
        synchronized(lock) {
            for (stop in stops) {
                registered[stop.id] = stop
            }
            while (registered.size > MAX_REGISTERED_STOPS) {
                val oldest = registered.keys.firstOrNull() ?: break
                registered.remove(oldest)
            }
        }
        _version.value += 1
    }

    fun register(stop: BusStop) = register(listOf(stop))

    /** Stops to draw on the uncovered map region right now, decluttered in screen dp. */
    fun visibleStops(
        region: BusStopVisibility.VisibleRegion,
        enabled: Boolean,
        fallbackNearby: List<NearbyLine> = emptyList(),
        fallbackStops: List<BusStop> = emptyList(),
        previouslyShownIDs: Set<String> = emptySet(),
    ): BusStopVisibility.Result {
        val pool = allKnownStops(fallbackNearby, fallbackStops, region.center)
        return BusStopVisibility.select(
            pool = pool,
            region = region,
            enabled = enabled,
            previouslyShownIDs = previouslyShownIDs,
        )
    }

    /**
     * Fetches uncovered London tiles intersecting [region], pacing against [budget] at dispatch
     * time while reserving keyless headroom for live bus tracking, retrying 429s after backoff,
     * and resuming stationary viewports automatically when quota frees up.
     */
    suspend fun loadIfNeeded(
        region: BusStopVisibility.VisibleRegion,
        enabled: Boolean,
        appKey: String?,
    ) {
        if (!enabled || region.metersPerDp > BusStopVisibility.MAX_AUTO_METERS_PER_DP) return
        val required = BusStopVisibility.tiles(region).filter { TfLBusStops.isInLondon(it.center) }
        if (required.isEmpty()) return

        var consecutiveFailures = 0
        var consecutiveRateLimits = 0
        var fetchedSincePublish = 0
        var publishedFirstTile = false
        val failedThisPass = mutableSetOf<BusStopVisibility.GridTile>()

        while (true) {
            coroutineContext.ensureActive()
            val now = clock()
            val nextTile = synchronized(lock) {
                required.firstOrNull { tile ->
                    tile !in failedThisPass && !isFreshLocked(tile, now)
                }
            } ?: break

            val dispatchTime = clock()
            if (!budget.takeWithReserve(appKey, LIVE_TRACKING_BUDGET_RESERVE, dispatchTime)) {
                if (fetchedSincePublish > 0) {
                    _version.value += 1
                    fetchedSincePublish = 0
                }
                val waitSeconds = budget.nextAvailableDelayWithReserve(appKey, LIVE_TRACKING_BUDGET_RESERVE, dispatchTime)
                if (waitSeconds <= 0.0) continue
                sleeper((waitSeconds * 1000.0).toLong().coerceAtLeast(50L))
                continue
            }

            try {
                val request = TfLBusStops.stopsRequest(
                    center = nextTile.center,
                    radius = BusStopVisibility.GridTile.FETCH_RADIUS_METERS,
                    appKey = appKey,
                )
                val stops = TfLBusStops.parseStops(http.data(request))
                val finishedAt = clock()
                synchronized(lock) {
                    tiles[nextTile] = CachedTile(
                        stops = stops.associateBy { it.id },
                        fetchedAt = finishedAt,
                        lastUsedAt = finishedAt,
                    )
                    evictIfNeededLocked()
                }
                consecutiveFailures = 0
                consecutiveRateLimits = 0
                fetchedSincePublish += 1
                if (!publishedFirstTile || fetchedSincePublish >= PUBLISH_BATCH_SIZE) {
                    publishedFirstTile = true
                    _version.value += 1
                    fetchedSincePublish = 0
                }
            } catch (e: CancellationException) {
                if (fetchedSincePublish > 0) _version.value += 1
                throw e
            } catch (e: ProviderError.Http) {
                if (fetchedSincePublish > 0) {
                    _version.value += 1
                    fetchedSincePublish = 0
                }
                if (e.code == 429) {
                    consecutiveRateLimits += 1
                    if (consecutiveRateLimits > MAX_RATE_LIMIT_RETRIES) break
                    // Cancellable backoff so a stationary viewport completes once TfL recovers.
                    sleeper(RATE_LIMIT_BACKOFF_MS)
                    continue
                }
                failedThisPass += nextTile
                consecutiveFailures += 1
                if (consecutiveFailures >= MAX_CONSECUTIVE_FAILURES) break
            } catch (_: Exception) {
                failedThisPass += nextTile
                consecutiveFailures += 1
                if (consecutiveFailures >= MAX_CONSECUTIVE_FAILURES) break
            }
        }

        if (fetchedSincePublish > 0) {
            _version.value += 1
        }
    }

    /**
     * Resolves a coordinate (such as a journey's bus boarding or alighting stop) to a full [BusStop],
     * checking cached stops first and falling back to a targeted TfL lookup when in London.
     */
    suspend fun resolveStop(
        coordinate: Coordinate,
        name: String? = null,
        line: String? = null,
        appKey: String? = null,
        fallbackNearby: List<NearbyLine> = emptyList(),
        fallbackStops: List<BusStop> = emptyList(),
    ): BusStop? {
        bestMatch(allKnownStops(fallbackNearby, fallbackStops, coordinate), coordinate, name, line)?.let { return it }

        if (!TfLBusStops.isInLondon(coordinate)) return null
        if (!budget.take(appKey, clock())) return null

        val fetched = try {
            val req = TfLBusStops.stopsRequest(coordinate, radius = 250, appKey = appKey)
            TfLBusStops.parseStops(http.data(req))
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return null
        }
        if (fetched.isEmpty()) return null
        register(fetched)
        return bestMatch(fetched, coordinate, name, line)
    }

    /**
     * Finds opposite and sibling stands within 150 m of [stop].
     * Returns [StopAlternatives.opposite] only when there is a single unambiguous opposite stand;
     * when multiple stands exist (e.g. an opposite stop plus a same-direction sibling at a hub),
     * [StopAlternatives.opposite] is null and [StopAlternatives.all] lists every stand with the
     * opposite stand first so none is hidden.
     */
    fun nearbyAlternatives(
        stop: BusStop,
        fallbackNearby: List<NearbyLine> = emptyList(),
        fallbackStops: List<BusStop> = emptyList(),
    ): StopAlternatives {
        val candidates = allKnownStops(fallbackNearby, fallbackStops, stop.coordinate)
            .filter { it.id != stop.id && it.coordinate.distance(stop.coordinate) <= ALTERNATIVE_RADIUS_METERS }

        if (candidates.isEmpty()) return StopAlternatives(opposite = null, all = emptyList())

        val sorted = candidates.sortedWith { a, b ->
            val aOpp = isOpposite(stop, a)
            val bOpp = isOpposite(stop, b)
            if (aOpp != bOpp) return@sortedWith if (aOpp) -1 else 1
            val aSame = a.name.equals(stop.name, ignoreCase = true)
            val bSame = b.name.equals(stop.name, ignoreCase = true)
            if (aSame != bSame) return@sortedWith if (aSame) -1 else 1
            val da = a.coordinate.distance(stop.coordinate)
            val db = b.coordinate.distance(stop.coordinate)
            if (kotlin.math.abs(da - db) > 3.0) return@sortedWith da.compareTo(db)
            a.id.compareTo(b.id)
        }.take(MAX_ALTERNATIVES)

        val directOpposite = if (sorted.size == 1 && isOpposite(stop, sorted[0])) sorted[0] else null
        return StopAlternatives(opposite = directOpposite, all = sorted)
    }

    /** Clears all cached tiles and registered stops (used in tests). */
    fun clear() {
        synchronized(lock) {
            tiles.clear()
            registered.clear()
        }
        _version.value += 1
    }

    private fun allKnownStops(fallbackNearby: List<NearbyLine>, fallbackStops: List<BusStop>, around: Coordinate): List<BusStop> {
        val merged = linkedMapOf<String, BusStop>()
        val now = clock()
        synchronized(lock) {
            for (tile in tiles.values) {
                for ((id, stop) in tile.stops) {
                    merged[id] = stop
                }
            }
            for ((id, stop) in registered) {
                merged.putIfAbsent(id, stop)
            }
            // Touch tiles containing stops near the active viewport so active tiles stay hot in LRU.
            for ((grid, cached) in tiles) {
                if (grid.center.distance(around) < 2500.0) {
                    cached.lastUsedAt = now
                }
            }
        }
        val fallbacks = if (fallbackStops.isNotEmpty()) fallbackStops else BusStop.fromNearby(fallbackNearby)
        if (fallbacks.isNotEmpty()) {
            val hasTfLNear = merged.values.any { it.isTfL && it.coordinate.distance(around) < 1200.0 }
            for (fb in fallbacks) {
                if (!TfLBusStops.isInLondon(fb.coordinate) || !hasTfLNear) {
                    // Canonical nearbyStopID keeps opposite sides of the road separate.
                    merged.putIfAbsent(fb.id, fb)
                }
            }
        }
        return merged.values.toList()
    }

    private fun bestMatch(
        pool: List<BusStop>,
        coordinate: Coordinate,
        name: String?,
        line: String?,
    ): BusStop? {
        val targetLine = TfLBuses.lineID(line)
        val normName = name?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        val nearby = pool.mapNotNull { stop ->
            val d = stop.coordinate.distance(coordinate)
            if (d <= RESOLVE_RADIUS_METERS) stop to d else null
        }
        if (nearby.isEmpty()) return null
        return nearby.minWithOrNull { (a, da), (b, db) ->
            val aLine = targetLine != null && a.lines.any { TfLBuses.lineID(it) == targetLine }
            val bLine = targetLine != null && b.lines.any { TfLBuses.lineID(it) == targetLine }
            if (aLine != bLine) return@minWithOrNull if (aLine) -1 else 1
            val aName = normName != null && (a.name.lowercase().contains(normName) || normName.contains(a.name.lowercase()))
            val bName = normName != null && (b.name.lowercase().contains(normName) || normName.contains(b.name.lowercase()))
            if (aName != bName) return@minWithOrNull if (aName) -1 else 1
            val cmp = da.compareTo(db)
            if (cmp != 0) cmp else a.id.compareTo(b.id)
        }?.first
    }

    private fun isFreshLocked(tile: BusStopVisibility.GridTile, now: Instant): Boolean {
        val cached = tiles[tile] ?: return false
        return (now since cached.fetchedAt) < TILE_FRESH_FOR_SECONDS
    }

    private fun evictIfNeededLocked() {
        while (tiles.size > MAX_CACHED_TILES) {
            val lruKey = tiles.entries.minByOrNull { it.value.lastUsedAt }?.key ?: break
            tiles.remove(lruKey)
        }
    }

    companion object {
        const val MAX_CACHED_TILES = 64
        const val MAX_REGISTERED_STOPS = 128
        const val TILE_FRESH_FOR_SECONDS = 30.0 * 60.0
        const val ALTERNATIVE_RADIUS_METERS = 150.0
        const val RESOLVE_RADIUS_METERS = 120.0
        const val MAX_ALTERNATIVES = 8
        /** Keyless slots held back from background tile loading so live bus tracking responds immediately. */
        const val LIVE_TRACKING_BUDGET_RESERVE = 12
        private const val PUBLISH_BATCH_SIZE = 4
        private const val MAX_CONSECUTIVE_FAILURES = 3
        private const val MAX_RATE_LIMIT_RETRIES = 3
        private const val RATE_LIMIT_BACKOFF_MS = 15_000L

        /** Shared opposite-direction predicate used by both sorting and UI "Opposite" badges. */
        fun isOpposite(stop: BusStop, other: BusStop): Boolean {
            val angle = BusStop.compassAngleDifference(stop.compass, other.compass)
            if (angle != null) return angle >= 120.0
            if (other.name.equals(stop.name, ignoreCase = true)) {
                val differentTowards = !stop.towards.isNullOrBlank() && !other.towards.isNullOrBlank() &&
                    !stop.towards.equals(other.towards, ignoreCase = true)
                val differentLetter = stop.letter != null && other.letter != null && stop.letter != other.letter
                return differentTowards || differentLetter || !stop.isTfL
            }
            return false
        }
    }
}
