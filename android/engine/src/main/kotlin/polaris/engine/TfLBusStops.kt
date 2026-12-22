package polaris.engine

import kotlinx.serialization.Serializable
import java.net.URLEncoder
import java.time.Instant
import java.util.Locale
import kotlin.math.abs
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * A bus stop shown on the map (ported from Polaris/Providers/TfLBusStops.swift): its flag letter,
 * direction, lines, and location.
 */
@Serializable
data class BusStop(
    val id: String,
    val name: String,
    val letter: String? = null,
    val compass: String? = null,
    val towards: String? = null,
    val latitude: Double,
    val longitude: Double,
    val lines: List<String> = emptyList(),
    val isTfL: Boolean = true,
) {
    val coordinate: Coordinate get() = Coordinate(latitude, longitude)

    /** Short title for the bar ("Stop K" when it has a flag letter, else "Bus stop"). */
    val barTitle: String get() = letter?.let { "Stop $it" } ?: "Bus stop"

    val directionText: String?
        get() {
            val parts = mutableListOf<String>()
            letter?.let { parts += "Stop $it" }
            if (!towards.isNullOrEmpty()) {
                parts += if (parts.isEmpty()) "Towards $towards" else "towards $towards"
            } else {
                compass?.let(::compassWord)?.let { parts += it }
            }
            return parts.takeIf { it.isNotEmpty() }?.joinToString(" · ")
        }

    /** Direction without repeating the stop letter when the bar already shows [barTitle]. */
    val subtitleDirectionText: String?
        get() = when {
            !towards.isNullOrEmpty() -> "Towards $towards"
            compass != null -> compassWord(compass)
            else -> null
        }

    companion object {
        fun encode(stop: BusStop): String = HTTP.json.encodeToString(serializer(), stop)

        fun decode(json: String): BusStop? = runCatching { HTTP.json.decodeFromString(serializer(), json) }.getOrNull()

        fun of(
            id: String,
            name: String,
            letter: String? = null,
            compass: String? = null,
            towards: String? = null,
            coordinate: Coordinate,
            lines: List<String>,
            isTfL: Boolean = true,
        ) = BusStop(id, name, letter, compass, towards, coordinate.latitude, coordinate.longitude, lines, isTfL)

        fun compassWord(code: String): String? = when (code.uppercase(Locale.ROOT)) {
            "N" -> "Northbound"
            "NE" -> "North-eastbound"
            "E" -> "Eastbound"
            "SE" -> "South-eastbound"
            "S" -> "Southbound"
            "SW" -> "South-westbound"
            "W" -> "Westbound"
            "NW" -> "North-westbound"
            else -> null
        }

        fun compassDegrees(code: String): Double? = when (code.uppercase(Locale.ROOT)) {
            "N" -> 0.0
            "NE" -> 45.0
            "E" -> 90.0
            "SE" -> 135.0
            "S" -> 180.0
            "SW" -> 225.0
            "W" -> 270.0
            "NW" -> 315.0
            else -> null
        }

        /** Smallest angular separation (`0..180` degrees) between two compass point codes. */
        fun compassAngleDifference(a: String?, b: String?): Double? {
            if (a == null || b == null) return null
            val degA = compassDegrees(a) ?: return null
            val degB = compassDegrees(b) ?: return null
            val raw = abs(degA - degB) % 360.0
            return min(raw, 360.0 - raw)
        }

        /** Canonical identity for a non-London fallback stop keeping opposite road sides distinct. */
        fun nearbyStopID(name: String, coordinate: Coordinate): String {
            val latBucket = (coordinate.latitude * 10_000.0).roundToInt()
            val lonBucket = (coordinate.longitude * 10_000.0).roundToInt()
            return "nearby:$name|$latBucket|$lonBucket"
        }

        /** Fallback bus stops built from Transitous nearby departures outside London. */
        fun fromNearby(nearby: List<NearbyLine>): List<BusStop> {
            val busLines = nearby.filter { it.mode == LegMode.bus || it.mode == LegMode.coach }
            data class Entry(
                val name: String,
                val coordinate: Coordinate,
                val lines: MutableSet<String> = mutableSetOf(),
                val headsigns: MutableList<String> = mutableListOf(),
            )
            val grouped = linkedMapOf<String, Entry>()
            for (item in busLines) {
                val id = nearbyStopID(item.stopName, item.stopCoordinate)
                val entry = grouped.getOrPut(id) { Entry(item.stopName, item.stopCoordinate) }
                entry.lines += item.line
                if (item.headsign.isNotEmpty() && item.headsign !in entry.headsigns) {
                    entry.headsigns += item.headsign
                }
            }
            return grouped.map { (id, entry) ->
                val towards = entry.headsigns.take(2).joinToString(" or ").takeIf { it.isNotEmpty() }
                of(
                    id = id,
                    name = entry.name,
                    towards = towards,
                    coordinate = entry.coordinate,
                    lines = entry.lines.sortedWith(TfLBusStops.naturalLineComparator),
                    isTfL = false,
                )
            }
        }
    }
}

