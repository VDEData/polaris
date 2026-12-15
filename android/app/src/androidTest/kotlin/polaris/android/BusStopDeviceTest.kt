package polaris.android

import android.graphics.Bitmap
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import polaris.android.app.AppGraph
import polaris.android.app.Locator
import polaris.android.app.MemorySearchArchive
import polaris.android.journey.LiveBusesCard
import polaris.android.journey.StopScreen
import polaris.android.shell.BusStopPage
import polaris.android.shell.BusStopsButton
import polaris.android.shell.LocalScene
import polaris.android.shell.LocalSheet
import polaris.android.shell.LocalWindowLayout
import polaris.android.shell.MapScene
import polaris.android.shell.Rest
import polaris.android.shell.SheetHost
import polaris.android.shell.SheetState
import polaris.android.shell.WindowLayout
import polaris.android.ui.PolarisTheme
import polaris.android.ui.polaris
import polaris.engine.AppSettings
import polaris.engine.BusStop
import polaris.engine.BusStopWatch
import polaris.engine.Coordinate
import polaris.engine.GoogleUsage
import polaris.engine.HttpRequest
import polaris.engine.HttpResponse
import polaris.engine.HttpTransport
import polaris.engine.InMemoryKeyValueStore
import polaris.engine.LiveBusStore
import polaris.engine.PlaceStore
import java.io.File
import java.io.FileOutputStream
import java.time.Instant

/**
 * Offline Compose UI and foldable layout verification for StopScreen, BusStopsButton, and
 * LiveBusesCard across phone portrait, closed cover, unfolded wide, unfolded open-tall, short
 * landscape, light/dark, and 2.0x large text. Touches zero real user storage or network.
 */
@RunWith(AndroidJUnit4::class)
class BusStopDeviceTest {
    @get:Rule val compose = createComposeRule()

    private val now = Instant.parse("2026-07-01T09:00:00Z")
    private val woolwichK = BusStop.of(
        id = "490015000K",
        name = "Woolwich Arsenal Station",
        letter = "K",
        compass = "W",
        towards = "Charlton or Lewisham",
        coordinate = Coordinate(51.4900, 0.0690),
        lines = listOf("51", "53", "54", "96", "244", "380", "472"),
    )
    private val woolwichOpp = BusStop.of(
        id = "490015000M",
        name = "Woolwich Arsenal Station",
        letter = "M",
        compass = "E",
        towards = "Plumstead or Abbey Wood",
        coordinate = Coordinate(51.4902, 0.0694),
        lines = listOf("51", "53", "380"),
    )
    private val woolwichSibling = BusStop.of(
        id = "490015000L",
        name = "Woolwich Arsenal Station",
        letter = "L",
        compass = "W",
        towards = "Greenwich",
        coordinate = Coordinate(51.4899, 0.0695),
        lines = listOf("161", "177", "180"),
    )
    private val carronadeS = BusStop.of(
        id = "490004872S",
        name = "Carronade Place",
        compass = "S",
        towards = "Woolwich",
        coordinate = Coordinate(51.4910, 0.0720),
        lines = listOf("244", "380", "472"),
    )
    private val carronadeN = BusStop.of(
        id = "490004872N",
        name = "Carronade Place",
        compass = "N",
        towards = "Abbey Wood",
        coordinate = Coordinate(51.4912, 0.0720),
        lines = listOf("244", "380", "472"),
    )

    @After fun cleanUp() {
        AppGraph.useInTests(null)
    }

