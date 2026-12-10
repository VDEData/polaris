package polaris.android.settings

import polaris.engine.AppSettings
import polaris.android.ui.SegmentedChoice
import polaris.android.ui.PageBar
import polaris.android.ui.TonalButton
import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.core.SeekableTransitionState
import androidx.compose.animation.core.rememberTransition
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import polaris.android.ui.QuietButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withLink
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import polaris.android.R
import polaris.android.app.AppGraph
import polaris.android.shell.LocalWindowLayout
import polaris.android.shell.SearchFor
import polaris.android.shell.ShellViewModel
import polaris.android.shell.factory
import polaris.android.ui.SectionHeader
import polaris.android.ui.SourceBadge
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.android.ui.staysAboveKeyboard
import polaris.android.ui.surface
import polaris.engine.Appearance
import polaris.engine.AlertServer
import polaris.android.BuildConfig
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.launch
import polaris.engine.GoogleAllowance
import polaris.engine.ProviderID

/**
 * A page over everything: full screen on a phone; wide open, a card over the leading half, never
 * across the fold (as the place search is). Its dialog window is drawn edge to edge. [beside],
 * when given and the window is wide, is a second card over the map's half, starting past the fold
 * (as Settings' open page beside its list), so neither card ends on it.
 */
@Composable
fun CoverPage(night: Boolean, beside: (@Composable androidx.compose.foundation.layout.ColumnScope.() -> Unit)? = null, content: @Composable androidx.compose.foundation.layout.ColumnScope.() -> Unit) {
    val layout = LocalWindowLayout.current
    val view = LocalView.current
    SideEffect {
        (view.parent as? DialogWindowProvider)?.window?.let { w ->
            WindowCompat.setDecorFitsSystemWindows(w, false)
            WindowCompat.getInsetsController(w, view).apply {
                isAppearanceLightStatusBars = !night
                isAppearanceLightNavigationBars = !night
            }
            w.setDimAmount(if (layout.wide) 0.25f else 0f)
        }
    }
    Box(Modifier.fillMaxSize()) {
        Surface(
            modifier = if (layout.wide) {
                // Where the card under it is: the main window's safe inset, not the dialog's own, which can differ.
                Modifier
                    .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Vertical))
                    .padding(start = layout.safeStart + 16.dp, top = if (layout.short) 4.dp else 12.dp, bottom = if (layout.short) 4.dp else 12.dp)
                    .width(layout.cardWidth)
                    .fillMaxHeight()
            } else Modifier.fillMaxSize(),
            shape = if (layout.wide) MaterialTheme.shapes.extraLarge else RoundedCornerShape(0.dp),
            color = polaris.paper,
        ) {
            // A reading width on a wide phone layout (tall-open, a tablet held tall), as the sheet has.
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
                Column(
                    Modifier.widthIn(max = 640.dp).fillMaxSize().windowInsetsPadding(
                        if (layout.wide) WindowInsets(0) else WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal),
                    ),
                ) { content() }
            }
        }
        if (layout.wide && beside != null) {
            Surface(
                modifier = Modifier
                    .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Vertical + WindowInsetsSides.End))
                    .padding(start = layout.mapStart, end = BESIDE_END, top = 12.dp, bottom = BESIDE_FOOT)
                    .widthIn(max = BESIDE_MAX)
                    .fillMaxWidth()
                    .fillMaxHeight(),
                shape = MaterialTheme.shapes.extraLarge,
                color = polaris.paper,
            ) {
                Column(Modifier.fillMaxSize()) { beside() }
            }
        }
    }
}

/** The widest a card beside the leading one gets: a reading width, the map showing past it on a big screen. */
private val BESIDE_MAX = 560.dp

/** Where a card beside the leading one stops: clear of the map's lane of floating controls (the location button, 48 dp at 12 dp in), with 12 dp to spare, so the button is never half under it. */
private val BESIDE_END = 72.dp

/** Where a card beside the leading one ends: above the map's credit, a 48 dp target at the foot of the map half, as the wide docked card does, so the credit the map's terms ask for is never under it. */
private val BESIDE_FOOT = 64.dp

/**
 * Whether a page can stand beside its list: a wide window that isn't short (under 480 dp tall two
 * cards leave neither room) with at least a phone's width past the fold and the map's controls.
 */
@Composable
fun roomBeside(): Boolean {
    val layout = LocalWindowLayout.current
    if (!layout.wide || layout.short) return false
    val width = with(androidx.compose.ui.platform.LocalDensity.current) { androidx.compose.ui.platform.LocalWindowInfo.current.containerSize.width.toDp() }
    val end = WindowInsets.safeDrawing.asPaddingValues().calculateEndPadding(androidx.compose.ui.platform.LocalLayoutDirection.current)
    return width - layout.mapStart - BESIDE_END - end >= 320.dp
}

/** The bottom padding for a cover page's list: the keyboard or the navigation bar, unless wide (a card). */
@Composable
fun coverBottom(): androidx.compose.ui.unit.Dp = 24.dp + coverInset()

/**
 * For a cover page's list that has text fields: the list ends above the keyboard while it is up
 * (so the field being typed in is scrolled into what is left showing), and otherwise runs to the
 * foot of the page with [coverBottom] under its last row. Returns the list's bottom padding and
 * its content's.
 */
@Composable
fun coverKeyboardPadding(): Pair<androidx.compose.ui.unit.Dp, androidx.compose.ui.unit.Dp> {
    // Wide, the page is a card whose window already ends above the keyboard.
    if (LocalWindowLayout.current.wide) return 0.dp to coverBottom()
    val keyboard = WindowInsets.ime.asPaddingValues().calculateBottomPadding()
    return if (keyboard > 0.dp) keyboard to 24.dp else 0.dp to coverBottom()
}

