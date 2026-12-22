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
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import polaris.android.R
import polaris.android.ui.Clock
import polaris.android.ui.Dimens
import polaris.android.ui.SEPARATOR
import polaris.android.ui.Symbol
import polaris.android.ui.polaris
import polaris.android.ui.shortLineName
import polaris.engine.Departure
import polaris.engine.DepartureBoard
import polaris.engine.DepartureChoices
import polaris.engine.Leg
import polaris.engine.StopName
import java.time.Instant

/** From here up the page stacks what it sets side by side: names over times, departures as rows. */
internal const val STACKED = 1.5f

/** The least width a departure's time and what it means need at ordinary text, in dp. */
private const val SEGMENT = 58f

/** How many departures fit across [width] dp with their words whole, beside [more] dp for the way to them all. None are cut: fewer show instead. */
internal fun pickerRoom(width: Float, fontScale: Float, more: Float): Int =
    ((width - more) / (SEGMENT * maxOf(1f, fontScale))).toInt().coerceIn(1, 6)

/**
 * Earlier and later departures for one ride, as one control: yours is the chosen one, and a tap on
 * another takes it, re-timing the whole route. The last cell opens every departure ([onAll]; null
 * where there's nowhere to open them).
 *
 * @param ready when you can be at the stop at the soonest.
 * @param differences what each would do to when you get there, in minutes.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DeparturePicker(
    board: DepartureBoard, ride: Leg, ready: Instant, now: Instant, differences: Map<String, Int>?,
    onPick: (Departure) -> Unit, onAll: (() -> Unit)?, modifier: Modifier = Modifier,
) {
    val fontScale = LocalDensity.current.fontScale
    if (fontScale >= STACKED) return PickerRows(board, ride, ready, now, differences, onPick, onAll, modifier)
    val c = polaris
    val outline = MaterialTheme.colorScheme.outlineVariant
    val label = stringResource(R.string.picker_label)
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val room = pickerRoom(maxWidth.value, fontScale, if (onAll == null) 0f else Dimens.control.value)
        val choices = DepartureChoices.make(board, ride, ready, now, differences, room).choices
        val named = choices.names(ride)
        val cells = choices.size + if (onAll == null) 0 else 1
        val corners = MaterialTheme.shapes.medium
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().height(IntrinsicSize.Max).semantics { contentDescription = label }) {
            choices.forEachIndexed { index, choice ->
                val spoken = spokenChoice(choice, named?.let { choice.line ?: it })
                SegmentedButton(
                    selected = choice.isYours,
                    onClick = { if (!choice.isYours) onPick(choice.departure) },
                    shape = SegmentedButtonDefaults.itemShape(index, cells, corners),
                    modifier = Modifier.heightIn(min = Dimens.control).fillMaxHeight(),
                    enabled = !choice.isOff,
                    colors = SegmentedButtonDefaults.colors(
                        activeContainerColor = c.tint.copy(alpha = if (c.isNight) 0.3f else 0.14f), activeContentColor = c.ink, activeBorderColor = outline,
                        inactiveContainerColor = Color.Transparent, inactiveContentColor = c.ink, inactiveBorderColor = outline,
                        disabledInactiveContainerColor = Color.Transparent, disabledInactiveContentColor = c.ink, disabledInactiveBorderColor = outline,
                        disabledActiveContainerColor = c.tint.copy(alpha = 0.1f), disabledActiveContentColor = c.ink, disabledActiveBorderColor = outline,
                    ),
                    border = BorderStroke(1.dp, outline),
                    contentPadding = PaddingValues(horizontal = 2.dp, vertical = 6.dp),
                    icon = {},
                    label = { Cell(choice, named?.let { choice.line ?: it }, Modifier.clearAndSetSemantics { contentDescription = spoken }) },
                )
            }
            if (onAll != null) {
                val all = stringResource(R.string.strip_all, StopName.short(board.stopName.ifEmpty { ride.fromName }))
                // A door, not another time: its own width, and a button to TalkBack.
                Surface(
                    onClick = onAll,
                    modifier = Modifier.width(Dimens.control).fillMaxHeight().semantics { contentDescription = all; role = Role.Button },
                    shape = SegmentedButtonDefaults.itemShape(cells - 1, cells, corners),
                    color = Color.Transparent, border = BorderStroke(1.dp, outline),
                ) {
                    Box(contentAlignment = Alignment.Center) { Symbol(R.drawable.sym_more_horiz, null, Modifier.size(20.dp), tint = c.inkSoft) }
                }
            }
        }
    }
}

/** The ride's own line, to be said of each departure where some are another line's; null where all are the same. */
private fun List<DepartureChoices.Choice>.names(ride: Leg): String? = if (any { it.line != null }) ride.line.orEmpty() else null

