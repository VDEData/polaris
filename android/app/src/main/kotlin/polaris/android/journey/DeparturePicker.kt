package polaris.android.journey

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import polaris.android.R
import polaris.android.ui.Clock
import polaris.android.ui.Dimens
import polaris.android.ui.PolarisColors
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.android.ui.shortLineName
import polaris.engine.Departure
import polaris.engine.DepartureBoard
import polaris.engine.DepartureChoices
import polaris.engine.Leg
import polaris.engine.StopName
import polaris.engine.hasGone
import java.time.Instant

/** From here up the page stacks what it sets side by side: names over times, departures as rows. */
internal const val STACKED = 1.5f

/** The least width a departure's time and what it means need at ordinary text, in dp. */
private const val SEGMENT = 58f

/** The way to them all, in dp at ordinary text: a door, not another time, so narrower than one. */
private const val ALL = 48f

/** One or two departures don't stretch across the page. */
private const val WIDEST = 132f

/** How many departures fit across [width] dp with their words whole, beside [more] dp for the way to them all. None are cut: fewer show instead. */
internal fun pickerRoom(width: Float, fontScale: Float, more: Float): Int =
    ((width - more) / (SEGMENT * maxOf(1f, fontScale))).toInt().coerceIn(1, 6)

/** How wide the control is, of [width] dp, with [count] departures in it. */
internal fun pickerWidth(width: Float, count: Int, more: Float): Float = minOf(width, count * WIDEST + more)

/** How tall it is, in dp: the same while its times are on the way, and whichever of them say their line. */
internal fun pickerHeight(isShared: Boolean, fontScale: Float): Float = (if (isShared) 68f else 52f) * maxOf(1f, fontScale)

/** How one departure on the control stands. */
internal enum class ChoiceState { yours, open, tooSoon, off, gone }

/** Yours is only the raised one while you can still take it: once it has gone, or is off, it isn't a choice any more. */
internal fun DepartureChoices.Choice.state(now: Instant): ChoiceState = choiceState(departure, isYours, isTooSoon, now)

/** How [departure] stands, on the control and on the full list alike. */
internal fun choiceState(departure: Departure, isYours: Boolean, isTooSoon: Boolean, now: Instant): ChoiceState = when {
    departure.isCancelled || departure.notRunning != null -> ChoiceState.off
    departure.hasGone(now) -> ChoiceState.gone
    isYours -> ChoiceState.yours
    isTooSoon -> ChoiceState.tooSoon
    else -> ChoiceState.open
}

/** One you'd have to run for is yours to run for. */
internal val ChoiceState.canBeTaken: Boolean get() = this != ChoiceState.off && this != ChoiceState.gone

/** It can be taken, at a run. */
internal fun DepartureChoices.Choice.isRun(state: ChoiceState): Boolean = needsRun && state.canBeTaken

/** On its way, by a live feed, and one you can be there for. */
private fun DepartureChoices.Choice.isLive(state: ChoiceState) = departure.isRealtime && (state == ChoiceState.yours || state == ChoiceState.open)

/** The time's colour: late in the warning one, [onChosen] where it stands on the raised tile. */
internal fun PolarisColors.time(state: ChoiceState, isLate: Boolean, onChosen: Boolean = false): Color = when (state) {
    ChoiceState.off -> warning
    ChoiceState.yours -> if (!isLate) ink else if (onChosen) warningOnChosen else warning
    ChoiceState.open -> if (isLate) warning else ink
    ChoiceState.tooSoon, ChoiceState.gone -> inkFaint
}

/** What's said over and under the time. One you can't take is further back, and still dark enough to read. */
internal fun PolarisColors.words(state: ChoiceState): Color = when (state) {
    ChoiceState.yours -> ink
    ChoiceState.open -> inkSoft
    else -> inkFaint
}