/** What covers the foot of a cover page: the keyboard or the navigation bar; nothing when wide (a card). */
@Composable
fun coverInset(): androidx.compose.ui.unit.Dp =
    if (LocalWindowLayout.current.wide) 0.dp else WindowInsets.ime.union(WindowInsets.navigationBars).asPaddingValues().calculateBottomPadding()

/**
 * Settings (iOS's `SettingsView`, as Android lists it): a short list that says whether each thing
 * is set up, with appearance inline, and a page under it for each group of controls (Route
 * sources, Keys and contact, Alerts server), so the list fits a short phone's first screenful.
 * Then saved places, the data credits the sources ask for, and the licences. Alerts for your lines
 * opens from the first row.
 *
 * On a phone a row's page slides in over the list; system and predictive back go page to list to
 * the map. Wide, the page stands in a second card past the fold, beside the list, which stays (the
 * first page shows there before a pick); back then closes Settings, as both are on screen. One
 * view model serves the list and every page, so the list's values follow what is typed, and a
 * draft lives while Settings is open (back to the list and in again, a rotation) and goes when it
 * closes, as on the one-page Settings.
 */
@Composable
fun SettingsScreen(
    graph: AppGraph,
    shell: ShellViewModel,
    night: Boolean,
    openSearch: (SearchFor) -> Unit,
    openLicences: () -> Unit,
    openAlerts: () -> Unit = {},
    /** Settings is the top cover page (no Alerts or licences over it): only then does a page stand beside the list. */
    onTop: Boolean = true,
    onClose: () -> Unit,
) {
    val model: SettingsViewModel = viewModel(factory = factory { SettingsViewModel(it, graph) })
    val ui by model.ui.collectAsStateWithLifecycle()
    val nav = rememberSaveable(saver = SettingsNav.Saver) { SettingsNav() }
    // A page asked for from elsewhere (Alerts with no server: "Open Settings"), opened once.
    val asked by shell.settingsPage.collectAsStateWithLifecycle()
    LaunchedEffect(asked) { asked?.let { nav.open(it); shell.settingsPageTaken() } }
    // Kept here, so coming back from a page finds the list where it was.
    val list = rememberLazyListState()
    // The lost-key notice comes in once the stores are read, above the row the list was keeping in
    // view, so the list would hold that row at the top and leave the notice out of sight: bring it
    // in, once, when it comes (here rather than in the list, which goes and comes back with each page).
    val lostShown = ui.lost.isNotEmpty()
    LaunchedEffect(lostShown) { if (lostShown && list.firstVisibleItemIndex <= 1) list.scrollToItem(0) }
    val beside = roomBeside()
    val listPage: @Composable ColumnScope.(SettingsPage?) -> Unit = { selected ->
        SettingsList(graph, shell, model, ui, list, selected, openSearch, openLicences, openAlerts, open = nav::open, onClose = onClose)
    }
    if (beside) {
        // The first page stands beside the list before a pick, named by its title.
        val pane = nav.open ?: SettingsPage.sources
        CoverPage(night, beside = if (onTop) ({
            AnimatedContent(pane, Modifier.fillMaxSize(), transitionSpec = { fadeIn() togetherWith fadeOut() }, label = "settings-pane") { page ->
                Column(Modifier.fillMaxSize()) { SettingsSubPage(page, ui, model, graph, onBack = null) }
            }
        }) else null) { listPage(pane) }
        return
    }
    // Back on a page follows the finger: the page slides off the list as the gesture goes.
    val seek = remember { SeekableTransitionState(nav.open) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(nav.open) { seek.animateTo(nav.open) }
    PredictiveBackHandler(enabled = nav.open != null) { progress ->
        try {
            progress.collect { seek.seekTo(it.progress, targetState = null) }
            nav.back()
        } catch (e: kotlin.coroutines.cancellation.CancellationException) {
            scope.launch { seek.animateTo(nav.open) }
            throw e
        }
    }
    val paper = polaris.paper
    val end = if (androidx.compose.ui.platform.LocalLayoutDirection.current == androidx.compose.ui.unit.LayoutDirection.Rtl) -1 else 1
    CoverPage(night) {
        rememberTransition(seek, label = "settings-page").AnimatedContent(
            Modifier.fillMaxSize(),
            // Pages slide in from the end over the list; back, the page slides away over it (as the sheet's pages do).
            transitionSpec = {
                if (targetState != null) slideInHorizontally { it * end } togetherWith ExitTransition.KeepUntilTransitionsFinished
                else (EnterTransition.None togetherWith slideOutHorizontally { it * end }).apply { targetContentZIndex = -1f }
            },
        ) { page ->
            Column(Modifier.fillMaxSize().background(paper)) {
                if (page == null) listPage(null) else SettingsSubPage(page, ui, model, graph, onBack = { nav.back() })
            }
        }
    }
}

/** The list: each row says how its page stands, so nothing needs opening to see whether it is set up. */
@Composable
private fun ColumnScope.SettingsList(
    graph: AppGraph,
    shell: ShellViewModel,
    model: SettingsViewModel,
    ui: SettingsViewModel.Ui,
    list: androidx.compose.foundation.lazy.LazyListState,
    /** The page shown beside the list, when one is (wide); its row is marked. */
    selected: SettingsPage?,
    openSearch: (SearchFor) -> Unit,
    openLicences: () -> Unit,
    openAlerts: () -> Unit,
    open: (SettingsPage) -> Unit,
    onClose: () -> Unit,
) {
    val c = polaris
    val places by shell.places.collectAsStateWithLifecycle()
    val alerts by graph.alerts.state.collectAsStateWithLifecycle()
    PageBar(stringResource(R.string.settings_title), back = stringResource(R.string.settings_close), onBack = onClose)
    LazyColumn(
        Modifier.fillMaxSize(),
        state = list,
        contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 8.dp, bottom = coverBottom()),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        // A value lost for good is said first, where it is seen on opening Settings.
        if (ui.lost.isNotEmpty()) item(key = "lost") { LostNotice(ui.lost, model::acknowledgeLost) }

        item(key = "alerts") {
            Column(Modifier.fillMaxWidth().surface(c)) {
                NavRow(
                    R.drawable.sym_notifications, stringResource(R.string.settings_alerts),
                    if (alerts.alerts.isEmpty()) stringResource(R.string.settings_alerts_none)
                    else pluralStringResource(R.plurals.settings_alerts_count, alerts.alerts.size, alerts.alerts.size.toString()),
                    onClick = openAlerts,
                )
            }
        }

        item(key = "appearance-h") { SectionHeader(stringResource(R.string.settings_appearance)) }
        item(key = "appearance") {
            val labels = listOf(R.string.settings_appearance_system, R.string.settings_appearance_light, R.string.settings_appearance_dark)
            SegmentedChoice(Appearance.entries.mapIndexed { i, a -> a to stringResource(labels[i]) }, ui.appearance, enabled = ui.loaded, pick = model::setAppearance)
        }

        item(key = "pages") {
            Column(Modifier.fillMaxWidth().padding(top = 8.dp).surface(c)) {
                val sources = SettingsRows.sources(ui)
                NavRow(
                    R.drawable.sym_alt_route, stringResource(R.string.settings_sources_title),
                    sources?.let { stringResource(R.string.settings_sources_on, it.on, it.of) },
                    selected = selected == SettingsPage.sources,
                ) { open(SettingsPage.sources) }
                HorizontalDivider(color = c.hairline)
                val keys = SettingsRows.keys(ui)
                NavRow(
                    R.drawable.sym_key, stringResource(R.string.settings_connections),
                    when (keys) {
                        null -> null
                        is SettingsRows.Keys.Unreadable -> stringResource(R.string.settings_keys_unreadable, stringResource(itemTitle(keys.item)))
                        is SettingsRows.Keys.NotSaved -> stringResource(R.string.settings_keys_not_saved, stringResource(itemTitle(keys.item)))
                        is SettingsRows.Keys.Set -> if (keys.count == 0) stringResource(R.string.settings_keys_none) else stringResource(R.string.settings_keys_count, keys.count, keys.of)
                    },
                    warning = keys is SettingsRows.Keys.Unreadable || keys is SettingsRows.Keys.NotSaved,
                    selected = selected == SettingsPage.keys,
                ) { open(SettingsPage.keys) }
                HorizontalDivider(color = c.hairline)
                val server = SettingsRows.server(alerts)
                NavRow(
                    R.drawable.sym_dns, stringResource(R.string.settings_server),
                    when (server) {
                        null -> null
                        SettingsRows.Server.Unreadable -> stringResource(R.string.settings_server_unreadable)
                        SettingsRows.Server.None -> stringResource(R.string.settings_server_none)
                        is SettingsRows.Server.BuiltIn -> stringResource(R.string.settings_server_built_in, server.label)
                        is SettingsRows.Server.Entered -> server.label
                    },
                    warning = server == SettingsRows.Server.Unreadable,
                    selected = selected == SettingsPage.server,
                ) { open(SettingsPage.server) }
            }
        }

        item(key = "places-h") { SectionHeader(stringResource(R.string.settings_places)) }
        item(key = "places") {
            Column(Modifier.fillMaxWidth().surface(c)) {
                PlaceRow(stringResource(R.string.settings_home), R.drawable.sym_home, places.home?.name, set = { openSearch(SearchFor.Home) }, clear = { shell.setHome(null) })
                HorizontalDivider(color = c.hairline)
                PlaceRow(stringResource(R.string.settings_work), R.drawable.sym_work, places.work?.name, set = { openSearch(SearchFor.Work) }, clear = { shell.setWork(null) })
            }
        }

        item(key = "data-h") { SectionHeader(stringResource(R.string.settings_data)) }
        item(key = "data") { DataCreditsFull(Modifier.padding(horizontal = 4.dp)) }

        item(key = "about-h") { SectionHeader(stringResource(R.string.settings_about)) }
        item(key = "about") {
            Column(Modifier.fillMaxWidth().surface(c)) {
                NavRow(null, stringResource(R.string.settings_licences), null, onClick = openLicences)
                HorizontalDivider(color = c.hairline)
                Text(
                    stringResource(R.string.settings_version, graph.version),
                    Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(horizontal = 16.dp, vertical = 16.dp),
                    style = MaterialTheme.typography.bodyLarge, color = c.ink,
                )
            }
        }
    }
}

