package polaris.android.map

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PointF
import android.graphics.RectF
import android.graphics.Typeface
import androidx.compose.ui.graphics.Color as ComposeColor
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.toArgb
import androidx.core.content.ContextCompat
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import org.maplibre.android.geometry.LatLng
import org.maplibre.android.maps.MapLibreMap
import org.maplibre.android.maps.Style
import org.maplibre.android.style.expressions.Expression
import org.maplibre.android.style.layers.LineLayer
import org.maplibre.android.style.layers.Property
import org.maplibre.android.style.layers.PropertyFactory
import org.maplibre.android.style.layers.SymbolLayer
import org.maplibre.android.style.sources.GeoJsonSource
import org.maplibre.geojson.Feature
import org.maplibre.geojson.Point
import polaris.android.R
import polaris.android.ui.PolarisColors
import polaris.engine.BusStop
import polaris.engine.BusStopVisibility
import polaris.engine.Coordinate
import polaris.engine.LiveBusStore
import polaris.engine.distance
import java.time.Instant
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Pure-Kotlin LRU tracker for MapLibre style images that never evicts keys currently referenced
 * by active map layers (tested on the JVM without Android dependencies).
 */
internal class ImageLruTracker(private val maxEntries: Int = 128) {
    private val entries = LinkedHashMap<String, Unit>(32, 0.75f, true)
    private val activeByGroup = mutableMapOf<String, Set<String>>()

    fun setActive(group: String, keys: Set<String>) {
        activeByGroup[group] = keys
    }

    fun contains(key: String): Boolean = entries.containsKey(key)

    /**
     * Marks [key] as used (or inserts it) and returns any unused oldest keys to remove from the
     * MapLibre style. Protected keys currently referenced by any active group are never evicted.
     */
    fun touchAndCollectEvictions(key: String): List<String> {
        entries[key] = Unit
        if (entries.size <= maxEntries) return emptyList()
        val protectedKeys = activeByGroup.values.flatten().toSet()
        val toEvict = mutableListOf<String>()
        val it = entries.keys.iterator()
        while (entries.size > maxEntries && it.hasNext()) {
            val candidate = it.next()
            if (candidate != key && candidate !in protectedKeys) {
                it.remove()
                toEvict += candidate
            }
        }
        return toEvict
    }

    val size: Int get() = entries.size
}

/**
 * MapLibre Native sources, layers, Canvas-rendered markers, and nearest-feature tap hit-testing
 * for bus stops, approach corridors, and smoothly moving live buses.
 *
 * Bus headings are rotated on the GPU via `iconRotate` using two shared chevron bitmaps, ETA
 * badges render as native MapLibre text labels (zero ETA bitmaps), and route pills cache only
 * per-line capsules in a protected LRU cache — keeping memory tiny and preventing stop pins from
 * ever being evicted.
 */
internal object PolarisBusLayers {
    const val CORRIDORS_SOURCE = "polaris-bus-corridors"
    const val STOPS_SOURCE = "polaris-bus-stops"
    const val BUSES_SOURCE = "polaris-live-buses"

    const val CORRIDOR_CASING_LAYER = "polaris-bus-corridor-casing"
    const val CORRIDOR_SOLID_LAYER = "polaris-bus-corridor-solid"
    const val CORRIDOR_DASHED_LAYER = "polaris-bus-corridor-dashed"
    const val STOPS_LAYER = "polaris-bus-stops-layer"
    const val BUSES_CHEVRONS_LAYER = "polaris-bus-chevrons-layer"
    const val BUSES_PILLS_LAYER = "polaris-live-buses-layer"
    const val BUSES_ETAS_LAYER = "polaris-bus-etas-layer"

    private const val CHEVRON_RED = "bchev:red"
    private const val CHEVRON_BLUE = "bchev:blue"

    private const val BUS_RED_DAY = 0xFFDC241F.toInt()
    private const val BUS_RED_NIGHT = 0xFFEF4444.toInt()
    /** How far a bus's colour fades to the map's paper once TfL has gone quiet. */
    private const val STALE_FADE = 0.45f
    private const val ETA_TEXT_DP = 10.5f
    /** How far below a bus's middle its minutes start, in lines of them, by [etaClearanceTier]. */
    private val ETA_OFFSETS = floatArrayOf(1.45f, 2.05f, 2.65f)
    /** The height of the minutes, in lines of them: over a bus they end where they'd have started under it. */
    private const val ETA_LINE = 1.2f
    private const val GROUP_STOPS = "stops"
    private const val GROUP_BUSES = "buses"
    private const val GROUP_SHARED = "shared"

