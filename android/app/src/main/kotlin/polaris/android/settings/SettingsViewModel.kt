package polaris.android.settings

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import polaris.android.app.AppGraph
import polaris.engine.AppSettings
import polaris.engine.Appearance
import polaris.engine.Contact
import polaris.engine.ProviderID
import java.time.Instant

/**
 * Settings and first-run setup: the same values, each kept in one place (keys and the contact
 * Keystore-sealed through [AppSettings], the rest in preferences), so the two screens are two views
 * of it, as on iOS. Keys are saved as they are typed, as on iOS, off the main thread and one at a
 * time, each write taking the latest text, so the stored value is always the last one typed. Saves
 * run on the app's scope, so leaving the screen never cancels one. A typed key is never put in the
 * saved instance state (it would sit there unsealed); only the contact is.
 *
 * What a field shows when it opens comes from one read of the store. A key saved but unreadable
 * right now shows as that, never as an empty field, and a blank field over it never deletes it
 * (the engine refuses); typing a new key replaces it. Nothing here sends a request.
 */
class SettingsViewModel(
    private val handle: SavedStateHandle,
    private val graph: AppGraph,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    /** Where saves run, on its own dispatcher (the app's IO scope): one typed just before leaving still lands. */
    private val saves: kotlinx.coroutines.CoroutineScope = graph.background,
) : ViewModel() {
    enum class Item(val account: String) { google(AppSettings.GOOGLE), tfl(AppSettings.TFL), contact(AppSettings.CONTACT) }

    /** What a key's field says under it. */
    enum class KeyState { builtIn, notSet, saved, unreadable, notSaved }

    data class Field(val text: String = "", val state: KeyState = KeyState.notSet) {
        /** Never the key itself in a log or a crash report. */
        override fun toString() = "Field(${if (text.isEmpty()) "empty" else "redacted"}, $state)"
    }

    data class Ui(
        val loaded: Boolean = false,
        val appearance: Appearance = Appearance.system,
        val enabled: Map<ProviderID, Boolean> = emptyMap(),
        val deepSearch: Boolean = true,
        val googleUsed: Int = 0,
        val fields: Map<Item, Field> = emptyMap(),
        /** Accounts whose saved value was lost for good, until the person has seen the notice. */
        val lost: Set<String> = emptySet(),
        /** Google can be asked: a key is entered or built in (its switch means nothing without one). */
        val googleUsable: Boolean = false,
        /** Google's entered key is saved but can't be read now (not the same as having none). */
        val googleUnreadable: Boolean = false,
    ) {
        override fun toString() = "Ui(loaded=$loaded, appearance=$appearance, fields=$fields)"

        fun field(item: Item) = fields[item] ?: Field()
        /** The typed contact is used only if it's an email or web address. */
        val contactInvalid: Boolean get() = field(Item.contact).text.isNotBlank() && Contact.valid(field(Item.contact).text) == null
    }

    private val settings get() = graph.settings
    private val _ui = MutableStateFlow(Ui())
    val ui: StateFlow<Ui> = _ui.asStateFlow()

    private val writes = Mutex()
    /** The text waiting to be written per item; each write takes the latest. */
    private val pending = java.util.concurrent.ConcurrentHashMap<Item, String>()

    init {
        viewModelScope.launch {
            // Reading the Keystore can take a moment: off the main thread, once.
            val read = withContext(io) {
                Ui(
                    loaded = true,
                    appearance = settings.appearance,
                    enabled = ProviderID.entries.filter { it != ProviderID.apple }.associateWith { settings.isEnabled(it) },
                    deepSearch = settings.deepSearch,
                    googleUsed = graph.usage.allowance.usedThisMonth(Instant.now()),
                    fields = Item.entries.associateWith { item -> fieldFor(item) },
                    lost = settings.lostSecrets,
                    googleUsable = googleUsable(),
                    googleUnreadable = settings.readKeys().google == AppSettings.Key.Unreadable,
                )
            }
            _ui.update { read }
            // The contact as typed before Android stopped the app wins over what was read, and is
            // saved again, so the field never says "Saved" over text the store doesn't hold (keys
            // are never kept in the saved state and are read back from the store).
            // A blank is never brought back as typed text: it would delete what the store holds without Remove.
            handle.get<String>(Item.contact.name)?.takeIf { it.isNotBlank() }?.let { typed -> if (typed != read.field(Item.contact).text) type(Item.contact, typed) }
        }
    }

    private fun fieldFor(item: Item): Field {
        val field = when (item) {
            Item.google -> settings.googleKeyField
            Item.tfl -> settings.tflKeyField
            Item.contact -> settings.contactField
        }
        return when (field) {
            is AppSettings.SecretField.Entered -> Field(field.text, KeyState.saved)
            AppSettings.SecretField.Unreadable -> Field("", KeyState.unreadable)
            AppSettings.SecretField.Empty -> Field("", if (builtIn(item)) KeyState.builtIn else KeyState.notSet)
        }
    }

    private fun builtIn(item: Item) = when (item) {
        Item.google -> settings.hasBuiltInGoogleKey
        Item.tfl -> settings.hasBuiltInTfLKey
        Item.contact -> false
    }

    private fun googleUsable() = (settings.readKeys().google as? AppSettings.Key.Use)?.value != null

    // Choices are written off the main thread, one at a time in the order tapped (setEnabled
    // rewrites the whole switched-off set, so two quick switches must not interleave); the screen
    // shows them at once. Their controls are enabled only once the stores have been read, so a tap
    // is never overwritten by that read.
    fun setAppearance(appearance: Appearance) {
        graph.appearance.value = appearance
        _ui.update { it.copy(appearance = appearance) }
        write { settings.appearance = appearance }
    }

    fun setEnabled(provider: ProviderID, enabled: Boolean) {
        _ui.update { it.copy(enabled = it.enabled + (provider to enabled)) }
        write { settings.setEnabled(provider, enabled) }
    }

    fun setDeepSearch(on: Boolean) {
        _ui.update { it.copy(deepSearch = on) }
        write { settings.deepSearch = on }
    }

    /** Ordered: each write waits for the one before, under the same lock as keys. */
    private val order = Channel<suspend () -> Unit>(Channel.UNLIMITED)
    init {
        saves.launch { for (job in order) writes.withLock { job() } }
    }
    private fun write(job: suspend () -> Unit) {
        val done = kotlinx.coroutines.CompletableDeferred<Unit>()
        // After the page has gone the channel is closed: nothing to wait for, so flush() can't hang.
        if (order.trySend { try { job() } finally { done.complete(Unit) } }.isFailure) done.complete(Unit)
        synchronized(jobs) { jobs.removeAll { it.isCompleted }; jobs += done }
    }

    /** Items whose unreadable value the person chose to replace: their keystrokes save again, as normal. */
    private val replacing = java.util.Collections.synchronizedSet(mutableSetOf<Item>())

    /**
     * Over a value that is saved but can't be read now, typing only drafts: nothing is written
     * until [replace], so a stray keystroke (or a backspace after it) never touches the sealed
     * value. Elsewhere a key is saved as it is typed, as on iOS.
     */
    fun type(item: Item, text: String) {
        if (_ui.value.field(item).state == KeyState.unreadable && item !in replacing) {
            // A draft over an unreadable value is never put in the saved state: brought back after
            // Android stopped the app it would be taken for typed text and saved without Replace.
            if (item == Item.contact) handle.remove<String>(item.name)
            _ui.update { ui -> ui.copy(fields = ui.fields + (item to ui.field(item).copy(text = text))) }
            return
        }
        typeAndSave(item, text)
    }

    /** Replaces an unreadable value with the text drafted over it: the person's explicit act. */
    fun replace(item: Item) {
        val draft = _ui.value.field(item).text.trim()
        if (draft.isEmpty()) return
        // From this tap on, what is typed is saved as typed (a key typed before the write lands included).
        replacing += item
        typeAndSave(item, draft)
    }

    /** Removes a saved key or contact on purpose (one that can be read; an unreadable one is only ever replaced). */
    fun remove(item: Item) {
        if (_ui.value.field(item).state == KeyState.unreadable) return
        typeAndSave(item, "")
    }

    /** A key or the contact typed: shown at once, saved in order off the main thread (trimmed). */
    private fun typeAndSave(item: Item, text: String) {
        if (item == Item.contact) handle[item.name] = text
        // Atomic: a save landing on the IO thread mid-keystroke changes only the state, never the text.
        _ui.update { ui -> ui.copy(fields = ui.fields + (item to ui.field(item).copy(text = text))) }
        pending[item] = text
        val job = saves.launch {
            writes.withLock {
                val latest = pending.remove(item)?.trim() ?: return@withLock
                val result = when (item) {
                    Item.google -> settings.setGoogleKeyOverride(latest)
                    Item.tfl -> settings.setTflKeyOverride(latest)
                    Item.contact -> settings.setContactOverride(latest)
                }
                val state = when (result) {
                    AppSettings.Save.saved -> if (latest.isBlank()) (if (builtIn(item)) KeyState.builtIn else KeyState.notSet) else KeyState.saved
                    AppSettings.Save.notSaved -> KeyState.notSaved
                    AppSettings.Save.keptUnreadable -> KeyState.unreadable
                }
                // A refused blank is never kept in the saved state, where it would come back as typed text.
                if (item == Item.contact && result == AppSettings.Save.keptUnreadable) handle.remove<String>(item.name)
                val google = if (item == Item.google) settings.readKeys().google else null
                _ui.update { ui ->
                    ui.copy(
                        fields = ui.fields + (item to ui.field(item).copy(state = state)),
                        googleUsable = google?.let { (it as? AppSettings.Key.Use)?.value != null } ?: ui.googleUsable,
                        googleUnreadable = google?.let { it == AppSettings.Key.Unreadable } ?: ui.googleUnreadable,
                    )
                }
                // A replace is over once its write lands, or is refused (the field is unreadable
                // again and the next keystroke only drafts, until Replace is tapped again). Only
                // after the field shows that, so a keystroke in between is never taken for a draft.
                if (result != AppSettings.Save.notSaved) replacing -= item
            }
        }
        synchronized(jobs) {
            jobs.removeAll { it.isCompleted }
            jobs += job
        }
    }

    private val jobs = mutableListOf<kotlinx.coroutines.Job>()

    /**
     * The alerts server's fields as typed, until "Use this server": kept while Settings (or setup)
     * is open, so going back to the list and in again, or a rotation, keeps them; dropped when it
     * closes, which leaves the server in use as it was (as iOS's draft). The address is in the
     * saved state, as it was on the one-page Settings; the token never is, and is never printed.
     */
    class ServerDraft internal constructor(private val handle: SavedStateHandle) {
        /** The address typed, or null while nothing has been typed or once it is put to use (the field shows the saved one). */
        var url: String?
            get() = handle[URL]
            set(value) { handle[URL] = value }

        /** The token typed: here only, for as long as the page's model lives. */
        var token: String = ""

        override fun toString() = "ServerDraft(redacted)"

        private companion object { const val URL = "server.url" }
    }

    val server = ServerDraft(handle)

    /** What the last "Use this server" said, for its page. Holds no token. */
    data class ServerStatus(
        val busy: Boolean = false,
        val problem: ServerProblem? = null,
        /** The server this phone couldn't be removed from, when it moved to another. */
        val couldNotLeave: String? = null,
    )

    sealed interface ServerProblem {
        data class Refused(val message: String) : ServerProblem
        data object NoToken : ServerProblem
        data object NotSaved : ServerProblem
    }

    private val _serverStatus = MutableStateFlow(ServerStatus())
    val serverStatus: StateFlow<ServerStatus> = _serverStatus.asStateFlow()

    /** A server was put to use: the page clears its token field and puts the keyboard away. */
    private val _serverUsed = Channel<Unit>(Channel.CONFLATED)
    val serverUsed = _serverUsed

    fun clearServerProblem() {
        if (_serverStatus.value.problem != null) _serverStatus.update { it.copy(problem = null) }
    }

    /**
     * Checks the address, removes this phone from the server it leaves and registers the alerts
     * with the new one (iOS's "Use this server"); a blank address and token go back to the built-in
     * server or none. On the page's model, so going back to the list mid-way doesn't cancel it.
     */
    fun useServer(address: String, token: String) {
        if (_serverStatus.value.busy) return
        _serverStatus.value = ServerStatus(busy = true)
        viewModelScope.launch {
            val status = when (val result = graph.alerts.useServer(address, token)) {
                is polaris.engine.AlertStore.UseResult.Used -> {
                    // The draft is spent: the field shows the address as it was saved (tidied), not as typed.
                    server.token = ""
                    server.url = null
                    _serverUsed.trySend(Unit)
                    ServerStatus(couldNotLeave = result.couldNotLeave)
                }
                is polaris.engine.AlertStore.UseResult.Refused -> ServerStatus(problem = ServerProblem.Refused(result.problem.message))
                polaris.engine.AlertStore.UseResult.NoToken -> ServerStatus(problem = ServerProblem.NoToken)
                polaris.engine.AlertStore.UseResult.NotSaved -> ServerStatus(problem = ServerProblem.NotSaved)
            }
            _serverStatus.value = status
        }
    }

    /** The page has gone: the writer stops once what was queued is written (it holds no reference after). */
    override fun onCleared() {
        order.close()
    }

    /** The person has read the notice about values lost for good. */
    fun acknowledgeLost() {
        saves.launch { settings.acknowledgeLost() }
        _ui.update { it.copy(lost = emptySet()) }
    }

    /** Waits for every key typed so far to be written (tests, and leaving setup). */
    suspend fun flush() {
        synchronized(jobs) { jobs.toList() }.forEach { it.join() }
    }
}