/**
 * Earlier and later departures for one ride, as one control: yours is the chosen one, and a tap on
 * another takes it, re-timing the whole route. The last cell opens every departure ([onAll]; null
 * where there's nowhere to open them).
 *
 * @param ready when you can be at the stop at the soonest.
 * @param differences what each would do to when you get there, in minutes.
 * @param isShared more than one line serves the ride, so each time says whose it is, whichever are on show.
 * @param run how many seconds sooner than [ready] a run would have you there.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DeparturePicker(
    board: DepartureBoard, ride: Leg, ready: Instant, now: Instant, differences: Map<String, Int>?,
    onPick: (Departure) -> Unit, onAll: (() -> Unit)?, modifier: Modifier = Modifier, isShared: Boolean = false, run: Double = 0.0,
) {
    val fontScale = LocalDensity.current.fontScale
    if (fontScale >= STACKED) return PickerRows(board, ride, ready, run, now, differences, onPick, onAll, modifier, isShared)
    val c = polaris
    val outline = MaterialTheme.colorScheme.outlineVariant
    val label = stringResource(R.string.picker_label)
    val take = stringResource(R.string.picker_take)
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val more = if (onAll == null) 0f else ALL * maxOf(1f, fontScale)
        val choices = DepartureChoices.make(board, ride, ready, now, differences, pickerRoom(maxWidth.value, fontScale, more), run).choices
        val isNamed = choices.saysLines(isShared)
        val height = pickerHeight(isNamed, fontScale).dp
        if (choices.isEmpty()) return@BoxWithConstraints NoneLeft(Modifier.height(height), more.dp, board.at(ride), onAll)
        val cells = choices.size + if (onAll == null) 0 else 1
        val corners = MaterialTheme.shapes.medium
        SingleChoiceSegmentedButtonRow(
            Modifier.width(pickerWidth(maxWidth.value, choices.size, more).dp).heightIn(min = height).height(IntrinsicSize.Max).semantics { contentDescription = label },
        ) {
            choices.forEachIndexed { index, choice ->
                val state = choice.state(now)
                val line = choice.lineSaid(ride, isNamed)
                val spoken = spokenChoice(choice, state, line)
                val pick = { onPick(choice.departure) }
                SegmentedButton(
                    selected = state == ChoiceState.yours,
                    onClick = { if (!choice.isYours) pick() },
                    shape = SegmentedButtonDefaults.itemShape(index, cells, corners),
                    modifier = Modifier.heightIn(min = Dimens.control).fillMaxHeight()
                        .then(if (state.canBeTaken && !choice.isYours) Modifier.semantics { onClick(label = take) { pick(); true } } else Modifier),
                    enabled = state.canBeTaken,
                    colors = SegmentedButtonDefaults.colors(
                        activeContainerColor = c.chosen, activeContentColor = c.ink, activeBorderColor = outline,
                        inactiveContainerColor = Color.Transparent, inactiveContentColor = c.ink, inactiveBorderColor = outline,
                        disabledInactiveContainerColor = Color.Transparent, disabledInactiveContentColor = c.ink, disabledInactiveBorderColor = outline,
                    ),
                    border = BorderStroke(1.dp, outline),
                    contentPadding = PaddingValues(horizontal = 2.dp, vertical = 6.dp),
                    icon = {},
                    label = { Cell(choice, state, line, Modifier.clearAndSetSemantics { contentDescription = spoken }) },
                )
            }
            if (onAll != null) AllCell(board.at(ride), SegmentedButtonDefaults.itemShape(cells - 1, cells, corners), Modifier.width(more.dp).fillMaxHeight(), onAll)
        }
    }
}

/** The stop a ride leaves from, as its board names it. */
private fun DepartureBoard.at(ride: Leg): String = StopName.short(stopName.ifEmpty { ride.fromName })

/** The last cell: every departure from the stop called [at]. */
@Composable
private fun AllCell(at: String, shape: Shape, modifier: Modifier, onAll: () -> Unit) {
    val c = polaris
    val all = stringResource(R.string.strip_all, at)
    Surface(
        onClick = onAll, modifier = modifier.semantics { contentDescription = all; role = Role.Button },
        shape = shape, color = Color.Transparent, border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
    ) {
        Row(Modifier.clearAndSetSemantics {}, horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.picker_all_short), style = MaterialTheme.typography.labelLarge, color = c.inkSoft, maxLines = 1, softWrap = false)
            Symbol(R.drawable.sym_chevron_right, null, Modifier.size(16.dp), tint = c.inkSoft)
        }
    }
}

/** With nothing left to choose the control says so, and still opens the full list. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NoneLeft(modifier: Modifier, more: Dp, at: String, onAll: (() -> Unit)?) {
    val corners = MaterialTheme.shapes.medium
    val cells = if (onAll == null) 1 else 2
    // The two edges between the cells are one line, as they are between the times.
    Row(modifier, horizontalArrangement = Arrangement.spacedBy((-1).dp)) {
        Surface(
            Modifier.weight(1f, fill = false).fillMaxHeight(), shape = SegmentedButtonDefaults.itemShape(0, cells, corners),
            color = Color.Transparent, border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
        ) {
            Box(Modifier.padding(horizontal = 14.dp), contentAlignment = Alignment.Center) {
                Text(stringResource(R.string.picker_none_left), style = MaterialTheme.typography.bodyMedium, color = polaris.inkSoft)
            }
        }
        if (onAll != null) AllCell(at, SegmentedButtonDefaults.itemShape(1, cells, corners), Modifier.width(more).fillMaxHeight(), onAll)
    }
}

/** Each departure says its line: more than one line's would do ([isShared]), or are on show. */
private fun List<DepartureChoices.Choice>.saysLines(isShared: Boolean): Boolean = isNotEmpty() && (isShared || any { it.line != null })

