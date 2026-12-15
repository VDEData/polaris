package polaris.engine

import java.time.Instant
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

/**
 * Shared rolling-minute request guard for keyless TfL calls (TfL allows 50 req/min without an
 * `app_key`). Keeps 14 req/min headroom for journey planner and status checks; bypassed whenever
 * an `appKey` is supplied.
 */
class TfLRequestBudget(
    private val limit: Int = KEYLESS_LIMIT_PER_MINUTE,
    private val clock: () -> Instant = Instant::now,
) {
    private val timestamps = ArrayDeque<Instant>()

    @Synchronized
    fun take(appKey: String?, now: Instant? = null): Boolean = takeWithReserve(appKey, reserve = 0, now = now)

    /**
     * Takes a request slot only when at least [reserve] keyless slots will remain afterward (used by
     * background viewport tile loading so live bus tracking always has headroom).
     */
    @Synchronized
    fun takeWithReserve(appKey: String?, reserve: Int, now: Instant? = null): Boolean {
        if (!appKey.isNullOrEmpty()) return true
        val t = now ?: clock()
        prune(t)
        val effectiveCap = max(1, limit - max(0, reserve))
        if (timestamps.size >= effectiveCap) return false
        timestamps.addLast(t)
        return true
    }

    @Synchronized
    fun remaining(appKey: String?, now: Instant? = null): Int {
        if (!appKey.isNullOrEmpty()) return Int.MAX_VALUE
        val t = now ?: clock()
        prune(t)
        return max(0, limit - timestamps.size)
    }

    /** Seconds until the next keyless request slot becomes free (`0.0` when available now). */
    @Synchronized
    fun nextAvailableDelay(appKey: String?, now: Instant? = null): Double =
        nextAvailableDelayWithReserve(appKey, reserve = 0, now = now)

    /** Seconds until a slot is free while keeping [reserve] keyless slots open for higher-priority calls. */
    @Synchronized
    fun nextAvailableDelayWithReserve(appKey: String?, reserve: Int, now: Instant? = null): Double {
        if (!appKey.isNullOrEmpty()) return 0.0
        val t = now ?: clock()
        prune(t)
        val effectiveCap = max(1, limit - max(0, reserve))
        if (timestamps.size < effectiveCap) return 0.0
        val releaseIndex = timestamps.size - effectiveCap
        val target = timestamps.elementAtOrNull(releaseIndex) ?: timestamps.firstOrNull() ?: return 0.0
        return max(0.05, WINDOW_SECONDS - (t since target))
    }

    @Synchronized
    fun reset() = timestamps.clear()

    private fun prune(now: Instant) {
        while (timestamps.isNotEmpty() && (now since timestamps.first()) >= WINDOW_SECONDS) {
            timestamps.removeFirst()
        }
    }

    companion object {
        const val KEYLESS_LIMIT_PER_MINUTE = 36
        const val WINDOW_SECONDS = 60.0
        val shared = TfLRequestBudget()
    }
}

/**
 * Citymapper-style zoom-adaptive visibility, tile grid decomposition, and screen-dp spatial
 * decluttering for bus stops on Android phones and foldables (ported from BusStopVisibility.swift).
 */
object BusStopVisibility {
    /**
     * Fixed ~1.1 km geographic tile at London's latitude. Each corner is ~778 m from the centre,
     * so one TfL `radius = 820 m` fetch guarantees 100% corner-to-corner coverage.
     */
    data class GridTile(val latIndex: Int, val lonIndex: Int) {
        val center: Coordinate
            get() = Coordinate(
                latitude = (latIndex + 0.5) * LAT_STEP,
                longitude = (lonIndex + 0.5) * LON_STEP,
            )

        companion object {
            const val LAT_STEP = 0.00995
            const val LON_STEP = 0.01588
            const val FETCH_RADIUS_METERS = 820
        }
    }

    data class VisibleRegion(
        val center: Coordinate,
        val latDelta: Double,
        val lonDelta: Double,
        /** Actual uncovered map width & height in screen dp (clear of side card or bottom sheet). */
        val widthDp: Double = 390.0,
        val heightDp: Double = 420.0,
    ) {
        val latMeters: Double get() = max(1.0, latDelta * 110_540.0)
        val lonMeters: Double get() = max(1.0, lonDelta * 111_320.0 * max(0.1, cos(Math.toRadians(center.latitude))))
        val spanMeters: Double get() = min(latMeters, lonMeters)

        /** Ground metres per screen dp on the uncovered map. */
        val metersPerDp: Double
            get() = max(latMeters / max(1.0, heightDp), lonMeters / max(1.0, widthDp))

        fun contains(point: Coordinate, padFraction: Double = 0.08): Boolean {
            val halfLat = latDelta * (0.5 + padFraction)
            val halfLon = lonDelta * (0.5 + padFraction)
            return abs(point.latitude - center.latitude) <= halfLat &&
                abs(point.longitude - center.longitude) <= halfLon
        }
    }

