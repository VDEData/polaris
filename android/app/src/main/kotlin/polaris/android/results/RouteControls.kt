package polaris.android.results

import androidx.compose.foundation.clickable
import polaris.android.ui.Dimens
import polaris.android.ui.SegmentedChoice
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.RadioButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DatePicker
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import polaris.android.ui.QuietButton
import polaris.android.ui.PrimaryButton
import polaris.android.shell.LocalWindowLayout
import androidx.compose.foundation.layout.Spacer
import androidx.compose.ui.semantics.selected
import androidx.compose.material3.TimePicker
import androidx.compose.material3.TimePickerLayoutType
import androidx.compose.material3.rememberDatePickerState
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.rememberTimePickerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.res.stringResource
import polaris.android.R
import polaris.android.ui.HalfDialog
import polaris.android.ui.Clock
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.android.ui.surface
import polaris.engine.ModeGroup
import polaris.engine.RouteFilter
import polaris.engine.SortOrder
import polaris.engine.TimeMode
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter

private val changeChoices = listOf<Pair<Int?, Int>>(null to R.string.filters_any, 1 to R.string.filters_up_to_one_change, 0 to R.string.filters_direct_only)
private val walkChoices = listOf<Pair<Int?, Int>>(null to R.string.filters_any, 10 to R.string.filters_up_to_10_min, 5 to R.string.filters_up_to_5_min)

/** A filter's choices with their words. */
@Composable
private fun List<Pair<Int?, Int>>.resolved(): List<Pair<Int?, String>> = map { (value, words) -> value to stringResource(words) }

/**
 * Everything that shapes the list, as iOS's Options: when (leave now, depart at or arrive by),
 * the order, and the rules that take routes off the list. The order and rules are remembered
 * between searches, because they're usually about the person ("I don't do buses") rather than
 * the trip. It doesn't scroll itself: the sheet or dialog around it does.
 */
@Composable
fun OptionsContent(
    time: TimeMode, sort: SortOrder, filter: RouteFilter,
    pickTime: (TimeKind?) -> Unit, setSort: (SortOrder) -> Unit, setFilter: (RouteFilter) -> Unit,
    modifier: Modifier = Modifier,
) {
    val c = polaris
    val kind = when (time) {
        TimeMode.LeaveNow -> null
        is TimeMode.DepartAt -> TimeKind.Depart
        is TimeMode.ArriveBy -> TimeKind.Arrive
    }
    val kinds = listOf<Pair<TimeKind?, String>>(
        null to stringResource(R.string.results_leave_now),
        TimeKind.Depart to stringResource(R.string.time_depart_at),
        TimeKind.Arrive to stringResource(R.string.time_arrive_by),
    )
    val changes = changeChoices.resolved()
    val walks = walkChoices.resolved()
    val setChanges = { value: Int? -> setFilter(filter.copy(maxChanges = value)) }
    val setWalk = { value: Int? -> setFilter(filter.copy(maxWalkMinutes = value)) }
    BoxWithConstraints(modifier) {
    // Three segments need about 120 dp each for their words; with less (a narrow phone, large
    // text) each choice is a menu instead, as iOS does at its largest sizes.
    val large = maxWidth / androidx.compose.ui.platform.LocalDensity.current.fontScale < 360.dp
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (!large) {
            Label(stringResource(R.string.options_time))
            SegmentedChoice(kinds, kind, pick = pickTime)
        }
        Column(Modifier.surface(c)) {
            if (large) {
                MenuRow(stringResource(R.string.options_time), kinds.first { it.first == kind }.second, kinds.map { it.second }) { i -> pickTime(kinds[i].first) }
                HorizontalDivider(color = c.hairline)
            }
            // The time chosen, and the way back to the picker to change it.
            if (kind != null) {
                val at = ((time as? TimeMode.DepartAt)?.at ?: (time as? TimeMode.ArriveBy)?.at)!!
                val day = dayLabel(at.atZone(ZoneId.systemDefault()).toLocalDate())
                Row(
                    Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = stringResource(R.string.results_change)) { pickTime(kind) }
                        .heightIn(min = Dimens.control).padding(horizontal = 16.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Text(
                        stringResource(R.string.common_label_value, kinds.first { it.first == kind }.second, stringResource(R.string.options_day_and_time, day, Clock.of(at))),
                        Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge, color = c.ink,
                    )
                    Symbol(R.drawable.sym_edit, null, tint = c.inkSoft)
                }
                HorizontalDivider(color = c.hairline)
            }
            MenuRow(stringResource(R.string.options_sort_by), sort.label, SortOrder.entries.map { it.label }) { i -> setSort(SortOrder.entries[i]) }
            if (large) {
                HorizontalDivider(color = c.hairline)
                MenuRow(stringResource(R.string.filters_changes), changes.first { it.first == filter.maxChanges }.second, changes.map { it.second }) { i -> setChanges(changes[i].first) }
                HorizontalDivider(color = c.hairline)
                MenuRow(stringResource(R.string.filters_walking), walks.first { it.first == filter.maxWalkMinutes }.second, walks.map { it.second }) { i -> setWalk(walks[i].first) }
            }
        }
        if (!large) {
            Label(stringResource(R.string.filters_changes))
            SegmentedChoice(changes, filter.maxChanges, pick = setChanges)
            Label(stringResource(R.string.filters_walking))
            SegmentedChoice(walks, filter.maxWalkMinutes, pick = setWalk)
        }
        Label(stringResource(R.string.filters_avoid))
        Column(Modifier.surface(c)) {
            ModeGroup.entries.forEach { group ->
                val on = group in filter.avoided
                Row(
                    Modifier.fillMaxWidth()
                        .toggleable(on, role = Role.Switch) { avoid -> setFilter(filter.copy(avoided = if (avoid) filter.avoided + group else filter.avoided - group)) }
                        .heightIn(min = 56.dp)
                        .padding(horizontal = 16.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Column(Modifier.weight(1f)) {
                        Text(group.label, style = MaterialTheme.typography.bodyLarge, color = c.ink)
                        group.detail?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = c.inkSoft) }
                    }
                    Switch(checked = on, onCheckedChange = null)
                }
            }
        }
    }
    }
}

