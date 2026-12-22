package polaris.engine

import kotlinx.serialization.Serializable
import java.util.Locale

/**
 * TfL Unified API Journey Planner: London's official planner, including National
 * Rail in and around London. Works without a key at 50 requests/minute.
 * Ported from Polaris/Providers/TfLProvider.swift.
 */
class TfLProvider(private val http: HTTP, val appKey: String? = null) : JourneyProvider {
    override val id = ProviderID.tfl

    data class Variant(val preference: String, val label: String)

    override suspend fun journeys(query: JourneyQuery, deep: Boolean, onAnswer: suspend (List<Journey>) -> Unit): List<Journey> =
        fanOut(if (deep) variants else listOf(variants[0]), onAnswer) { variant ->
            val data = try {
                http.data(request(query, variant.preference))
            } catch (e: ProviderError.Http) {
                // TfL answers 404 where it has no journey between the two places: an answer, not a failure.
                throw if (e.code == 404) ProviderError.NoRoutes else e
            }
            parse(data, variant.label)
        }

    fun request(query: JourneyQuery, preference: String): HttpRequest {
        val items = mutableListOf("journeyPreference" to preference)
        if (query.time != TimeMode.LeaveNow) {
            val c = Time.londonComponents(query.time.date)
            items += "date" to String.format(Locale.ROOT, "%04d%02d%02d", c.year, c.monthValue, c.dayOfMonth)
            items += "time" to String.format(Locale.ROOT, "%02d%02d", c.hour, c.minute)
            items += "timeIs" to if (query.time.isArriveBy) "Arriving" else "Departing"
        }
        if (!appKey.isNullOrEmpty()) items += "app_key" to appKey
        return HttpRequest(
            HTTP.url("https://api.tfl.gov.uk/Journey/JourneyResults/${query.origin.coordinate.pair}/to/${query.destination.coordinate.pair}", items),
        )
    }