/**
 * Bus stops around the visible map and live arrivals at a pressed stop, from TfL's StopPoint API.
 */
object TfLBusStops {
    data class StopArrival(
        val vehicleID: String,
        val lineID: String,
        val lineName: String,
        val direction: String,
        val destination: String,
        val expected: Instant,
        val towards: String? = null,
    ) {
        val id: String get() = "$vehicleID|$lineID|${expected.epochSecond}"
    }

    /** Greater London TfL bus network bounds. */
    fun isInLondon(coordinate: Coordinate): Boolean =
        coordinate.latitude in 51.24..51.74 && coordinate.longitude in -0.56..0.36

    fun stopsRequest(center: Coordinate, radius: Int, appKey: String?): HttpRequest {
        val items = mutableListOf(
            "lat" to String.format(Locale.ROOT, "%.5f", center.latitude),
            "lon" to String.format(Locale.ROOT, "%.5f", center.longitude),
            "radius" to radius.coerceIn(100, 1000).toString(),
            "stopTypes" to "NaptanPublicBusCoachTram",
            "returnLines" to "true",
            "modes" to "bus",
            "categories" to "Direction",
        )
        if (!appKey.isNullOrEmpty()) items += "app_key" to appKey
        return HttpRequest(HTTP.url("https://api.tfl.gov.uk/StopPoint", items))
    }

    fun stopArrivalsRequest(stopID: String, appKey: String?): HttpRequest {
        val encoded = URLEncoder.encode(stopID, "UTF-8").replace("+", "%20")
        return request("StopPoint/$encoded/Arrivals", appKey)
    }

    fun vehicleArrivalsRequest(vehicleIDs: List<String>, appKey: String?): HttpRequest? {
        val clean = vehicleIDs.map { it.trim() }.filter { it.isNotEmpty() }
        if (clean.isEmpty()) return null
        val joined = clean.joinToString(",") { URLEncoder.encode(it, "UTF-8").replace("+", "%20") }
        return request("Vehicle/$joined/Arrivals", appKey)
    }

    private fun request(path: String, appKey: String?): HttpRequest {
        val items = if (!appKey.isNullOrEmpty()) listOf("app_key" to appKey) else emptyList()
        return HttpRequest(HTTP.url("https://api.tfl.gov.uk/$path", items))
    }

    /** Parses TfL StopPoint radius response, dropping set-down-only stands with no lines. */
    fun parseStops(data: ByteArray): List<BusStop> {
        val response = HTTP.decode<StopPointsDTO>(data)
        val seen = mutableSetOf<String>()
        val stops = mutableListOf<BusStop>()
        for (sp in response.stopPoints.orEmpty()) {
            val id = (sp.naptanId ?: sp.id).trim()
            val lat = sp.lat ?: continue
            val lon = sp.lon ?: continue
            if (id.isEmpty() || !seen.add(id)) continue

            val rawLines = sp.lines.orEmpty().mapNotNull { line ->
                val name = (line.name ?: line.id ?: "").trim()
                if (TfLBuses.lineID(name) != null) name else null
            }
            val lines = rawLines.distinct().sortedWith(naturalLineComparator)
            if (lines.isEmpty()) continue

            val rawLetter = sp.stopLetter?.trim()
            var compass = sp.additionalProperties.orEmpty()
                .firstOrNull { it.key == "CompassPoint" }?.value?.trim()?.takeIf { it.isNotEmpty() }
            val letter: String? = when {
                rawLetter.isNullOrEmpty() -> null
                rawLetter.startsWith("->") -> {
                    if (compass == null) compass = rawLetter.removePrefix("->").trim().takeIf { it.isNotEmpty() }
                    null
                }
                else -> rawLetter
            }
            val towards = sp.additionalProperties.orEmpty()
                .firstOrNull { it.key == "Towards" }?.value?.trim()?.takeIf { it.isNotEmpty() }
            stops += BusStop.of(
                id = id,
                name = StopName.tidy(sp.commonName),
                letter = letter,
                compass = compass,
                towards = towards,
                coordinate = Coordinate(lat, lon),
                lines = lines,
                isTfL = true,
            )
        }
        return stops
    }

