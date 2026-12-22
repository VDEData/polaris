package polaris.android

import kotlinx.coroutines.delay
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.JsonArray
import polaris.engine.Coordinate
import polaris.engine.HttpRequest
import polaris.engine.HttpResponse
import polaris.engine.HttpTransport
import polaris.engine.JourneyQuery
import polaris.engine.Place
import polaris.engine.Time
import polaris.engine.TimeMode
import java.io.IOException
import java.net.URI
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.temporal.ChronoUnit
import kotlin.math.roundToInt

/**
 * `--es demo bus [--es demoBus live|two|busy|none|down|lost|work|last|off|change|empty|boards|long]`: a canned bus
 * trip, King's Cross to Newington Green, with buses that move (iOS's `BusDemo`). It opens on its routes; the first is the
 * bus. The route, stops and times are made up here and answered in TfL's and Transitous's own
 * shapes, so the real reading, matching and picking runs; nothing is fetched for it.
 * - `live`: one line, a bus every few minutes.
 * - `two`: a second line that would do, and a train to change to.
 * - `busy`: six minutes from the stop, on a street with a bus a minute on two lines: ones you'd run
 *   for, and one nobody could get.
 * - `none`: TfL answers with no buses, so the timetable stands.
 * - `down`: TfL's live times can't be reached.
 * - `lost`: TfL answers for twenty seconds, then no more: after two minutes the buses stop.
 * - `work`: TfL has planned work on the bus, in made-up words.
 * - `last`: one bus is listed and no more; with `--ei ahead 9` it has gone.
 * - `off`: that one bus is cancelled.
 * - `change`: as `two`, with the train to change to cancelled and none after it.
 * - `empty`: the stop's timetable has nothing on it, and TfL no buses.
 * - `boards`: the stop's timetable can't be reached, and TfL has no buses.
 * - `long`: as `two`, with a third line that would do and a long name for the stop.
 */
internal class BusDemo(private val scenario: String) : HttpTransport {
    /** Everything is timed from the launch, so a minute later each bus is a minute nearer. */
    private val began: Instant = Instant.now().let { now ->
        val minute = now.truncatedTo(ChronoUnit.MINUTES)
        if (minute == now) minute else minute.plusSeconds(60)
    }

    /** Two lines from the stop, and a train to change to. */
    private val hasChange = scenario == "two" || scenario == "change" || scenario == "long"

    /** The other line would do for the ride. */
    private val hasOther = hasChange || scenario == "busy"

    private val here = here(scenario)
    /** Minutes to the stop on foot. */
    private val walk = if (scenario == "busy") 6.0 else 3.0

    private fun at(minutes: Double): Instant = began.plusSeconds((minutes * 60).roundToInt().toLong())

    /** A stop along the way, with how long after the stop you get on at a bus is there. */
    private data class Call(val name: String, val letter: String?, val at: Coordinate, val minutes: Double)

    /** Buses due where you get on, in minutes from the launch. */
    private val buses: List<Triple<String, String, Double>> = when (scenario) {
        "none", "last", "off", "empty", "boards" -> emptyList()
        "long" -> listOf(Triple("73", "LTZ1701", 3.0), Triple("476", "LTZ2102", 6.0), Triple("N73", "LTZ1702", 9.0), Triple("73", "LTZ1703", 16.0), Triple("476", "LTZ2103", 21.0))
        "busy" -> listOf(Triple("476", "LTZ2100", 1.2), Triple("73", "LTZ1701", 3.3), Triple("476", "LTZ2101", 5.6), Triple("73", "LTZ1702", 7.8), Triple("476", "LTZ2102", 8.4), Triple("73", "LTZ1703", 9.6), Triple("73", "LTZ1704", 12.0), Triple("476", "LTZ2103", 15.0))
        "two", "change" -> listOf(Triple("73", "LTZ1701", 3.0), Triple("476", "LTZ2102", 6.0), Triple("73", "LTZ1702", 9.0), Triple("73", "LTZ1703", 16.0), Triple("476", "LTZ2103", 21.0))
        else -> listOf(Triple("73", "LTZ1701", 2.5), Triple("73", "LTZ1702", 7.0), Triple("73", "LTZ1703", 13.0), Triple("73", "LTZ1704", 19.0), Triple("73", "LTZ1705", 26.0))
    }

