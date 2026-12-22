package polaris.android.results

import android.content.Intent
import android.net.Uri
import androidx.annotation.DrawableRes
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import polaris.android.R
import polaris.android.ui.ButtonIcon
import polaris.android.ui.Dimens
import polaris.android.ui.FractalStar
import polaris.android.ui.OutlineButton
import polaris.android.ui.PrimaryButton
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.android.ui.spokenList
import polaris.engine.JourneyQuery
import polaris.engine.ProviderID
import polaris.engine.ProviderStatus
import polaris.engine.SourceFailure

/** The sources that plan routes. Apple only gives an estimate, and not on Android. */
val planners = listOf(ProviderID.google, ProviderID.tfl, ProviderID.transitous)

/** The planners that should have answered and didn't. One that answered with no routes answered. */
fun missed(statuses: Map<ProviderID, ProviderStatus>): List<ProviderID> =
    planners.filter { id -> (statuses[id] as? ProviderStatus.Failed)?.let { it.why != SourceFailure.NoRoutes } ?: false }

/** Why there is no route to show (iOS's `SearchWords.Nothing`). */
sealed interface NoRoute {
    /** It has said what became of the sources, so the status line would only say it again. */
    val speaksForSources: Boolean get() = false

    data object NotFound : NoRoute
    /** Every route found goes through a part of the network that's shut. */
    data object NoneRunning : NoRoute
    data object Offline : NoRoute { override val speaksForSources get() = true }
    /** None of these planners answered. */
    data class Unreachable(val planners: List<ProviderID>) : NoRoute { override val speaksForSources get() = true }

    companion object {
        /** Decided from the planners alone. */
        fun of(statuses: Map<ProviderID, ProviderStatus>): NoRoute {
            val asked = planners.filter { statuses[it] != null && statuses[it] !is ProviderStatus.Off }
            val missed = missed(statuses)
            return when {
                asked.isEmpty() || missed.size < asked.size -> NotFound
                asked.all { statuses[it] == ProviderStatus.Failed(SourceFailure.Offline) } -> Offline
                else -> Unreachable(missed)
            }
        }
    }
}

/**
 * How the search is going, in a place of its own beside Options, kept while it's empty so nothing
 * beside or below it moves: the star while sources are asked, its points filling in as they
 * answer, then a mark if a planner didn't, opening who and why.
 */
@Composable
fun SearchMark(ui: ResultsViewModel.Ui, showSources: () -> Unit) {
    Box(Modifier.size(Dimens.control), contentAlignment = Alignment.Center) {
        val missed = missed(ui.statuses)
        if (ui.isSearching) {
            val looking = stringResource(R.string.results_looking)
            Box(Modifier.semantics { contentDescription = looking; liveRegion = LiveRegionMode.Polite }) {
                FractalStar(24.dp, lit = (planners + ProviderID.apple).map { ui.statuses[it] is ProviderStatus.Done })
            }
        } else if (missed.isNotEmpty() && ui.nothing != NoRoute.Offline) {
            val who = stringResource(R.string.summary_missed, names(missed))
            val opens = stringResource(R.string.results_show_sources)
            IconButton(onClick = showSources, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite; onClick(label = opens) { showSources(); true } }) {
                Symbol(R.drawable.sym_warning, who, tint = polaris.warning)
            }
        }
    }
}

/** How many routes and from whom, with the sources behind it: always at the foot, so nothing above it moves as it changes. */
@Composable
fun StatusLine(ui: ResultsViewModel.Ui, showSources: () -> Unit, searchAgain: () -> Unit) {
    val c = polaris
    Row(verticalAlignment = Alignment.CenterVertically) {
        Row(
            Modifier
                .weight(1f)
                .clickable(role = Role.Button, onClickLabel = stringResource(R.string.results_show_sources)) { showSources() }
                .heightIn(min = Dimens.control)
                .padding(horizontal = 4.dp)
                .semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite },
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Text(summary(ui, rememberSummaryWords()), Modifier.weight(1f), style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
            Symbol(R.drawable.sym_info, null, Modifier.size(18.dp), tint = c.inkFaint)
        }
        // With nothing found, Try again is just above.
        if (!ui.isSearching && ui.nothing == null) {
            IconButton(onClick = searchAgain) { Symbol(R.drawable.sym_refresh, stringResource(R.string.common_search_again), tint = c.tint) }
        }
    }
}

