package polaris.android

import android.content.Intent
import android.view.KeyEvent
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasAnyDescendant
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.isDialog
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasScrollToNodeAction
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.ComposeTestRule
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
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
import polaris.engine.SecretRead
import polaris.engine.SecretStore

private fun ComposeTestRule.waitFor(matcher: androidx.compose.ui.test.SemanticsMatcher, timeout: Long = 5_000) =
    waitUntil(timeout) { onAllNodes(matcher).fetchSemanticsNodes().isNotEmpty() }

private fun ComposeTestRule.waitGone(matcher: androidx.compose.ui.test.SemanticsMatcher, timeout: Long = 5_000) =
    waitUntil(timeout) { onAllNodes(matcher).fetchSemanticsNodes().isEmpty() }

/** Nothing is sent: every request is answered "not found". */
private object NoNetwork : polaris.engine.HttpTransport {
    override suspend fun send(request: polaris.engine.HttpRequest) = HttpResponse(404, ByteArray(0))
}

private object Nowhere : Locator {
    override val hasPermission = false
    override suspend fun current(): Coordinate? = null
    override fun last(): Coordinate? = null
}

/**
 * A key store kept in memory for one test: [unreadable] accounts read as saved but unreadable (as
 * the Keystore does when it is locked), [refused] ones are never kept, and [lost] ones were lost
 * for good, until the notice is seen.
 */
private class TestStore(
    private val unreadable: Set<String> = emptySet(),
    private val refused: Set<String> = emptySet(),
    lost: Set<String> = emptySet(),
) : SecretStore {
    private val memory = InMemorySecretStore()
    @Volatile private var lost = lost
    override fun read(account: String) = if (account in unreadable) SecretRead.Unreadable else memory.read(account)
    override fun write(value: String, account: String) = account !in refused && memory.write(value, account)
    override fun lostAccounts() = lost
    override fun acknowledgeLost() { lost = emptySet() }
}

/**
 * Settings on a device, in the app's own window, on a graph each test builds for itself: its key
 * store and everything else kept in memory, no keys built in, and nothing sent. Each row opens
 * its page, system back returns to the list and then to the map, a page outlasts the activity
 * being recreated, as on a rotation, and a key lost for good is said where it is seen on opening.
 * Run it only with ANDROID_SERIAL set to an emulator, at a phone's size.
 */
