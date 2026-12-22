package polaris.engine

import kotlinx.serialization.Serializable
import java.time.Instant
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * Where London's buses are (ported from Polaris/Providers/TfLBuses.swift).
 * TfL publishes predicted arrivals at stops ahead (Countdown), not raw GPS, so each bus is placed
 * between the stop it last passed and the one it is due at next, with distance-scaled hop times,
 * terminus layover detection, slow-traffic anti-freeze, and forward-only road polyline smoothing.
 */
object TfLBuses {
    data class Route(
        val lineID: String,
        val direction: String,
        val stops: List<Stop>,
        val path: List<Coordinate>,
        /** Each stop's distance in metres along [path], rising, or null if path and stops disagree. */
        val stopAlong: List<Double>?,
    ) {
        data class Stop(
            val id: String,
            val name: String,
            val letter: String?,
            val coordinate: Coordinate,
        )

        /** Each stop's place in order, a stop called at twice by its first. */
        private val places: Map<String, Int> by lazy {
            buildMap { stops.forEachIndexed { index, stop -> putIfAbsent(stop.id, index) } }
        }

        fun indexOf(stopID: String): Int? = places[stopID]

        /** TfL's [times] that are for this route: the same line, going this way, at one of its stops. */
        fun own(times: List<Prediction>): List<Prediction> {
            val id = lineID(lineID) ?: lineID.lowercase()
            return times.filter { it.direction == direction && (it.lineID.isEmpty() || it.lineID == id) && it.stopID in places }
        }

        fun nearestStop(point: Coordinate, within: Double = 120.0, after: Int = -1): Pair<Int, Double>? =
            stops.indices
                .filter { it > after }
                .map { it to stops[it].coordinate.distance(point) }
                .filter { it.second <= within }
                .minByOrNull { it.second }

        fun distanceAlong(from: Int, to: Int, fraction: Double): Double? {
            val f = fraction.coerceIn(0.0, 1.0)
            val along = stopAlong ?: return null
            if (from !in along.indices || to !in along.indices || along[to] <= along[from]) return null
            return along[from] + (along[to] - along[from]) * f
        }

        fun point(from: Int, to: Int, fraction: Double): Pair<Coordinate, Double?> {
            val f = fraction.coerceIn(0.0, 1.0)
            distanceAlong(from, to, f)?.let { dist -> return BusGeometry.point(dist, path) }
            val a = stops[from].coordinate
            val b = stops[to].coordinate
            val c = Coordinate(a.latitude + (b.latitude - a.latitude) * f, a.longitude + (b.longitude - a.longitude) * f)
            return c to BusGeometry.bearing(a, b)
        }

        /** The stretch of road leading into [stopIndex] (up to [stopsBack] stops behind it). */
        fun approachPath(stopIndex: Int, stopsBack: Int = 8): List<Coordinate> {
            if (stopIndex !in stops.indices || stopIndex <= 0) return emptyList()
            return road(max(0, stopIndex - stopsBack), stopIndex)
        }

        /** The road from the stop you get on at to the one you get off at (the end of the route when that isn't known). */
        fun legPath(stopIndex: Int, endIndex: Int?): List<Coordinate> {
            val last = min(endIndex ?: stops.lastIndex, stops.lastIndex)
            if (stopIndex !in stops.indices || last <= stopIndex) return emptyList()
            return road(stopIndex, last)
        }

        /** Where to look for your bus and where it takes you: the road into [stopIndex] and on to [endIndex], in one piece. */
        fun ridePath(stopIndex: Int, endIndex: Int?, stopsBack: Int): List<Coordinate> {
            val last = min(endIndex ?: stopIndex, stops.lastIndex)
            val first = max(0, stopIndex - stopsBack)
            return if (stopIndex !in stops.indices || last <= first) emptyList() else road(first, last)
        }

        private fun road(from: Int, to: Int): List<Coordinate> {
            val along = stopAlong
            if (along != null && from in along.indices && to in along.indices && along[to] > along[from]) {
                return BusGeometry.slice(path, along[from], along[to])
            }
            return stops.subList(from, to + 1).map { it.coordinate }
        }
    }

    data class Prediction(
        val vehicleID: String,
        val stopID: String,
        val direction: String,
        val destination: String,
        val expected: Instant,
        val lineID: String = "",
    )

    data class Bus(
        val id: String,
        val coordinate: Coordinate,
        val heading: Double?,
        val destination: String,
        val nextStop: Int,
        val due: Map<String, Instant>,
        val waiting: Boolean = false,
        val alongPath: Double? = null,
    )

    /** Normalised TfL bus line id ("N25" -> "n25", "SL11" -> "sl11"), or null for non-bus names. */
    fun lineID(line: String?): String? {
        val raw = line ?: return null
        val id = Journey.normalise(raw)
        return if (id.isEmpty() || id.length > 5) null else id
    }