    override suspend fun send(request: HttpRequest): HttpResponse {
        android.util.Log.i("PolarisDemo", "request ${request.host}${URI(request.url).path}")
        delay(500)
        val url = request.url
        val parts = URI(url).path.split("/").filter { it.isNotEmpty() }
        fun ok(body: JsonElement) = HttpResponse(200, body.toString().encodeToByteArray())
        return when {
            "/Journey/JourneyResults/" in url -> ok(tflJourneys())
            "/api/v5/plan" in url -> ok(transitousPlan())
            "/api/v6/stoptimes" in url && "fetchStops=true" in url && scenario == "boards" -> throw IOException("simulated: Transitous can't be reached")
            "/api/v6/stoptimes" in url -> ok(if ("fetchStops=true" in url && scenario != "empty") board(isBus = "mode=BUS" in url, isTube = "mode=SUBWAY" in url) else json("stopTimes" to emptyList<Any>()))
            // A bus line's stops, one way; and every bus on the lines asked for.
            "/Route/Sequence/" in url -> when {
                scenario == "down" -> throw IOException("simulated: TfL can't be reached")
                parts.last() == "outbound" -> ok(route(parts[1]))
                else -> HttpResponse(404, ByteArray(0))
            }
            parts.firstOrNull() == "Line" && parts.last() == "Arrivals" -> {
                if (scenario == "down" || (scenario == "lost" && Instant.now() > began.plusSeconds(20))) throw IOException("simulated: TfL can't be reached")
                ok(arrivals(parts[1].split(",").toSet()))
            }
            "/Line/Mode/" in url || "/StopPoint/Mode/" in url || "/api/v1/geocode" in url -> ok(JsonArray(emptyList()))
            else -> HttpResponse(404, ByteArray(0))
        }
    }

    // The trip

    /** One ride or walk of the canned routes, however a source would put it. */
    private data class Part(
        val mode: String, val from: String, val to: String, val leaves: Double, val arrives: Double, val path: List<Coordinate>,
        val line: String? = null, val lineId: String? = null, val agency: String? = null, val headsign: String? = null,
        val others: List<Pair<String, String>> = emptyList(), val stand: String? = null, val stops: List<String> = emptyList(), val metres: Double? = null,
    )

    private val stopOn = if (scenario == "long") "King's Cross and St. Pancras International Station" else STOP_ON

    private val bus: List<Part> = buildList {
        add(Part("walking", "King's Cross", stopOn, 6.0 - walk, 6.0, listOf(here, CALLS[ON].at), metres = 70 * walk))
        add(
            Part(
                "bus", stopOn, CALLS[OFF].name, 6.0, 24.0, CALLS.subList(ON, OFF + 1).map { it.at }, line = "73", lineId = "73", agency = "London Buses",
                headsign = CALLS.last().name, others = if (scenario == "long") listOf("476" to "Northumberland Park", "N73" to "Walthamstow Central") else if (hasOther) listOf("476" to "Northumberland Park") else emptyList(), stand = CALLS[ON].letter,
                stops = CALLS.subList(ON + 1, OFF + 1).map { it.name },
            ),
        )
        if (hasChange) {
            add(Part("walking", CALLS[OFF].name, "Canonbury Station", 24.0, 30.0, listOf(CALLS[OFF].at, CANONBURY), metres = 480.0))
            add(
                Part(
                    "overground", "Canonbury Station", "Hackney Central Station", 33.0, 39.0, listOf(CANONBURY, HACKNEY), line = "Mildmay", lineId = "mildmay",
                    agency = "London Overground", headsign = "Stratford", stand = "3", stops = listOf("Dalston Kingsland Station", "Hackney Central Station"),
                ),
            )
        } else add(Part("walking", CALLS[OFF].name, "Newington Green", 24.0, 25.0, listOf(CALLS[OFF].at, THERE), metres = 70.0))
    }

    /** Another way, for the list to have more than one: the Victoria line and a longer walk. */
    private val tube: List<Part> = listOf(
        Part("walking", "King's Cross", "King's Cross St. Pancras Underground Station", 2.0, 6.0, listOf(here, KINGS_CROSS), metres = 260.0),
        Part(
            "tube", "King's Cross St. Pancras Underground Station", "Highbury & Islington Underground Station", 6.0, 10.0, listOf(KINGS_CROSS, HIGHBURY),
            line = "Victoria", lineId = "victoria", agency = "London Underground (TfL)", headsign = "Walthamstow Central", stand = "3",
            stops = listOf("Highbury & Islington Underground Station"),
        ),
        Part("walking", "Highbury & Islington Underground Station", if (hasChange) "Hackney Central" else "Newington Green", 10.0, if (hasChange) 47.0 else 28.0,
            listOf(HIGHBURY, if (hasChange) HACKNEY else THERE), metres = if (hasChange) 2_900.0 else 1_400.0),
    )