private fun itemTitle(item: SettingsViewModel.Item) = when (item) {
    SettingsViewModel.Item.google -> R.string.item_google_title
    SettingsViewModel.Item.tfl -> R.string.item_tfl_title
    SettingsViewModel.Item.contact -> R.string.item_contact_title
}

/**
 * A row that opens something: its symbol, its name and under it how it stands (Android's
 * settings rows, title over summary), and a chevron. [value] is null while that isn't known yet;
 * the row keeps its height then, so the list doesn't jump when it is read.
 */
@Composable
private fun NavRow(
    @androidx.annotation.DrawableRes icon: Int?,
    title: String,
    value: String?,
    warning: Boolean = false,
    selected: Boolean = false,
    trailing: (@Composable () -> Unit)? = null,
    valueColor: androidx.compose.ui.graphics.Color? = null,
    clickLabel: String? = null,
    onClick: () -> Unit,
) {
    val c = polaris
    Row(
        Modifier
            .fillMaxWidth()
            .then(if (selected) Modifier.background(c.tint.copy(alpha = if (c.isNight) 0.22f else 0.10f)) else Modifier)
            .clickable(role = Role.Button, onClickLabel = clickLabel, onClick = onClick)
            .semantics { if (selected) this.selected = true }
            .heightIn(min = 56.dp)
            .padding(start = 16.dp, end = if (trailing != null) 4.dp else 12.dp, top = 6.dp, bottom = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        if (icon != null) Symbol(icon, null, tint = c.tint)
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyLarge, color = c.ink)
            if (value != null) Text(value, style = MaterialTheme.typography.bodyMedium, color = valueColor ?: if (warning) c.warning else c.inkSoft)
        }
        if (trailing != null) trailing() else Symbol(R.drawable.sym_chevron_right, null, tint = c.inkFaint)
    }
}