/**
 * Nothing to show, and why: no signal, no planner answering, a trip nobody serves, or only routes
 * through a part of the network that's shut. Short enough that its buttons show with the sheet at
 * half height; at the largest text on a short phone ([isTight]) they come before the advice.
 */
@Composable
fun NoRouteNote(why: NoRoute, query: JourneyQuery, resolved: JourneyQuery?, isTight: Boolean = false, tryAgain: () -> Unit) {
    val c = polaris
    val advice: @Composable () -> Unit = { Text(why.advice(), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft, textAlign = TextAlign.Center) }
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp).padding(top = 8.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Column(Modifier.semantics(mergeDescendants = true) { heading(); liveRegion = LiveRegionMode.Polite }, horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Symbol(why.symbol, null, Modifier.size(22.dp), tint = c.inkSoft)
                Text(why.title(), Modifier.weight(1f, fill = false), style = MaterialTheme.typography.titleMedium, color = c.ink, textAlign = TextAlign.Center)
            }
            if (!isTight) advice()
        }
        // Side by side while they fit; one above the other in large text.
        FlowRow(horizontalArrangement = Arrangement.spacedBy(10.dp, Alignment.CenterHorizontally), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            PrimaryButton(onClick = tryAgain) {
                ButtonIcon(R.drawable.sym_refresh)
                Text(stringResource(R.string.results_try_again))
            }
            // Another app has no more signal than this one.
            if (why != NoRoute.Offline) OtherApp(query, resolved)
        }
        if (isTight) advice()
    }
}

/** The same trip in another app, from a menu of them. */
@Composable
private fun OtherApp(query: JourneyQuery, resolved: JourneyQuery?) {
    val context = LocalContext.current
    var menu by rememberSaveable { mutableStateOf(false) }
    Box {
        OutlineButton(onClick = { menu = true }) {
            ButtonIcon(R.drawable.sym_open_in_new)
            Text(stringResource(R.string.results_other_app))
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            OpenIn.entries.forEach { app ->
                DropdownMenuItem(text = { Text(app.label) }, onClick = {
                    menu = false
                    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(app.url(query, resolved)))) }
                })
            }
        }
    }
}

@Composable
private fun names(sources: List<ProviderID>): String =
    spokenList(sources.map { it.displayName }, stringResource(R.string.list_and), stringResource(R.string.list_separator))

private val NoRoute.symbol: Int
    @DrawableRes get() = when (this) {
        NoRoute.NotFound, NoRoute.NoneRunning -> R.drawable.sym_alt_route
        NoRoute.Offline -> R.drawable.sym_wifi_off
        is NoRoute.Unreachable -> R.drawable.sym_warning
    }

@Composable
private fun NoRoute.title(): String = stringResource(
    when (this) {
        NoRoute.NotFound -> R.string.results_empty_title
        NoRoute.NoneRunning -> R.string.results_none_running_title
        NoRoute.Offline -> R.string.results_offline_title
        is NoRoute.Unreachable -> R.string.results_unreachable_title
    },
)

@Composable
private fun NoRoute.advice(): String = when (this) {
    NoRoute.NotFound -> stringResource(R.string.results_empty_body)
    NoRoute.NoneRunning -> stringResource(R.string.results_none_running_body)
    NoRoute.Offline -> stringResource(R.string.results_offline_body)
    is NoRoute.Unreachable -> stringResource(R.string.results_unreachable_body, names(planners))
}
