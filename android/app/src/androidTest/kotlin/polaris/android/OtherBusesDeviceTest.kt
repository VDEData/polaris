package polaris.android

import android.graphics.Bitmap
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import polaris.android.journey.LiveBusesCard
import polaris.android.results.RouteCard
import polaris.android.ui.PolarisTheme
import polaris.android.ui.polaris
import polaris.engine.BusReach
import polaris.engine.Coordinate
import polaris.engine.Journey
import polaris.engine.Leg
import polaris.engine.LegMode
import polaris.engine.LineColors
import polaris.engine.LiveBusStore
import polaris.engine.ProviderID
import polaris.engine.RouteOption
import polaris.engine.SourceTag
import polaris.engine.TfLBuses
import java.io.File
import java.io.FileOutputStream
import java.time.Instant

/** The results card and the live-bus card where several buses would do, on the closed screen and at 2.0x text. Nothing is sent. */
@RunWith(AndroidJUnit4::class)
class OtherBusesDeviceTest {
    @get:Rule val compose = createComposeRule()

    private val now = Instant.parse("2026-07-01T09:00:00Z")
    private val stop = Coordinate(51.4910, 0.0650)
    private fun red(line: String) = LineColors.color(line, LegMode.bus)

    private fun option(vararg others: String): RouteOption {
        fun at(minutes: Long) = now.plusSeconds(minutes * 60)
        val end = Coordinate(51.4910, 0.0850)
        val legs = listOf(
            Leg(mode = LegMode.walk, fromName = "Home", toName = "High Street", departure = at(1), arrival = at(6), path = listOf(Coordinate(51.49, 0.06), stop)),
            Leg(
                mode = LegMode.bus, line = "244", lineColor = red("244"), fromName = "High Street", toName = "North Greenwich", departure = at(6), arrival = at(18), path = listOf(stop, end),
                alternativeLines = others.mapIndexed { i, line ->
                    Leg.AlternativeLine(line, red(line), fromName = if (i == 0) "Belmarsh Road" else "High Street", start = stop, end = end)
                },
            ),
            Leg(mode = LegMode.tube, line = "Jubilee", lineColor = LineColors.color("Jubilee", LegMode.tube), fromName = "North Greenwich", toName = "Canary Wharf", departure = at(22), arrival = at(26), path = listOf(end, end)),
        )
        val journey = Journey(departure = at(1), arrival = at(26), legs = legs, sources = listOf(SourceTag(ProviderID.tfl, "Fastest")))
        return RouteOption(journey, otherDepartures = listOf(at(-5), at(9), at(14)), providers = listOf(ProviderID.tfl))
    }

    private fun bus(line: String, destination: String, minutes: Long, away: Int, yours: Boolean = false, from: TfLBuses.Route.Stop? = null) =
        LiveBusStore.ApproachingSummary("V$line$minutes", line, line, destination, now.plusSeconds(minutes * 60), away, isYours = yours, lineColor = red(line), otherStop = from)

    private fun show(night: Boolean, fontScale: Float) = compose.setContent {
        CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density, fontScale)) {
            PolarisTheme(night = night) {
                Column(
                    Modifier.fillMaxSize().background(polaris.paper).windowInsetsPadding(WindowInsets.safeDrawing).verticalScroll(rememberScrollState()).width(382.dp).padding(16.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    RouteCard(option("380"), isBest = true, isShown = false, reference = null, arriveBy = false, now = now, onClick = {})
                    RouteCard(option("380", "178", "96", "422"), isBest = false, isShown = false, reference = null, arriveBy = false, now = now, onClick = {})
                    LiveBusesCard(
                        approaching = listOf(
                            bus("380", "Belmarsh Prison", 3, 2, from = TfLBuses.Route.Stop("s", "Belmarsh Road", "G", stop)),
                            bus("244", "Abbey Wood", 6, 5, yours = true),
                            bus("178", "Woolwich Arsenal Station and Town Centre", 9, 8, yours = false),
                        ),
                        isLoading = false, problem = null, now = now, onTapBus = {}, line = "244", reach = BusReach.of(now.plusSeconds(300), run = 150.0, now = now), walkMinutes = 5,
                        // As narrow as it is beside the times and the rail on the journey's page.
                        modifier = Modifier.padding(start = 84.dp),
                    )
                }
            }
        }
    }

    @Test fun severalBusesOnOneCard() {
        show(night = false, fontScale = 1f)
        compose.onNode(hasContentDescription("244 or 380 and Jubilee", substring = true) and hasContentDescription("380 from Belmarsh Road", substring = true)).assertIsDisplayed()
        compose.onNode(hasContentDescription("244, 380, 178, 96 or 422 and Jubilee", substring = true)).assertExists()
        // 08:55 has gone.
        compose.onNode(hasContentDescription("08:55", substring = true)).assertDoesNotExist()
        compose.onNode(hasText("Run, 5\u00A0min walk")).assertExists()
        compose.onNode(hasText("2 stops away\u00A0· from Stop G")).assertExists()
        // The row is one thing to TalkBack, and its line is part of what it says.
        compose.onNode(hasText("380") and hasText("Belmarsh Prison") and hasClickAction()).assertExists()
        saveShot("20-other-buses")
    }

    @Test fun severalBusesOnOneCardAtTheLargestText() {
        show(night = true, fontScale = 2f)
        compose.onNode(hasText("Run, 5\u00A0min walk")).assertExists()
        saveShot("21-other-buses-large-text")
    }

    private fun saveShot(name: String) {
        val dir = File(InstrumentationRegistry.getInstrumentation().targetContext.getExternalFilesDir(null), "qa-shots")
        dir.mkdirs()
        // The drawn content itself: the screen can still be on its way to showing it.
        val shot: Bitmap = compose.onRoot().captureToImage().asAndroidBitmap()
        FileOutputStream(File(dir, "$name.png")).use { shot.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }
}