/** A page under Settings: its title (with back on a phone; beside the list, none) and its controls. */
@Composable
private fun ColumnScope.SettingsSubPage(page: SettingsPage, ui: SettingsViewModel.Ui, model: SettingsViewModel, graph: AppGraph, onBack: (() -> Unit)?) {
    val title = when (page) {
        SettingsPage.sources -> R.string.settings_sources_title
        SettingsPage.keys -> R.string.settings_connections
        SettingsPage.server -> R.string.settings_server
    }
    PageBar(stringResource(title), back = onBack?.let { stringResource(R.string.settings_back) }, onBack = onBack)
    // Pages with fields end above the keyboard, so the field being typed in is scrolled into what is left.
    val (aboveKeyboard, underLast) = if (page == SettingsPage.sources) 0.dp to coverBottom() else coverKeyboardPadding()
    LazyColumn(
        Modifier.fillMaxSize().padding(bottom = aboveKeyboard),
        contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 8.dp, bottom = underLast),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        when (page) {
            SettingsPage.sources -> sourceItems(ui, model)
            SettingsPage.keys -> keyItems(ui, model, graph, identity = true)
            SettingsPage.server -> item(key = ConnectionItems.SERVER) { AlertServerItem(graph, model) }
        }
    }
}

/** Route sources (iOS's `RouteSourcesView`): which sources a search asks, deep search, and Google's allowance this month. */
private fun LazyListScope.sourceItems(ui: SettingsViewModel.Ui, model: SettingsViewModel) {
    item(key = "sources") {
        val c = polaris
        Column(Modifier.fillMaxWidth().surface(c)) {
            ui.enabled.keys.forEachIndexed { i, provider ->
                if (i > 0) HorizontalDivider(color = c.hairline)
                // Google without a key sends nothing: its switch says so rather than showing on.
                val needsKey = provider == ProviderID.google && !ui.googleUsable
                SwitchRow(
                    title = provider.displayName,
                    detail = stringResource(
                        when {
                            needsKey && ui.googleUnreadable -> R.string.settings_google_unreadable
                            needsKey -> R.string.settings_google_needs_key
                            provider == ProviderID.google -> R.string.settings_source_google
                            provider == ProviderID.tfl -> R.string.settings_source_tfl
                            else -> R.string.settings_source_transitous
                        },
                    ),
                    checked = ui.enabled[provider] == true && !needsKey,
                    enabled = ui.loaded && !needsKey,
                    leading = { Badge(provider) },
                ) { model.setEnabled(provider, it) }
            }
            HorizontalDivider(color = c.hairline)
            SwitchRow(stringResource(R.string.settings_deep), stringResource(R.string.settings_deep_detail), ui.deepSearch, enabled = ui.loaded, badgeSpace = true) { model.setDeepSearch(it) }
        }
    }
    item(key = "google-count") {
        val number = java.text.NumberFormat.getIntegerInstance()
        Text(
            stringResource(
                R.string.settings_google_count,
                number.format(ui.googleUsed), number.format(GoogleAllowance.monthlyCap),
                number.format(GoogleAllowance.deepUntil), number.format(GoogleAllowance.monthlyCap - GoogleAllowance.reserve),
            ),
            Modifier.padding(horizontal = 4.dp), style = MaterialTheme.typography.bodySmall, color = polaris.inkSoft,
        )
    }
}

/**
 * The optional things a person can set, the same items in the same words in setup and Settings
 * (iOS's `ConnectionSections`), in [ConnectionItems.all]'s order: each says what it is for, that
 * it's optional and where to get it. Setup shows them all ([showLater]: no build details under
 * the Google key); Settings splits them over its Keys and contact and Alerts server pages.
 */
fun LazyListScope.connectionItems(ui: SettingsViewModel.Ui, model: SettingsViewModel, graph: AppGraph, showLater: Boolean) {
    ConnectionItems.all.forEach { key -> connectionItem(key, ui, model, graph, identity = !showLater) }
}

/** The keys and the contact, for Settings' Keys and contact page; [identity] adds this build's package and certificate under the Google key. */
fun LazyListScope.keyItems(ui: SettingsViewModel.Ui, model: SettingsViewModel, graph: AppGraph, identity: Boolean) {
    ConnectionItems.keys.forEach { key -> connectionItem(key, ui, model, graph, identity) }
}

private fun LazyListScope.connectionItem(key: String, ui: SettingsViewModel.Ui, model: SettingsViewModel, graph: AppGraph, identity: Boolean) {
    item(key = key) {
        when (key) {
            ConnectionItems.GOOGLE -> KeyItem(
                SettingsViewModel.Item.google, R.string.item_google_title, R.string.item_google_note, ui, model,
                // This build's package and certificate, for restricting a key: in Settings, not in first-run setup.
                extra = if (!identity) null else graph.identity.certificateSha1?.let { sha -> stringResource(R.string.item_google_identity, graph.identity.packageName, sha) },
            )
            ConnectionItems.TFL -> KeyItem(SettingsViewModel.Item.tfl, R.string.item_tfl_title, R.string.item_tfl_note, ui, model)
            ConnectionItems.CONTACT -> ContactItem(ui, model)
            ConnectionItems.SERVER -> AlertServerItem(graph, model)
        }
    }
}

