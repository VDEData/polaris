package polaris.android

import android.content.Intent
import android.view.KeyEvent
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.ComposeTestRule
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import polaris.android.app.AppGraph
import polaris.android.app.Locator
import polaris.android.app.MemorySearchArchive
import polaris.android.settings.SetupScreen
import polaris.android.ui.PolarisTheme
import polaris.engine.AppSettings
import polaris.engine.BuildDefaults
import polaris.engine.Coordinate
import polaris.engine.GoogleUsage
import polaris.engine.HttpResponse
import polaris.engine.InMemoryKeyValueStore
import polaris.engine.InMemorySecretStore
import polaris.engine.NetworkStatusCache
import polaris.engine.PlaceStore

private fun ComposeTestRule.waitFor(matcher: androidx.compose.ui.test.SemanticsMatcher, timeout: Long = 5_000) =
    waitUntil(timeout) { onAllNodes(matcher).fetchSemanticsNodes().isNotEmpty() }

private fun ComposeTestRule.waitGone(matcher: androidx.compose.ui.test.SemanticsMatcher, timeout: Long = 5_000) =
    waitUntil(timeout) { onAllNodes(matcher).fetchSemanticsNodes().isEmpty() }

/**
 * Settings on a device, on the debug build's recorded answers and simulated key store (nothing is
 * sent, and nothing saved is read or written): each row opens its page, system back returns to the
 * list and then to the map, a page outlasts the activity being recreated, as on a rotation, and a
 * key lost for good is said where it is seen on opening.
 * Run it only with ANDROID_SERIAL set to an emulator, at a phone's size.
 */
@RunWith(AndroidJUnit4::class)
class SettingsDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()

    /** The key the system sends for back, to the window in front (Settings is a window over the map). */
    private fun back() = instrumentation.sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)

    private fun launch(): ActivityScenario<MainActivity> {
        val intent = Intent(instrumentation.targetContext, MainActivity::class.java)
            .putExtra("demo", "routes").putExtra("unreadableKey", true).putExtra("lostKey", true)
        return ActivityScenario.launch(intent)
    }

    private fun openSettings() {
        compose.waitFor(hasContentDescription("Settings"), 15_000)
        compose.onAllNodes(hasContentDescription("Settings")).onFirst().performClick()
        compose.waitFor(hasContentDescription("Close Settings"))
    }

    @Test fun eachRowOpensItsPageAndBackReturnsToTheListThenTheMap() {
        launch().use {
            openSettings()
            for (row in listOf("Route sources", "Keys and contact", "Alerts server")) {
                compose.onAllNodes(hasText(row) and hasContentDescription("Close Settings").not()).onFirst().performClick()
                compose.waitFor(hasContentDescription("Back to Settings"))
                compose.waitFor(hasText(row))
                back()
                compose.waitGone(hasContentDescription("Back to Settings"))
                compose.waitFor(hasContentDescription("Close Settings"))
            }
            back()
            compose.waitGone(hasContentDescription("Close Settings"))
            compose.waitFor(hasContentDescription("Search for where to go"))
        }
    }

    @Test fun theRowsSayWhatIsSetAndAnUnreadableKeyComesFirst() {
        launch().use {
            openSettings()
            // The simulated store's TfL key can't be read: the Keys row says so, not a count.
            compose.waitFor(hasText("TfL app key can't be read"))
            // The sources row says how many are asked.
            compose.waitUntil(5_000) {
                compose.onAllNodes(hasText(" of ", substring = true) and hasText(" on", substring = true)).fetchSemanticsNodes().isNotEmpty()
            }
        }
    }

    /** The notice comes in once the stores are read, above the first row: it must be in view, not scrolled above it. */
    @Test fun theLostKeyNoticeIsInViewOnOpening() {
        launch().use {
            openSettings()
            compose.waitFor(hasText("could no longer be read", substring = true))
            compose.waitForIdle()
            compose.onNode(hasText("could no longer be read", substring = true)).assertIsDisplayed()
        }
    }

    @Test fun anOpenPageOutlastsTheActivityBeingRecreated() {
        launch().use { scenario ->
            openSettings()
            compose.onAllNodes(hasText("Keys and contact")).onFirst().performClick()
            compose.waitFor(hasContentDescription("Back to Settings"))
            scenario.recreate()
            compose.waitFor(hasContentDescription("Back to Settings"), 15_000)
            compose.waitFor(hasText("TfL app key"))
            back()
            compose.waitFor(hasContentDescription("Close Settings"))
        }
    }
}

/**
 * First-run setup on a device, on its own in-memory stores: it still shows every item Settings
 * now splits over its pages, and its way out.
 */
@RunWith(AndroidJUnit4::class)
class SetupDeviceTest {
    @get:Rule val compose = createComposeRule()

    private object NoNetwork : polaris.engine.HttpTransport {
        override suspend fun send(request: polaris.engine.HttpRequest) = HttpResponse(404, ByteArray(0))
    }

    private object Nowhere : Locator {
        override val hasPermission = false
        override suspend fun current(): Coordinate? = null
        override fun last(): Coordinate? = null
    }

    @Test fun setupShowsEveryItemAndItsWayOut() {
        val kv = InMemoryKeyValueStore()
        val graph = AppGraph(
            AppSettings(InMemorySecretStore(), BuildDefaults(), kv), GoogleUsage(kv), PlaceStore(kv),
            NoNetwork, MemorySearchArchive(), Nowhere, networkCache = NetworkStatusCache(),
            background = CoroutineScope(SupervisorJob() + Dispatchers.Default),
        )
        compose.setContent { PolarisTheme(false) { SetupScreen(graph, night = false, onDone = {}) } }
        for (item in listOf("Google Routes API key", "TfL app key", "Contact for Transitous", "Alerts server")) {
            compose.waitFor(hasText(item, substring = true))
        }
        compose.waitFor(hasText("Start using Polaris"))
    }
}