    private fun tflJourneys() = json(
        "journeys" to listOf(bus to 185, tube to 290).map { (parts, pence) ->
            json(
                "startDateTime" to london(at(parts.first().leaves)), "arrivalDateTime" to london(at(parts.last().arrives)), "fare" to json("totalCost" to pence),
                "legs" to parts.map { p ->
                    json(
                        "departureTime" to london(at(p.leaves)), "arrivalTime" to london(at(p.arrives)), "mode" to json("id" to p.mode),
                        "departurePoint" to json("commonName" to p.from, "platformName" to p.stand), "arrivalPoint" to json("commonName" to p.to), "distance" to p.metres,
                        "path" to json("lineString" to p.path.joinToString(",", "[", "]") { "[${it.latitude},${it.longitude}]" }, "stopPoints" to p.stops.map { json("name" to it) }),
                        "disruptions" to if (scenario == "work" && p.mode == "bus") listOf(json("category" to "PlannedWork", "type" to "lineInfo", "description" to WORK)) else null,
                        "routeOptions" to p.line?.let { line ->
                            (listOf(Triple(line, p.lineId, p.headsign)) + p.others.map { Triple(it.first, it.first, it.second) }).map { (name, id, to) ->
                                json("name" to name, "directions" to listOf(to), "lineIdentifier" to json("id" to id, "name" to name))
                            }
                        },
                    )
                },
            )
        },
    )

    private fun transitousPlan() = json(
        "itineraries" to listOf(bus, tube).map { parts ->
            json(
                "startTime" to iso(at(parts.first().leaves)), "endTime" to iso(at(parts.last().arrives)),
                "legs" to parts.mapIndexed { i, p ->
                    json(
                        "mode" to MODES.getValue(p.mode), "startTime" to iso(at(p.leaves)), "endTime" to iso(at(p.arrives)), "headsign" to p.headsign, "distance" to p.metres,
                        "routeShortName" to p.line, "agencyName" to p.agency, "legGeometry" to json("points" to encoded(p.path), "precision" to 6),
                        "from" to json("name" to if (i == 0) "START" else p.from, "track" to p.stand), "to" to json("name" to if (i == parts.lastIndex) "END" else p.to),
                        "intermediateStops" to if (p.line == null) null else p.stops.dropLast(1).map { json("name" to it) },
                    )
                },
            )
        },
    )

    // The timetable: a bus every ten minutes, or a train.

    private fun board(isBus: Boolean, isTube: Boolean): JsonElement {
        val ride = if (isTube) tube[1] else if (isBus) bus[1] else bus.last()
        val offsets = if (isBus && (scenario == "last" || scenario == "off")) listOf(6) else if (scenario == "change" && !isBus && !isTube) listOf(33)
        else if (isBus) listOf(-4, 6, 16, 26, 36, 46) else if (isTube) listOf(2, 4, 6, 8, 10, 13, 15) else listOf(23, 33, 43, 53)
        val isOff = isBus && scenario == "off" || !isBus && !isTube && scenario == "change"
        val place = { name: String, at: Coordinate -> arrayOf<Pair<String, Any?>>("name" to name, "lat" to at.latitude, "lon" to at.longitude) }
        return json(
            "stopTimes" to offsets.map { minutes ->
                val leaves = iso(at(minutes.toDouble()))
                val arrives = iso(at(minutes + ride.arrives - ride.leaves))
                json(
                    "place" to json(*place(ride.from, ride.path.first()), "departure" to leaves, "scheduledDeparture" to leaves, "track" to ride.stand),
                    "mode" to MODES.getValue(ride.mode), "realTime" to !isBus, "cancelled" to isOff, "headsign" to ride.headsign, "tripId" to "demo-${ride.line}-$minutes",
                    "agencyName" to ride.agency, "routeShortName" to ride.line,
                    "nextStops" to listOf(json(*place(ride.to, ride.path.last()), "arrival" to arrives, "scheduledArrival" to arrives)),
                )
            },
        )
    }

    // TfL's live answers

    private fun route(line: String) = json(
        "lineId" to line, "direction" to "outbound",
        "lineStrings" to listOf(CALLS.joinToString(",", "[[", "]]") { "[${it.at.longitude},${it.at.latitude}]" }),
        "stopPointSequences" to listOf(
            json(
                "direction" to "outbound",
                "stopPoint" to CALLS.mapIndexed { i, call -> json("id" to "$line-$i", "name" to call.name, "lat" to call.at.latitude, "lon" to call.at.longitude, "stopLetter" to call.letter) },
            ),
        ),
    )