    companion object {
        val variants = listOf(
            Variant("leasttime", "Fastest"),
            Variant("leastinterchange", "Fewer changes"),
            Variant("leastwalking", "Less walking"),
        )

        fun parse(data: ByteArray, variant: String): List<Journey> {
            val response = HTTP.decode<Response>(data)
            val journeys = response.journeys
            if (journeys.isNullOrEmpty()) throw ProviderError.NoRoutes
            return journeys.mapNotNull { j ->
                val start = Time.londonLocal(j.startDateTime) ?: return@mapNotNull null
                val end = Time.londonLocal(j.arrivalDateTime) ?: return@mapNotNull null
                Journey(
                    departure = start, arrival = end, legs = j.legs.mapNotNull(::leg),
                    sources = listOf(SourceTag(ProviderID.tfl, variant)),
                    fare = j.fare?.totalCost?.let { if (it > 0) String.format(Locale.ROOT, "£%.2f", it / 100.0) else null },
                    hasDisruption = j.legs.any { it.isDisrupted == true },
                )
            }
        }

        private fun leg(l: Response.Leg): Leg? {
            val dep = Time.londonLocal(l.departureTime) ?: return null
            val arr = Time.londonLocal(l.arrivalTime) ?: return null
            val option = l.routeOptions?.firstOrNull()
            val lineID = option?.lineIdentifier?.id
            val base = mode(l.mode?.id)
            // The planner calls a river bus "Boat RB1"; the line, as TfL and other sources name it, is "RB1".
            val lineName = if (base == LegMode.ferry) option?.lineIdentifier?.name ?: option?.name else option?.name
            val rawLine = lineName?.takeIf { it.isNotEmpty() }
            val mode = base.refined(rawLine, null)
            val line = if (mode.isTransit) rawLine else null
            val path = l.path?.lineString?.let { runCatching { HTTP.json.decodeFromString<List<List<Double>>>(it) }.getOrNull() } ?: emptyList()
            val drawn = path.mapNotNull { if (it.size == 2) Coordinate(it[0], it[1]) else null }
            val coords = if (mode == LegMode.bus) reaching(drawn, l.departurePoint?.coordinate, l.arrivalPoint?.coordinate) else drawn
            // TfL lists every bus that does this ride: the first is the plan, the rest will do as well.
            val others = if (mode != LegMode.bus) emptyList() else (l.routeOptions ?: emptyList()).drop(1).mapNotNull { other ->
                val name = other.name?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
                Leg.AlternativeLine(
                    line = name, lineColor = LineColors.color(other.lineIdentifier?.id ?: name, mode),
                    headsign = other.directions?.firstOrNull(), fromName = cleanName(l.departurePoint?.commonName),
                    start = coords.firstOrNull(), end = coords.lastOrNull(),
                )
            }
            val realtime = l.scheduledDepartureTime != null && l.scheduledDepartureTime != l.departureTime
            return Leg(
                mode = mode, line = line,
                lineColor = if (mode.isTransit) LineColors.color(lineID ?: line, mode) else null,
                headsign = option?.directions?.firstOrNull(),
                fromName = cleanName(l.departurePoint?.commonName),
                toName = cleanName(l.arrivalPoint?.commonName),
                departure = dep, arrival = arr,
                stopCount = if (mode.isTransit) l.path?.stopPoints?.size else null,
                distanceMeters = l.distance,
                path = coords,
                isRealtime = realtime,
                platform = l.departurePoint?.platformName?.takeIf { it.isNotEmpty() },
                // stopPoints ends with the alighting stop.
                intermediateStops = if (mode.isTransit) (l.path?.stopPoints ?: emptyList()).mapNotNull { p -> p.name?.let(::cleanName) }.dropLast(1) else emptyList(),
                reports = if (mode.isTransit) reports(l, line ?: mode.label) else emptyList(),
            ).withAlternatives(others)
        }

        /**
         * A bus's line run on to its stops. TfL's can begin or end some way along the road (50 m at
         * King's Cross), and where you board and get off is read from its ends. One that passes its
         * stop is left.
         */
        internal fun reaching(path: List<Coordinate>, from: Coordinate?, to: Coordinate?): List<Coordinate> {
            if (path.size < 2) return path
            fun fallsShort(end: Coordinate, stop: Coordinate): Boolean {
                val gap = end.distance(stop)
                return gap in 15.0..200.0 && path.all { it.distance(stop) >= gap }
            }
            return listOfNotNull(from?.takeIf { fallsShort(path.first(), it) }) + path + listOfNotNull(to?.takeIf { fallsShort(path.last(), it) })
        }

        /** TfL's words about a ride, each message once. A flag with no words gives nothing to say. */
        private fun reports(l: Response.Leg, line: String): List<Leg.Report> {
            val seen = mutableSetOf<String>()
            return l.disruptions.orEmpty().mapNotNull { d ->
                val detail = d.description?.trim()?.takeIf { it.isNotEmpty() && seen.add(it) } ?: return@mapNotNull null
                val what = when (d.category) {
                    "PlannedWork" -> "Planned work"
                    "RealTime" -> "Disruption"
                    else -> "Notice"
                }
                val isLine = d.type != "stopInfo"
                // "BANK AND MONUMENT STATIONS: …": which end of the ride it's about, if either.
                val opening = detail.substringBefore(':').lowercase()
                val stop = listOf(l.departurePoint, l.arrivalPoint).map { cleanName(it?.commonName) }.firstOrNull { it.isNotEmpty() && it.lowercase() in opening }
                if (!isLine && stop != null) Leg.Report("$what at $stop", detail, isLine = false)
                else Leg.Report("$what ${if (what == "Notice") "for" else "on"} the $line", detail, isLine)
            }
        }

        fun mode(id: String?): LegMode = when (id) {
            "walking" -> LegMode.walk
            "bus", "replacement-bus" -> LegMode.bus
            "tube" -> LegMode.tube
            "overground" -> LegMode.overground
            "elizabeth-line" -> LegMode.elizabeth
            "dlr" -> LegMode.dlr
            "tram" -> LegMode.tram
            "national-rail", "international-rail" -> LegMode.rail
            "river-bus", "river-tour" -> LegMode.ferry
            "cable-car" -> LegMode.cableCar
            "coach" -> LegMode.coach
            "cycle", "cycle-hire" -> LegMode.cycle
            else -> LegMode.other
        }

        fun cleanName(name: String?): String {
            val full = StopName.tidy(name ?: "")
            val short = StopName.short(full)
            // One ending comes off: "Battersea Power Station Underground Station" keeps its own
            // "Station", and a bus or coach station is its whole name.
            val whole = listOf(" Bus Station", " Coach Station", " Power Station").any { full.endsWith(it) }
            return if (short == full && full.endsWith(" Station") && !whole) full.dropLast(" Station".length) else short
        }
    }

    @Serializable
    internal data class Response(val journeys: List<JourneyDTO>? = null) {
        @Serializable
        data class JourneyDTO(
            val startDateTime: String? = null,
            val arrivalDateTime: String? = null,
            val legs: List<Leg>,
            val fare: Fare? = null,
        )

        @Serializable
        data class Fare(val totalCost: Int? = null)

        @Serializable
        data class Leg(
            val departureTime: String? = null,
            val arrivalTime: String? = null,
            val scheduledDepartureTime: String? = null,
            val departurePoint: Point? = null,
            val arrivalPoint: Point? = null,
            val path: Path? = null,
            val routeOptions: List<RouteOption>? = null,
            val mode: Identifier? = null,
            val isDisrupted: Boolean? = null,
            val disruptions: List<Disruption>? = null,
            val distance: Double? = null,
        )

        @Serializable
        data class Disruption(val category: String? = null, val type: String? = null, val description: String? = null)

        @Serializable
        data class Point(val commonName: String? = null, val platformName: String? = null, val lat: Double? = null, val lon: Double? = null) {
            val coordinate: Coordinate? get() = if (lat != null && lon != null) Coordinate(lat, lon) else null
        }

        @Serializable
        data class Path(val lineString: String? = null, val stopPoints: List<Identifier>? = null)

        @Serializable
        data class RouteOption(val name: String? = null, val directions: List<String>? = null, val lineIdentifier: Identifier? = null)

        @Serializable
        data class Identifier(val id: String? = null, val name: String? = null)
    }
}