    private val EMPTY_FC = """{"type":"FeatureCollection","features":[]}"""

    /** Tracks bitmap keys registered on a single MapLibre [Style] instance with protected LRU eviction. */
    class StyleImageCache(maxEntries: Int = 128) {
        private val tracker = ImageLruTracker(maxEntries)

        fun setActive(group: String, keys: Set<String>) = tracker.setActive(group, keys)

        fun ensure(style: Style, key: String, create: () -> Bitmap) {
            val existed = tracker.contains(key)
            val evicted = tracker.touchAndCollectEvictions(key)
            if (!existed) {
                style.addImage(key, create())
            }
            for (old in evicted) {
                runCatching { style.removeImage(old) }
            }
        }
    }

    /**
     * Installs bus layers with clean z-order:
     * - Approach corridors sit below `polaris-casing` so journey lines stay crisp on top.
     * - Bus stop pins sit below `polaris-stop` so journey boarding/alighting markers and the
     *   destination star are never covered by muted stops.
     * - Live moving buses (rotated chevron + route pill + native GPU ETA label) sit at the top, under
     *   the destination star only: where you're going is never covered.
     */
    fun install(context: Context, style: Style, cache: StyleImageCache, colors: PolarisColors) {
        val busRed = if (colors.isNight) BUS_RED_NIGHT else BUS_RED_DAY
        val casingColor = colors.casing.toArgb()

        cache.setActive(GROUP_SHARED, setOf(CHEVRON_RED, CHEVRON_BLUE))
        cache.ensure(style, CHEVRON_RED) { chevronBitmap(context, busRed) }
        cache.ensure(style, CHEVRON_BLUE) { chevronBitmap(context, colors.here.toArgb()) }

        style.addSource(GeoJsonSource(CORRIDORS_SOURCE))
        style.addSource(GeoJsonSource(STOPS_SOURCE))
        style.addSource(GeoJsonSource(BUSES_SOURCE))

        val solid = Expression.eq(Expression.get("dashed"), Expression.literal(false))
        val dashed = Expression.eq(Expression.get("dashed"), Expression.literal(true))

        val belowJourneyLines = if (style.getLayer("polaris-casing") != null) "polaris-casing" else null
        val belowJourneyStops = if (style.getLayer("polaris-stop") != null) "polaris-stop" else null
        val belowDestination = if (style.getLayer("polaris-destination") != null) "polaris-destination" else null

        fun addLayerOrdered(layer: org.maplibre.android.style.layers.Layer, belowId: String?) {
            if (belowId != null) style.addLayerBelow(layer, belowId) else style.addLayer(layer)
        }

        addLayerOrdered(
            LineLayer(CORRIDOR_CASING_LAYER, CORRIDORS_SOURCE).withFilter(solid).withProperties(
                PropertyFactory.lineColor(casingColor),
                PropertyFactory.lineOpacity(0.8f),
                PropertyFactory.lineWidth(
                    Expression.interpolate(Expression.linear(), Expression.zoom(), Expression.stop(11, 5f), Expression.stop(16, 9.5f)),
                ),
                PropertyFactory.lineCap(Property.LINE_CAP_ROUND),
                PropertyFactory.lineJoin(Property.LINE_JOIN_ROUND),
            ),
            belowJourneyLines,
        )
        addLayerOrdered(
            LineLayer(CORRIDOR_DASHED_LAYER, CORRIDORS_SOURCE).withFilter(dashed).withProperties(
                PropertyFactory.lineColor(busRed),
                PropertyFactory.lineOpacity(if (colors.isNight) 0.65f else 0.55f),
                PropertyFactory.lineWidth(
                    Expression.interpolate(Expression.linear(), Expression.zoom(), Expression.stop(11, 2.5f), Expression.stop(16, 4.5f)),
                ),
                PropertyFactory.lineDasharray(arrayOf(2.2f, 1.8f)),
                PropertyFactory.lineCap(Property.LINE_CAP_ROUND),
                PropertyFactory.lineJoin(Property.LINE_JOIN_ROUND),
            ),
            belowJourneyLines,
        )
        addLayerOrdered(
            LineLayer(CORRIDOR_SOLID_LAYER, CORRIDORS_SOURCE).withFilter(solid).withProperties(
                PropertyFactory.lineColor(busRed),
                PropertyFactory.lineOpacity(0.88f),
                PropertyFactory.lineWidth(
                    Expression.interpolate(Expression.linear(), Expression.zoom(), Expression.stop(11, 3.2f), Expression.stop(16, 6.0f)),
                ),
                PropertyFactory.lineCap(Property.LINE_CAP_ROUND),
                PropertyFactory.lineJoin(Property.LINE_JOIN_ROUND),
            ),
            belowJourneyLines,
        )

        addLayerOrdered(
            SymbolLayer(STOPS_LAYER, STOPS_SOURCE).withProperties(
                PropertyFactory.iconImage(Expression.get("icon")),
                PropertyFactory.iconAllowOverlap(true),
                PropertyFactory.iconIgnorePlacement(true),
                PropertyFactory.iconAnchor(Property.ICON_ANCHOR_CENTER),
                PropertyFactory.symbolSortKey(
                    Expression.switchCase(Expression.get("selected"), Expression.literal(100f), Expression.literal(1f)),
                ),
            ),
            belowJourneyStops,
        )

        addLayerOrdered(
            SymbolLayer(BUSES_CHEVRONS_LAYER, BUSES_SOURCE)
                .withFilter(Expression.eq(Expression.get("hasHeading"), Expression.literal(true)))
                .withProperties(
                    PropertyFactory.iconImage(Expression.get("chevron")),
                    PropertyFactory.iconRotate(Expression.get("heading")),
                    PropertyFactory.iconRotationAlignment(Property.ICON_ROTATION_ALIGNMENT_MAP),
                    PropertyFactory.iconAllowOverlap(true),
                    PropertyFactory.iconIgnorePlacement(true),
                    PropertyFactory.iconAnchor(Property.ICON_ANCHOR_CENTER),
                    PropertyFactory.iconOpacity(Expression.get("opacity")),
                    PropertyFactory.symbolSortKey(Expression.get("priority")),
                ),
            belowDestination,
        )
        addLayerOrdered(
            SymbolLayer(BUSES_PILLS_LAYER, BUSES_SOURCE).withProperties(
                PropertyFactory.iconImage(Expression.get("icon")),
                PropertyFactory.iconAllowOverlap(true),
                PropertyFactory.iconIgnorePlacement(true),
                PropertyFactory.iconAnchor(Property.ICON_ANCHOR_CENTER),
                PropertyFactory.symbolSortKey(Expression.get("priority")),
            ),
            belowDestination,
        )
        addLayerOrdered(
            SymbolLayer(BUSES_ETAS_LAYER, BUSES_SOURCE)
                .withFilter(Expression.neq(Expression.get("eta"), Expression.literal("")))
                .withProperties(
                    PropertyFactory.textField(Expression.get("eta")),
                    PropertyFactory.textFont(arrayOf("Noto Sans Bold")),
                    PropertyFactory.textSize(ETA_TEXT_DP),
                    PropertyFactory.textAnchor(Property.TEXT_ANCHOR_TOP),
                    PropertyFactory.textOffset(
                        Expression.match(
                            Expression.toNumber(Expression.get("etaTier")),
                            Expression.literal(arrayOf(0f, etaOffset(0))),
                            *ETA_TIERS.map { Expression.stop(it, Expression.literal(arrayOf(0f, etaOffset(it)))) }.toTypedArray(),
                        ),
                    ),
                    PropertyFactory.textColor(if (colors.isNight) Color.WHITE else PolarisColors.Navy.toArgb()),
                    PropertyFactory.textHaloColor(if (colors.isNight) PolarisColors.Navy.toArgb() else Color.WHITE),
                    PropertyFactory.textHaloWidth(2.2f),
                    PropertyFactory.textAllowOverlap(false),
                    PropertyFactory.textIgnorePlacement(false),
                    PropertyFactory.symbolSortKey(Expression.get("priority")),
                ),
            belowDestination,
        )
    }

