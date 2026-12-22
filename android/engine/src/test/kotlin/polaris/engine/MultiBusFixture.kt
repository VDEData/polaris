package polaris.engine

import java.time.Instant

/**
 * One corridor with several buses along it, as MultiBusTests.swift lays it out: home, a stop
 * ("A") with another across the road, one too far to count, and where the ride gets off ("B").
 */
object MultiBusFixture {
    val t0: Instant = Instant.ofEpochSecond(1_800_000_000)
    val home = Coordinate(51.4900, 0.0600)
    val stopA = Coordinate(51.4910, 0.0650)
    /** About 80 m from A. */
    val stopANearby = Coordinate(51.4914, 0.0660)
    /** About 650 m from A. */
    val stopFar = Coordinate(51.4960, 0.0700)
    val stopB = Coordinate(51.4910, 0.0850)
    val dest = Coordinate(51.4915, 0.0860)

    fun after(seconds: Number): Instant = t0.plusMillis((seconds.toDouble() * 1000).toLong())
    private fun minutes(value: Double) = after(value * 60)

    fun busJourney(
        line: String, from: Coordinate = stopA, fromName: String = "Woolwich Stop A",
        to: Coordinate = stopB, toName: String = "Abbey Wood",
        walkMin: Double = 5.0, departOffsetMin: Double = 6.0, rideMin: Double = 12.0,
        blocked: Boolean = false, delayed: Boolean = false, disrupted: Boolean = false,
    ): Journey {
        val leave = minutes(departOffsetMin - walkMin)
        val board = minutes(departOffsetMin)
        val alight = minutes(departOffsetMin + rideMin)
        val end = alight.plusSeconds(120)
        val walkThere = Leg(mode = LegMode.walk, fromName = "Home", toName = fromName, departure = leave, arrival = board,
            distanceMeters = walkMin * 80, path = listOf(home, from))
        val bus = Leg(mode = LegMode.bus, line = line, lineColor = LineColors.color(line, LegMode.bus), headsign = toName,
            fromName = fromName, toName = toName, departure = board, arrival = alight, stopCount = 5, path = listOf(from, to))
        val walkOn = Leg(mode = LegMode.walk, fromName = toName, toName = "Dest", departure = alight, arrival = end,
            distanceMeters = 150.0, path = listOf(to, dest))
        val notices = listOfNotNull(
            if (blocked) ServiceNotice("No service", "Closed.", ServiceNotice.Severity.closed, ProviderID.tfl, bus.id) else null,
            if (delayed) ServiceNotice("Severe delays", "Heavy traffic.", ServiceNotice.Severity.delays, ProviderID.tfl, bus.id) else null,
        )
        return Journey(departure = leave, arrival = end, legs = listOf(walkThere, bus, walkOn),
            sources = listOf(SourceTag(ProviderID.tfl, "Fastest")), hasDisruption = disrupted, notices = notices)
    }

    fun busLeg(line: String = "244"): Leg = busJourney(line).transitLegs[0]

    /** The 380 as another bus for the 244's ride, from the same stop. */
    val also380 = Leg.AlternativeLine("380", headsign = "Belmarsh", fromName = "Woolwich Stop A", start = stopA, end = stopB)

    /**
     * TfL's route for one line: four stops, `<line>-s0` to `<line>-s3`, boarding at s1 and getting
     * off at s3, on a road that bends off the straight line between them.
     */
    fun routeJson(line: String, direction: String = "outbound", bendLat: Double = 51.4913): String = """
        {"lineId":"$line","direction":"$direction",
         "lineStrings":["[[[0.055,51.4910],[0.065,51.4910],[0.070,$bendLat],[0.075,51.4910],[0.085,51.4910]]]"],
         "stopPointSequences":[{"direction":"$direction","stopPoint":[
           {"id":"$line-s0","name":"Prev Stop","lat":51.4910,"lon":0.0550},
           {"id":"$line-s1","name":"Woolwich Stop A","stopLetter":"K","lat":51.4910,"lon":0.0650},
           {"id":"$line-s2","name":"Mid Stop","lat":51.4910,"lon":0.0750},
           {"id":"$line-s3","name":"Abbey Wood","lat":51.4910,"lon":0.0850}
         ]}]}
    """.trimIndent()

    fun route(line: String): TfLBuses.Route = TfLBuses.parseRoutes(routeJson(line).toByteArray()).single()

    /** One of TfL's times: [vehicle] on [line] at its stop number [stop], [seconds] after t0. */
    fun prediction(vehicle: String, line: String, stop: Int, seconds: Number, destination: String = "Abbey Wood") =
        TfLBuses.Prediction(vehicle, "$line-s$stop", "outbound", destination, after(seconds), line)

    fun arrivalsJson(vararg predictions: TfLBuses.Prediction): String = predictions.joinToString(",", "[", "]") {
        """{"vehicleId":"${it.vehicleID}","lineId":"${it.lineID}","lineName":"${it.lineID}","direction":"${it.direction}",""" +
            """"naptanId":"${it.stopID}","destinationName":"${it.destination}","expectedArrival":"${it.expected}"}"""
    }

    /** TfL, answered by [handler], which can take as long as it likes or throw. */
    fun http(handler: suspend (HttpRequest) -> HttpResponse): HTTP = HTTP(HttpTransport(handler), appVersion = "1.0-test")

    fun json(body: String): HttpResponse = HttpResponse(200, body.toByteArray())

    /** What was asked for, as TfL's address has it after the host: "Line/244,380/Arrivals". */
    val HttpRequest.asked: String get() = url.substringAfter("api.tfl.gov.uk/").substringBefore("?")

    /** The lines an arrivals request is for, or null for another kind of request. */
    val HttpRequest.arrivalLines: List<String>?
        get() = asked.takeIf { it.endsWith("/Arrivals") }?.split("/")?.get(1)?.split(",")
}
