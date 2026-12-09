package polaris.android

import androidx.compose.runtime.saveable.SaverScope
import androidx.lifecycle.SavedStateHandle
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import polaris.android.app.AppGraph
import polaris.android.app.MemorySearchArchive
import polaris.android.settings.SettingsNav
import polaris.android.settings.SettingsPage
import polaris.android.settings.SettingsRows
import polaris.android.settings.SettingsViewModel
import polaris.engine.AlertStore
import polaris.engine.AppSettings
import polaris.engine.BuildDefaults
import polaris.engine.GoogleUsage
import polaris.engine.InMemoryKeyValueStore
import polaris.engine.InMemorySecretStore
import polaris.engine.NetworkStatusCache
import polaris.engine.PlaceStore
import polaris.engine.ProviderID
import polaris.engine.SecretRead
import polaris.engine.SecretStore
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Settings as a list of rows over its pages, on the JVM: the open page is held one at a time and
 * back clears it, where you are is kept across a rotation, each row's value follows the stores, and the
 * alerts server's draft is held by the model, outlasting Android stopping the app as far as its
 * address goes, without its token ever reaching the saved state. What the screen draws (each
 * page's items, setup's four, the draft kept through a real page and back, back closing Settings
 * from the list) is checked on a device in `SettingsDeviceTest`.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class SettingsRowsTest {
    private val dispatcher = StandardTestDispatcher()

    @BeforeTest fun setUp() = Dispatchers.setMain(dispatcher)
    @AfterTest fun tearDown() = Dispatchers.resetMain()

    private class Rig(secrets: SecretStore, build: BuildDefaults, scope: CoroutineScope) {
        val kv = InMemoryKeyValueStore()
        val settings = AppSettings(secrets, build, kv)
        val graph = AppGraph(settings, GoogleUsage(kv), PlaceStore(kv), CountingTransport(), MemorySearchArchive(), FakeLocator(), networkCache = NetworkStatusCache(), background = scope)
    }

    private fun TestScope.rig(secrets: SecretStore = InMemorySecretStore(), build: BuildDefaults = BuildDefaults()) =
        Rig(secrets, build, CoroutineScope(SupervisorJob() + dispatcher))

    private fun TestScope.model(rig: Rig, handle: SavedStateHandle = SavedStateHandle()) =
        SettingsViewModel(handle, rig.graph, io = dispatcher).also { advanceUntilIdle() }

    @Test fun theNavHoldsOnePageAtATimeAndBackClearsIt() {
        for (page in SettingsPage.entries) {
            val nav = SettingsNav()
            assertNull(nav.open, "Settings opens on its list")
            nav.open(page)
            assertEquals(page, nav.open)
            nav.back()
            assertNull(nav.open, "back on a page: the list")
        }
        // One deep: a row picked while a page is open (wide, beside the list) takes its place, so back is still one step.
        val nav = SettingsNav()
        nav.open(SettingsPage.sources)
        nav.open(SettingsPage.server)
        assertEquals(SettingsPage.server, nav.open)
        nav.back()
        assertNull(nav.open)
    }

    @Test fun theOpenPageOutlastsARotation() {
        val scope = SaverScope { true }
        for (page in SettingsPage.entries + listOf(null)) {
            val nav = SettingsNav(page)
            val saved = with(SettingsNav.Saver) { scope.save(nav) }!!
            assertEquals(page, SettingsNav.Saver.restore(saved)!!.open)
        }
    }

    @Test fun routeSourcesSaysHowManyAreAskedAndCountsGoogleOnlyWithAKey() = runTest(dispatcher) {
        val rig = rig()
        assertNull(SettingsRows.sources(SettingsViewModel.Ui()), "nothing said before the stores are read")
        // Every switch on, but no Google key: Google's switch is off, so two of three.
        assertEquals(SettingsRows.Sources(2, 3), SettingsRows.sources(model(rig).ui.value))
        rig.settings.setGoogleKeyOverride("a-key")
        val withKey = model(rig)
        assertEquals(SettingsRows.Sources(3, 3), SettingsRows.sources(withKey.ui.value))
        withKey.setEnabled(ProviderID.tfl, false)
        assertEquals(SettingsRows.Sources(2, 3), SettingsRows.sources(withKey.ui.value), "a switch flipped on the page shows on the list at once")
    }

    @Test fun keysSaysWhatIsSetAndPutsAnUnreadableOneBeforeOneNotSaved() = runTest(dispatcher) {
        assertNull(SettingsRows.keys(SettingsViewModel.Ui()))
        assertEquals(SettingsRows.Keys.Set(0, 3), SettingsRows.keys(model(rig()).ui.value))
        // A key built into the app counts as set, as does one typed on the page.
        val built = model(rig(build = BuildDefaults(tflKey = "built-in")))
        assertEquals(SettingsRows.Keys.Set(1, 3), SettingsRows.keys(built.ui.value))
        built.type(SettingsViewModel.Item.google, "typed")
        built.flush(); advanceUntilIdle()
        assertEquals(SettingsRows.Keys.Set(2, 3), SettingsRows.keys(built.ui.value))
        // Saved but unreadable is said by name, ahead of the count.
        val locked = object : SecretStore {
            override fun read(account: String) = if (account == AppSettings.TFL) SecretRead.Unreadable else SecretRead.Absent
            override fun write(value: String, account: String) = true
        }
        assertEquals(SettingsRows.Keys.Unreadable(SettingsViewModel.Item.tfl), SettingsRows.keys(model(rig(secrets = locked)).ui.value))
        // A key the store wouldn't keep is said too.
        val refusing = object : SecretStore {
            override fun read(account: String) = SecretRead.Absent
            override fun write(value: String, account: String) = false
        }
        val refused = model(rig(secrets = refusing))
        refused.type(SettingsViewModel.Item.google, "not-kept")
        refused.flush(); advanceUntilIdle()
        assertEquals(SettingsRows.Keys.NotSaved(SettingsViewModel.Item.google), SettingsRows.keys(refused.ui.value))
        // Both at once: Google, first in order, not saved, and TfL's unreadable. The unreadable one is said.
        val lockedAndRefusing = object : SecretStore {
            override fun read(account: String) = if (account == AppSettings.TFL) SecretRead.Unreadable else SecretRead.Absent
            override fun write(value: String, account: String) = false
        }
        val both = model(rig(secrets = lockedAndRefusing))
        both.type(SettingsViewModel.Item.google, "not-kept")
        both.flush(); advanceUntilIdle()
        assertEquals(SettingsViewModel.KeyState.notSaved, both.ui.value.field(SettingsViewModel.Item.google).state)
        assertEquals(SettingsViewModel.KeyState.unreadable, both.ui.value.field(SettingsViewModel.Item.tfl).state)
        assertEquals(SettingsRows.Keys.Unreadable(SettingsViewModel.Item.tfl), SettingsRows.keys(both.ui.value))
    }

    @Test fun alertsServerSaysWhichServerOrThatAlertsAreOff() {
        assertNull(SettingsRows.server(AlertStore.State()), "not read yet: nothing said")
        assertEquals(SettingsRows.Server.None, SettingsRows.server(AlertStore.State(serverRead = true)))
        assertEquals(SettingsRows.Server.Unreadable, SettingsRows.server(AlertStore.State(serverRead = true, serverUnreadable = true)))
        assertEquals(SettingsRows.Server.BuiltIn("alerts.example.com"), SettingsRows.server(AlertStore.State(serverRead = true, configured = true, serverLabel = "alerts.example.com", serverIsBuiltIn = true)))
        assertEquals(SettingsRows.Server.Entered("mine.example.org"), SettingsRows.server(AlertStore.State(serverRead = true, configured = true, serverLabel = "mine.example.org")))
    }

    @Test fun aServerDraftIsHeldByTheModelButItsTokenNeverReachesTheSavedState() = runTest(dispatcher) {
        val rig = rig()
        val handle = SavedStateHandle()
        val model = model(rig, handle)
        assertNull(model.server.url, "nothing typed: the field shows the saved address")
        model.server.url = "https://mine.example.org"
        model.server.token = "TOKEN-SECRET"
        assertTrue(handle.keys().none { handle.get<Any?>(it)?.toString()?.contains("TOKEN-SECRET") == true }, "the token is never in the saved state")
        assertFalse("TOKEN-SECRET" in model.server.toString())
        // Android stopped the app: the address comes back, the token doesn't.
        val again = model(rig, handle)
        assertEquals("https://mine.example.org", again.server.url)
        assertEquals("", again.server.token)
        // Put to use as typed: the draft is spent, so the field goes back to the address as saved, tidied.
        again.server.url = "https://Mine.example.org/"
        again.server.token = "TOKEN-SECRET"
        again.useServer(again.server.url!!, again.server.token)
        // The store saves on its own IO thread, so wait for the answer rather than for this dispatcher to idle.
        assertEquals(SettingsViewModel.ServerStatus(), again.serverStatus.first { !it.busy })
        assertNull(again.server.url, "the field shows the saved address again")
        assertEquals("", again.server.token)
        assertEquals("https://mine.example.org", (rig.settings.enteredAlertsServer as AppSettings.EnteredServer.Saved).url)
        assertTrue(handle.keys().none { handle.get<Any?>(it)?.toString()?.contains("TOKEN-SECRET") == true })
    }
}