    fun showCorridors(style: Style, overlays: List<LiveBusStore.RouteOverlay>) {
        val source = style.getSourceAs<GeoJsonSource>(CORRIDORS_SOURCE) ?: return
        if (overlays.isEmpty()) {
            source.setGeoJson(EMPTY_FC)
            return
        }
        val features = overlays.mapNotNull { overlay ->
            if (overlay.points.size < 2) return@mapNotNull null
            feature(
                geometry = buildJsonObject {
                    put("type", "LineString")
                    put("coordinates", JsonArray(overlay.points.map(::position)))
                },
                properties = buildJsonObject {
                    put("id", overlay.id)
                    put("dashed", overlay.isDashed)
                },
            )
        }
        source.setGeoJson(featureCollection(features))
    }

    fun showStops(
        context: Context,
        style: Style,
        cache: StyleImageCache,
        colors: PolarisColors,
        stops: List<BusStop>,
        selectedStop: BusStop?,
        showsLetters: Boolean,
        muted: Boolean,
    ) {
        val source = style.getSourceAs<GeoJsonSource>(STOPS_SOURCE) ?: return
        val combined = buildList {
            for (s in stops) {
                if (selectedStop == null || s.id != selectedStop.id) add(s to false)
            }
            if (selectedStop != null) add(selectedStop to true)
        }
        if (combined.isEmpty()) {
            cache.setActive(GROUP_STOPS, emptySet())
            source.setGeoJson(EMPTY_FC)
            return
        }

        val activeKeys = mutableSetOf<String>()
        val prepared = combined.map { (stop, isSelected) ->
            val shownLetter = if (showsLetters || isSelected) stop.letter?.take(3) else null
            val key = "bstop:${shownLetter.orEmpty()}:${if (isSelected) 1 else 0}:${if (muted && !isSelected) 1 else 0}:${if (colors.isNight) 1 else 0}"
            activeKeys += key
            Triple(stop, isSelected, key to shownLetter)
        }
        cache.setActive(GROUP_STOPS, activeKeys)

        val features = prepared.map { (stop, isSelected, keyAndLetter) ->
            val (key, shownLetter) = keyAndLetter
            cache.ensure(style, key) {
                stopPinBitmap(context, colors, shownLetter, selected = isSelected, muted = muted && !isSelected)
            }
            feature(
                geometry = buildJsonObject {
                    put("type", "Point")
                    put("coordinates", position(stop.coordinate))
                },
                properties = buildJsonObject {
                    put("id", stop.id)
                    put("icon", key)
                    put("selected", isSelected)
                },
            )
        }
        source.setGeoJson(featureCollection(features))
    }

