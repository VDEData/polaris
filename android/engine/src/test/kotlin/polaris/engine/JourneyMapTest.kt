package polaris.engine

import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** What the map draws for a journey, against the recorded Transitous search. */
class JourneyMapTest {
    private val journey = TransitousProvider.parse(Fixtures.bytes("transitous-plan.json"), "King's Cross", "Canary Wharf").first()

    @Test fun eachLegIsALineInItsLinesColourAndWalksAreDotted() {
        val drawing = JourneyMap.drawing(journey, night = false)
        assertEquals(journey.legs.size, drawing.lines.size)
        assertEquals(listOf(true, false, true, false, true), drawing.lines.map { it.isWalk })
        // TfL's colours, not the feed's own (Transitous says ec9bad for the Hammersmith & City).
        assertEquals(listOf("#F3A9BB", "#6950A1"), drawing.lines.mapNotNull { it.color }.map(JourneyMap::hex))
        assertTrue(drawing.lines.all { it.points.size >= 2 })
    }

    @Test fun nearBlackLinesLiftAtNight() {
        val northern = Leg(mode = LegMode.tube, line = "Northern", lineColor = LineColors.color("Northern", LegMode.tube),
            fromName = "Euston", toName = "Bank", departure = Instant.EPOCH, arrival = Instant.EPOCH)
        assertEquals("#2B2B2B", JourneyMap.hex(JourneyMap.color(northern, night = false)!!))
        assertEquals(JourneyMap.nightLift, JourneyMap.color(northern, night = true))
        val elizabeth = northern.copy(line = "Elizabeth line", lineColor = LineColors.color("Elizabeth line", LegMode.elizabeth))
        assertEquals("#6950A1", JourneyMap.hex(JourneyMap.color(elizabeth, night = true)!!))
        assertNull(JourneyMap.color(northern.copy(mode = LegMode.walk), night = true))
    }

    @Test fun stopsAreWhereYouStartChangeAndArrive() {
        val drawing = JourneyMap.drawing(journey, night = false)
        val kinds = drawing.stops.map { it.kind }
        assertEquals(1, kinds.count { it == JourneyMap.Stop.Kind.origin })
        assertEquals(1, kinds.count { it == JourneyMap.Stop.Kind.destination })
        val changes = drawing.stops.filter { it.kind == JourneyMap.Stop.Kind.change }.map { it.name }
        assertTrue("King's Cross St. Pancras" in changes && "Canary Wharf" in changes, "$changes")
        assertTrue(changes.any { it.startsWith("Farringdon") })
        // No two stops drawn on top of each other.
        for (a in drawing.stops) for (b in drawing.stops) if (a !== b) assertTrue(JourneyMap.metres(a.coordinate, b.coordinate) >= 40)
    }

    /** Where you get on and off, each in its line's colour, as the route's page has them; the star has the destination to itself. */
    @Test fun everyRideHasARingAtEachEndInItsLinesColour() {
        val rings = JourneyMap.drawing(journey, night = false).rings
        assertEquals(listOf("#F3A9BB", "#F3A9BB", "#6950A1", "#6950A1"), rings.map { JourneyMap.hex(it.color) })
        assertEquals(journey.transitLegs.flatMap { listOf(it.path.first(), it.path.last()) }, rings.map { it.coordinate })
        val stop = Coordinate(51.4910, 0.0720)
        val end = Coordinate(51.4900, 0.0690)
        val bus = Leg(mode = LegMode.bus, line = "380", lineColor = LineColors.color("380", LegMode.bus), fromName = "Carronade Place", toName = "Woolwich Arsenal",
            departure = Instant.EPOCH, arrival = Instant.EPOCH.plusSeconds(480), path = listOf(stop, end))
        // From your door to your door: the stop you start at is still a ring, and the one you end at is the star's.
        val direct = JourneyMap.drawing(journey.copy(legs = listOf(bus)), night = false)
        assertEquals(listOf(stop to "380"), direct.rings.map { it.coordinate to it.busLine })
        val points = HTTP.json.parseToJsonElement(JourneyMap.stopsGeoJson(direct)).jsonObject["features"]!!.jsonArray.map { it.jsonObject["properties"]!!.jsonObject }
        assertEquals(mapOf("origin" to "true", "destination" to "false"), points.associate { it["kind"]!!.jsonPrimitive.content to it["ringed"]!!.jsonPrimitive.content })
        val ring = HTTP.json.parseToJsonElement(JourneyMap.ringsGeoJson(direct)).jsonObject["features"]!!.jsonArray.single().jsonObject["properties"]!!.jsonObject
        assertEquals(JourneyMap.hex(bus.lineColor!!), ring["color"]!!.jsonPrimitive.content)
    }

    @Test fun theCameraFitsEveryPointOfTheJourney() {
        val drawing = JourneyMap.drawing(journey, night = false)
        val bounds = assertNotNull(drawing.bounds)
        assertFalse(bounds.isPoint)
        for (point in drawing.lines.flatMap { it.points }) {
            assertTrue(point.latitude in bounds.south..bounds.north && point.longitude in bounds.west..bounds.east)
        }
        // King's Cross is north-west of Canary Wharf; the box spans both.
        assertTrue(bounds.north > 51.53 && bounds.south < 51.51 && bounds.west < -0.12 && bounds.east > -0.03, "$bounds")
    }