    data class Result(
        val stops: List<BusStop>,
        val showsLetters: Boolean,
        val isZoomedOut: Boolean,
    )

    const val MAX_AUTO_METERS_PER_DP = 5.5
    const val STREET_METERS_PER_DP = 1.6
    const val NORMAL_MIN_SPACING_DP = 30.0
    const val OPPOSITE_SIDE_MIN_SPACING_DP = 24.0

    /**
     * All grid tiles intersecting [region] (up to 64 tiles so large unfolded foldable viewports
     * never drop corners), sorted nearest the viewport centre first.
     */
    fun tiles(region: VisibleRegion): List<GridTile> {
        val minLat = region.center.latitude - region.latDelta / 2.0
        val maxLat = region.center.latitude + region.latDelta / 2.0
        val minLon = region.center.longitude - region.lonDelta / 2.0
        val maxLon = region.center.longitude + region.lonDelta / 2.0

        val latStart = floor(minLat / GridTile.LAT_STEP).toInt()
        val latEnd = floor(maxLat / GridTile.LAT_STEP).toInt()
        val lonStart = floor(minLon / GridTile.LON_STEP).toInt()
        val lonEnd = floor(maxLon / GridTile.LON_STEP).toInt()

        val count = (latEnd - latStart + 1) * (lonEnd - lonStart + 1)
        if (count <= 0 || count > 64) return emptyList()

        val all = ArrayList<GridTile>(count)
        for (la in latStart..latEnd) {
            for (lo in lonStart..lonEnd) {
                all += GridTile(la, lo)
            }
        }
        all.sortBy { it.center.distance(region.center) }
        return all
    }

    fun select(
        pool: List<BusStop>,
        region: VisibleRegion,
        enabled: Boolean,
        previouslyShownIDs: Set<String> = emptySet(),
    ): Result {
        val mpp = region.metersPerDp
        if (!enabled) {
            return Result(emptyList(), showsLetters = mpp <= STREET_METERS_PER_DP, isZoomedOut = false)
        }
        if (mpp > MAX_AUTO_METERS_PER_DP) {
            return Result(emptyList(), showsLetters = false, isZoomedOut = true)
        }

        val inView = pool.filter { region.contains(it.coordinate) }
        if (inView.isEmpty()) {
            return Result(emptyList(), showsLetters = mpp <= STREET_METERS_PER_DP, isZoomedOut = false)
        }

        val showsLetters = mpp <= STREET_METERS_PER_DP
        val normalSpacingMeters = NORMAL_MIN_SPACING_DP * mpp
        val oppositeSpacingMeters = if (showsLetters) OPPOSITE_SIDE_MIN_SPACING_DP * mpp else normalSpacingMeters
        val area = max(1.0, region.widthDp) * max(1.0, region.heightDp)
        val streetCap = kotlin.math.round(area / (56.0 * 56.0)).toInt().coerceIn(36, 120)
        val cap = when {
            showsLetters -> streetCap
            mpp <= 3.0 -> kotlin.math.round(streetCap * 0.75).toInt().coerceIn(28, 90)
            else -> kotlin.math.round(streetCap * 0.55).toInt().coerceIn(22, 66)
        }

        val ranked = inView.sortedWith { a, b ->
            if (!showsLetters && a.lines.size != b.lines.size) {
                return@sortedWith b.lines.size.compareTo(a.lines.size)
            }
            val aKept = a.id in previouslyShownIDs
            val bKept = b.id in previouslyShownIDs
            if (aKept != bKept) return@sortedWith if (aKept) -1 else 1
            if (a.lines.size != b.lines.size) return@sortedWith b.lines.size.compareTo(a.lines.size)
            val da = a.coordinate.distance(region.center)
            val db = b.coordinate.distance(region.center)
            if (abs(da - db) > 5.0) return@sortedWith da.compareTo(db)
            a.id.compareTo(b.id)
        }

        val kept = ArrayList<BusStop>(min(cap, ranked.size))
        for (stop in ranked) {
            if (kept.size >= cap) break
            val collides = kept.any { existing ->
                val d = existing.coordinate.distance(stop.coordinate)
                val isOppositePair = showsLetters && existing.name == stop.name && existing.id != stop.id
                val minSpacing = if (isOppositePair) oppositeSpacingMeters else normalSpacingMeters
                d < minSpacing
            }
            if (!collides) kept += stop
        }
        return Result(kept, showsLetters = showsLetters, isZoomedOut = false)
    }
}