    fun showBuses(
        context: Context,
        style: Style,
        cache: StyleImageCache,
        colors: PolarisColors,
        buses: List<LiveBusStore.DrawnBus>,
        positions: Map<String, Coordinate>,
        now: Instant,
        degreesPerDp: Double = 0.0,
        isRoute: Boolean = false,
        stop: Coordinate? = null,
    ) {
        val source = style.getSourceAs<GeoJsonSource>(BUSES_SOURCE) ?: return
        val shown = if (isRoute) clearOfNamed(buses, positions, degreesPerDp) else buses
        if (shown.isEmpty()) {
            cache.setActive(GROUP_BUSES, emptySet())
            source.setGeoJson(EMPTY_FC)
            return
        }
        val activeKeys = mutableSetOf<String>()
        val prepared = shown.map { bus ->
            val highlighted = bus.isSelected || bus.isYours
            val key = if (bus.isDot) "lbusdot:${if (bus.isStale) 1 else 0}:${if (colors.isNight) 1 else 0}"
            else "lbus:${bus.lineName}:${if (highlighted) 1 else 0}:${if (bus.isSelected) 1 else 0}:${if (bus.isStale) 1 else 0}:${if (colors.isNight) 1 else 0}"
            activeKeys += key
            Triple(bus, highlighted, key)
        }
        cache.setActive(GROUP_BUSES, activeKeys)

        val features = prepared.map { (bus, highlighted, key) ->
            val coord = positions[bus.id] ?: bus.coordinate
            val heading = headingShown(bus)
            val tier = etaTier(coord, heading, stop, degreesPerDp)
            val etaLabel = if (bus.isDot || !bus.saysDue || minutesCoverYours(bus, shown, positions, degreesPerDp, stop)) "" else formatEtaLabel(context, bus.etaSeconds(now))
            cache.ensure(style, key) {
                if (bus.isDot) liveBusDotBitmap(context, colors, bus.isStale)
                else liveBusPillBitmap(
                    context = context,
                    colors = colors,
                    lineName = bus.lineName,
                    highlighted = highlighted,
                    selected = bus.isSelected,
                    stale = bus.isStale,
                )
            }
            val priority = when {
                bus.isSelected -> 200f
                bus.isYours -> 150f
                else -> 50f
            }
            feature(
                geometry = buildJsonObject {
                    put("type", "Point")
                    put("coordinates", position(coord))
                },
                properties = buildJsonObject {
                    put("id", bus.id)
                    put("icon", key)
                    put("chevron", if (highlighted) CHEVRON_BLUE else CHEVRON_RED)
                    put("hasHeading", heading != null)
                    put("heading", heading ?: 0.0)
                    put("eta", etaLabel)
                    put("etaTier", tier)
                    put("priority", priority)
                    // The arrow of a bus shown where it was when TfL went quiet; its pill fades by its fill.
                    put("opacity", if (bus.isStale) 1f - STALE_FADE else 1f)
                },
            )
        }
        source.setGeoJson(featureCollection(features))
    }

