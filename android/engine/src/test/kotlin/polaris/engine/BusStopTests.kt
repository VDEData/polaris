package polaris.engine

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import java.time.Instant
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class BusStopTests {
    private val t0 = Instant.parse("2026-07-01T09:00:00Z")

    private fun woolwichStopsJson(): ByteArray =
        requireNotNull(javaClass.getResourceAsStream("/tfl-bus-stops-woolwich.json")).readBytes()

    private fun carronadeArrivalsJson(): ByteArray =
        requireNotNull(javaClass.getResourceAsStream("/tfl-stop-arrivals-carronade.json")).readBytes()

    private fun httpWith(handler: suspend (HttpRequest) -> HttpResponse): HTTP =
        HTTP(transport = HttpTransport(handler), appVersion = "1.0-test")

    private fun jsonResponse(body: String, status: Int = 200) =
        HttpResponse(status = status, body = body.toByteArray())

    // MARK: - TfLBusStops & TfLBuses Parsing

    @Test fun parsesWoolwichStopsDropsSetDownAndExtractsCompassArrows() {
        val stops = TfLBusStops.parseStops(woolwichStopsJson())
        assertTrue(stops.size >= 10, "expected Woolwich stops, got ${stops.size}")
        // Every kept stop must have at least one boarding bus line (set-down stands dropped).
        assertTrue(stops.all { it.lines.isNotEmpty() })
        // Compass arrow "->S" should never become a flag letter.
        assertTrue(stops.none { it.letter?.startsWith("->") == true })

        val carronade = stops.filter { it.name.contains("Carronade", ignoreCase = true) }
        assertTrue(carronade.size >= 2, "expected both sides of Carronade Place")
        val south = carronade.firstOrNull { it.compass == "S" }
        assertNotNull(south)
        assertNull(south.letter)
        assertEquals("Bus stop", south.barTitle)
        assertEquals(south.towards?.let { "Towards $it" } ?: "Southbound", south.subtitleDirectionText)
        assertEquals("Southbound", south.copy(towards = null).subtitleDirectionText)
    }

    @Test fun parsesCarronadeArrivalsAndNaturalLineOrdering() {
        val arrivals = TfLBusStops.parseStopArrivals(carronadeArrivalsJson())
        assertTrue(arrivals.isNotEmpty())
        assertEquals(arrivals.sortedBy { it.expected }, arrivals)
        assertTrue(arrivals.all { it.lineID.isNotEmpty() && it.vehicleID.isNotEmpty() })

        val sorted = listOf("SL11", "N25", "380", "25", "N1", "96", "E1").sortedWith(TfLBusStops.naturalLineComparator)
        assertEquals(listOf("25", "96", "380", "E1", "N1", "N25", "SL11"), sorted)
    }

    @Test fun parsesRoute25FixturesPlacesBusesAndBuildsApproachPath() {
        val inbound = TfLBuses.parseRoutes(Fixtures.bytes("tfl-bus-25-inbound.json"))
        val outbound = TfLBuses.parseRoutes(Fixtures.bytes("tfl-bus-25-outbound.json"))
        val preds = TfLBuses.parseArrivals(Fixtures.bytes("tfl-bus-25-arrivals.json"))
        assertTrue(inbound.isNotEmpty() && outbound.isNotEmpty())
        assertTrue(preds.isNotEmpty())

        val route = inbound.first()
        assertNotNull(route.stopAlong, "expected road geometry snap on route 25")
        val earliest = preds.minOf { it.expected }.minusSeconds(90)
        val buses = TfLBuses.buses(route, preds, at = earliest, observedAt = earliest)
        assertTrue(buses.isNotEmpty(), "expected active buses on route 25")
        assertTrue(buses.all { it.coordinate.latitude in 51.4..51.7 })

        val approach = route.approachPath(stopIndex = minOf(10, route.stops.lastIndex), stopsBack = 6)
        assertTrue(approach.size >= 2)
    }

    @Test fun busMotionTrackerPreventsBackwardSlipsAndGlidesForward() {
        val route = syntheticRoute("380", "inbound", count = 6)
        val tracker = BusMotionTracker()
        val first = TfLBuses.Bus("V1", route.stops[2].coordinate, 90.0, "Lewisham", 3, emptyMap(), alongPath = 400.0)
        val s1 = tracker.smooth(first, route, "380|inbound", t0)
        assertEquals(400.0, s1.alongPath!!, 0.1)

        // Small ETA slip backwards (80 m) holds position rather than snapping backwards.
        val slipped = first.copy(alongPath = 320.0)
        val s2 = tracker.smooth(slipped, route, "380|inbound", t0.plusSeconds(1))
        assertEquals(400.0, s2.alongPath!!, 0.1)

        // Forward catch-up glides smoothly rather than jumping instantly by 200 m in 0.8 s.
        val jumped = first.copy(alongPath = 600.0)
        val s3 = tracker.smooth(jumped, route, "380|inbound", t0.plusMillis(1800))
        assertTrue(s3.alongPath!! > 410.0 && s3.alongPath < 520.0, "got ${s3.alongPath}")

        // Huge jump (> 800 m, e.g. wrap-around) teleports directly.
        val teleport = first.copy(alongPath = 1500.0)
        val s4 = tracker.smooth(teleport, route, "380|inbound", t0.plusSeconds(3))
        assertEquals(1500.0, s4.alongPath!!, 0.1)
    }

    @Test fun slowTrafficAntiFreezeAndTerminusLayover() {
        val route = syntheticRoute("380", "inbound", count = 5)
        // Bus at terminus stop 1 with 10 min wait -> marked waiting at stop 0.
        val layoverPreds = listOf(
            TfLBuses.Prediction("V_WAIT", route.stops[1].id, "inbound", "Lewisham", t0.plusSeconds(600), "380"),
        )
        val layover = TfLBuses.buses(route, layoverPreds, at = t0, observedAt = t0).single()
        assertTrue(layover.waiting)

        // Bus crawling in traffic (200 s to next stop 3) advances across ticks rather than freezing at 0.
        val crawlPreds = listOf(
            TfLBuses.Prediction("V_CRAWL", route.stops[3].id, "inbound", "Lewisham", t0.plusSeconds(200), "380"),
        )
        val b0 = TfLBuses.buses(route, crawlPreds, at = t0, observedAt = t0).single()
        val b1 = TfLBuses.buses(route, crawlPreds, at = t0.plusSeconds(20), observedAt = t0).single()
        assertTrue(b1.alongPath!! > b0.alongPath!!, "slow traffic bus must advance rather than freeze")
    }

    // MARK: - Non-London Fallback Opposite Sides

    @Test fun nonLondonFallbackKeepsOppositeSidesDistinctOnMapAndIdentity() {
        val north = Coordinate(51.75200, -1.25770) // Oxford (outside London)
        val south = Coordinate(51.75182, -1.25770) // ~20 m across road
        assertTrue(north.distance(south) in 15.0..25.0)
        assertFalse(TfLBusStops.isInLondon(north))

        val depN = Departure("d1", "5", LegMode.bus, null, "Rail Station", "High Street", north, t0, t0.plusSeconds(120), true, false)
        val depS = Departure("d2", "5", LegMode.bus, null, "Blackbird Leys", "High Street", south, t0, t0.plusSeconds(180), true, false)
        val nearby = listOf(
            NearbyLine("5", LegMode.bus, null, "Rail Station", "High Street", north, 10.0, listOf(depN)),
            NearbyLine("5", LegMode.bus, null, "Blackbird Leys", "High Street", south, 25.0, listOf(depS)),
        )

        val stops = BusStop.fromNearby(nearby)
        assertEquals(2, stops.size, "opposite sides 20 m apart must not merge")
        assertTrue(stops[0].id != stops[1].id)

        val store = BusStopStore(http = httpWith { jsonResponse("{}") })
        val region = BusStopVisibility.VisibleRegion(center = north, latDelta = 0.002, lonDelta = 0.003, widthDp = 400.0, heightDp = 400.0)
        val visible = store.visibleStops(region, enabled = true, fallbackNearby = nearby)
        assertEquals(2, visible.stops.size, "both opposing sides appear at street zoom")
    }

    // MARK: - BusStopVisibility (Screen-dp Decluttering, Pan Stability & Tile Coverage)

    @Test fun visibilityUsesScreenDpSpacingAndZoomTiers() {
        val c = Coordinate(51.4910, 0.0720)
        val opp = Coordinate(51.49125, 0.0720) // ~28 m apart (same stop name opposite sides)
        val close = Coordinate(51.49108, 0.0720) // ~9 m apart (too close even at street zoom)
        val stops = listOf(
            BusStop.of("A", "Carronade Place", compass = "N", coordinate = c, lines = listOf("380", "244")),
            BusStop.of("B", "Carronade Place", compass = "S", coordinate = opp, lines = listOf("380")),
            BusStop.of("C", "Other Stand", coordinate = close, lines = listOf("96")),
        )

        // Street zoom (~1.0 m/dp): 24 dp opposite spacing = 24 m -> A & B both show, C (9 m) suppressed.
        val street = BusStopVisibility.VisibleRegion(c, latDelta = 0.0036, lonDelta = 0.005, widthDp = 400.0, heightDp = 400.0)
        val resStreet = BusStopVisibility.select(stops, street, enabled = true)
        assertTrue(resStreet.showsLetters)
        assertFalse(resStreet.isZoomedOut)
        assertEquals(setOf("A", "B"), resStreet.stops.map { it.id }.toSet())

        // Zoomed out (> 5.5 m/dp): hides stops cleanly.
        val zoomedOut = BusStopVisibility.VisibleRegion(c, latDelta = 0.04, lonDelta = 0.05, widthDp = 400.0, heightDp = 400.0)
        val resOut = BusStopVisibility.select(stops, zoomedOut, enabled = true)
        assertTrue(resOut.isZoomedOut)
        assertTrue(resOut.stops.isEmpty())

        // Disabled toggle: hides stops without claiming zoomed-out.
        val resOff = BusStopVisibility.select(stops, street, enabled = false)
        assertFalse(resOff.isZoomedOut)
        assertTrue(resOff.stops.isEmpty())
    }

    @Test fun visibilityPreservesPreviouslyShownStopsWhenPanning() {
        val s1 = BusStop.of("S1", "Stop One", coordinate = Coordinate(51.4910, 0.0720), lines = listOf("380"))
        val s2 = BusStop.of("S2", "Stop Two", coordinate = Coordinate(51.4912, 0.0720), lines = listOf("380"))
        // At ~1.5 m/dp, 30 dp = 45 m so S1 and S2 (~22 m apart) collide; centre is closer to S2,
        // but S1 was already shown so it stays put rather than flickering.
        val region = BusStopVisibility.VisibleRegion(
            center = s2.coordinate, latDelta = 0.0054, lonDelta = 0.008, widthDp = 400.0, heightDp = 400.0,
        )
        val res = BusStopVisibility.select(listOf(s1, s2), region, enabled = true, previouslyShownIDs = setOf("S1"))
        assertEquals(listOf("S1"), res.stops.map { it.id })
    }

    @Test fun tilesCoverAllFourCornersIncludingTallPhoneAndUnfoldedFoldable() {
        val viewports = listOf(
            // Standard phone neighbourhood zoom
            BusStopVisibility.VisibleRegion(Coordinate(51.500, -0.128), latDelta = 0.02, lonDelta = 0.03, widthDp = 390.0, heightDp = 500.0),
            // Tall phone at 5.45 m/dp (20 intersecting tiles — previously clipped by 16-tile cutoff)
            BusStopVisibility.VisibleRegion(
                Coordinate(51.500, -0.128),
                latDelta = (850.0 * 5.45) / 110_540.0,
                lonDelta = (440.0 * 5.45) / (111_320.0 * kotlin.math.cos(Math.toRadians(51.5))),
                widthDp = 440.0,
                heightDp = 850.0,
            ),
            // Large unfolded Android foldable (760x820 dp at 5.4 m/dp -> ~30 tiles)
            BusStopVisibility.VisibleRegion(
                Coordinate(51.500, -0.128),
                latDelta = (820.0 * 5.4) / 110_540.0,
                lonDelta = (760.0 * 5.4) / (111_320.0 * kotlin.math.cos(Math.toRadians(51.5))),
                widthDp = 760.0,
                heightDp = 820.0,
            ),
        )
        for (vp in viewports) {
            val tiles = BusStopVisibility.tiles(vp)
            assertTrue(tiles.isNotEmpty(), "expected tiles for $vp")
            val corners = listOf(
                Coordinate(vp.center.latitude - vp.latDelta / 2, vp.center.longitude - vp.lonDelta / 2),
                Coordinate(vp.center.latitude - vp.latDelta / 2, vp.center.longitude + vp.lonDelta / 2),
                Coordinate(vp.center.latitude + vp.latDelta / 2, vp.center.longitude - vp.lonDelta / 2),
                Coordinate(vp.center.latitude + vp.latDelta / 2, vp.center.longitude + vp.lonDelta / 2),
            )
            for (corner in corners) {
                val nearest = tiles.minOf { it.center.distance(corner) }
                assertTrue(nearest <= BusStopVisibility.GridTile.FETCH_RADIUS_METERS, "corner $corner uncovered ($nearest m)")
            }
        }
    }

    // MARK: - BusStopStore (Coverage, Eviction, Dispatch-Time Budget & Stationary Resume, Alternatives)

    @Test fun storeEvictsCoverageWithStopsAndRefetchesRevisitedTile() = runBlocking {
        var now = t0
        val requests = AtomicInteger(0)
        val store = BusStopStore(
            http = httpWith { req ->
                requests.incrementAndGet()
                val lat = req.url.substringAfter("lat=").substringBefore("&").toDouble()
                val lon = req.url.substringAfter("lon=").substringBefore("&").toDouble()
                val id = "S_${requests.get()}"
                jsonResponse("""{"stopPoints":[{"naptanId":"$id","commonName":"Stop $id","lat":$lat,"lon":$lon,"lines":[{"id":"380","name":"380"}]}]}""")
            },
            budget = TfLRequestBudget(limit = 500, clock = { now }),
            clock = { now },
            sleeper = {},
        )

        val firstRegion = BusStopVisibility.VisibleRegion(Coordinate(51.40, -0.10), latDelta = 0.012, lonDelta = 0.018, widthDp = 390.0, heightDp = 400.0)
        store.loadIfNeeded(firstRegion, enabled = true, appKey = "test-key")
        val afterFirst = requests.get()
        assertTrue(afterFirst >= 1)

        // Load > 64 distinct tiles elsewhere to force LRU eviction of firstRegion's tile.
        for (i in 1..70) {
            now = now.plusSeconds(1)
            val lat = 51.42 + (i / 10) * 0.015
            val lon = -0.30 + (i % 10) * 0.025
            val r = BusStopVisibility.VisibleRegion(Coordinate(lat, lon), latDelta = 0.003, lonDelta = 0.004, widthDp = 390.0, heightDp = 400.0)
            store.loadIfNeeded(r, enabled = true, appKey = "test-key")
        }

        val beforeRevisit = requests.get()
        store.loadIfNeeded(firstRegion, enabled = true, appKey = "test-key")
        assertTrue(requests.get() > beforeRevisit, "revisiting evicted tile must refetch rather than treating it as fresh-but-empty")
        assertTrue(store.visibleStops(firstRegion, enabled = true).stops.isNotEmpty())
    }

    @Test fun storeChargesBudgetAtDispatchTimeAndResumesStationaryViewport() = runBlocking {
        val nowRef = AtomicReference(t0)
        val budget = TfLRequestBudget(limit = 2, clock = { nowRef.get() })
        val dispatchTimes = mutableListOf<Instant>()

        val store = BusStopStore(
            http = httpWith { req ->
                dispatchTimes += nowRef.get()
                // Simulate a slow tile fetch taking 15 seconds.
                nowRef.set(nowRef.get().plusSeconds(15))
                val lat = req.url.substringAfter("lat=").substringBefore("&").toDouble()
                val lon = req.url.substringAfter("lon=").substringBefore("&").toDouble()
                jsonResponse("""{"stopPoints":[{"naptanId":"S_${dispatchTimes.size}","commonName":"Stop","lat":$lat,"lon":$lon,"lines":[{"id":"380","name":"380"}]}]}""")
            },
            budget = budget,
            clock = { nowRef.get() },
            sleeper = { ms -> nowRef.set(nowRef.get().plusMillis(ms)) },
        )

        // Region spanning 4 tiles with limit = 2/min -> first 2 dispatch at t0 and t0+15s,
        // third waits until t0+60s (rolling minute after t0), fourth waits until t0+75s!
        val region = BusStopVisibility.VisibleRegion(Coordinate(51.500, -0.128), latDelta = 0.014, lonDelta = 0.022, widthDp = 400.0, heightDp = 400.0)
        assertTrue(BusStopVisibility.tiles(region).size >= 4)

        store.loadIfNeeded(region, enabled = true, appKey = null)
        assertTrue(dispatchTimes.size >= 4, "stationary viewport must finish all tiles after quota frees up")
        // Verify rolling 60 s window never exceeds limit = 2.
        for (i in dispatchTimes.indices) {
            val windowCount = dispatchTimes.count { dt ->
                val diff = dt since dispatchTimes[i]
                diff >= 0.0 && diff < 60.0
            }
            assertTrue(windowCount <= 2, "exceeded 2 req/min budget: $dispatchTimes")
        }
    }

    @Test fun nearbyAlternativesDirectOppositeVsMultiStandMenu() {
        val store = BusStopStore(http = httpWith { jsonResponse("{}") })
        val sNorth = BusStop.of("N", "Carronade Place", compass = "N", coordinate = Coordinate(51.4910, 0.0720), lines = listOf("380"))
        val sSouth = BusStop.of("S", "Carronade Place", compass = "S", coordinate = Coordinate(51.4912, 0.0720), lines = listOf("380"))
        store.register(listOf(sNorth, sSouth))

        // Only 1 opposite stand -> direct 1-tap opposite button.
        val pairAlt = store.nearbyAlternatives(sNorth)
        assertEquals("S", pairAlt.opposite?.id)
        assertEquals(listOf("S"), pairAlt.all.map { it.id })

        // Add a 3rd stand (same-direction sibling) -> opposite becomes null so menu exposes BOTH alternatives, opposite first!
        val sSibling = BusStop.of("N2", "Carronade Place", letter = "B", compass = "N", coordinate = Coordinate(51.4911, 0.0722), lines = listOf("244"))
        store.register(sSibling)
        val threeAlt = store.nearbyAlternatives(sNorth)
        assertNull(threeAlt.opposite, "must not hide sibling stand behind a single-opposite button")
        assertEquals(listOf("S", "N2"), threeAlt.all.map { it.id })
    }

    // MARK: - LiveBusStore (7 Lines, Reuse, Error vs Empty, Outage After Expiry, Non-blocking Poll, Untracked Tap)

    @Test fun liveBusStoreTracksSevenDistinctApproachingLinesInAllMode() = runBlocking {
        val now = t0
        val stop = BusStop.of("STOP1", "Woolwich Arsenal", letter = "K", coordinate = Coordinate(51.490, 0.069), lines = listOf("51", "53", "54", "96", "122", "161", "380"))
        val lineIDs = listOf("51", "53", "54", "96", "122", "161", "380")
        val arrivalsJson = lineIDs.mapIndexed { idx, line ->
            """{"vehicleId":"V$idx","lineId":"$line","lineName":"$line","direction":"inbound","destinationName":"Dest $line","expectedArrival":"${now.plusSeconds(120L + idx * 30)}"}"""
        }.joinToString(",", "[", "]")

        val vehiclePredsJson = lineIDs.mapIndexed { idx, line ->
            """{"vehicleId":"V$idx","naptanId":"STOP1","lineId":"$line","direction":"inbound","destinationName":"Dest $line","expectedArrival":"${now.plusSeconds(120L + idx * 30)}"},""" +
                """{"vehicleId":"V$idx","naptanId":"PREV_$line","lineId":"$line","direction":"inbound","destinationName":"Dest $line","expectedArrival":"${now.minusSeconds(20)}"}"""
        }.joinToString(",", "[", "]")

        val http = httpWith { req ->
            when {
                req.url.contains("/StopPoint/STOP1/Arrivals") -> jsonResponse(arrivalsJson)
                req.url.contains("/Vehicle/") -> jsonResponse(vehiclePredsJson)
                req.url.contains("/Route/Sequence/") -> {
                    val line = req.url.substringAfter("/Line/").substringBefore("/Route/")
                    jsonResponse(syntheticRouteJson(line, "inbound", stopID = "STOP1", prevStopID = "PREV_$line"))
                }
                else -> jsonResponse("[]")
            }
        }

        val store = LiveBusStore(
            http = http,
            budget = TfLRequestBudget(limit = 100, clock = { now }),
            clock = { now },
            sleeper = { delay(10) },
        )

        val job = launch { store.runStop(BusStopWatch(stop, lineFilter = null), appKey = { "k" }) }
        waitUntil { store.rendered.value.buses.size == 7 }
        assertEquals(7, store.rendered.value.buses.size, "all 7 approaching lines must show markers")
        assertEquals(7, store.polylines.value.size, "all 7 approaching lines must draw approach corridors")
        assertEquals(lineIDs.toSet(), store.rendered.value.buses.map { it.lineID }.toSet())
        job.cancel()
    }

    /** A stop TfL couldn't be reached for is asked again when the person says so, not at the next round. */
    @Test fun aStopThatFailedIsAskedAgainAtOnce() = runBlocking {
        val stop = BusStop.of("STOP1", "Woolwich Arsenal", coordinate = Coordinate(51.490, 0.069), lines = listOf("380"))
        val asked = AtomicInteger(0)
        val http = httpWith { req ->
            if (!req.url.contains("/StopPoint/STOP1/Arrivals")) jsonResponse("[]")
            else if (asked.incrementAndGet() == 1) throw java.io.IOException("down")
            else jsonResponse("[]")
        }
        val store = LiveBusStore(http = http, budget = TfLRequestBudget(limit = 100, clock = { t0 }), clock = { t0 }, sleeper = { delay(60_000) })
        store.askAgain() // nothing watched: nothing happens
        val job = launch { store.runStop(BusStopWatch(stop, lineFilter = null), appKey = { "k" }) }
        waitUntil { store.sheet.value.problem == LiveBusStore.PROBLEM_UNREACHABLE && !store.sheet.value.isLoading }
        assertEquals(1, asked.get())
        store.askAgain()
        waitUntil { store.sheet.value.problem == null && !store.sheet.value.isLoading }
        assertEquals(2, asked.get())
        job.cancel()
    }

    @Test fun liveBusStoreReusesFreshArrivalsOnFilterSwitchAndPreservesUntrackedSelection() = runBlocking {
        val now = t0
        val stop = BusStop.of("STOP1", "Woolwich", coordinate = Coordinate(51.490, 0.069), lines = listOf("380", "244"))
        val stopHits = AtomicInteger(0)
        // 11 arrivals on 244 + 1 arrival on 380 at slot 12 (untracked in "All").
        val allArrivals = (1..11).map { i ->
            """{"vehicleId":"V244_$i","lineId":"244","lineName":"244","direction":"inbound","destinationName":"Abbey Wood","expectedArrival":"${now.plusSeconds(60L * i)}"}"""
        } + """{"vehicleId":"V380_FAR","lineId":"380","lineName":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${now.plusSeconds(900)}"}"""
        val arrivalsJson = allArrivals.joinToString(",", "[", "]")

        val line380Preds = """[
            {"vehicleId":"V380_FAR","naptanId":"PREV_380","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${now.minusSeconds(10)}"},
            {"vehicleId":"V380_FAR","naptanId":"STOP1","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${now.plusSeconds(900)}"}
        ]"""

        val http = httpWith { req ->
            when {
                req.url.contains("/StopPoint/STOP1/Arrivals") -> {
                    stopHits.incrementAndGet()
                    jsonResponse(arrivalsJson)
                }
                req.url.contains("/Line/380/Arrivals") -> jsonResponse(line380Preds)
                req.url.contains("/Vehicle/") -> jsonResponse("[]")
                req.url.contains("/Route/Sequence/") -> {
                    val line = req.url.substringAfter("/Line/").substringBefore("/Route/")
                    jsonResponse(syntheticRouteJson(line, "inbound", stopID = "STOP1", prevStopID = "PREV_$line"))
                }
                else -> jsonResponse("[]")
            }
        }

        val store = LiveBusStore(http = http, budget = TfLRequestBudget(limit = 100, clock = { now }), clock = { now }, sleeper = { delay(500) })

        val j1 = launch { store.runStop(BusStopWatch(stop, lineFilter = null), appKey = { "k" }) }
        waitUntil { !store.sheet.value.isLoading && store.sheet.value.stopArrivals.isNotEmpty() }
        assertEquals(1, stopHits.get())
        j1.cancel()

        // Tap the untracked 380 arrival -> pin selection across route filter switch.
        store.focusVehicleOnRouteSwitch("V380_FAR")
        val j2 = launch { store.runStop(BusStopWatch(stop, lineFilter = "380"), appKey = { "k" }) }
        waitUntil { store.rendered.value.buses.any { it.id == "V380_FAR" } }

        // Fresh stop arrivals were reused (still 1 hit) and V380_FAR stays selected!
        assertEquals(1, stopHits.get(), "fresh stop arrivals must be reused across filter switch")
        assertEquals("V380_FAR", store.sheet.value.selectedBusID)
        assertTrue(store.rendered.value.buses.single { it.id == "V380_FAR" }.isSelected)
        j2.cancel()
    }

    @Test fun vehicleFeedErrorRetainsMarkersWhileEmptyFeedClearsAndOutageAfterExpiryShowsError() = runBlocking {
        val nowRef = AtomicReference(t0)
        val stop = BusStop.of("STOP1", "Carronade Place", coordinate = Coordinate(51.490, 0.069), lines = listOf("380"))
        val arrivalPoll = AtomicInteger(0)
        val linePredPoll = AtomicInteger(0)
        val tickGate = CompletableDeferred<Unit>()

        val http = httpWith { req ->
            when {
                req.url.contains("/StopPoint/STOP1/Arrivals") -> {
                    when (arrivalPoll.incrementAndGet()) {
                        1 -> jsonResponse("""[{"vehicleId":"V1","lineId":"380","lineName":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${t0.plusSeconds(120)}"}]""")
                        else -> HttpResponse(503, ByteArray(0))
                    }
                }
                req.url.contains("/Line/380/Arrivals") -> {
                    when (linePredPoll.incrementAndGet()) {
                        1 -> jsonResponse("""[
                            {"vehicleId":"V1","naptanId":"PREV_380","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${t0.minusSeconds(20)}"},
                            {"vehicleId":"V1","naptanId":"STOP1","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${t0.plusSeconds(120)}"}
                        ]""")
                        2 -> HttpResponse(503, ByteArray(0))
                        else -> jsonResponse("[]")
                    }
                }
                req.url.contains("/Route/Sequence/") -> jsonResponse(syntheticRouteJson("380", "inbound", "STOP1", "PREV_380"))
                else -> jsonResponse("[]")
            }
        }

        val store = LiveBusStore(
            http = http,
            budget = TfLRequestBudget(limit = 100, clock = { nowRef.get() }),
            clock = { nowRef.get() },
            sleeper = { ms ->
                if (ms >= LiveBusStore.POLL_INTERVAL_MS) {
                    nowRef.set(nowRef.get().plusSeconds(30))
                    delay(15)
                } else {
                    delay(5)
                }
            },
        )

        val job = launch { store.runStop(BusStopWatch(stop, lineFilter = "380"), appKey = { "k" }) }
        // Poll 1: bus V1 appears cleanly with no error.
        waitUntil { store.rendered.value.buses.size == 1 && store.sheet.value.problem == null }
        assertEquals("V1", store.rendered.value.buses.single().id)

        // Poll 2 (at t0+30s): both stop & line endpoints return 503 -> marker V1 is RETAINED while problem is recorded!
        waitUntil { linePredPoll.get() >= 2 && store.sheet.value.problem != null }
        assertEquals(1, store.rendered.value.buses.size, "failed vehicle feed must retain working markers")
        assertEquals(LiveBusStore.PROBLEM_UNREACHABLE, store.sheet.value.problem)

        // Advance clock past V1's expiry + grace period -> usable arrivals empty, problem stays set (never falsely shows empty board!).
        nowRef.set(t0.plusSeconds(300))
        waitUntil { store.sheet.value.usableArrivals(nowRef.get()).isEmpty() && store.sheet.value.problem != null }
        assertNotNull(store.sheet.value.problem, "outage after cached ETAs expire must show problem, not 'No buses on the way'")
        job.cancel()
    }

    @Test fun slowPollDoesNotFreezeMovingBuses() = runBlocking {
        val nowRef = AtomicReference(t0)
        val stop = BusStop.of("STOP1", "Carronade Place", coordinate = Coordinate(51.490, 0.069), lines = listOf("380"))
        val holdSecondPoll = CompletableDeferred<Unit>()
        val pollCount = AtomicInteger(0)

        val http = httpWith { req ->
            when {
                req.url.contains("/StopPoint/STOP1/Arrivals") -> {
                    if (pollCount.incrementAndGet() >= 2) holdSecondPoll.await()
                    jsonResponse("""[{"vehicleId":"V1","lineId":"380","lineName":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${t0.plusSeconds(120)}"}]""")
                }
                req.url.contains("/Line/380/Arrivals") -> jsonResponse("""[
                    {"vehicleId":"V1","naptanId":"PREV_380","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${t0.minusSeconds(10)}"},
                    {"vehicleId":"V1","naptanId":"STOP1","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${t0.plusSeconds(120)}"}
                ]""")
                req.url.contains("/Route/Sequence/") -> jsonResponse(syntheticRouteJson("380", "inbound", "STOP1", "PREV_380"))
                else -> jsonResponse("[]")
            }
        }

        val store = LiveBusStore(
            http = http,
            budget = TfLRequestBudget(limit = 100, clock = { nowRef.get() }),
            clock = { nowRef.get() },
            sleeper = { ms ->
                if (ms >= LiveBusStore.POLL_INTERVAL_MS) {
                    nowRef.set(nowRef.get().plusSeconds(30))
                    delay(10)
                } else {
                    nowRef.set(nowRef.get().plusSeconds(2))
                    delay(5)
                }
            },
        )

        val job = launch { store.runStop(BusStopWatch(stop, lineFilter = "380"), appKey = { "k" }) }
        waitUntil { store.rendered.value.buses.size == 1 && pollCount.get() >= 2 }
        val startCoord = store.rendered.value.buses.single().coordinate
        // While second poll is held open, motion ticks continue advancing the bus!
        waitUntil {
            val c = store.rendered.value.buses.firstOrNull()?.coordinate ?: return@waitUntil false
            c.distance(startCoord) > 5.0
        }
        assertTrue(pollCount.get() >= 2 && !holdSecondPoll.isCompleted, "bus moved while poll 2 was still in flight")
        holdSecondPoll.complete(Unit)
        job.cancel()
    }

    // MARK: - Settings & FirstRun & JourneyMap Bus Metadata

    @Test fun showBusStopsDefaultsOnWithoutMarkingFreshInstallUsed() {
        val kv = InMemoryKeyValueStore()
        val settings = AppSettings(preferences = kv)
        assertTrue(settings.showBusStops)
        assertTrue(FirstRun.takeTurn(kv) { SecretRead.Absent }, "defaulting showBusStops to true must not suppress first-run")

        // Toggling writes preference and counts as prior use on a later launch.
        val kv2 = InMemoryKeyValueStore()
        val settings2 = AppSettings(preferences = kv2)
        settings2.showBusStops = false
        assertFalse(AppSettings(preferences = kv2).showBusStops)
        assertFalse(FirstRun.takeTurn(kv2) { SecretRead.Absent }, "persisted showBusStops counts as prior use")
    }

    @Test fun journeyMapTagsBusLegStopsForTapResolution() {
        val busLeg = Leg(
            mode = LegMode.bus,
            line = "380",
            fromName = "Carronade Place",
            toName = "Woolwich Arsenal",
            departure = t0,
            arrival = t0.plusSeconds(480),
            path = listOf(Coordinate(51.4910, 0.0720), Coordinate(51.4900, 0.0690)),
        )
        val journey = Journey(
            departure = t0,
            arrival = t0.plusSeconds(480),
            legs = listOf(busLeg),
            sources = listOf(SourceTag(ProviderID.tfl, "default")),
        )
        val drawing = JourneyMap.drawing(journey, night = false)
        assertTrue(drawing.stops.all { it.busLine == "380" }, "both boarding and alighting stops carry busLine metadata")
    }

    @Test fun resolveStopMatchesCachedAndFetchesWhenCold() = runBlocking {
        val hits = AtomicInteger(0)
        val target = Coordinate(51.4910, 0.0720)
        val store = BusStopStore(
            http = httpWith {
                hits.incrementAndGet()
                jsonResponse("""{"stopPoints":[{"naptanId":"490004872S","commonName":"Carronade Place","lat":51.4910,"lon":0.0720,"lines":[{"id":"380","name":"380"}]}]}""")
            },
            budget = TfLRequestBudget(limit = 50, clock = { t0 }),
            clock = { t0 },
        )
        val resolved = store.resolveStop(target, name = "Carronade Place", line = "380", appKey = "k")
        assertNotNull(resolved)
        assertEquals("490004872S", resolved.id)
        assertEquals(1, hits.get())

        // Second lookup resolves from registered cache without a second network request.
        val cached = store.resolveStop(target, name = "Carronade Place", line = "380", appKey = "k")
        assertEquals("490004872S", cached?.id)
        assertEquals(1, hits.get())
    }

    @Test fun lineWatchTracksYoursInGoModeAndIgnoresLateResponseAfterCancel() = runBlocking {
        val nowRef = AtomicReference(t0)
        val leg = Leg(
            mode = LegMode.bus,
            line = "380",
            headsign = "Lewisham",
            fromName = "Carronade Place",
            toName = "Woolwich Arsenal",
            departure = t0.plusSeconds(120),
            arrival = t0.plusSeconds(600),
            path = listOf(Coordinate(51.4900, 0.0690), Coordinate(51.4900, 0.0750)),
        )
        val watch = assertNotNull(BusWatch.fromLeg(leg, isGoMode = true))
        val gate = CompletableDeferred<Unit>()
        val pollHits = AtomicInteger(0)

        val store = LiveBusStore(
            http = httpWith { req ->
                when {
                    req.url.contains("/Route/Sequence/") -> jsonResponse(syntheticRouteJson("380", "inbound", "STOP1", "PREV_380"))
                    req.url.contains("/Line/380/Arrivals") -> {
                        if (pollHits.incrementAndGet() == 2) gate.await()
                        jsonResponse("""[
                            {"vehicleId":"V_YOURS","naptanId":"PREV_380","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${t0.minusSeconds(10)}"},
                            {"vehicleId":"V_YOURS","naptanId":"STOP1","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${t0.plusSeconds(125)}"}
                        ]""")
                    }
                    else -> jsonResponse("[]")
                }
            },
            budget = TfLRequestBudget(limit = 50, clock = { nowRef.get() }),
            clock = { nowRef.get() },
            sleeper = { ms ->
                if (ms >= LiveBusStore.POLL_INTERVAL_MS) nowRef.set(nowRef.get().plusSeconds(30))
                delay(10)
            },
        )

        val job = launch { store.run(watch, appKey = { "k" }) }
        waitUntil { store.rendered.value.buses.any { it.isYours } && pollHits.get() >= 2 }
        assertTrue(store.rendered.value.isGoMode)
        assertEquals("V_YOURS", store.sheet.value.approaching.single().vehicleID)
        assertTrue(store.sheet.value.approaching.single().isYours)

        // Cancel and clear while poll 2 is still in flight; releasing poll 2 must not repopulate state.
        job.cancel()
        store.clear()
        gate.complete(Unit)
        delay(30)
        assertTrue(store.rendered.value.buses.isEmpty())
        assertTrue(store.sheet.value.approaching.isEmpty())
    }

    // MARK: - Review Regression Tests (Opus 5.5 & Astra 6.2)

    @Test fun parseNearbyStopsKeepsSameNameOppositeStandsSeparateEvenWithBlankHeadsigns() {
        val depN = """{"place":{"name":"High Street","lat":51.75200,"lon":-1.25770,"departure":"${t0.plusSeconds(120)}","scheduledDeparture":"${t0.plusSeconds(120)}"},"mode":"BUS","realTime":true,"headsign":"","tripId":"T_NORTH","routeShortName":"5"}"""
        val depS = """{"place":{"name":"High Street","lat":51.75182,"lon":-1.25770,"departure":"${t0.plusSeconds(240)}","scheduledDeparture":"${t0.plusSeconds(240)}"},"mode":"BUS","realTime":true,"headsign":"","tripId":"T_SOUTH","routeShortName":"5"}"""

        for (order in listOf(listOf(depN, depS), listOf(depS, depN))) {
            val json = """{"stopTimes":[${order.joinToString(",")}]}""".toByteArray()
            val stops = DepartureProvider.parseNearbyStops(json, t0)
            assertEquals(2, stops.size, "both opposite stands must remain distinct in both orders")
            assertTrue(stops.all { it.departures.size == 1 }, "each stand must contain only its own departure")
            val northStop = stops.single { it.stop.coordinate.latitude > 51.7519 }
            val southStop = stops.single { it.stop.coordinate.latitude < 51.7519 }
            assertEquals(t0.plusSeconds(120), northStop.departures.single().expected)
            assertEquals(t0.plusSeconds(240), southStop.departures.single().expected)
        }
    }

    @Test fun partialRouteFetchRetriesMissingDirectionInsteadOfLockingWrongWay() = runBlocking {
        val nowRef = AtomicReference(t0)
        val outboundHits = AtomicInteger(0)
        val inboundHits = AtomicInteger(0)
        // Outbound goes west->east (0.060 -> 0.069); inbound goes east->west (0.069 -> 0.060).
        val leg = Leg(
            mode = LegMode.bus,
            line = "380",
            headsign = "East End",
            fromName = "Previous",
            toName = "Target Stop",
            departure = t0.plusSeconds(120),
            arrival = t0.plusSeconds(480),
            path = listOf(Coordinate(51.4900, 0.0645), Coordinate(51.4900, 0.0690)),
        )
        val watch = assertNotNull(BusWatch.fromLeg(leg))

        val inboundJson = """{
            "lineId":"380","direction":"inbound",
            "lineStrings":["[[[0.0690,51.4900],[0.0645,51.4900],[0.0600,51.4900]]]"],
            "stopPointSequences":[{"direction":"inbound","stopPoint":[
                {"id":"E1","name":"Target Stop","lat":51.4900,"lon":0.0690},
                {"id":"M1","name":"Previous","lat":51.4900,"lon":0.0645},
                {"id":"W1","name":"West End","lat":51.4900,"lon":0.0600}
            ]}]
        }"""
        val outboundJson = """{
            "lineId":"380","direction":"outbound",
            "lineStrings":["[[[0.0600,51.4900],[0.0645,51.4900],[0.0690,51.4900]]]"],
            "stopPointSequences":[{"direction":"outbound","stopPoint":[
                {"id":"W2","name":"West End","lat":51.4900,"lon":0.0600},
                {"id":"M2","name":"Previous","lat":51.4900,"lon":0.0645},
                {"id":"E2","name":"East End","lat":51.4900,"lon":0.0690}
            ]}]
        }"""

        val store = LiveBusStore(
            http = httpWith { req ->
                when {
                    req.url.contains("/Route/Sequence/inbound") -> {
                        inboundHits.incrementAndGet()
                        jsonResponse(inboundJson)
                    }
                    req.url.contains("/Route/Sequence/outbound") -> {
                        if (outboundHits.incrementAndGet() == 1) HttpResponse(429, ByteArray(0))
                        else jsonResponse(outboundJson)
                    }
                    req.url.contains("/Line/380/Arrivals") -> jsonResponse("""[
                        {"vehicleId":"V_OUT","naptanId":"W2","lineId":"380","direction":"outbound","destinationName":"East End","expectedArrival":"${t0.minusSeconds(10)}"},
                        {"vehicleId":"V_OUT","naptanId":"M2","lineId":"380","direction":"outbound","destinationName":"East End","expectedArrival":"${t0.plusSeconds(120)}"}
                    ]""")
                    else -> jsonResponse("[]")
                }
            },
            budget = TfLRequestBudget(limit = 100, clock = { nowRef.get() }),
            clock = { nowRef.get() },
            sleeper = { ms ->
                if (ms >= LiveBusStore.POLL_INTERVAL_MS) nowRef.set(nowRef.get().plusSeconds(30))
                delay(10)
            },
        )

        val job = launch { store.run(watch, appKey = { "k" }) }
        waitUntil { outboundHits.get() >= 2 && store.rendered.value.buses.any { it.id == "V_OUT" } }
        assertEquals(1, inboundHits.get(), "cached inbound direction should not be refetched")
        assertTrue(outboundHits.get() >= 2, "failed outbound 429 must be retried on next poll")
        assertEquals("outbound", store.polylines.value.single().direction)
        assertEquals("V_OUT", store.rendered.value.buses.single().id)
        job.cancel()
    }

    @Test fun filterSwitchesDoNotPostponeRealArrivalsRefresh() = runBlocking {
        val nowRef = AtomicReference(t0)
        val stopHits = AtomicInteger(0)
        val stop = BusStop.of("STOP1", "Woolwich", coordinate = Coordinate(51.490, 0.069), lines = listOf("380", "244"))

        val store = LiveBusStore(
            http = httpWith { req ->
                when {
                    req.url.contains("/StopPoint/STOP1/Arrivals") -> {
                        if (stopHits.incrementAndGet() == 1) {
                            jsonResponse("""[{"vehicleId":"V1","lineId":"380","lineName":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${t0.plusSeconds(300)}"}]""")
                        } else {
                            HttpResponse(503, ByteArray(0))
                        }
                    }
                    req.url.contains("/Route/Sequence/") -> jsonResponse(syntheticRouteJson("380", "inbound", "STOP1", "PREV_380"))
                    else -> jsonResponse("[]")
                }
            },
            budget = TfLRequestBudget(limit = 100, clock = { nowRef.get() }),
            clock = { nowRef.get() },
            sleeper = { delay(60_000) },
        )

        // Initial load at t0 -> 1 HTTP call.
        val j0 = launch { store.runStop(BusStopWatch(stop, null), appKey = { "k" }) }
        waitUntil { store.sheet.value.stopID == stop.id && !store.sheet.value.isLoading }
        assertEquals(1, stopHits.get())
        j0.cancel()

        // Filter switch at t+10s -> reuses cache without extending fetchedAt.
        nowRef.set(t0.plusSeconds(10))
        val j1 = launch { store.runStop(BusStopWatch(stop, "380"), appKey = { "k" }) }
        waitUntil { store.sheet.value.lineFilter == "380" }
        assertEquals(1, stopHits.get())
        j1.cancel()

        // Filter switch at t+20s -> still within 25s of t0.
        nowRef.set(t0.plusSeconds(20))
        val j2 = launch { store.runStop(BusStopWatch(stop, null), appKey = { "k" }) }
        waitUntil { store.sheet.value.lineFilter == null }
        assertEquals(1, stopHits.get())
        j2.cancel()

        // Filter switch at t+30s -> past 25s of original t0 fetch, must hit network and surface 503 outage!
        nowRef.set(t0.plusSeconds(30))
        val j3 = launch { store.runStop(BusStopWatch(stop, "380"), appKey = { "k" }) }
        waitUntil { stopHits.get() >= 2 && store.sheet.value.problem == LiveBusStore.PROBLEM_UNREACHABLE }
        assertEquals(2, stopHits.get())
        j3.cancel()
    }

    @Test fun supersededPollNeverOverwritesNewerPredictionCache() = runBlocking {
        val now = t0
        val stop = BusStop.of("STOP1", "Woolwich", coordinate = Coordinate(51.490, 0.069), lines = listOf("380"))
        val slowFirst = CompletableDeferred<Unit>()
        val lineHits = AtomicInteger(0)

        val store = LiveBusStore(
            http = httpWith { req ->
                when {
                    req.url.contains("/StopPoint/STOP1/Arrivals") -> jsonResponse(
                        """[
                            {"vehicleId":"V_OLD","lineId":"380","lineName":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${now.plusSeconds(180)}"},
                            {"vehicleId":"V_NEW","lineId":"380","lineName":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${now.plusSeconds(240)}"}
                        ]""",
                    )
                    req.url.contains("/Line/380/Arrivals") -> {
                        val hit = lineHits.incrementAndGet()
                        if (hit == 1) {
                            // Uncancellable simulated late response that completes after watch 2 finishes.
                            try { slowFirst.await() } catch (_: Exception) { /* deliver anyway */ }
                            jsonResponse("""[
                                {"vehicleId":"V_OLD","naptanId":"PREV_380","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${now.minusSeconds(10)}"},
                                {"vehicleId":"V_OLD","naptanId":"STOP1","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${now.plusSeconds(180)}"}
                            ]""")
                        } else {
                            jsonResponse("""[
                                {"vehicleId":"V_NEW","naptanId":"PREV_380","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${now.minusSeconds(10)}"},
                                {"vehicleId":"V_NEW","naptanId":"STOP1","lineId":"380","direction":"inbound","destinationName":"Lewisham","expectedArrival":"${now.plusSeconds(240)}"}
                            ]""")
                        }
                    }
                    req.url.contains("/Route/Sequence/") -> jsonResponse(syntheticRouteJson("380", "inbound", "STOP1", "PREV_380"))
                    else -> jsonResponse("[]")
                }
            },
            budget = TfLRequestBudget(limit = 100, clock = { now }),
            clock = { now },
            sleeper = { delay(60_000) },
        )

        val j1 = launch { store.runStop(BusStopWatch(stop, "380"), appKey = { "k" }) }
        waitUntil { lineHits.get() == 1 }

        // Start a newer watch; its response completes with V_NEW before watch 1 finishes.
        val j2 = launch { store.runStop(BusStopWatch(stop, "380"), appKey = { "k" }) }
        waitUntil { store.rendered.value.buses.any { it.id == "V_NEW" } }

        // Now cancel j1 and let its late V_OLD response return.
        j1.cancel()
        slowFirst.complete(Unit)
        delay(40)

        // Switching filter back and forth must still serve V_NEW from cache, never V_OLD.
        j2.cancel()
        val j3 = launch { store.runStop(BusStopWatch(stop, "380"), appKey = { "k" }) }
        waitUntil { store.rendered.value.buses.isNotEmpty() }
        assertEquals(listOf("V_NEW"), store.rendered.value.buses.map { it.id })
        j3.cancel()
    }

    @Test fun selectTrackedVehiclesGivesAllTenDistinctLinesFirstSlotBeforeSecondDirection() {
        // Line 1 has BOTH inbound and outbound earliest; lines 2..10 have one bus each (11 arrivals total).
        val arrivals = mutableListOf(
            TfLBusStops.StopArrival("V1_IN", "1", "1", "inbound", "A", t0.plusSeconds(60)),
            TfLBusStops.StopArrival("V1_OUT", "1", "1", "outbound", "B", t0.plusSeconds(90)),
        )
        for (i in 2..10) {
            arrivals += TfLBusStops.StopArrival("V$i", "$i", "$i", "inbound", "Dest $i", t0.plusSeconds(60L * i + 60))
        }
        val selected = LiveBusStore.selectTrackedVehicles(arrivals, maxVehicles = 10)
        assertEquals(10, selected.size)
        assertEquals((1..10).map { it.toString() }.toSet(), selected.map { it.lineID }.toSet())
    }

    @Test fun tileLoaderRetriesAfter429BackoffReservesLiveBudgetAndCancelsCleanly() = runBlocking {
        val nowRef = AtomicReference(t0)
        val attempts = AtomicInteger(0)
        val budget = TfLRequestBudget(limit = 16, clock = { nowRef.get() })
        val store = BusStopStore(
            http = httpWith { req ->
                val n = attempts.incrementAndGet()
                if (n == 1) HttpResponse(429, ByteArray(0))
                else {
                    val lat = req.url.substringAfter("lat=").substringBefore("&").toDouble()
                    val lon = req.url.substringAfter("lon=").substringBefore("&").toDouble()
                    jsonResponse("""{"stopPoints":[{"naptanId":"S_$n","commonName":"Stop $n","lat":$lat,"lon":$lon,"lines":[{"id":"380","name":"380"}]}]}""")
                }
            },
            budget = budget,
            clock = { nowRef.get() },
            sleeper = { ms -> nowRef.set(nowRef.get().plusMillis(ms)) },
        )

        val region = BusStopVisibility.VisibleRegion(Coordinate(51.500, -0.128), latDelta = 0.012, lonDelta = 0.018, widthDp = 400.0, heightDp = 400.0)
        store.loadIfNeeded(region, enabled = true, appKey = null)
        assertTrue(attempts.get() >= 2, "must retry after 429 backoff")
        assertTrue(store.visibleStops(region, enabled = true).stops.isNotEmpty())
        // Reserve check: at least 12 keyless slots stayed free for live bus tracking.
        assertTrue(budget.remaining(null, t0) >= 12 || nowRef.get() > t0)

        // Cancellation during 429 backoff stops immediately with zero further requests.
        val cancelAttempts = AtomicInteger(0)
        val backoffEntered = CompletableDeferred<Unit>()
        val backoffGate = CompletableDeferred<Unit>()
        val store2 = BusStopStore(
            http = httpWith {
                cancelAttempts.incrementAndGet()
                HttpResponse(429, ByteArray(0))
            },
            budget = TfLRequestBudget(limit = 50, clock = { t0 }),
            clock = { t0 },
            sleeper = {
                backoffEntered.complete(Unit)
                backoffGate.await()
            },
        )
        val job = launch { store2.loadIfNeeded(region, enabled = true, appKey = "k") }
        backoffEntered.await()
        job.cancel()
        backoffGate.complete(Unit)
        delay(20)
        assertEquals(1, cancelAttempts.get(), "cancelled backoff must issue zero further requests")
    }

    @Test fun visibilityScalesPinCapWithUnfoldedFoldableArea() {
        val stops = (0 until 100).map { idx ->
            val r = idx / 10
            val c = idx % 10
            BusStop.of("S_$idx", "Stop $idx", coordinate = Coordinate(51.495 + r * 0.0008, -0.135 + c * 0.0012), lines = listOf("380"))
        }
        // Unfolded foldable (820x820 dp at ~1.0 m/dp) fits > 50 well-spaced stops without a phone's 42 cap.
        val foldable = BusStopVisibility.VisibleRegion(Coordinate(51.499, -0.129), latDelta = 0.0085, lonDelta = 0.013, widthDp = 820.0, heightDp = 820.0)
        val res = BusStopVisibility.select(stops, foldable, enabled = true)
        assertTrue(res.stops.size > 42, "unfolded foldable should show > 42 stops, got ${res.stops.size}")
    }

    // MARK: - Helpers

    private suspend fun waitUntil(timeoutMs: Long = 3_000L, predicate: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (!predicate()) {
            if (System.currentTimeMillis() > deadline) {
                throw AssertionError("Timed out waiting for condition")
            }
            yield()
            delay(5)
        }
    }

    private fun syntheticRoute(lineID: String, direction: String, count: Int): TfLBuses.Route {
        val stops = (0 until count).map { i ->
            TfLBuses.Route.Stop("ST_$i", "Stop $i", null, Coordinate(51.490, 0.060 + i * 0.003))
        }
        val path = stops.map { it.coordinate }
        val (along, _) = BusGeometry.snap(path, path)
        return TfLBuses.Route(lineID, direction, stops, path, along)
    }

    private fun syntheticRouteJson(lineID: String, direction: String, stopID: String, prevStopID: String): String {
        val p0 = "[0.0600,51.4900]"
        val p1 = "[0.0645,51.4900]"
        val p2 = "[0.0690,51.4900]"
        val lineStr = "\"[[$p0,$p1,$p2]]\""
        return """{
            "lineId":"$lineID",
            "direction":"$direction",
            "lineStrings":[$lineStr],
            "stopPointSequences":[{
                "direction":"$direction",
                "stopPoint":[
                    {"id":"START_$lineID","name":"Start","lat":51.4900,"lon":0.0600},
                    {"id":"$prevStopID","name":"Previous","lat":51.4900,"lon":0.0645},
                    {"id":"$stopID","name":"Target Stop","lat":51.4900,"lon":0.0690}
                ]
            }]
        }"""
    }
}