    @Test fun aLegWithNoPathIsDrawnStraightBetweenItsNeighbours() {
        val noWalkPath = journey.copy(legs = journey.legs.mapIndexed { i, leg -> if (i == 2) leg.copy(path = emptyList()) else leg })
        val drawing = JourneyMap.drawing(noWalkPath, night = false)
        val walk = drawing.lines.single { it.legIndex == 2 }
        assertEquals(listOf(journey.legs[1].end, journey.legs[3].start), walk.points)
        // The first and last legs fall back to the query's ends.
        val origin = Coordinate(51.5308, -0.1238)
        val bare = journey.copy(legs = journey.legs.mapIndexed { i, leg -> if (i == 0) leg.copy(path = emptyList()) else leg })
        assertEquals(origin, JourneyMap.drawing(bare, night = false, origin = origin).lines.first().points.first())
        assertEquals(journey.legs.size - 1, JourneyMap.drawing(bare, night = false).lines.size)
    }

    @Test fun nothingToDrawHasNoBounds() {
        val empty = journey.copy(legs = journey.legs.map { it.copy(path = emptyList()) })
        val drawing = JourneyMap.drawing(empty, night = false)
        assertEquals(emptyList(), drawing.lines)
        assertNull(drawing.bounds)
    }

    @Test fun theGeoJsonIsLongitudeFirstWithTheStylesProperties() {
        val drawing = JourneyMap.drawing(journey, night = true)
        val lines = HTTP.json.parseToJsonElement(JourneyMap.linesGeoJson(drawing)).jsonObject
        val features = lines["features"]!!.jsonArray
        assertEquals(drawing.lines.size, features.size)
        val tube = features[1].jsonObject
        assertEquals("#F3A9BB", tube["properties"]!!.jsonObject["color"]!!.jsonPrimitive.content)
        assertEquals("false", tube["properties"]!!.jsonObject["walk"]!!.jsonPrimitive.content)
        val first = tube["geometry"]!!.jsonObject["coordinates"]!!.jsonArray.first().jsonArray
        assertEquals(drawing.lines[1].points.first().longitude, first[0].jsonPrimitive.content.toDouble())
        val stops = HTTP.json.parseToJsonElement(JourneyMap.stopsGeoJson(drawing)).jsonObject["features"]!!.jsonArray
        assertEquals(drawing.stops.map { it.kind.name }, stops.map { it.jsonObject["properties"]!!.jsonObject["kind"]!!.jsonPrimitive.content })
    }

    /** A route's page makes room for the bus coming to its stop, but not for one across town. */
    @Test fun theViewWidensForABusNearEnough() {
        val stop = Coordinate(51.4910, 0.0650)
        val close = JourneyMap.around(stop)
        assertEquals(stop.latitude, close.centre.latitude, 1e-9)
        assertEquals(600.0, JourneyMap.metres(Coordinate(close.south, stop.longitude), Coordinate(close.north, stop.longitude)), 1.0)
        val coming = Coordinate(51.4910, 0.0500)
        assertEquals(coming.longitude, close.takingIn(coming).west)
        assertEquals(close.east, close.takingIn(coming).east)
        assertEquals(close, close.takingIn(Coordinate(51.4910, 0.0100)))
        // A longer route has more room to give.
        val route = JourneyMap.Bounds(51.49, 0.0600, 51.50, 0.1400)
        assertEquals(0.0200, route.takingIn(Coordinate(51.4910, 0.0200)).west)
    }

    /** The one before yours comes in with yours; one of them being across town leaves the other in. */
    @Test fun theViewTakesInMoreThanOneBus() {
        val close = JourneyMap.around(Coordinate(51.4910, 0.0650))
        val (yours, sooner, across) = listOf(Coordinate(51.4910, 0.0500), Coordinate(51.4960, 0.0650), Coordinate(51.4910, 0.0100))
        val shown = close.takingIn(yours, sooner)
        assertEquals(yours.longitude to sooner.latitude, shown.west to shown.north)
        assertEquals(shown, close.takingIn(yours, across, sooner))
        assertEquals(close, close.takingIn())
    }

    @Test fun placesAreShownWithTheStreetsRoundThem() {
        val stop = Coordinate(51.4910, 0.0650)
        val bus = Coordinate(51.4960, 0.0500)
        assertEquals(JourneyMap.around(stop, 120.0), JourneyMap.around(listOf(stop), 120.0))
        val both = JourneyMap.around(listOf(stop, bus), 120.0)
        for (place in listOf(stop, bus)) assertEquals(both, JourneyMap.Bounds(
            minOf(both.south, JourneyMap.around(place, 120.0).south), minOf(both.west, JourneyMap.around(place, 120.0).west),
            maxOf(both.north, JourneyMap.around(place, 120.0).north), maxOf(both.east, JourneyMap.around(place, 120.0).east),
        ), "each with its streets")
        assertEquals(JourneyMap.around(bus, 120.0).north to JourneyMap.around(stop, 120.0).south, both.north to both.south)
    }
}