    /** A route's buses as they're drawn at this scale ([LiveBusStore.marks]), without any that would cover yours. */
    internal fun clearOfNamed(buses: List<LiveBusStore.DrawnBus>, positions: Map<String, Coordinate>, degreesPerDp: Double): List<LiveBusStore.DrawnBus> {
        val marks = LiveBusStore.marks(
            buses, yours = buses.firstOrNull { it.isYours && !it.isDot }?.id, selected = buses.firstOrNull { it.isSelected }?.id,
            isWholeRoute = buses.any { it.isDot }, degreesPerDp = degreesPerDp,
        ) { positions[it.id] ?: it.coordinate }
        return buses.mapNotNull { bus ->
            val mark = marks[bus.id] ?: return@mapNotNull null
            bus.copy(isDot = mark == LiveBusStore.Mark.dot, saysDue = mark == LiveBusStore.Mark.due)
        }
    }

    private fun headingShown(bus: LiveBusStore.DrawnBus): Double? = bus.heading?.takeIf { !bus.waiting && !bus.isDot }

    /**
     * Whether the minutes under this bus would print over the pill of yours, or of the one you tapped:
     * every bus's minutes are drawn above every pill, and "476" with "3 min" on it says neither.
     */
    internal fun minutesCoverYours(
        bus: LiveBusStore.DrawnBus, buses: List<LiveBusStore.DrawnBus>, positions: Map<String, Coordinate>, degreesPerDp: Double, stop: Coordinate? = null,
    ): Boolean {
        if (bus.isYours || bus.isSelected || degreesPerDp <= 0) return false
        val at = positions[bus.id] ?: bus.coordinate
        val below = (etaOffset(etaTier(at, headingShown(bus), stop, degreesPerDp)) + ETA_LINE / 2) * ETA_TEXT_DP
        return buses.any { other ->
            if (!other.isYours && !other.isSelected) return@any false
            val pill = positions[other.id] ?: other.coordinate
            val across = (at.longitude - pill.longitude) * cos(Math.toRadians(pill.latitude)) / degreesPerDp
            val down = (pill.latitude - at.latitude) / degreesPerDp + below
            kotlin.math.abs(across) < 42 && kotlin.math.abs(down) < 18
        }
    }

    /** The map's scale in the middle of the view, north to south. */
    fun degreesPerDp(map: MapLibreMap, widthPx: Int, heightPx: Int, density: Float): Double {
        if (widthPx <= 0 || heightPx <= 0 || density <= 0f) return 0.0
        val centre = PointF(widthPx / 2f, heightPx / 2f)
        val north = map.projection.fromScreenLocation(centre).latitude
        val south = map.projection.fromScreenLocation(PointF(centre.x, centre.y + 100f * density)).latitude
        return ((north - south) / 100.0).coerceAtLeast(0.0)
    }

    /** Computes the exact uncovered [BusStopVisibility.VisibleRegion] in dp, clear of sheets and side cards. */
    fun computeVisibleRegion(
        map: MapLibreMap,
        widthPx: Int,
        heightPx: Int,
        paddingPx: IntArray,
        density: Float,
    ): BusStopVisibility.VisibleRegion? {
        if (widthPx <= 0 || heightPx <= 0 || density <= 0f) return null
        val left = paddingPx[0].toFloat().coerceIn(0f, widthPx.toFloat())
        val top = paddingPx[1].toFloat().coerceIn(0f, heightPx.toFloat())
        val right = (widthPx - paddingPx[2]).toFloat().coerceIn(left, widthPx.toFloat())
        val bottom = (heightPx - paddingPx[3]).toFloat().coerceIn(top, heightPx.toFloat())
        val visW = right - left
        val visH = bottom - top
        if (visW < 40f * density || visH < 40f * density) return null

        val proj = map.projection
        val tl = proj.fromScreenLocation(PointF(left, top))
        val tr = proj.fromScreenLocation(PointF(right, top))
        val bl = proj.fromScreenLocation(PointF(left, bottom))
        val br = proj.fromScreenLocation(PointF(right, bottom))
        val center = proj.fromScreenLocation(PointF((left + right) / 2f, (top + bottom) / 2f))

        val minLat = minOf(tl.latitude, tr.latitude, bl.latitude, br.latitude)
        val maxLat = maxOf(tl.latitude, tr.latitude, bl.latitude, br.latitude)
        val minLon = minOf(tl.longitude, tr.longitude, bl.longitude, br.longitude)
        val maxLon = maxOf(tl.longitude, tr.longitude, bl.longitude, br.longitude)

        return BusStopVisibility.VisibleRegion(
            center = Coordinate(center.latitude, center.longitude),
            latDelta = (maxLat - minLat).coerceAtLeast(1e-5),
            lonDelta = (maxLon - minLon).coerceAtLeast(1e-5),
            widthDp = (visW / density).toDouble(),
            heightDp = (visH / density).toDouble(),
        )
    }