@Composable
private fun Caption(note: Int, extra: String? = null) {
    val c = polaris
    // The same left edge as the field's helper text and the Remove button: 16 dp.
    Column(Modifier.padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
        // What it adds and where to get it, as one quiet note under the field.
        Text(stringResource(note), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
        extra?.let {
            // For someone restricting a key to this app; not something to read past otherwise.
            var shown by rememberSaveable { mutableStateOf(false) }
            if (shown) Text(it, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
            else QuietButton(onClick = { shown = true }, contentPadding = androidx.compose.foundation.layout.PaddingValues(0.dp)) {
                Text(stringResource(R.string.item_google_identity_show), style = MaterialTheme.typography.bodySmall)
            }
        }
    }
}

/**
 * A key: a password-style field with a show toggle, saved as it is typed, beating any built into
 * the app. The text lives here while it is typed (fast typing never loses a character or moves
 * the cursor) and goes to the view model, which trims it and saves it. Not saveable: a key is
 * never put in the saved instance state. Over a key that can't be read, typing only drafts and
 * "Replace the saved one" commits it; a saved key has Remove.
 */
@Composable
private fun KeyItem(item: SettingsViewModel.Item, title: Int, note: Int, ui: SettingsViewModel.Ui, model: SettingsViewModel, extra: String? = null) {
    val c = polaris
    val field = ui.field(item)
    var text by remember(item, ui.loaded) { mutableStateOf(field.text) }
    var shown by rememberSaveable(item) { mutableStateOf(false) }
    val name = stringResource(title)
    val stateText = when (field.state) {
        SettingsViewModel.KeyState.builtIn -> stringResource(R.string.key_built_in)
        SettingsViewModel.KeyState.notSet -> stringResource(R.string.key_not_set)
        SettingsViewModel.KeyState.saved -> stringResource(R.string.key_saved)
        SettingsViewModel.KeyState.unreadable -> stringResource(R.string.key_unreadable)
        SettingsViewModel.KeyState.notSaved -> stringResource(R.string.key_not_saved)
    }
    val stateColor = when (field.state) {
        SettingsViewModel.KeyState.builtIn -> c.live
        SettingsViewModel.KeyState.unreadable, SettingsViewModel.KeyState.notSaved -> c.warning
        else -> c.inkSoft
    }
    Column(Modifier.fillMaxWidth().padding(bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        OutlinedTextField(
            value = text,
            onValueChange = { text = it; model.type(item, it) },
            modifier = Modifier.fillMaxWidth().semantics { stateDescription = stateText },
            enabled = ui.loaded,
            label = { Text(name) },
            singleLine = true,
            visualTransformation = if (shown) VisualTransformation.None else PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
            trailingIcon = if (text.isNotEmpty()) ({
                val label = stringResource(if (shown) R.string.key_hide_label else R.string.key_show_label, name)
                QuietButton(onClick = { shown = !shown }, modifier = Modifier.semantics { contentDescription = label }) {
                    Text(stringResource(if (shown) R.string.key_hide else R.string.key_show))
                }
            }) else null,
            supportingText = { Text(stateText, color = stateColor) },
        )
        KeyActions(item, field, text, name, model) { text = it }
        Caption(note, extra)
    }
}

/** Replace (over an unreadable value, with a draft) or Remove (a saved value), each a deliberate tap. */
@Composable
private fun KeyActions(item: SettingsViewModel.Item, field: SettingsViewModel.Field, text: String, name: String, model: SettingsViewModel, setText: (String) -> Unit) {
    when {
        field.state == SettingsViewModel.KeyState.unreadable && text.isNotBlank() ->
            QuietButton(onClick = { model.replace(item) }, contentPadding = PaddingValues(horizontal = 16.dp)) { Text(stringResource(R.string.key_replace)) }
        field.state == SettingsViewModel.KeyState.saved && text.isNotEmpty() -> {
            val label = stringResource(R.string.key_remove_label, name)
            QuietButton(onClick = { setText(""); model.remove(item) }, modifier = Modifier.semantics { contentDescription = label }, contentPadding = PaddingValues(horizontal = 16.dp)) {
                Text(stringResource(R.string.key_remove))
            }
        }
    }
}

@Composable
private fun ContactItem(ui: SettingsViewModel.Ui, model: SettingsViewModel) {
    val c = polaris
    val field = ui.field(SettingsViewModel.Item.contact)
    var text by remember(ui.loaded) { mutableStateOf(field.text) }
    val name = stringResource(R.string.item_contact_title)
    Column(Modifier.fillMaxWidth().padding(bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        OutlinedTextField(
            value = text,
            onValueChange = { text = it; model.type(SettingsViewModel.Item.contact, it) },
            modifier = Modifier.fillMaxWidth(),
            enabled = ui.loaded,
            label = { Text(name) },
            placeholder = { Text(stringResource(R.string.item_contact_hint), maxLines = 1, overflow = TextOverflow.Ellipsis) },
            singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email, autoCorrectEnabled = false),
            isError = ui.contactInvalid,
            supportingText = when {
                ui.contactInvalid -> ({ Text(stringResource(R.string.item_contact_invalid), color = c.warning) })
                field.state == SettingsViewModel.KeyState.unreadable -> ({ Text(stringResource(R.string.key_unreadable), color = c.warning) })
                field.state == SettingsViewModel.KeyState.notSaved -> ({ Text(stringResource(R.string.key_not_saved), color = c.warning) })
                else -> null
            },
        )
        KeyActions(SettingsViewModel.Item.contact, field, text, name, model) { text = it }
        Caption(R.string.item_contact_note)
    }
}

/**
 * The alerts server (iOS's alerts-server section): its address and its token, entered together
 * and used only on "Use this server", which checks the address, removes this phone from the
 * server it leaves and registers the alerts with the new one. Typing alone changes nothing. The
 * token is never put in the saved instance state, and never shown once saved. What is typed is
 * kept by the page's model ([SettingsViewModel.ServerDraft]), so it outlasts a trip back to the
 * list and a rotation, and goes when Settings (or setup) closes.
 */
@Composable
private fun AlertServerItem(graph: AppGraph, model: SettingsViewModel) {
    val c = polaris
    val state by graph.alerts.state.collectAsStateWithLifecycle()
    val status by model.serverStatus.collectAsStateWithLifecycle()
    val hasBuiltIn = remember(graph) { polarisBuildHasServer() }
    // What is entered now, read off the main thread (it is sealed): again whenever the server in use
    // changes, and after every use, since a server can change without its name (a tidied address, or
    // an entered one named like the built-in one).
    var uses by remember { androidx.compose.runtime.mutableIntStateOf(0) }
    val entered by androidx.compose.runtime.produceState<AppSettings.EnteredServer?>(null, state.serverLabel, state.configured, state.serverIsBuiltIn, uses) {
        value = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { graph.settings.enteredAlertsServer }
    }
    val saved = entered as? AppSettings.EnteredServer.Saved
    // The draft as typed; with none, the saved address, as it is read and again whenever it changes.
    var url by remember { mutableStateOf(model.server.url ?: "") }
    LaunchedEffect(saved?.url) { if (model.server.url == null) url = saved?.url ?: "" }
    var token by remember { mutableStateOf(model.server.token) }
    var shown by rememberSaveable { mutableStateOf(false) }
    val busy = status.busy
    val problem = when (val p = status.problem) {
        null -> null
        is SettingsViewModel.ServerProblem.Refused -> p.message
        SettingsViewModel.ServerProblem.NoToken -> stringResource(R.string.item_server_no_token)
        SettingsViewModel.ServerProblem.NotSaved -> stringResource(R.string.item_server_not_saved)
    }
    val note = status.couldNotLeave?.let { stringResource(R.string.item_server_could_not_leave, it) }
    val focus = androidx.compose.ui.platform.LocalFocusManager.current
    val keyboard = androidx.compose.ui.platform.LocalSoftwareKeyboardController.current
    // Done: the keyboard goes, the token's field says it is saved rather than standing empty and
    // focused, and the address reads as it was saved (the store tidies it), or blank with none.
    LaunchedEffect(model) {
        for (used in model.serverUsed) {
            focus.clearFocus()
            keyboard?.hide()
            token = model.server.token
            url = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                (graph.settings.enteredAlertsServer as? AppSettings.EnteredServer.Saved)?.url
            } ?: ""
            uses++
        }
    }
    fun use(address: String, appToken: String) = model.useServer(address, appToken)
    Column(Modifier.fillMaxWidth().padding(bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        val stateText = when {
            entered == AppSettings.EnteredServer.Unreadable -> stringResource(R.string.item_server_state_unreadable)
            state.serverLabel == null -> stringResource(R.string.item_server_state_none)
            state.serverIsBuiltIn -> stringResource(R.string.item_server_state_built_in, state.serverLabel ?: "")
            else -> stringResource(R.string.item_server_state_entered, state.serverLabel ?: "")
        }
        OutlinedTextField(
            value = url,
            onValueChange = { url = it; model.server.url = it; model.clearServerProblem() },
            modifier = Modifier.fillMaxWidth().staysAboveKeyboard(),
            // Held while a server is being put to use: what it answers replaces what is typed.
            enabled = !busy,
            label = { Text(stringResource(R.string.item_server_title)) },
            placeholder = { Text(stringResource(R.string.item_server_hint), maxLines = 1, overflow = TextOverflow.Ellipsis) },
            singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false, imeAction = androidx.compose.ui.text.input.ImeAction.Next),
            isError = problem != null,
            supportingText = {
                // An address typed and not yet put to use says so, rather than "alerts are off" under a filled-in field.
                val typing = url.isNotBlank() && url.trim() != (saved?.url ?: "")
                Text(
                    problem ?: if (typing) stringResource(R.string.item_server_state_typing) else stateText,
                    color = if (problem != null || entered == AppSettings.EnteredServer.Unreadable) c.warning else c.inkSoft,
                )
            },
        )
        val tokenName = stringResource(R.string.item_server_token)
        OutlinedTextField(
            value = token,
            onValueChange = { token = it; model.server.token = it; model.clearServerProblem() },
            modifier = Modifier.fillMaxWidth().staysAboveKeyboard(),
            enabled = !busy,
            label = { Text(tokenName) },
            singleLine = true,
            supportingText = if (saved != null && token.isEmpty()) ({ Text(stringResource(R.string.item_server_token_saved), color = c.inkSoft) }) else null,
            visualTransformation = if (shown) VisualTransformation.None else PasswordVisualTransformation(),
            // The keyboard covers the button under this field: its own Done key does the same.
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false, imeAction = androidx.compose.ui.text.input.ImeAction.Done),
            keyboardActions = androidx.compose.foundation.text.KeyboardActions(onDone = { if (!busy && url.isNotBlank() && token.isNotBlank()) use(url, token) }),
            trailingIcon = if (token.isNotEmpty()) ({
                val label = stringResource(if (shown) R.string.key_hide_label else R.string.key_show_label, tokenName)
                QuietButton(onClick = { shown = !shown }, modifier = Modifier.semantics { contentDescription = label }) {
                    Text(stringResource(if (shown) R.string.key_hide else R.string.key_show))
                }
            }) else null,
        )
        @OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
        androidx.compose.foundation.layout.FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            TonalButton(onClick = { use(url, token) }, enabled = !busy && url.isNotBlank() && token.isNotBlank()) { Text(stringResource(R.string.item_server_use)) }
            if (saved != null || entered == AppSettings.EnteredServer.Unreadable) {
                QuietButton(onClick = { use("", "") }, enabled = !busy) {
                    Text(stringResource(if (hasBuiltIn) R.string.item_server_use_built_in else R.string.item_server_remove))
                }
            }
            if (busy) androidx.compose.material3.CircularProgressIndicator(Modifier.padding(12.dp).size(20.dp), strokeWidth = 2.dp)
        }
        note?.let { Text(it, Modifier.padding(horizontal = 16.dp), style = MaterialTheme.typography.bodySmall, color = c.warning) }
        Caption(R.string.item_server_note)
    }
}

