package polaris.android.settings

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.setValue
import polaris.engine.AlertStore
import polaris.engine.ProviderID

/** Settings' pages under its list (iOS's `RouteSourcesView` and the connection sections), one open at a time. */
enum class SettingsPage { sources, keys, server }

/**
 * Which of Settings' pages is open over its list, kept across a rotation and Android stopping the
 * app. One deep: a row opens its page in place of any other, so back is always one step to the list.
 */
class SettingsNav(initial: SettingsPage? = null) {
    var open: SettingsPage? by mutableStateOf(initial)
        private set

    fun open(page: SettingsPage) {
        open = page
    }

    /** Back on a page goes to the list (true); on the list it isn't Settings' own, and Settings closes (false). */
    fun back(): Boolean {
        if (open == null) return false
        open = null
        return true
    }

    companion object {
        val Saver = Saver<SettingsNav, String>(
            save = { it.open?.name ?: "" },
            restore = { name -> SettingsNav(SettingsPage.entries.firstOrNull { it.name == name }) },
        )
    }
}

/**
 * What the list's rows say of their pages, so it answers "is it set up" without opening any of
 * them. Worked out from the stores' state alone (never a key's text); the screen picks the words.
 * Null while the state isn't read yet, so a row never says "None" over something saved.
 */
object SettingsRows {
    /** Sources asked: Google counts only with a key to send (its switch is off without one). */
    data class Sources(val on: Int, val of: Int)

    fun sources(ui: SettingsViewModel.Ui): Sources? {
        if (!ui.loaded) return null
        val on = ui.enabled.count { (provider, enabled) -> enabled && (provider != ProviderID.google || ui.googleUsable) }
        return Sources(on, ui.enabled.size)
    }

    sealed interface Keys {
        /** Saved but can't be read now: said first, as it needs the person. */
        data class Unreadable(val item: SettingsViewModel.Item) : Keys
        data class NotSaved(val item: SettingsViewModel.Item) : Keys
        /** How many of the three are set (entered, or built into this app). */
        data class Set(val count: Int, val of: Int) : Keys
    }

    fun keys(ui: SettingsViewModel.Ui): Keys? {
        if (!ui.loaded) return null
        val states = SettingsViewModel.Item.entries.map { it to ui.field(it).state }
        states.firstOrNull { it.second == SettingsViewModel.KeyState.unreadable }?.let { return Keys.Unreadable(it.first) }
        states.firstOrNull { it.second == SettingsViewModel.KeyState.notSaved }?.let { return Keys.NotSaved(it.first) }
        return Keys.Set(states.count { it.second == SettingsViewModel.KeyState.saved || it.second == SettingsViewModel.KeyState.builtIn }, states.size)
    }

    sealed interface Server {
        data object Unreadable : Server
        data object None : Server
        data class BuiltIn(val label: String) : Server
        data class Entered(val label: String) : Server
    }

    fun server(state: AlertStore.State): Server? {
        if (!state.serverRead) return null
        val label = state.serverLabel
        return when {
            state.serverUnreadable -> Server.Unreadable
            label == null -> Server.None
            state.serverIsBuiltIn -> Server.BuiltIn(label)
            else -> Server.Entered(label)
        }
    }
}

/** The items setup and Settings share, in order, by their list keys (setup shows them all; Settings splits them over Keys and Alerts server). */
object ConnectionItems {
    const val GOOGLE = "key-google"
    const val TFL = "key-tfl"
    const val CONTACT = "contact"
    const val SERVER = "alerts-server"

    val keys = listOf(GOOGLE, TFL, CONTACT)
    val all = keys + SERVER
}