    sealed interface MapTap {
        data class Bus(val vehicleID: String) : MapTap
        data class Stop(val stopID: String) : MapTap
        data class JourneyBusStop(val coordinate: Coordinate, val name: String, val busLine: String) : MapTap
    }

    /**
     * Priority nearest-feature hit-test around [latLng]:
     * 1. Live moving bus markers (nearest to tap).
     * 2. On JourneyPage (`allowJourneyStopTap`), journey bus stops beat muted background stops.
     * 3. Bus stop pins (nearest to tap, so 24 dp opposite-side stops resolve accurately).
     */
    fun hitTest(
        map: MapLibreMap,
        latLng: LatLng,
        density: Float,
        allowJourneyStopTap: Boolean,
    ): MapTap? {
        val pt = map.projection.toScreenLocation(latLng)
        val slop = 20f * density
        val box = RectF(pt.x - slop, pt.y - slop, pt.x + slop, pt.y + slop)

        nearestFeature(map, map.queryRenderedFeatures(box, BUSES_PILLS_LAYER), pt)
            ?.getStringProperty("id")
            ?.takeIf { it.isNotEmpty() }
            ?.let { return MapTap.Bus(it) }

        if (allowJourneyStopTap) {
            val journeyCandidates = map.queryRenderedFeatures(box, "polaris-stop", "polaris-origin", "polaris-destination")
                .filter { it.hasNonNullValueForProperty("busLine") }
            val hit = nearestFeature(map, journeyCandidates, pt)
            if (hit != null) {
                val busLine = hit.getStringProperty("busLine")
                val name = hit.getStringProperty("name") ?: ""
                val geom = hit.geometry() as? Point
                val coord = if (geom != null) Coordinate(geom.latitude(), geom.longitude()) else Coordinate(latLng.latitude, latLng.longitude)
                if (!busLine.isNullOrEmpty()) {
                    return MapTap.JourneyBusStop(coord, name, busLine)
                }
            }
        }

        nearestFeature(map, map.queryRenderedFeatures(box, STOPS_LAYER), pt)
            ?.getStringProperty("id")
            ?.takeIf { it.isNotEmpty() }
            ?.let { return MapTap.Stop(it) }

        return null
    }

    private fun nearestFeature(map: MapLibreMap, features: List<Feature>, tapPt: PointF): Feature? {
        if (features.isEmpty()) return null
        if (features.size == 1) return features[0]
        return features.minByOrNull { feature ->
            val p = feature.geometry() as? Point ?: return@minByOrNull Float.MAX_VALUE
            val screen = map.projection.toScreenLocation(LatLng(p.latitude(), p.longitude()))
            hypot((screen.x - tapPt.x).toDouble(), (screen.y - tapPt.y).toDouble()).toFloat()
        }
    }

    /**
     * Vertical clearance tier for the native GPU ETA label so it sits cleanly below the pill and
     * never overlaps a downward-pointing heading chevron (which extends 25.5 dp below center at 180°).
     */
    internal fun etaClearanceTier(heading: Double?): Int {
        heading ?: return 0
        val downDp = -cos(Math.toRadians(((heading % 360.0) + 360.0) % 360.0)) * 25.5
        return when {
            downDp >= 21.0 -> 2
            downDp >= 12.0 -> 1
            else -> 0
        }
    }

    /**
     * Where a bus's minutes go: under it, clear of its arrow, or from [ETA_ABOVE] over it, where its
     * stop (and you, waiting there) would be on top of them.
     */
    internal fun etaTier(at: Coordinate, heading: Double?, stop: Coordinate?, degreesPerDp: Double): Int =
        if (stop != null && LiveBusStore.isMinutesPlace(at, stop, degreesPerDp)) ETA_ABOVE + etaClearanceTier(heading?.plus(180.0))
        else etaClearanceTier(heading)

    /** Where a bus's minutes start from its middle, down, in lines of them. */
    internal fun etaOffset(tier: Int): Float = if (tier < ETA_ABOVE) ETA_OFFSETS[tier] else -(ETA_OFFSETS[tier - ETA_ABOVE] + ETA_LINE)

    internal const val ETA_ABOVE = 3
    internal val ETA_TIERS = 0..5