/** Whether this build has an alerts server built in (so removing an entered one goes back to it). */
private fun polarisBuildHasServer(): Boolean =
    AlertServer.resolve("", "", BuildConfig.POLARIS_ALERTS_URL, BuildConfig.POLARIS_ALERTS_TOKEN) != null

/**
 * A switch row: the badge in a fixed column, centred, so every title starts at the same place
 * ([badgeSpace] keeps a row without a badge, Deep search, on that edge too); the whole row
 * toggles. At the largest text, or in a narrow row (a 320 dp screen), the description takes the
 * row's full width under the title, with the badge beside the title, so it isn't squeezed to a few
 * words a line.
 */
@Composable
private fun SwitchRow(title: String, detail: String, checked: Boolean, enabled: Boolean = true, leading: (@Composable () -> Unit)? = null, badgeSpace: Boolean = false, onChange: (Boolean) -> Unit) {
    val c = polaris
    val scale = androidx.compose.ui.platform.LocalDensity.current.fontScale
    val badgeColumn = 40.dp * scale.coerceAtLeast(1f)
    val titleText: @Composable () -> Unit = { Text(title, style = MaterialTheme.typography.bodyLarge, color = if (enabled) c.ink else c.inkSoft) }
    val detailText: @Composable () -> Unit = { Text(detail, style = MaterialTheme.typography.bodyMedium, color = c.inkSoft) }
    val rowModifier = Modifier.fillMaxWidth()
        .toggleable(value = checked, enabled = enabled, role = Role.Switch, onValueChange = onChange)
        .heightIn(min = 56.dp)
        .padding(horizontal = 16.dp, vertical = 10.dp)
    androidx.compose.foundation.layout.BoxWithConstraints(Modifier.fillMaxWidth()) {
        if (scale >= 1.5f || maxWidth < 340.dp) {
            Column(rowModifier, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Box(Modifier.weight(1f)) { titleText() }
                    leading?.invoke()
                    Switch(checked = checked, onCheckedChange = null, enabled = enabled)
                }
                detailText()
            }
        } else {
            Row(rowModifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                if (leading != null || badgeSpace) Box(Modifier.width(badgeColumn), contentAlignment = Alignment.Center) { leading?.invoke() }
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    titleText()
                    detailText()
                }
                Switch(checked = checked, onCheckedChange = null, enabled = enabled)
            }
        }
    }
}