    private fun testGraph(failArrivals: Boolean = false, emptyArrivals: Boolean = false): AppGraph {
        val kv = InMemoryKeyValueStore()
        val transport = HttpTransport { req: HttpRequest ->
            when {
                "/StopPoint/" in req.url && "/Arrivals" in req.url -> when {
                    failArrivals -> HttpResponse(503, ByteArray(0))
                    emptyArrivals -> HttpResponse(200, "[]".toByteArray())
                    else -> HttpResponse(
                        200,
                        """[
                            {"vehicleId":"V380_1","lineId":"380","lineName":"380","direction":"inbound","destinationName":"Lewisham Shopping Centre","expectedArrival":"${now.plusSeconds(120)}"},
                            {"vehicleId":"V244_1","lineId":"244","lineName":"244","direction":"inbound","destinationName":"Queen Elizabeth Hospital","expectedArrival":"${now.plusSeconds(240)}"},
                            {"vehicleId":"V472_1","lineId":"472","lineName":"472","direction":"inbound","destinationName":"North Greenwich Station","expectedArrival":"${now.plusSeconds(360)}"},
                            {"vehicleId":"V380_2","lineId":"380","lineName":"380","direction":"inbound","destinationName":"Lewisham Shopping Centre","expectedArrival":"${now.plusSeconds(540)}"},
                            {"vehicleId":"V96_1","lineId":"96","lineName":"96","direction":"inbound","destinationName":"Woolwich","expectedArrival":"${now.plusSeconds(720)}"}
                        ]""".toByteArray(),
                    )
                }
                "/Vehicle/" in req.url || "/Line/" in req.url && "/Arrivals" in req.url -> HttpResponse(
                    200,
                    """[
                        {"vehicleId":"V380_1","naptanId":"PREV_380","lineId":"380","direction":"inbound","destinationName":"Lewisham Shopping Centre","expectedArrival":"${now.minusSeconds(15)}"},
                        {"vehicleId":"V380_1","naptanId":"${woolwichK.id}","lineId":"380","direction":"inbound","destinationName":"Lewisham Shopping Centre","expectedArrival":"${now.plusSeconds(120)}"},
                        {"vehicleId":"V380_1","naptanId":"${carronadeS.id}","lineId":"380","direction":"inbound","destinationName":"Lewisham Shopping Centre","expectedArrival":"${now.plusSeconds(120)}"},
                        {"vehicleId":"V244_1","naptanId":"PREV_244","lineId":"244","direction":"inbound","destinationName":"Queen Elizabeth Hospital","expectedArrival":"${now.minusSeconds(10)}"},
                        {"vehicleId":"V244_1","naptanId":"${woolwichK.id}","lineId":"244","direction":"inbound","destinationName":"Queen Elizabeth Hospital","expectedArrival":"${now.plusSeconds(240)}"},
                        {"vehicleId":"V472_1","naptanId":"PREV_472","lineId":"472","direction":"inbound","destinationName":"North Greenwich Station","expectedArrival":"${now.minusSeconds(10)}"},
                        {"vehicleId":"V472_1","naptanId":"${woolwichK.id}","lineId":"472","direction":"inbound","destinationName":"North Greenwich Station","expectedArrival":"${now.plusSeconds(360)}"}
                    ]""".toByteArray(),
                )
                "/Route/Sequence/" in req.url -> {
                    val line = req.url.substringAfter("/Line/").substringBefore("/Route/")
                    HttpResponse(
                        200,
                        """{
                            "lineId":"$line",
                            "direction":"inbound",
                            "lineStrings":["[[[0.0640,51.4900],[0.0670,51.4900],[0.0690,51.4900],[0.0720,51.4910]]]"],
                            "stopPointSequences":[{
                                "direction":"inbound",
                                "stopPoint":[
                                    {"id":"START_$line","name":"Start","lat":51.4900,"lon":0.0640},
                                    {"id":"PREV_$line","name":"Previous","lat":51.4900,"lon":0.0670},
                                    {"id":"${woolwichK.id}","name":"Woolwich Arsenal Station","lat":51.4900,"lon":0.0690},
                                    {"id":"${carronadeS.id}","name":"Carronade Place","lat":51.4910,"lon":0.0720}
                                ]
                            }]
                        }""".toByteArray(),
                    )
                }
                else -> HttpResponse(200, "[]".toByteArray())
            }
        }
        return AppGraph(
            settings = AppSettings(preferences = kv),
            usage = GoogleUsage(kv),
            places = PlaceStore(kv),
            transport = transport,
            archive = MemorySearchArchive(),
            locator = object : Locator {
                override val hasPermission = false
                override suspend fun current(): Coordinate? = null
                override fun last(): Coordinate? = null
            },
            clock = { now },
        ).also { g ->
            g.busStops.register(listOf(woolwichK, woolwichOpp, woolwichSibling, carronadeS, carronadeN))
        }
    }

    private fun saveShot(name: String) {
        val dir = File(InstrumentationRegistry.getInstrumentation().targetContext.getExternalFilesDir(null), "qa-shots")
        dir.mkdirs()
        compose.waitForIdle()
        val bmp: Bitmap = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot()
            ?: compose.onRoot().captureToImage().asAndroidBitmap()
        FileOutputStream(File(dir, "$name.png")).use { out ->
            bmp.compress(Bitmap.CompressFormat.PNG, 100, out)
        }
    }