    /** Linearly interpolates bus positions between ticks (teleporting across large jumps > 400 m). */
    fun interpolatePositions(
        previous: Map<String, Coordinate>,
        targets: List<LiveBusStore.DrawnBus>,
        fraction: Double,
    ): Map<String, Coordinate> {
        val f = fraction.coerceIn(0.0, 1.0)
        return buildMap(targets.size) {
            for (bus in targets) {
                val from = previous[bus.id]
                val to = bus.coordinate
                val interp = if (from != null && f < 1.0 && from.distance(to) in 0.5..400.0) {
                    Coordinate(
                        latitude = from.latitude + (to.latitude - from.latitude) * f,
                        longitude = from.longitude + (to.longitude - from.longitude) * f,
                    )
                } else {
                    to
                }
                put(bus.id, interp)
            }
        }
    }

    /** Whole minutes left, as the page and its list count them. */
    private fun formatEtaLabel(context: Context, seconds: Double?): String {
        seconds ?: return ""
        val mins = Math.floorDiv(seconds.toLong(), 60L).toInt()
        return when {
            mins <= 0 -> context.getString(R.string.bus_stop_due)
            mins <= 59 -> context.getString(R.string.bus_stop_minutes, mins.toString())
            else -> ""
        }
    }

    /** Shared north-pointing chevron offset cleanly outside the pill; GPU-rotated by `iconRotate`. */
    private fun chevronBitmap(context: Context, fillColor: Int): Bitmap {
        val d = context.resources.displayMetrics.density
        val size = (58f * d).roundToInt()
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val cx = size / 2f
        val tipY = 3.5f * d
        val baseY = 12.5f * d
        val halfW = 5.5f * d

        val chevron = Path().apply {
            moveTo(cx, tipY)
            lineTo(cx + halfW, baseY)
            lineTo(cx - halfW, baseY)
            close()
        }
        canvas.drawPath(
            chevron,
            Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.WHITE
                style = Paint.Style.STROKE
                strokeWidth = 2.6f * d
                strokeJoin = Paint.Join.ROUND
            },
        )
        canvas.drawPath(
            chevron,
            Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = fillColor
                style = Paint.Style.FILL
            },
        )
        return bitmap
    }

    private fun stopPinBitmap(
        context: Context,
        colors: PolarisColors,
        letter: String?,
        selected: Boolean,
        muted: Boolean,
    ): Bitmap {
        val d = context.resources.displayMetrics.density
        val diameterDp = when {
            selected -> 32f
            letter != null -> 25f
            muted -> 19f
            else -> 22f
        }
        val haloExtraDp = if (selected) 8f else 4f
        val sizePx = ((diameterDp + haloExtraDp) * d).roundToInt().coerceAtLeast(24)
        val bitmap = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val cx = sizePx / 2f
        val cy = sizePx / 2f
        val r = (diameterDp / 2f) * d
        val alpha = if (muted) 168 else 255

        if (selected) {
            val haloPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = colors.here.copy(alpha = 0.28f).toArgb()
                style = Paint.Style.FILL
            }
            canvas.drawCircle(cx, cy, r + 3.5f * d, haloPaint)
        }

        val shadowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(if (muted) 36 else 72, 0, 0, 0)
            style = Paint.Style.FILL
        }
        canvas.drawCircle(cx, cy + 1.2f * d, r, shadowPaint)

        val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = if (colors.isNight) BUS_RED_NIGHT else BUS_RED_DAY
            this.alpha = alpha
            style = Paint.Style.FILL
        }
        canvas.drawCircle(cx, cy, r, fillPaint)

        val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            this.alpha = alpha
            style = Paint.Style.STROKE
            strokeWidth = (if (selected) 2.6f else 1.8f) * d
        }
        canvas.drawCircle(cx, cy, r - borderPaint.strokeWidth / 2f, borderPaint)

        if (!letter.isNullOrEmpty()) {
            val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.WHITE
                this.alpha = alpha
                textAlign = Paint.Align.CENTER
                typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
                textSize = (when {
                    selected && letter.length == 1 -> 14f
                    selected -> 11.5f
                    letter.length == 1 -> 12f
                    letter.length == 2 -> 10f
                    else -> 8.5f
                }) * d
            }
            val fm = textPaint.fontMetrics
            val baseline = cy - (fm.ascent + fm.descent) / 2f
            canvas.drawText(letter, cx, baseline, textPaint)
        } else {
            val icon = ContextCompat.getDrawable(context, R.drawable.sym_directions_bus)?.mutate()
            if (icon != null) {
                val iconSize = (r * 1.15f).roundToInt()
                val half = iconSize / 2
                icon.setTint(Color.WHITE)
                icon.alpha = alpha
                icon.setBounds((cx - half).roundToInt(), (cy - half).roundToInt(), (cx + half).roundToInt(), (cy + half).roundToInt())
                icon.draw(canvas)
            }
        }
        return bitmap
    }

    /**
     * Compact route pill `[🚌 380]` cached per line only (no heading or ETA baked in). A stale one
     * is paler but still solid, so the road under it never runs through its number.
     */
    private fun liveBusDotBitmap(context: Context, colors: PolarisColors, stale: Boolean): Bitmap {
        val d = context.resources.displayMetrics.density
        val size = (18f * d).roundToInt()
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val centre = size / 2f
        val red = if (colors.isNight) BUS_RED_NIGHT else BUS_RED_DAY
        fun disc(radius: Float, fill: Int, down: Float = 0f) =
            canvas.drawCircle(centre, centre + down, radius, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = fill; style = Paint.Style.FILL })
        disc(7f * d, Color.argb(72, 0, 0, 0), down = d)
        disc(7f * d, Color.WHITE)
        disc(5.5f * d, if (stale) lerp(ComposeColor(red), colors.paper, STALE_FADE).toArgb() else red)
        return bitmap
    }

    private fun liveBusPillBitmap(
        context: Context,
        colors: PolarisColors,
        lineName: String,
        highlighted: Boolean,
        selected: Boolean,
        stale: Boolean,
    ): Bitmap {
        val d = context.resources.displayMetrics.density
        val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            textSize = 12.5f * d
            textAlign = Paint.Align.LEFT
        }
        val label = lineName.take(6)
        val labelW = textPaint.measureText(label)
        val iconSizePx = 13f * d
        val pillH = 24f * d
        val pillW = max(44f * d, 8f * d + iconSizePx + 3.5f * d + labelW + 8f * d)

        val pad = 6f * d
        val totalW = (pillW + pad * 2).roundToInt()
        val totalH = (pillH + pad * 2).roundToInt()
        val bitmap = Bitmap.createBitmap(totalW, totalH, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val cx = totalW / 2f
        val cy = totalH / 2f

        val pillFill = when {
            highlighted -> colors.here.toArgb()
            colors.isNight -> BUS_RED_NIGHT
            else -> BUS_RED_DAY
        }.let { if (stale) lerp(ComposeColor(it), colors.paper, STALE_FADE).toArgb() else it }

        val rect = RectF(cx - pillW / 2f, cy - pillH / 2f, cx + pillW / 2f, cy + pillH / 2f)
        val corner = pillH / 2f

        if (selected) {
            val haloRect = RectF(rect.left - 3f * d, rect.top - 3f * d, rect.right + 3f * d, rect.bottom + 3f * d)
            canvas.drawRoundRect(
                haloRect,
                corner + 3f * d,
                corner + 3f * d,
                Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    color = colors.here.copy(alpha = 0.32f).toArgb()
                    style = Paint.Style.FILL
                },
            )
        }

        val shadowRect = RectF(rect.left, rect.top + 1.5f * d, rect.right, rect.bottom + 1.5f * d)
        canvas.drawRoundRect(
            shadowRect,
            corner,
            corner,
            Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.argb(84, 0, 0, 0)
                style = Paint.Style.FILL
            },
        )

        canvas.drawRoundRect(rect, corner, corner, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = pillFill; style = Paint.Style.FILL })
        canvas.drawRoundRect(
            rect,
            corner,
            corner,
            Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.WHITE
                style = Paint.Style.STROKE
                strokeWidth = 2f * d
            },
        )

        val contentW = iconSizePx + 3.5f * d + labelW
        val startX = cx - contentW / 2f
        val icon = ContextCompat.getDrawable(context, R.drawable.sym_directions_bus)?.mutate()
        if (icon != null) {
            icon.setTint(Color.WHITE)
            icon.setBounds(
                startX.roundToInt(),
                (cy - iconSizePx / 2f).roundToInt(),
                (startX + iconSizePx).roundToInt(),
                (cy + iconSizePx / 2f).roundToInt(),
            )
            icon.draw(canvas)
        }
        val fm = textPaint.fontMetrics
        val baseline = cy - (fm.ascent + fm.descent) / 2f
        canvas.drawText(label, startX + iconSizePx + 3.5f * d, baseline, textPaint)

        return bitmap
    }

    private fun position(c: Coordinate) = JsonArray(listOf(JsonPrimitive(c.longitude), JsonPrimitive(c.latitude)))

    private fun feature(geometry: JsonObject, properties: JsonObject) = buildJsonObject {
        put("type", "Feature")
        put("geometry", geometry)
        put("properties", properties)
    }

    private fun featureCollection(features: List<JsonObject>): String = buildJsonObject {
        put("type", "FeatureCollection")
        putJsonArray("features") { features.forEach { add(it) } }
    }.toString()
}