/** A source's badge for Settings: the same letters, in ink, readable in both appearances. */
@Composable
private fun Badge(provider: ProviderID) {
    Text(
        provider.badge,
        // Decorative: the row's title already names the source, and TalkBack reads the merged row once.
        Modifier
            .badgeBackground()
            .padding(horizontal = 6.dp, vertical = 1.dp)
            .clearAndSetSemantics {},
        style = MaterialTheme.typography.labelMedium,
        color = polaris.ink,
        maxLines = 1,
    )
}

@Composable
private fun Modifier.badgeBackground(): Modifier =
    this.then(Modifier.background(polaris.ink.copy(alpha = if (polaris.isNight) 0.18f else 0.08f), androidx.compose.foundation.shape.CircleShape))

/** A saved place: its name, or "Add" in the tint while it isn't set (as Home's tiles say); a tap picks it, and a set one can be removed. */
@Composable
private fun PlaceRow(title: String, icon: Int, name: String?, set: () -> Unit, clear: () -> Unit) {
    val c = polaris
    NavRow(
        icon, title, name ?: stringResource(R.string.settings_place_set),
        valueColor = if (name == null) c.tint else null,
        trailing = if (name != null) ({
            IconButton(onClick = clear) { Symbol(R.drawable.sym_close, stringResource(R.string.settings_place_clear, title), tint = c.inkSoft) }
        }) else null,
        clickLabel = stringResource(R.string.settings_place_change, title),
        onClick = set,
    )
}

@Composable
private fun LostNotice(lost: Set<String>, ok: () -> Unit) {
    val c = polaris
    val names = lost.map { account ->
        when (account) {
            AppSettings.GOOGLE -> stringResource(R.string.item_google_title)
            AppSettings.TFL -> stringResource(R.string.item_tfl_title)
            AppSettings.CONTACT -> stringResource(R.string.item_contact_title)
            else -> account
        }
    }
    // OK at the end, as a card's action sits; the padding round it allows for its 48 dp target, so
    // the space under OK's word matches the space over the text.
    Column(Modifier.fillMaxWidth().surface(c).padding(start = 16.dp, top = 16.dp, end = 8.dp, bottom = 4.dp)) {
        Text(stringResource(R.string.key_lost, names.joinToString(", ")), Modifier.padding(end = 8.dp), style = MaterialTheme.typography.bodyMedium, color = c.ink)
        QuietButton(onClick = ok, modifier = Modifier.align(Alignment.End)) { Text(stringResource(R.string.key_lost_ok)) }
    }
}

/**
 * The credits each source's terms ask for, in full: TfL's statement with its OS and Geomni lines
 * (iOS Settings' exact words), Transitous with the link to its sources and OpenStreetMap's credit,
 * and the map's own credit (which the map also shows).
 */