/** One departure: its [line] where the ride has more than one, its time, and what it means for you. */
@Composable
private fun Cell(choice: DepartureChoices.Choice, line: String?, modifier: Modifier) {
    val c = polaris
    val departure = choice.departure
    Column(
        modifier.alpha(if (choice.isTooSoon || choice.isOff) 0.5f else 1f),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (line != null) Text(
            shortLineName(line), style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold,
            color = if (choice.isYours) c.ink else c.inkSoft, textAlign = TextAlign.Center, maxLines = 1,
        )
        Box {
            Text(
                Clock.of(departure.expected), style = MaterialTheme.typography.labelLarge.tabular,
                fontWeight = if (choice.isYours) FontWeight.Bold else FontWeight.Medium,
                color = if (choice.isOff || departure.isLate) c.warning else c.ink,
                textDecoration = if (choice.isOff) TextDecoration.LineThrough else null, maxLines = 1, softWrap = false,
            )
            // On the time it's true of, and hung off it so the times stay in line.
            if (departure.isRealtime && !choice.isOff && !choice.isTooSoon) Box(Modifier.align(Alignment.TopEnd).offset(x = 7.dp, y = 2.dp).size(5.dp).background(c.live, androidx.compose.foundation.shape.CircleShape))
        }
        Text(
            captionText(choice.caption), style = MaterialTheme.typography.labelSmall.tabular,
            fontWeight = if (choice.isYours) FontWeight.SemiBold else FontWeight.Medium,
            color = if (choice.isYours) c.ink else c.inkSoft, textAlign = TextAlign.Center,
        )
    }
}

/** At large text they would be cut off side by side: one under another, yours ticked. */
@Composable
private fun PickerRows(
    board: DepartureBoard, ride: Leg, ready: Instant, now: Instant, differences: Map<String, Int>?,
    onPick: (Departure) -> Unit, onAll: (() -> Unit)?, modifier: Modifier,
) {
    val c = polaris
    val choices = DepartureChoices.make(board, ride, ready, now, differences, room = 4).choices
    val named = choices.names(ride)
    Column(modifier.fillMaxWidth().selectableGroup()) {
        choices.forEach { choice ->
            val line = named?.let { choice.line ?: it }
            val spoken = spokenChoice(choice, line)
            HorizontalDivider(color = c.hairline)
            Row(
                Modifier.fillMaxWidth()
                    .selectable(choice.isYours, enabled = !choice.isOff, role = Role.RadioButton) { if (!choice.isYours) onPick(choice.departure) }
                    .heightIn(min = Dimens.control).padding(vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Column(Modifier.weight(1f).alpha(if (choice.isTooSoon || choice.isOff) 0.5f else 1f).clearAndSetSemantics { contentDescription = spoken }) {
                    Text(
                        listOfNotNull(Clock.of(choice.departure.expected), line?.let(::shortLineName)).joinToString(SEPARATOR),
                        style = MaterialTheme.typography.bodyLarge.tabular, fontWeight = if (choice.isYours) FontWeight.Bold else FontWeight.Medium,
                        color = if (choice.isOff || choice.departure.isLate) c.warning else c.ink,
                        textDecoration = if (choice.isOff) TextDecoration.LineThrough else null,
                    )
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (choice.departure.isRealtime && !choice.isOff && !choice.isTooSoon) LiveDot()
                        Text(captionText(choice.caption), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
                    }
                }
                if (choice.isYours) Symbol(R.drawable.go_check, null, Modifier.size(24.dp), tint = c.tint)
            }
        }
        HorizontalDivider(color = c.hairline)
        if (onAll != null) {
            Row(
                Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = onAll).heightIn(min = Dimens.control).padding(vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(stringResource(R.string.picker_all), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge, color = c.ink)
                Symbol(R.drawable.sym_chevron_right, null, Modifier.size(24.dp), tint = c.inkFaint)
            }
            HorizontalDivider(color = c.hairline)
        }
    }
}

/** The room the control will take, so nothing below it jumps when the times are in. */
@Composable
internal fun PickerPlaceholder(modifier: Modifier = Modifier) {
    val c = polaris
    val words = stringResource(R.string.strip_checking)
    Box(
        modifier.fillMaxWidth().height(52.dp).background(c.ink.copy(alpha = 0.05f), MaterialTheme.shapes.medium).clearAndSetSemantics { contentDescription = words },
        contentAlignment = Alignment.Center,
    ) { CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp, color = c.inkFaint) }
}