    fun parseStopArrivals(data: ByteArray): List<StopArrival> =
        HTTP.decode<List<StopArrivalDTO>>(data).mapNotNull { a ->
            val vehicle = a.vehicleId?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
            val rawLineName = a.lineName ?: a.lineId ?: return@mapNotNull null
            val lineID = TfLBuses.lineID(a.lineId ?: rawLineName) ?: return@mapNotNull null
            val expected = Time.iso(a.expectedArrival) ?: return@mapNotNull null
            val trimmedName = rawLineName.trim()
            StopArrival(
                vehicleID = vehicle,
                lineID = lineID,
                lineName = trimmedName.ifEmpty { lineID.uppercase(Locale.ROOT) },
                direction = a.direction ?: "",
                destination = (a.destinationName ?: "").trim(),
                expected = expected,
                towards = a.towards?.trim()?.takeIf { it.isNotEmpty() },
            )
        }.sortedBy { it.expected }

    /** Natural sort: numeric routes first (25, 96, 380), then letter-prefixed (N1, N25, SL11). */
    val naturalLineComparator = Comparator<String> { a, b ->
        val aNum = a.toIntOrNull()
        val bNum = b.toIntOrNull()
        when {
            aNum != null && bNum != null -> aNum.compareTo(bNum)
            aNum != null -> -1
            bNum != null -> 1
            else -> naturalAlphaNumCompare(a, b)
        }
    }

    private fun naturalAlphaNumCompare(a: String, b: String): Int {
        val partsA = splitAlphaNum(a.lowercase(Locale.ROOT))
        val partsB = splitAlphaNum(b.lowercase(Locale.ROOT))
        for (i in 0 until min(partsA.size, partsB.size)) {
            val pa = partsA[i]
            val pb = partsB[i]
            val na = pa.toIntOrNull()
            val nb = pb.toIntOrNull()
            val cmp = if (na != null && nb != null) na.compareTo(nb) else pa.compareTo(pb)
            if (cmp != 0) return cmp
        }
        return partsA.size.compareTo(partsB.size)
    }

    private fun splitAlphaNum(s: String): List<String> {
        val out = mutableListOf<String>()
        var i = 0
        while (i < s.length) {
            val digit = s[i].isDigit()
            val start = i
            while (i < s.length && s[i].isDigit() == digit) i++
            out += s.substring(start, i)
        }
        return out
    }

    @Serializable
    private data class StopPointsDTO(val stopPoints: List<StopPointDTO>? = null)

    @Serializable
    private data class StopPointDTO(
        val id: String = "",
        val naptanId: String? = null,
        val commonName: String = "",
        val stopLetter: String? = null,
        val lat: Double? = null,
        val lon: Double? = null,
        val lines: List<LineDTO>? = null,
        val additionalProperties: List<PropertyDTO>? = null,
    )

    @Serializable
    private data class LineDTO(val id: String? = null, val name: String? = null)

    @Serializable
    private data class PropertyDTO(val key: String? = null, val value: String? = null)

    @Serializable
    private data class StopArrivalDTO(
        val vehicleId: String? = null,
        val lineId: String? = null,
        val lineName: String? = null,
        val direction: String? = null,
        val destinationName: String? = null,
        val expectedArrival: String? = null,
        val towards: String? = null,
    )
}
