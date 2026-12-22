package polaris.android

import polaris.android.app.AppGraph
import polaris.android.app.MemorySearchArchive
import polaris.android.map.ImageLruTracker
import polaris.android.map.PolarisBusLayers
import polaris.android.shell.BusStopPage
import polaris.engine.AppSettings
import polaris.engine.BusMark
import polaris.engine.BusStop
import polaris.engine.BusTag
import polaris.engine.Coordinate
import polaris.engine.FirstRun
import polaris.engine.GoogleUsage
import polaris.engine.HttpResponse
import polaris.engine.HttpTransport
import polaris.engine.InMemoryKeyValueStore
import polaris.engine.LiveBusStore
import polaris.engine.PlaceStore
import polaris.engine.ScreenPoint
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

    /** Drawn where they were laid out: under a bus or over it, clear of its arrow, to the half dp. */
    @Test fun aBusesMinutesAreDrawnWhereTheirRoomIs() {
        val bus = ScreenPoint(200.0, 300.0)
        for (isAbove in listOf(false, true)) for (heading in listOf(null, 0.0, 135.0, 180.0, 300.0)) {
            val tier = PolarisBusLayers.etaTier(isAbove, heading)
            assertEquals(isAbove, tier >= PolarisBusLayers.ETA_ABOVE)
            assertEquals(BusTag.minutes(bus, isAbove, heading).top, 300 + PolarisBusLayers.etaOffset(tier) * BusTag.MINUTES_SIZE, 0.5, "$isAbove, $heading")
        }
        assertEquals(PolarisBusLayers.ETA_ABOVE, PolarisBusLayers.etaTier(isAbove = true, heading = 180.0), "coming down the map, its arrow is under it")
        assertEquals(PolarisBusLayers.ETA_ABOVE + 2, PolarisBusLayers.etaTier(isAbove = true, heading = 0.0), "clear of an arrow that points up")
        assertEquals(2, PolarisBusLayers.etaTier(isAbove = false, heading = 180.0))
        assertEquals(6, PolarisBusLayers.ETA_TIERS.map(PolarisBusLayers::etaOffset).distinct().size)
    }

    /** A tag's picture holds the tag, its line and the end of the line by the bus, wherever the tag is. */
    @Test fun aTagsPictureHoldsAllOfIt() {
        for (by in BusTag.asides(54.0)) for (from in listOf(ScreenPoint.zero, ScreenPoint(by.x / 3, by.y / 3))) {
            val box = PolarisBusLayers.tagBox(54.0, BusMark.Aside(by, from, hasDot = from == ScreenPoint.zero))
            assertTrue(box.holds(BusTag.aside(54.0, ScreenPoint.zero, by)) && box.holds(from), "$by from $from: $box")
        }
    }

    @Test fun minutesClearASouthboundBussArrow() {
        for ((tier, headings) in mapOf(0 to listOf(null, 0.0, 90.0, 270.0), 1 to listOf(135.0, 225.0), 2 to listOf(180.0, -175.0))) {
            for (heading in headings) assertEquals(tier, BusTag.arrowTier(heading), "$heading")
        }
    }
}