    private fun arrivals(lines: Set<String>): JsonElement {
        val now = Instant.now()
        return element(
            buses.filter { it.first in lines }.flatMap { (line, id, due) ->
                CALLS.mapIndexedNotNull { i, call ->
                    val expected = at(due + call.minutes)
                    // As TfL does: nothing already passed, and half an hour ahead.
                    if (expected <= now || expected >= now.plusSeconds(30 * 60)) null
                    else json(
                        "vehicleId" to id, "lineId" to line, "lineName" to line, "direction" to "outbound", "naptanId" to "$line-$i",
                        "stationName" to call.name, "destinationName" to CALLS.last().name, "expectedArrival" to iso(expected),
                    )
                }
            },
        )
    }

    companion object {
        private val CALLS = listOf(
            Call("Warren Street Station", "J", Coordinate(51.5249, -0.1385), -9.0),
            Call("Euston Square Station", "P", Coordinate(51.5259, -0.1352), -7.0),
            Call("Euston Station", "K", Coordinate(51.5272, -0.1320), -5.0),
            Call("British Library", "C", Coordinate(51.5291, -0.1275), -2.0),
            Call("King's Cross St. Pancras Station", "E", Coordinate(51.5304, -0.1222), 0.0),
            Call("Penton Street", "D", Coordinate(51.5318, -0.1130), 3.0),
            Call("Angel Station", "Z", Coordinate(51.5322, -0.1060), 6.0),
            Call("Islington Green", "V", Coordinate(51.5362, -0.1030), 9.0),
            Call("Essex Road Station", "G", Coordinate(51.5407, -0.0962), 12.0),
            Call("Balls Pond Road", "N", Coordinate(51.5468, -0.0860), 15.0),
            Call("Newington Green", "W", Coordinate(51.5512, -0.0850), 18.0),
            Call("Stoke Newington, Common", null, Coordinate(51.5640, -0.0720), 25.0),
        )
        private const val ON = 4
        private const val OFF = 10
        private val STOP_ON = CALLS[ON].name
        private fun here(scenario: String) = if (scenario == "busy") Coordinate(51.5272, -0.1197) else Coordinate(51.5312, -0.1245)
        private val THERE = Coordinate(51.5518, -0.0846)
        private val CANONBURY = Coordinate(51.5482, -0.0921)
        private val HACKNEY = Coordinate(51.5471, -0.0563)
        private val KINGS_CROSS = Coordinate(51.5303, -0.1233)
        private val HIGHBURY = Coordinate(51.5460, -0.1040)
        const val WORK = "ESSEX ROAD: Closed for gas main works. Route 73 is on diversion and misses four stops."
        private val MODES = mapOf("walking" to "WALK", "bus" to "BUS", "tube" to "SUBWAY", "overground" to "SUBURBAN")
        private val LONDON = ZoneId.of("Europe/London")

        fun query(scenario: String) = JourneyQuery(
            Place(id = "demo-here", name = "King's Cross", coordinate = here(scenario)),
            if (scenario == "two" || scenario == "change") Place(id = "demo-hackney", name = "Hackney Central", coordinate = HACKNEY)
            else Place(id = "demo-there", name = "Newington Green", coordinate = THERE),
            TimeMode.LeaveNow,
        )

        private fun iso(at: Instant): String = Time.isoString(at)
        private fun london(at: Instant): String = LocalDateTime.ofInstant(at, LONDON).toString().let { if (it.length == 16) "$it:00" else it }

        private fun json(vararg fields: Pair<String, Any?>): JsonElement = JsonObject(fields.toMap().mapValues { element(it.value) })

        private fun element(value: Any?): JsonElement = when (value) {
            null -> JsonNull
            is JsonElement -> value
            is Boolean -> JsonPrimitive(value)
            is Number -> JsonPrimitive(value)
            is List<*> -> buildJsonArray { value.forEach { add(element(it)) } }
            else -> JsonPrimitive(value.toString())
        }

        /** Google's encoded polyline, to six places, as Transitous draws a leg. */
        private fun encoded(path: List<Coordinate>): String = buildString {
            var before = 0L to 0L
            fun put(difference: Long) {
                var left = if (difference < 0) (difference shl 1).inv() else difference shl 1
                while (left >= 0x20) {
                    append(((0x20L or (left and 0x1f)) + 63).toInt().toChar())
                    left = left shr 5
                }
                append((left + 63).toInt().toChar())
            }
            for (point in path) {
                val here = Math.round(point.latitude * 1e6) to Math.round(point.longitude * 1e6)
                put(here.first - before.first)
                put(here.second - before.second)
                before = here
            }
        }
    }
}