/** One departure: its [line] where the ride has more than one, its time, and what it means for you. */
@Composable
private fun Cell(choice: DepartureChoices.Choice, state: ChoiceState, line: String?, modifier: Modifier) {
    val isYours = state == ChoiceState.yours
    Column(modifier, horizontalAlignment = Alignment.CenterHorizontally) {
        if (line != null) Text(
            shortLineName(line), style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold,
            color = polaris.words(state), textAlign = TextAlign.Center, maxLines = 1,
        )
        Box {
            Text(
                Clock.of(choice.departure.expected), style = MaterialTheme.typography.labelLarge.tabular,
                fontWeight = if (isYours) FontWeight.Bold else if (state == ChoiceState.open) FontWeight.Medium else FontWeight.Normal,
                color = polaris.time(state, choice.departure.isLate, onChosen = true), textDecoration = if (state == ChoiceState.off) TextDecoration.LineThrough else null, maxLines = 1, softWrap = false,
            )
            // On the time it's true of, and hung off it so the times stay in line.
            if (choice.isLive(state)) Box(Modifier.align(Alignment.TopEnd).offset(x = 7.dp, y = 2.dp).size(5.dp).background(polaris.live, androidx.compose.foundation.shape.CircleShape))
        }
        val style = MaterialTheme.typography.labelSmall.tabular.copy(fontWeight = if (isYours) FontWeight.SemiBold else FontWeight.Medium, textAlign = TextAlign.Center)
        if (choice.isRun(state)) RunLabel(choiceText(choice, state), style, color = if (isYours) polaris.warningOnChosen else polaris.warning)
        else Text(choiceText(choice, state), style = style, color = polaris.words(state))
    }
}

/** What a departure you'd have to run for means, with the figure its bus has on the map. */
@Composable
internal fun RunLabel(text: String, style: TextStyle, modifier: Modifier = Modifier, color: Color = polaris.warning) {
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(1.dp), verticalAlignment = Alignment.CenterVertically) {
        Symbol(R.drawable.sym_directions_run, null, Modifier.size(with(LocalDensity.current) { style.fontSize.toDp() }), tint = color)
        Text(text, style = style, color = color)
    }
}

/** At large text they would be cut off side by side: one under another, yours ticked. */
@Composable
private fun PickerRows(
    board: DepartureBoard, ride: Leg, ready: Instant, run: Double, now: Instant, differences: Map<String, Int>?,
    onPick: (Departure) -> Unit, onAll: (() -> Unit)?, modifier: Modifier, isShared: Boolean,
) {
    val c = polaris
    val choices = DepartureChoices.make(board, ride, ready, now, differences, room = 4, run).choices
    val isNamed = choices.saysLines(isShared)
    val take = stringResource(R.string.picker_take)
    Column(modifier.fillMaxWidth().selectableGroup()) {
        choices.forEach { choice ->
            val line = choice.lineSaid(ride, isNamed)
            val state = choice.state(now)
            val spoken = spokenChoice(choice, state, line)
            HorizontalDivider(color = c.hairline)
            Row(
                Modifier.fillMaxWidth()
                    .selectable(state == ChoiceState.yours, enabled = state.canBeTaken, role = Role.RadioButton) { if (!choice.isYours) onPick(choice.departure) }
                    .then(if (state.canBeTaken && !choice.isYours) Modifier.semantics { onClick(label = take) { onPick(choice.departure); true } } else Modifier)
                    .heightIn(min = Dimens.control).padding(vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Column(Modifier.weight(1f).clearAndSetSemantics { contentDescription = spoken }) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            Clock.of(choice.departure.expected), style = MaterialTheme.typography.bodyLarge.tabular, fontWeight = if (state == ChoiceState.yours) FontWeight.Bold else FontWeight.Medium,
                            color = c.time(state, choice.departure.isLate), textDecoration = if (state == ChoiceState.off) TextDecoration.LineThrough else null,
                        )
                        if (choice.isLive(state)) LiveDot()
                    }
                    Text(
                        listOfNotNull(
                            line?.let(::shortLineName)?.ifEmpty { null }, choiceText(choice, state), if (choice.isRun(state)) stringResource(R.string.picker_if_you_run) else null,
                        ).joinToString(", "),
                        style = MaterialTheme.typography.bodyMedium, color = c.words(if (state == ChoiceState.yours) ChoiceState.open else state),
                    )
                }
                if (state == ChoiceState.yours) Symbol(R.drawable.go_check, null, Modifier.size(24.dp), tint = c.tint)
            }
        }
        HorizontalDivider(color = c.hairline)
        if (choices.isEmpty()) {
            Text(stringResource(R.string.picker_none_left), Modifier.padding(vertical = 12.dp), style = MaterialTheme.typography.bodyLarge, color = c.inkSoft)
            HorizontalDivider(color = c.hairline)
        }
        if (onAll != null) {
            Row(
                Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = onAll).heightIn(min = Dimens.control).padding(vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(stringResource(R.string.picker_all), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium, color = c.tint)
                Symbol(R.drawable.sym_chevron_right, null, Modifier.size(24.dp), tint = c.tint)
            }
            HorizontalDivider(color = c.hairline)
        }
    }
}

/** The room the control will take, so nothing below it jumps when the times are in. */
@Composable
internal fun PickerPlaceholder(modifier: Modifier = Modifier, isShared: Boolean = false) {
    val c = polaris
    val height = pickerHeight(isShared, LocalDensity.current.fontScale)
    val words = stringResource(R.string.strip_checking)
    Box(
        modifier.fillMaxWidth().height(height.dp).background(c.ink.copy(alpha = 0.05f), MaterialTheme.shapes.medium).clearAndSetSemantics { contentDescription = words },
        contentAlignment = Alignment.Center,
    ) { CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp, color = c.inkFaint) }
}