@Composable
private fun Label(text: String) {
    Text(text, Modifier.padding(start = 4.dp, top = 8.dp).semantics { heading() }, style = MaterialTheme.typography.titleSmall, color = polaris.inkSoft)
}

/**
 * Options. On a phone, Material's modal sheet: the title, the choices (scrolling if they must)
 * and Reset and Done kept in view under them. Where the window is wide, a dialog on the leading
 * half, as the page's other dialogs, never a sheet across both halves.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun OptionsSheet(
    time: TimeMode, sort: SortOrder, filter: RouteFilter, usual: Boolean,
    pickTime: (TimeKind?) -> Unit, setSort: (SortOrder) -> Unit, setFilter: (RouteFilter) -> Unit,
    reset: () -> Unit, onDismiss: () -> Unit,
) {
    val c = polaris
    val title = stringResource(R.string.results_options)
    if (LocalWindowLayout.current.wide) {
        HalfDialog(
            onDismissRequest = onDismiss,
            title = title,
            confirmButton = { QuietButton(onDismiss) { Text(stringResource(R.string.common_done)) } },
            dismissButton = { QuietButton(reset, enabled = !usual) { Text(stringResource(R.string.common_reset)) } },
        ) { OptionsContent(time, sort, filter, pickTime, setSort, setFilter) }
        return
    }
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = c.paper) {
        // The sheet already keeps its content above the navigation bar.
        Column(Modifier.fillMaxWidth()) {
            Text(
                title, Modifier.fillMaxWidth().padding(start = Dimens.page, end = Dimens.page, bottom = 4.dp).semantics { heading() },
                style = MaterialTheme.typography.titleMedium, color = c.ink, textAlign = androidx.compose.ui.text.style.TextAlign.Center,
            )
            OptionsContent(
                time, sort, filter, pickTime, setSort, setFilter,
                Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()).padding(start = Dimens.page, end = Dimens.page, bottom = 12.dp),
            )
            HorizontalDivider(color = c.hairline)
            Row(Modifier.fillMaxWidth().padding(horizontal = Dimens.page, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                // Not a cancel: it puts time, order and rules back, and the sheet stays open.
                QuietButton(onClick = reset, enabled = !usual) { Text(stringResource(R.string.common_reset)) }
                Spacer(Modifier.weight(1f))
                PrimaryButton(onClick = onDismiss) { Text(stringResource(R.string.common_done)) }
            }
        }
    }
}

/** A choice of a few as one row: its name and value, and a menu of the others. */
@Composable
private fun MenuRow(label: String, value: String, choices: List<String>, pick: (Int) -> Unit) {
    val c = polaris
    var open by rememberSaveable { mutableStateOf(false) }
    Box {
        Row(
            Modifier.fillMaxWidth().clickable(role = Role.DropdownList) { open = true }.heightIn(min = Dimens.control).padding(horizontal = 16.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(stringResource(R.string.common_label_value, label, value), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge, color = c.ink)
            Symbol(R.drawable.sym_keyboard_arrow_down, null, tint = c.inkSoft)
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            choices.forEach { choice ->
                DropdownMenuItem(
                    text = { Text(choice) },
                    leadingIcon = { RadioButton(selected = choice == value, onClick = null) },
                    modifier = Modifier.semantics { selected = choice == value },
                    onClick = { open = false; pick(choices.indexOf(choice)) },
                )
            }
        }
    }
}

/**
 * Depart at or arrive by: Material's time picker in a dialog, with a date row for another day
 * (iOS's wheel doesn't carry over). Times are the phone's own time zone.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun TimeDialog(kind: TimeKind, current: TimeMode, onDismiss: () -> Unit, onDone: (TimeMode) -> Unit) {
    val zone = ZoneId.systemDefault()
    val start = (current as? TimeMode.DepartAt)?.at ?: (current as? TimeMode.ArriveBy)?.at ?: Instant.now()
    val local = start.atZone(zone)
    val time = rememberTimePickerState(local.hour, local.minute, is24Hour = true)
    var day by rememberSaveable { mutableStateOf(local.toLocalDate().toEpochDay()) }
    var pickingDay by rememberSaveable { mutableStateOf(false) }
    val date = LocalDate.ofEpochDay(day)
    val c = polaris
    val short = LocalWindowLayout.current.short
    val typed = androidx.compose.ui.platform.LocalDensity.current.fontScale >= 1.5f || (!short && androidx.compose.ui.platform.LocalConfiguration.current.screenHeightDp < 700)
    HalfDialog(
        onDismissRequest = onDismiss,
        title = if (kind == TimeKind.Depart) stringResource(R.string.time_depart_at) else stringResource(R.string.time_arrive_by),
        confirmButton = {
            QuietButton(onClick = {
                val at = date.atTime(LocalTime.of(time.hour, time.minute)).atZone(zone).toInstant()
                onDone(if (kind == TimeKind.Depart) TimeMode.DepartAt(at) else TimeMode.ArriveBy(at))
            }) { Text(stringResource(R.string.common_done)) }
        },
        dismissButton = { QuietButton(onDismiss) { Text(stringResource(R.string.common_cancel)) } },
        scrollsWhole = short && !typed,
    ) {
            Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
                Row(
                    Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = stringResource(R.string.time_change_day)) { pickingDay = true }.heightIn(min = 48.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(stringResource(R.string.time_day), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge, color = c.inkSoft)
                    Text(dayLabel(date), style = MaterialTheme.typography.bodyLarge, color = c.tint, fontWeight = FontWeight.SemiBold)
                }
                // The dial's numbers crowd at large text sizes, and an upright window under 700 dp tall
                // has no room for it above the buttons: typed hours and minutes there. The dial is
                // upright always: Material lays it beside the digits whenever the window is wider than
                // tall, which a half-width dialog has no room for. On a short window (a phone on its
                // side) the whole dialog scrolls to it.
                if (typed) androidx.compose.material3.TimeInput(time) else TimePicker(time, layoutType = TimePickerLayoutType.Vertical)
            }
    }
    if (pickingDay) {
        val picker = rememberDatePickerState(initialSelectedDateMillis = date.atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli())
        HalfDialog(
            onDismissRequest = { pickingDay = false },
            title = null,
            contentPadding = 0.dp,
            // A calendar needs more than a short window leaves between pinned buttons and its edge.
            scrollsWhole = short,
            confirmButton = {
                QuietButton(onClick = {
                    picker.selectedDateMillis?.let { day = Instant.ofEpochMilli(it).atZone(ZoneOffset.UTC).toLocalDate().toEpochDay() }
                    pickingDay = false
                }) { Text(stringResource(R.string.common_done)) }
            },
            dismissButton = { QuietButton({ pickingDay = false }) { Text(stringResource(R.string.common_cancel)) } },
        ) { DatePicker(picker, colors = androidx.compose.material3.DatePickerDefaults.colors(containerColor = androidx.compose.ui.graphics.Color.Transparent)) }
    }
}

@Composable
private fun dayLabel(date: LocalDate): String {
    val today = LocalDate.now()
    return when (date) {
        today -> stringResource(R.string.time_today)
        today.plusDays(1) -> stringResource(R.string.time_tomorrow)
        else -> date.format(DateTimeFormatter.ofPattern("EEE d MMM"))
    }
}