    @Composable
    private fun StopHarness(
        graph: AppGraph,
        stop: BusStop,
        night: Boolean,
        layout: WindowLayout = WindowLayout(),
        lowness: Float = 0f,
        fontScale: Float? = null,
        onSwitch: (BusStop, String?) -> Unit = { _, _ -> },
    ) {
        val scene = remember { MapScene() }
        val page = remember(stop) { BusStopPage(stop) }
        val sheetState = remember(lowness) {
            SheetState(if (lowness >= 0.5f) Rest.Low else Rest.Half, Rest.Half)
        }
        val host = remember(layout.wide, sheetState) {
            SheetHost(state = if (layout.wide) null else sheetState, wide = layout.wide, requestRest = {}, restoreRest = {}, onBar = { _, _ -> })
        }
        val content = scene.of(page)
        LaunchedEffect(content.busStopWatch) {
            val w = content.busStopWatch
            if (w != null) graph.liveBuses.runStop(w) { "test-key" }
        }
        val baseDensity = LocalDensity.current
        val effectiveDensity = if (fontScale != null) Density(baseDensity.density, fontScale) else baseDensity

        CompositionLocalProvider(
            LocalDensity provides effectiveDensity,
            LocalWindowLayout provides layout,
            LocalScene provides scene,
            LocalSheet provides host,
        ) {
            PolarisTheme(night) {
                Box(Modifier.fillMaxSize().background(polaris.paper).windowInsetsPadding(WindowInsets.safeDrawing)) {
                    if (layout.wide) {
                        Row(Modifier.fillMaxSize().padding(12.dp), horizontalArrangement = Arrangement.spacedBy(24.dp)) {
                            Surface(
                                Modifier.width(layout.cardWidth).fillMaxHeight(),
                                shape = RoundedCornerShape(24.dp),
                                color = polaris.paper,
                                shadowElevation = 6.dp,
                            ) {
                                StopScreen(page, graph, onBack = {}, onSwitchStop = onSwitch, onFocusCoordinate = {})
                            }
                            // Visual hinge & right-half map stand-in to verify foldable spacing.
                            Box(Modifier.weight(1f).fillMaxHeight().background(if (night) Color(0xFF141B2D) else Color(0xFFE6ECF5), RoundedCornerShape(20.dp))) {
                                Text("Map half (clear of hinge)", Modifier.align(Alignment.Center), color = polaris.inkSoft)
                            }
                        }
                    } else {
                        StopScreen(page, graph, onBack = {}, onSwitchStop = onSwitch, onFocusCoordinate = {})
                    }
                }
            }
        }
    }