    fun routeRequest(lineID: String, direction: String, appKey: String?): HttpRequest =
        request("Line/$lineID/Route/Sequence/$direction", appKey)

    fun arrivalsRequest(lineID: String, appKey: String?): HttpRequest = arrivalsRequest(listOf(lineID), appKey)

    /** Every bus on several lines in one request, so following five costs TfL no more than one. */
    fun arrivalsRequest(lineIDs: List<String>, appKey: String?): HttpRequest =
        request("Line/${lineIDs.map { it.trim().lowercase() }.filter { it.isNotEmpty() }.distinct().joinToString(",")}/Arrivals", appKey)

    private fun request(path: String, appKey: String?): HttpRequest {
        val items = if (!appKey.isNullOrEmpty()) listOf("app_key" to appKey) else emptyList()
        return HttpRequest(HTTP.url("https://api.tfl.gov.uk/$path", items))
    }

    fun parseRoutes(data: ByteArray): List<Route> {
        val response = HTTP.decode<RouteDTO>(data)
        val lines: List<List<Coordinate>> = response.lineStrings.mapNotNull { str ->
            val nested = runCatching { HTTP.json.decodeFromString<List<List<List<Double>>>>(str) }.getOrNull() ?: return@mapNotNull null
            val pts = nested.flatten().mapNotNull { if (it.size >= 2) Coordinate(it[1], it[0]) else null }
            pts.takeIf { it.size > 1 }
        }
        return response.stopPointSequences.mapNotNull { seq ->
            val stops = seq.stopPoint.mapNotNull { s ->
                val lat = s.lat ?: return@mapNotNull null
                val lon = s.lon ?: return@mapNotNull null
                val letter = s.stopLetter?.trim()?.takeIf { it.isNotEmpty() && !it.startsWith("->") }
                Route.Stop(id = s.id, name = StopName.tidy(s.name), letter = letter, coordinate = Coordinate(lat, lon))
            }
            if (stops.size <= 1) return@mapNotNull null
            val fitted = lines.map { line -> line to BusGeometry.snap(stops.map { it.coordinate }, line) }
                .minByOrNull { it.second.second }
            val along = fitted?.takeIf { it.second.second < 40.0 }?.second?.first
            Route(
                lineID = response.lineId,
                direction = seq.direction ?: response.direction ?: "",
                stops = stops,
                path = fitted?.first ?: stops.map { it.coordinate },
                stopAlong = along,
            )
        }
    }

    fun parseArrivals(data: ByteArray): List<Prediction> =
        HTTP.decode<List<ArrivalDTO>>(data).mapNotNull { a ->
            val vehicle = a.vehicleId?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
            val stop = a.naptanId ?: return@mapNotNull null
            val expected = Time.iso(a.expectedArrival) ?: return@mapNotNull null
            Prediction(
                vehicleID = vehicle,
                stopID = stop,
                direction = a.direction ?: "",
                destination = (a.destinationName ?: "").trim(),
                expected = expected,
                lineID = lineID(a.lineId) ?: "",
            )
        }

    /** How long a time that has passed is kept: long enough for the slowest hop between two stops. */
    const val PASSED_KEPT_SECONDS = 300.0

    /**
     * The times in [before] that are behind the bus by [at], when TfL's new answer [fresh] came.
     * TfL drops a stop the moment a bus leaves it; kept, the bus moves on from the stop it just
     * left instead of being guessed at again from the one ahead, which shows as a stall then a lurch.
     * A stop the answer skips while listing later ones for the same bus was left early: it counts
     * as left when the answer came.
     */
    fun passed(before: List<Prediction>, fresh: List<Prediction>, at: Instant): List<Prediction> {
        val listed = fresh.mapTo(HashSet()) { it.vehicleID to it.stopID }
        val nextCall = fresh.groupBy { it.vehicleID }.mapValues { (_, calls) -> calls.minOf { it.expected } }
        return before.mapNotNull { call ->
            when {
                (call.vehicleID to call.stopID) in listed -> null
                call.expected <= at -> call.takeIf { (at since it.expected) <= PASSED_KEPT_SECONDS }
                nextCall[call.vehicleID]?.let { call.expected < it } == true -> call.copy(expected = at)
                else -> null
            }
        }
    }

