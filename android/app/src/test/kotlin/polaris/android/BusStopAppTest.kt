package polaris.android

import polaris.android.app.AppGraph
import polaris.android.app.MemorySearchArchive
import polaris.android.map.ImageLruTracker
import polaris.android.map.PolarisBusLayers
import polaris.android.shell.BusStopPage
import polaris.engine.AppSettings
import polaris.engine.BusStop
import polaris.engine.Coordinate
import polaris.engine.FirstRun
import polaris.engine.GoogleUsage
import polaris.engine.HttpResponse
import polaris.engine.HttpTransport
import polaris.engine.InMemoryKeyValueStore
import polaris.engine.LiveBusStore
import polaris.engine.PlaceStore
import polaris.engine.SecretRead
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class BusStopAppTest {
    @Test fun busStopPageRoundTripsStopAndInitialLine() {
        val stop = BusStop.of(
            id = "490004872S",
            name = "Carronade Place",
            letter = "K",
            compass = "S",
            towards = "Woolwich",
            coordinate = Coordinate(51.4910, 0.0720),
            lines = listOf("244", "380", "472"),
            isTfL = true,
        )
        val page = BusStopPage(stop, initialLine = "380")
        val decoded = assertNotNull(page.stop)
        assertEquals(stop, decoded)
        assertEquals("380", page.initialLine)
    }

    @Test fun graphShowBusStopsDefaultsOnWithoutMarkingFirstRunUsed() {
        val kv = InMemoryKeyValueStore()
        val settings = AppSettings(preferences = kv)
        val graph = AppGraph(
            settings = settings,
            usage = GoogleUsage(kv),
            places = PlaceStore(kv),
            transport = HttpTransport { HttpResponse(200, "{}".toByteArray()) },
            archive = MemorySearchArchive(),
            locator = FakeLocator(),
        )
        assertTrue(graph.showBusStops.value)
        assertTrue(FirstRun.takeTurn(kv) { SecretRead.Absent })

        graph.setShowBusStops(false)
        assertFalse(graph.showBusStops.value)
        assertFalse(settings.showBusStops)
    }

    @Test fun busInterpolationGlidesNearbyAndTeleportsFarJumps() {
        val a = Coordinate(51.4900, 0.0700)
        val b = Coordinate(51.4910, 0.0700) // ~111 m north
        val far = Coordinate(51.5100, 0.0700) // ~2.2 km north
        val busNear = LiveBusStore.DrawnBus("V1", "380", "380", b, 0.0, "Lewisham", null, 2, false, false, false)
        val busFar = LiveBusStore.DrawnBus("V2", "380", "380", far, 0.0, "Lewisham", null, 5, false, false, false)

        val mid = PolarisBusLayers.interpolatePositions(mapOf("V1" to a, "V2" to a), listOf(busNear, busFar), 0.5)
        assertEquals(51.4905, mid["V1"]!!.latitude, 1e-6)
        assertEquals(far.latitude, mid["V2"]!!.latitude, 1e-6)
    }

    /** Zoomed out, the dot of the bus behind yours is left out rather than drawn over yours; zoomed in, both show. */
    @Test fun aDotOnYourBusIsLeftOut() {
        val stop = Coordinate(51.5300, -0.1200)
        val behind = Coordinate(51.5290, -0.1200)
        fun bus(id: String, at: Coordinate, yours: Boolean) = LiveBusStore.DrawnBus(id, "73", "73", at, 0.0, "", null, 2, yours, false, false, isDot = !yours)
        val buses = listOf(bus("yours", stop, true), bus("behind", behind, false))
        val at = buses.associate { it.id to it.coordinate }
        assertEquals(listOf("yours"), PolarisBusLayers.clearOfNamed(buses, at, 0.0001).map { it.id })
        assertEquals(listOf("yours", "behind"), PolarisBusLayers.clearOfNamed(buses, at, 0.00001).map { it.id })
        assertEquals(2, PolarisBusLayers.clearOfNamed(buses.map { it.copy(isDot = true) }, at, 0.0001).size, "with none named every dot shows")
        // Close in on the stop, the one behind is its line alone: only yours says when it's due.
        val close = PolarisBusLayers.clearOfNamed(buses.map { it.copy(isDot = false) }, at, 0.00001)
        assertEquals(listOf(true to false, false to false), close.map { it.saysDue to it.isDot })
    }

    /** The minutes under a bus just up the road from yours would print over your bus's number: they wait until there is room. */
    @Test fun anotherBussMinutesNeverCoverYourBus() {
        val yours = LiveBusStore.DrawnBus("yours", "476", "476", Coordinate(51.5300, -0.1200), 0.0, "", null, 2, true, false, false)
        fun next(up: Double, across: Double, heading: Double? = null) =
            yours.copy(id = "next", coordinate = Coordinate(51.5300 + up * 0.0001, -0.1200 + across * 0.00016), isYours = false, heading = heading)
        fun covers(bus: LiveBusStore.DrawnBus, scale: Double = 0.0001) = PolarisBusLayers.minutesCoverYours(bus, listOf(bus, yours), emptyMap(), scale)
        assertTrue(covers(next(up = 20.0, across = 25.0)))
        assertTrue(!covers(next(up = 20.0, across = 60.0)), "beside it")
        assertTrue(!covers(next(up = -20.0, across = 0.0)), "below it")
        assertTrue(!covers(next(up = 45.0, across = 0.0)), "well above it")
        assertTrue(covers(next(up = 35.0, across = 0.0, heading = 180.0)), "lower still under an arrow pointing down")
        assertTrue(!covers(next(up = 20.0, across = 25.0), scale = 0.00001), "zoomed in there is room for both")
        assertTrue(!covers(next(up = 20.0, across = 25.0).copy(isSelected = true)), "the one you tapped keeps its own")
        assertTrue(!covers(yours))
    }

    @Test fun imageLruCacheProtectsActiveStopImagesAcross300BusUpdates() {
        val tracker = ImageLruTracker(maxEntries = 32)
        val activeStops = setOf("bstop:K:1:0:1", "bstop:M:0:0:1", "bstop::0:0:1")
        tracker.setActive("stops", activeStops)
        for (k in activeStops) tracker.touchAndCollectEvictions(k)

        val evictedAll = mutableSetOf<String>()
        for (i in 1..300) {
            val key = "lbus:line$i:0:0:1"
            tracker.setActive("buses", setOf(key))
            evictedAll += tracker.touchAndCollectEvictions(key)
        }

        // Active stop keys must never be evicted, while old unused bus keys are evicted to keep RAM bounded.
        for (k in activeStops) {
            assertTrue(tracker.contains(k), "active stop image $k must survive bus badge churn")
            assertFalse(k in evictedAll, "active stop image $k must never be evicted")
        }
        assertTrue(tracker.size <= 32, "cache size must stay bounded, was ${tracker.size}")
    }

    /** A bus just short of its stop says when it's due over itself: the stop's ring and your dot are under it. */
    @Test fun aBusesMinutesGoOverItWhereItsStopIsUnderIt() {
        val stop = Coordinate(51.53, -0.12)
        val scale = 0.0001
        fun tier(up: Double, heading: Double?, at: Coordinate? = stop) = PolarisBusLayers.etaTier(Coordinate(51.53 + up * scale, -0.12), heading, at, scale)
        assertEquals(PolarisBusLayers.ETA_ABOVE, tier(25.0, 180.0), "coming down the map, its arrow is under it")
        assertEquals(PolarisBusLayers.ETA_ABOVE + 2, tier(0.0, 0.0), "clear of an arrow that points up")
        assertEquals(2, tier(80.0, 180.0))
        assertEquals(2, tier(25.0, 180.0, at = null), "a stop's own map keeps them under")
        // The same gap over the pill as under it.
        assertEquals(-(PolarisBusLayers.etaOffset(0) + 1.2f), PolarisBusLayers.etaOffset(PolarisBusLayers.ETA_ABOVE))
        assertEquals(6, PolarisBusLayers.ETA_TIERS.map(PolarisBusLayers::etaOffset).distinct().size)
    }

    @Test fun etaClearanceTierClearsSouthboundHeadingChevron() {
        assertEquals(0, PolarisBusLayers.etaClearanceTier(null))
        assertEquals(0, PolarisBusLayers.etaClearanceTier(0.0))
        assertEquals(0, PolarisBusLayers.etaClearanceTier(90.0))
        assertEquals(0, PolarisBusLayers.etaClearanceTier(270.0))
        assertEquals(1, PolarisBusLayers.etaClearanceTier(135.0))
        assertEquals(1, PolarisBusLayers.etaClearanceTier(225.0))
        assertEquals(2, PolarisBusLayers.etaClearanceTier(180.0))
        assertEquals(2, PolarisBusLayers.etaClearanceTier(-175.0))
    }
}