@Composable
fun DataCreditsFull(modifier: Modifier = Modifier) {
    val c = polaris
    val link = TextLinkStyles(SpanStyle(color = c.tint))
    val routes = buildAnnotatedString {
        append(stringResource(R.string.credits_routes_start))
        withLink(LinkAnnotation.Url("https://transitous.org/sources/", link)) { append(stringResource(R.string.credits_routes_sources)) }
        append(stringResource(R.string.credits_routes_middle))
        withLink(LinkAnnotation.Url("https://www.openstreetmap.org/copyright", link)) { append(stringResource(R.string.credits_routes_osm)) }
        append(stringResource(R.string.credits_routes_end))
    }
    val map = buildAnnotatedString {
        append(stringResource(R.string.credits_map_start))
        withLink(LinkAnnotation.Url("https://openfreemap.org", link)) { append(stringResource(R.string.credits_map_openfreemap)) }
        append(" ")
        withLink(LinkAnnotation.Url("https://www.openmaptiles.org/", link)) { append(stringResource(R.string.credits_map_openmaptiles)) }
        append(" ")
        withLink(LinkAnnotation.Url("https://www.openstreetmap.org/copyright", link)) { append(stringResource(R.string.credits_map_data)) }
    }
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(routes, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
        Text(stringResource(R.string.sources_credits_tfl).trim(), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
        Text(map, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
        Text(stringResource(R.string.credits_places), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
    }
}

/** One block of the notices: a heading, a list item, a paragraph or a preformatted licence text. */
data class NoticeBlock(val text: String, val heading: Boolean = false, val bullet: Boolean = false, val preformatted: Boolean = false)

/**
 * The notices file as the app shows it: the passages between `<!-- repo-only -->` and
 * `<!-- /repo-only -->` (written for someone reading the repository: paths, "this folder") left
 * out, and any other comment left out up to its own `-->`; lines joined into paragraphs and list
 * items (`- ` and `* `); headings apart; a link shown as its words and its address (once, when
 * they are the same); `---` rules and `=====` rows taken as breaks; fenced licence texts kept line
 * for line; `**` and backticks dropped. A repo-only block or fence still open at the end of the
 * file is an error, never silently dropped text. One file is kept, so the repository's notices
 * and the app's can't drift apart. Plain, so it is tested.
 */
fun noticeBlocks(lines: List<String>): List<NoticeBlock> {
    val blocks = mutableListOf<NoticeBlock>()
    var current: StringBuilder? = null
    var bullet = false
    var repoOnly = false
    var comment = false
    var fence: StringBuilder? = null
    val link = Regex("""\[([^\]]+)]\(([^)]+)\)""")
    fun clean(t: String) = link.replace(t.replace("**", "").replace("`", "")) { m ->
        if (m.groupValues[1] == m.groupValues[2]) m.groupValues[1] else "${m.groupValues[1]} (${m.groupValues[2]})"
    }.trim()
    fun flush() {
        current?.let { blocks += NoticeBlock(clean(it.toString()), bullet = bullet) }
        current = null
        bullet = false
    }
    for (raw in lines) {
        val line = raw.trimEnd()
        val trimmed = line.trim()
        when {
            fence != null -> if (trimmed.startsWith("```")) { blocks += NoticeBlock(fence.toString().trimEnd(), preformatted = true); fence = null } else fence.append(line).append('\n')
            comment -> if (trimmed.endsWith("-->")) comment = false
            trimmed == "<!-- repo-only -->" -> { flush(); repoOnly = true }
            trimmed == "<!-- /repo-only -->" -> { check(repoOnly) { "a /repo-only with no repo-only before it" }; repoOnly = false }
            repoOnly -> Unit
            trimmed.startsWith("<!--") -> { flush(); if (!trimmed.endsWith("-->")) comment = true }
            trimmed.startsWith("```") -> { flush(); fence = StringBuilder() }
            line.isBlank() || Regex("^(-{3,}|={3,})$").matches(trimmed) -> flush()
            line.startsWith("#") -> { flush(); blocks += NoticeBlock(clean(line.trimStart('#', ' ')), heading = true) }
            trimmed.startsWith("- ") || trimmed.startsWith("* ") -> { flush(); current = StringBuilder(trimmed.drop(2)); bullet = true }
            current == null -> current = StringBuilder(trimmed)
            // An entry's URL and licence each on their own line, as written.
            trimmed.startsWith("URL:") || trimmed.startsWith("License:") -> current!!.append('\n').append(trimmed)
            else -> current!!.append(' ').append(trimmed)
        }
    }
    check(!repoOnly) { "a repo-only block is never closed" }
    check(fence == null) { "a fenced block is never closed" }
    check(!comment) { "a comment is never closed" }
    flush()
    return blocks
}

/** The third-party notices shipped with the app (android/THIRD_PARTY_NOTICES.md), every word of them. */
@Composable
fun LicencesScreen(night: Boolean, onClose: () -> Unit) {
    val c = polaris
    val context = LocalContext.current
    val blocks by androidx.compose.runtime.produceState<List<NoticeBlock>?>(null) {
        value = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            runCatching { noticeBlocks(context.assets.open("THIRD_PARTY_NOTICES.md").bufferedReader().readLines()).drop(1) }.getOrElse { emptyList() }
        }
    }
    CoverPage(night) {
        PageBar(stringResource(R.string.licences_title), back = stringResource(R.string.licences_back), onBack = onClose)
        val shown = blocks
        LazyColumn(
            Modifier.fillMaxSize(),
            contentPadding = PaddingValues(start = 20.dp, end = 20.dp, top = 8.dp, bottom = coverBottom()),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            if (shown != null && shown.isEmpty()) item { Text(stringResource(R.string.licences_missing), color = c.inkSoft) }
            if (!shown.isNullOrEmpty()) item { Text(stringResource(R.string.licences_intro), style = MaterialTheme.typography.bodyMedium, color = c.ink) }
            shown?.let { all ->
                items(all.size) { i ->
                    val b = all[i]
                    when {
                        b.heading -> Text(b.text, Modifier.padding(top = 12.dp).semantics { heading() }, style = MaterialTheme.typography.titleSmall, color = c.ink)
                        b.preformatted -> Text(b.text, style = MaterialTheme.typography.bodySmall.copy(fontFamily = androidx.compose.ui.text.font.FontFamily.Monospace), color = c.inkSoft)
                        b.bullet -> Row {
                            Text("•", Modifier.padding(end = 8.dp), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
                            Text(b.text, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
                        }
                        else -> Text(b.text, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
                    }
                }
            }
        }
    }
}