    fun buses(route: Route, predictions: List<Prediction>, at: Instant, observedAt: Instant? = null): List<Bus> {
        val byVehicle = route.own(predictions).groupBy { it.vehicleID }

        return byVehicle.mapNotNull { (vehicle, preds) ->
            val calls = preds.mapNotNull { p -> route.indexOf(p.stopID)?.let { it to p.expected } }.sortedBy { it.first }
            val nextCall = calls.indexOfFirst { it.second > at }.takeIf { it >= 0 } ?: return@mapNotNull null
            val next = calls[nextCall]
            val from: Int
            val fraction: Double
            if (nextCall > 0 && calls[nextCall - 1].first < next.first) {
                val last = calls[nextCall - 1]
                from = last.first
                val span = next.second since last.second
                fraction = if (span > 0) (at since last.second) / span else 1.0
            } else {
                if (next.first == 0) {
                    return@mapNotNull makeBus(
                        vehicle, route.stops[0].coordinate, null, 0,
                        route.stopAlong?.firstOrNull(), calls, route, preds, waiting = true,
                    )
                }
                from = next.first - 1
                val following = calls.getOrNull(nextCall + 1)
                val rawHop = following?.let { (it.second since next.second) / max(1, it.first - next.first).toDouble() } ?: 75.0
                val along = route.stopAlong
                val hop = if (following != null && along != null &&
                    from in along.indices && next.first in along.indices && following.first in along.indices
                ) {
                    val prevLen = along[next.first] - along[from]
                    val nextPerStop = (along[following.first] - along[next.first]) / max(1, following.first - next.first).toDouble()
                    if (prevLen > 20.0 && nextPerStop > 20.0) {
                        rawHop * (prevLen / nextPerStop).coerceIn(0.5, 2.5)
                    } else rawHop
                } else rawHop

                val span = hop.coerceIn(30.0, 240.0)
                val remaining = next.second since at
                if (next.first == 1 && remaining > max(span * 2.0, 240.0)) {
                    return@mapNotNull makeBus(
                        vehicle, route.stops[0].coordinate, null, 1,
                        route.stopAlong?.firstOrNull(), calls, route, preds, waiting = true,
                    )
                }
                val effectiveSpan = if (observedAt != null) {
                    val observedRemaining = next.second since observedAt
                    if (observedRemaining > span) min(observedRemaining + 15.0, 360.0) else span
                } else span
                fraction = 1.0 - min(1.0, remaining / effectiveSpan)
            }
            val (coord, heading) = route.point(from, next.first, fraction)
            val alongPos = route.distanceAlong(from, next.first, fraction)
            makeBus(vehicle, coord, heading, next.first, alongPos, calls, route, preds, waiting = false)
        }.sortedByDescending { it.nextStop }
    }

    private fun makeBus(
        vehicle: String,
        coordinate: Coordinate,
        heading: Double?,
        next: Int,
        alongPath: Double?,
        calls: List<Pair<Int, Instant>>,
        route: Route,
        predictions: List<Prediction>,
        waiting: Boolean,
    ): Bus {
        val due = mutableMapOf<String, Instant>()
        for ((stopIdx, at) in calls) {
            if (stopIdx >= next) due.putIfAbsent(route.stops[stopIdx].id, at)
        }
        return Bus(
            id = vehicle,
            coordinate = coordinate,
            heading = heading,
            destination = predictions.firstOrNull()?.destination ?: "",
            nextStop = next,
            due = due,
            waiting = waiting,
            alongPath = alongPath,
        )
    }

    @Serializable
    private data class RouteDTO(
        val lineId: String = "",
        val direction: String? = null,
        val lineStrings: List<String> = emptyList(),
        val stopPointSequences: List<SequenceDTO> = emptyList(),
    )

    @Serializable
    private data class SequenceDTO(
        val direction: String? = null,
        val stopPoint: List<StopDTO> = emptyList(),
    )

    @Serializable
    private data class StopDTO(
        val id: String = "",
        val name: String = "",
        val stopLetter: String? = null,
        val lat: Double? = null,
        val lon: Double? = null,
    )

    @Serializable
    private data class ArrivalDTO(
        val vehicleId: String? = null,
        val naptanId: String? = null,
        val lineId: String? = null,
        val direction: String? = null,
        val destinationName: String? = null,
        val expectedArrival: String? = null,
    )
}

/**
 * Forward-only polyline distance smoother preventing backward snaps on Countdown ETA slips
 * while gliding forward smoothly during catch-up.
 */
class BusMotionTracker {
    private data class Tracked(val routeKey: String, val distanceAlong: Double, val updatedAt: Instant)

    private val tracked = mutableMapOf<String, Tracked>()

    fun reset() = tracked.clear()

    fun prune(keeping: Set<String>) {
        tracked.keys.retainAll(keeping)
    }