@RunWith(AndroidJUnit4::class)
class SettingsDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()

    /** The graph this process had before (another test's, or none), put back afterwards. */
    private var before: AppGraph? = null

    @Before fun keepTheProcessGraph() { before = AppGraph.cached() }

    @After fun putItBack() = AppGraph.useInTests(before)

    /** The key the system sends for back, to the window in front (Settings is a window over the map). */
    private fun back() = instrumentation.sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)

    /** The app on this test's own graph, over [store]. */
    private fun launch(store: SecretStore = TestStore()): ActivityScenario<MainActivity> {
        val kv = InMemoryKeyValueStore()
        AppGraph.useInTests(
            AppGraph(
                AppSettings(store, BuildDefaults(), kv), GoogleUsage(kv), PlaceStore(kv),
                NoNetwork, MemorySearchArchive(), Nowhere, networkCache = NetworkStatusCache(),
                background = CoroutineScope(SupervisorJob() + Dispatchers.Default), secrets = store,
            ),
        )
        return ActivityScenario.launch(Intent(instrumentation.targetContext, MainActivity::class.java))
    }

    private fun openSettings() {
        compose.waitFor(hasContentDescription("Settings"), 15_000)
        compose.onAllNodes(hasContentDescription("Settings")).onFirst().performClick()
        compose.waitFor(hasContentDescription("Close Settings"))
    }

    private fun field(label: String) = hasSetTextAction() and hasText(label, substring = true)

    private fun openPage(row: String) {
        compose.onAllNodes(hasText(row) and hasContentDescription("Close Settings").not()).onFirst().performClick()
        compose.waitFor(hasContentDescription("Back to Settings"))
    }

    /** The page's own back arrow (system back would first take the keyboard down). */
    private fun pageBack() {
        compose.onNode(hasContentDescription("Back to Settings") and hasClickAction()).performClick()
        compose.waitFor(hasContentDescription("Close Settings"))
        compose.waitGone(hasContentDescription("Back to Settings"))
    }

    /**
     * The open page's list, the one holding [first], from its top to its end, most of a screenful
     * at a time (a lazy list draws only what is near view), with [check] at each stop.
     */
    private fun throughThePage(first: SemanticsMatcher, check: () -> Unit) {
        val id = compose.onNode(hasScrollToIndexAction() and hasAnyAncestor(isDialog()) and hasAnyDescendant(first)).fetchSemanticsNode().id
        val list = compose.onNode(SemanticsMatcher("the page's list") { it.id == id })
        repeat(30) {
            compose.waitForIdle()
            check()
            val node = list.fetchSemanticsNode()
            val range = node.config[SemanticsProperties.VerticalScrollAxisRange]
            if (range.value() >= range.maxValue()) return
            list.performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, node.size.height * 0.7f) }
        }
        throw AssertionError("The page's list never reached its end")
    }

    /** Each page draws its own items and none of another's, anywhere down its list (setup, which draws them all, is below). */
    @Test fun eachRowOpensItsPageAndBackReturnsToTheListThenTheMap() {
        val keys = listOf("Google Routes API key", "TfL app key", "Contact for Transitous")
        val server = listOf("Alerts server address", "Server token")
        val drawn = mapOf(
            "Route sources" to (listOf("Google", "TfL", "Transitous", "Deep search") to keys + server),
            "Keys and contact" to (keys to server),
            "Alerts server" to (server to keys),
        )
        launch().use {
            openSettings()
            for ((row, items) in drawn) {
                openPage(row)
                compose.waitFor(hasText(row))
                val (shown, absent) = items
                val matcher = { item: String -> if (row == "Route sources") hasText(item) else field(item) }
                compose.waitFor(matcher(shown.first()))
                val seen = mutableSetOf<String>()
                throughThePage(matcher(shown.first())) {
                    seen += shown.filter { compose.onAllNodes(matcher(it)).fetchSemanticsNodes().isNotEmpty() }
                    for (item in absent) compose.onAllNodes(field(item)).assertCountEquals(0)
                }
                assertEquals("drawn on $row", shown.toSet(), seen)
                back()
                compose.waitGone(hasContentDescription("Back to Settings"))
                compose.waitFor(hasContentDescription("Close Settings"))
            }
            back()
            compose.waitGone(hasContentDescription("Close Settings"))
            compose.waitFor(hasContentDescription("Search for where to go"))
        }
    }

    /** Google, first among the keys, typed but refused by the store; TfL's saved but unreadable: the row names TfL's. */
    @Test fun theRowsSayWhatIsSetAndAnUnreadableKeyComesBeforeOneNotSaved() {
        launch(TestStore(unreadable = setOf(AppSettings.TFL), refused = setOf(AppSettings.GOOGLE))).use {
            openSettings()
            compose.waitFor(hasText("TfL app key can't be read"))
            // The sources row says how many are asked.
            compose.waitUntil(5_000) {
                compose.onAllNodes(hasText(" of ", substring = true) and hasText(" on", substring = true)).fetchSemanticsNodes().isNotEmpty()
            }
            openPage("Keys and contact")
            compose.onNode(field("Google Routes API key")).performTextInput("typed-key")
            compose.waitFor(hasText("Couldn't save that", substring = true))
            pageBack()
            compose.waitFor(hasText("TfL app key can't be read"))
            compose.onAllNodes(hasText("wasn't saved", substring = true)).assertCountEquals(0)
        }
    }

    /** The notice comes in once the stores are read, above the first row: it must be in view, not scrolled above it. */
    @Test fun theLostKeyNoticeIsInViewOnOpening() {
        launch(TestStore(lost = setOf(AppSettings.GOOGLE))).use {
            openSettings()
            compose.waitFor(hasText("could no longer be read", substring = true))
            compose.waitForIdle()
            compose.onNode(hasText("could no longer be read", substring = true)).assertIsDisplayed()
        }
    }

    /** What is typed on Alerts server is kept by Settings, not the page: back to the list and in again, it is still there. */
    @Test fun aServerDraftOutlastsGoingBackToTheList() {
        launch().use {
            openSettings()
            openPage("Alerts server")
            compose.onNode(field("Alerts server address")).performTextInput("https://mine.example.org")
            compose.onNode(field("Server token")).performTextInput("draft-token")
            pageBack()
            openPage("Alerts server")
            compose.waitFor(field("Alerts server address") and hasText("https://mine.example.org"))
            // The token's field is masked; its Show button is there only while it holds text.
            compose.waitFor(hasText("Show") and hasClickAction())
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

    @Test fun setupShowsEveryItemAndItsWayOut() {
        val kv = InMemoryKeyValueStore()
        val graph = AppGraph(
            AppSettings(InMemorySecretStore(), BuildDefaults(), kv), GoogleUsage(kv), PlaceStore(kv),
            NoNetwork, MemorySearchArchive(), Nowhere, networkCache = NetworkStatusCache(),
            background = CoroutineScope(SupervisorJob() + Dispatchers.Default),
        )
        compose.setContent { PolarisTheme(false) { SetupScreen(graph, night = false, onDone = {}) } }
        // All four fields are drawn, each reached by scrolling the one page.
        for (item in listOf("Google Routes API key", "TfL app key", "Contact for Transitous", "Alerts server address", "Server token")) {
            val field = hasSetTextAction() and hasText(item, substring = true)
            compose.onNode(hasScrollToNodeAction()).performScrollToNode(field)
            compose.onNode(field).assertExists()
        }
        compose.waitFor(hasText("Start using Polaris"))
    }
}

/**
 * The alerts server's fields after "Use this server", in setup (the same fields as Settings' page),
 * on a graph kept in memory with no alerts, so using a server sends nothing.
 */
@RunWith(AndroidJUnit4::class)
class AlertServerFieldDeviceTest {
    @get:Rule val compose = createComposeRule()

    private val address = hasSetTextAction() and hasText("Alerts server address", substring = true)
    private val token = hasSetTextAction() and hasText("Server token", substring = true)
    private val typing = hasText("Not in use yet", substring = true)
    private val tokenSaved = hasText("Saved on this phone", substring = true)
    private val remove = hasClickAction() and (hasText("Remove this server") or hasText("Use the built-in server"))

    private fun show(secrets: InMemorySecretStore, build: BuildDefaults = BuildDefaults()): AppSettings {
        val kv = InMemoryKeyValueStore()
        val settings = AppSettings(secrets, build, kv)
        val graph = AppGraph(
            settings, GoogleUsage(kv), PlaceStore(kv),
            NoNetwork, MemorySearchArchive(), Nowhere, networkCache = NetworkStatusCache(),
            background = CoroutineScope(SupervisorJob() + Dispatchers.Default),
        )
        compose.setContent { PolarisTheme(false) { SetupScreen(graph, night = false, onDone = {}) } }
        compose.onNode(hasScrollToNodeAction()).performScrollToNode(token)
        return settings
    }

    private fun use(typed: String, appToken: String) {
        compose.onNode(address).performTextReplacement(typed)
        compose.onNode(token).performTextInput(appToken)
        compose.onNode(hasScrollToNodeAction()).performScrollToNode(hasText("Use this server"))
        compose.onNode(hasText("Use this server") and hasClickAction()).performClick()
    }

    /** The store tidies the address; the server's name doesn't change, and the field must still read as saved. */
    @Test fun theAddressReadsAsSavedAfterUseEvenWhenItsNameIsUnchanged() {
        val settings = show(InMemorySecretStore().apply {
            write(polaris.engine.AlertServer.encodeRecord("https://mine.example.org", "old"), polaris.engine.AlertServer.ACCOUNT)
        })
        compose.waitFor(address and hasText("https://mine.example.org"))
        use("https://Mine.example.org/", "new")
        compose.waitUntil(5_000) { (settings.enteredAlertsServer as? AppSettings.EnteredServer.Saved)?.token == "new" }
        compose.waitFor(tokenSaved)
        // The saved address is read off the main thread after the token's state changes: wait for the field to follow.
        compose.waitFor(address and hasText("https://mine.example.org"))
        compose.waitGone(typing)
    }

    /** From the built-in server to an entered one of the same name: the entered one is shown as saved, with its Remove. */
    @Test fun anEnteredServerNamedLikeTheBuiltInOneShowsAsSaved() {
        val settings = show(InMemorySecretStore(), BuildDefaults(alertsUrl = "https://mine.example.org", alertsToken = "built"))
        compose.waitFor(hasText("Using the built-in server", substring = true))
        use("https://mine.example.org", "mine")
        compose.waitUntil(5_000) { settings.enteredAlertsServer is AppSettings.EnteredServer.Saved }
        compose.waitFor(tokenSaved)
        compose.onNode(hasScrollToNodeAction()).performScrollToNode(remove)
        compose.onNode(remove).assertExists()
        compose.onAllNodes(typing).assertCountEquals(0)
    }
}
