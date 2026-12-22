package polaris.engine

import java.time.Instant

/**
 * A route with a five-minute walk to the 244, twelve minutes on it and two more on foot, and its
 * departures in minutes from t0, as PlannedTripTests.swift lays them out.
 */
object PlannedTripFixture {
    val t0: Instant = Instant.ofEpochSecond(1_800_000_000)
    val home = Coordinate(51.4900, 0.0600)
    val stop = Coordinate(51.4910, 0.0650)
    val off = Coordinate(51.4910, 0.0850)

    fun at(minutes: Number): Instant = t0.plusMillis(Math.round(minutes.toDouble() * 60_000))
    fun minutes(time: Instant): Double = Math.round((time since t0) / 6) / 10.0

    fun bus(leaves: Double = 6.0, walk: Double = 5.0): Journey {
        val legs = listOf(
            Leg("walk", LegMode.walk, fromName = "Home", toName = "Stop A", departure = at(leaves - walk), arrival = at(leaves), path = listOf(home, stop)),
            Leg("bus", LegMode.bus, "244", headsign = "Abbey Wood", fromName = "Stop A", toName = "Abbey Wood",
                departure = at(leaves), arrival = at(leaves + 12), path = listOf(stop, off)),
            Leg("on", LegMode.walk, fromName = "Abbey Wood", toName = "Work", departure = at(leaves + 12), arrival = at(leaves + 14), path = listOf(off, home)),
        )
        return Journey("journey", legs[0].departure, legs[2].arrival, legs, emptyList())
    }

    /** The same with a train where the walk on was. */
    fun busThenTrain(leaves: Double, arrives: Double): Journey = bus().let { journey ->
        val train = Leg("train", LegMode.rail, "Mildmay", fromName = "Abbey Wood", toName = "Work", departure = at(leaves), arrival = at(arrives), path = listOf(off, home))
        journey.copy(legs = journey.legs.take(2) + train, arrival = train.arrival)
    }

    fun departure(
        id: String, line: String = "244", at: Number, ride: Double = 12.0, mode: LegMode = LegMode.bus, cancelled: Boolean = false,
    ) = Departure(
        id = id, line = line, mode = mode, lineColor = null, headsign = "Abbey Wood", stopName = "Stop A", stopCoordinate = stop,
        scheduled = at(at), expected = at(at), isRealtime = true, isCancelled = cancelled, arrivalThere = at(at.toDouble() + ride),
    )

    fun board(departures: List<Departure>, planned: String? = null) = DepartureBoard("Stop A", departures, planned)

    fun make(
        journey: Journey, departures: List<Departure>, planned: String? = null, leaving: TimeMode = TimeMode.LeaveNow,
        held: Map<String, DeparturePick> = emptyMap(), now: Number = 0, walkLeft: Double? = null,
    ): PlannedTrip {
        val ride = journey.transitLegs[0].id
        return PlannedTrip.make(journey, leaving, held, at(now), walkLeft) { if (it.id == ride) board(departures, planned) else null }
    }
}