    fun smooth(bus: TfLBuses.Bus, route: TfLBuses.Route, routeKey: String, at: Instant): TfLBuses.Bus {
        val target = bus.alongPath
        if (bus.waiting || target == null) {
            if (target != null) tracked[bus.id] = Tracked(routeKey, target, at)
            return bus
        }
        val previous = tracked[bus.id]
        if (previous == null || previous.routeKey != routeKey) {
            tracked[bus.id] = Tracked(routeKey, target, at)
            return bus
        }
        val dt = (at since previous.updatedAt).coerceIn(0.0, 5.0)
        val delta = target - previous.distanceAlong
        val rendered = when {
            abs(delta) > 800.0 -> target
            delta < 0.0 -> if (delta > -300.0) previous.distanceAlong else target
            dt <= 0.0 -> previous.distanceAlong
            else -> {
                val maxStep = max(25.0 * dt, delta * min(1.0, dt / 1.8))
                previous.distanceAlong + min(delta, maxStep)
            }
        }
        tracked[bus.id] = Tracked(routeKey, rendered, at)
        val (coord, heading) = BusGeometry.point(rendered, route.path)
        return bus.copy(coordinate = coord, heading = heading, alongPath = rendered)
    }
}

/** Flat-earth polyline geometry matching iOS's `Geometry` in `TfLBuses.swift`. */
object BusGeometry {
    fun snap(points: List<Coordinate>, path: List<Coordinate>): Pair<List<Double>, Double> {
        val origin = path.firstOrNull() ?: return emptyList<Double>() to Double.POSITIVE_INFINITY
        if (path.size <= 1) return emptyList<Double>() to Double.POSITIVE_INFINITY
        val xy = path.map { metres(it, origin) }
        val cumulative = DoubleArray(xy.size)
        for (i in 1 until xy.size) {
            cumulative[i] = cumulative[i - 1] + hypot(xy[i].first - xy[i - 1].first, xy[i].second - xy[i - 1].second)
        }
        val along = ArrayList<Double>(points.size)
        var worst = 0.0
        var segment = 1
        for (point in points) {
            val (px, py) = metres(point, origin)
            var bestDist = Double.POSITIVE_INFINITY
            var bestAlong = 0.0
            var bestSeg = segment
            for (i in segment until xy.size) {
                val (ax, ay) = xy[i - 1]
                val (bx, by) = xy[i]
                val dx = bx - ax
                val dy = by - ay
                val len2 = dx * dx + dy * dy
                val t = if (len2 > 0) (((px - ax) * dx + (py - ay) * dy) / len2).coerceIn(0.0, 1.0) else 0.0
                val dist = hypot(ax + t * dx - px, ay + t * dy - py)
                if (dist < bestDist - 0.5) {
                    bestDist = dist
                    bestAlong = cumulative[i - 1] + t * sqrt(len2)
                    bestSeg = i
                }
                if (bestDist < 30.0 && cumulative[i - 1] - bestAlong > 1500.0) break
            }
            along += bestAlong
            worst = max(worst, bestDist)
            segment = bestSeg
        }
        return along to worst
    }

    fun point(distance: Double, path: List<Coordinate>): Pair<Coordinate, Double?> {
        val origin = path.firstOrNull() ?: return Coordinate(0.0, 0.0) to null
        var previous = origin
        var travelled = 0.0
        for (i in 1 until path.size) {
            val next = path[i]
            val a = metres(previous, origin)
            val b = metres(next, origin)
            val length = hypot(b.first - a.first, b.second - a.second)
            if (travelled + length >= distance && length > 0) {
                val f = ((distance - travelled) / length).coerceIn(0.0, 1.0)
                return Coordinate(
                    previous.latitude + (next.latitude - previous.latitude) * f,
                    previous.longitude + (next.longitude - previous.longitude) * f,
                ) to bearing(previous, next)
            }
            travelled += length
            previous = next
        }
        val heading = if (path.size >= 2) bearing(path[path.size - 2], path.last()) else null
        return previous to heading
    }

    fun slice(path: List<Coordinate>, from: Double, to: Double): List<Coordinate> {
        val origin = path.firstOrNull() ?: return emptyList()
        if (path.size <= 1 || to <= from) return emptyList()
        val result = mutableListOf(point(from, path).first)
        var previous = origin
        var travelled = 0.0
        for (i in 1 until path.size) {
            val next = path[i]
            val a = metres(previous, origin)
            val b = metres(next, origin)
            travelled += hypot(b.first - a.first, b.second - a.second)
            if (travelled > from && travelled < to) result += next
            previous = next
        }
        result += point(to, path).first
        return result
    }

    /** Degrees clockwise from true north (`0..360`). */
    fun bearing(from: Coordinate, to: Coordinate): Double {
        val (x, y) = metres(to, from)
        val deg = Math.toDegrees(atan2(x, y))
        return if (deg < 0) deg + 360.0 else deg
    }

    private fun metres(c: Coordinate, origin: Coordinate): Pair<Double, Double> {
        val k = cos(Math.toRadians(origin.latitude))
        return ((c.longitude - origin.longitude) * 111_320.0 * k) to ((c.latitude - origin.latitude) * 110_540.0)
    }
}