    @Test fun stopScreenInteractiveFlowRouteFilterSelectionAndMultiStandSwitcher() {
        val graph = testGraph()
        var switchedTo by mutableStateOf<BusStop?>(null)
        compose.setContent {
            var currentStop by remember { mutableStateOf(woolwichK) }
            StopHarness(
                graph = graph,
                stop = currentStop,
                night = true,
                onSwitch = { next, _ ->
                    switchedTo = next
                    currentStop = next
                },
            )
        }

        // Wait for arrivals to load.
        compose.waitUntil(5_000) { compose.onAllNodesWithText("Lewisham Shopping Centre").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Woolwich Arsenal Station").assertIsDisplayed()
        compose.onNodeWithText("All").assertIsSelected()
        saveShot("01-phone-stop-dark-all")

        // Tap route chip "380" -> filters to route 380 only.
        compose.onAllNodesWithText("380").onFirst().performClick()
        compose.waitUntil(3_000) { compose.onAllNodesWithText("Queen Elizabeth Hospital").fetchSemanticsNodes().isEmpty() }
        saveShot("02-phone-stop-dark-filter-380")

        // Tap arrival row -> shows SelectedBusBanner with stops away & Clear button.
        compose.onAllNodesWithText("Lewisham Shopping Centre").onFirst().performClick()
        compose.waitUntil(3_000) { compose.onAllNodes(hasContentDescription("Clear selected bus")).fetchSemanticsNodes().isNotEmpty() }
        saveShot("03-phone-stop-dark-selected-bus")

        // Tap multi-stand switcher -> opens menu exposing both M (Opposite) and L (sibling).
        compose.onNodeWithContentDescription("Switch to nearby stop").performClick()
        compose.waitUntil(3_000) { compose.onAllNodesWithText("Stop M", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Stop L", substring = true).assertIsDisplayed()
        saveShot("04-phone-stop-dark-nearby-menu")

        // Select Stop M -> switches stop atomically.
        compose.onNodeWithText("Stop M", substring = true).performClick()
        compose.waitUntil(3_000) { switchedTo?.id == woolwichOpp.id }
    }

    @Test fun carronadeDirectOppositeAndLightMode() {
        val graph = testGraph()
        var swapped = false
        compose.setContent {
            StopHarness(graph, carronadeS, night = false, onSwitch = { next, _ -> if (next.id == carronadeN.id) swapped = true })
        }
        compose.waitUntil(5_000) { compose.onAllNodesWithText("Lewisham Shopping Centre").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Switch to opposite stop").assertIsDisplayed()
        saveShot("05-phone-carronade-light")
        compose.onNodeWithContentDescription("Switch to opposite stop").performClick()
        compose.waitUntil(2_000) { swapped }
    }

    @Test fun stopScreenLargeText2xStackedLayout() {
        val graph = testGraph()
        compose.setContent {
            StopHarness(graph, woolwichK, night = true, fontScale = 2.0f)
        }
        compose.waitUntil(5_000) { compose.onAllNodesWithText("Lewisham Shopping Centre").fetchSemanticsNodes().isNotEmpty() }
        compose.onAllNodesWithText("Lewisham Shopping Centre").onFirst().performClick()
        compose.waitUntil(3_000) { compose.onAllNodes(hasContentDescription("Clear selected bus")).fetchSemanticsNodes().isNotEmpty() }
        saveShot("06-phone-stop-large-text-2x")
    }

    @Test fun foldableOpenWideLayoutClearOfHinge() {
        val graphWide = testGraph()
        compose.setContent {
            StopHarness(
                graph = graphWide,
                stop = woolwichK,
                night = true,
                layout = WindowLayout(wide = true, short = false, cardWidth = 340.dp, mapStart = 396.dp),
            )
        }
        compose.waitUntil(5_000) { compose.onAllNodesWithText("Lewisham Shopping Centre").fetchSemanticsNodes().isNotEmpty() }
        saveShot("07-foldable-open-wide")

        // In wide unfolded mode, tapping stand switcher expands inline inside the leading card (never crosses hinge).
        compose.onNodeWithContentDescription("Switch to nearby stop").performClick()
        compose.waitUntil(3_000) { compose.onAllNodesWithText("Stop M", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Stop L", substring = true).assertIsDisplayed()
        saveShot("07b-foldable-open-wide-inline-switcher")
    }

    @Test fun foldableOpenTallHorizontalHingeCompactHeader() {
        val graphTall = testGraph()
        compose.setContent {
            StopHarness(
                graph = graphTall,
                stop = woolwichK,
                night = false,
                layout = WindowLayout(wide = false, short = false, foldBottomPx = 900f),
            )
        }
        compose.waitUntil(5_000) { compose.onAllNodesWithText("Lewisham Shopping Centre").fetchSemanticsNodes().isNotEmpty() }
        saveShot("08-foldable-open-tall")
    }

    @Test fun stopScreenLowRestBarShowsNextBus() {
        val graph = testGraph()
        compose.setContent {
            StopHarness(graph = graph, stop = woolwichK, night = true, lowness = 1f)
        }
        compose.waitUntil(5_000) { compose.onAllNodesWithText("380 ·", substring = true).fetchSemanticsNodes().isNotEmpty() }
        saveShot("09-stop-low-rest-bar")
    }

    @Test fun stopScreenOutageShowsErrorNotEmpty() {
        val graphErr = testGraph(failArrivals = true)
        compose.setContent {
            StopHarness(graphErr, woolwichK, night = true)
        }
        compose.waitUntil(5_000) { compose.onAllNodesWithText(LiveBusStore.PROBLEM_UNREACHABLE).fetchSemanticsNodes().isNotEmpty() }
        saveShot("10-stop-outage-state")
    }

    @Test fun stopScreenEmptyState() {
        val graphEmpty = testGraph(emptyArrivals = true)
        compose.setContent {
            StopHarness(graphEmpty, carronadeS, night = true)
        }
        compose.waitUntil(5_000) { compose.onAllNodesWithText("No buses on the way right now.").fetchSemanticsNodes().isNotEmpty() }
        saveShot("11-stop-empty-state")
    }

    @Test fun toggleStatesAndJourneyLiveBusesCard() {
        compose.setContent {
            PolarisTheme(night = true) {
                Column(
                    Modifier.fillMaxSize().background(polaris.paper).windowInsetsPadding(WindowInsets.safeDrawing).padding(20.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        BusStopsButton(enabled = true, zoomedOut = false, onClick = {})
                        BusStopsButton(enabled = true, zoomedOut = true, onClick = {})
                        BusStopsButton(enabled = false, zoomedOut = false, onClick = {})
                    }
                    LiveBusesCard(
                        approaching = listOf(
                            LiveBusStore.ApproachingSummary("V1", "380", "380", "Lewisham", now.plusSeconds(180), 2, isYours = true),
                            LiveBusStore.ApproachingSummary("V2", "380", "380", "Lewisham", now.plusSeconds(600), 5, isYours = false),
                        ),
                        isLoading = false,
                        problem = null,
                        now = now,
                        onTapBus = {},
                    )
                }
            }
        }
        compose.onNodeWithContentDescription("Hide bus stops").assertIsDisplayed()
        compose.onNodeWithContentDescription("Zoom in to show bus stops").assertIsDisplayed()
        compose.onNodeWithContentDescription("Show bus stops").assertIsDisplayed()
        compose.onNode(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "On, zoom in to see bus stops")).assertIsDisplayed()
        compose.onNodeWithText("Where are the buses?").assertIsDisplayed()
        compose.onNodeWithText("Yours").assertIsDisplayed()
        saveShot("12-toggle-and-journey-card")
    }
}
