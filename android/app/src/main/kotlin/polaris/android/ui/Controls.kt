package polaris.android.ui

import androidx.annotation.DrawableRes
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.height
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.material3.FilterChipDefaults
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.ProvideTextStyle
import androidx.compose.material3.Shapes
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.graphics.RectangleShape
import polaris.android.R

/** The sizes every screen shares, so a row of controls lines up wherever it is. */
object Dimens {
    /** The least height of anything you can tap: every button is this tall, not only its touch area. */
    val control = 48.dp
    /** An icon inside a button, and the gap between it and the label. */
    val buttonIcon = 18.dp
    val buttonIconGap = 8.dp
    /** From the screen's edge to a page's content. */
    val page = 16.dp
    /** Inside the ends of a button that sits in a row of them, so three fit across a phone. */
    val compactButton = PaddingValues(horizontal = 16.dp, vertical = 8.dp)
    /** Between the groups of a page. */
    val group = 12.dp
}

/**
 * One set of corners: menus and fields (extra small), small boxes (small), rows that stand alone
 * (medium), grouped surfaces (large, [SurfaceShape]) and sheets, dialogs and the search field
 * (extra large).
 */
val PolarisShapes = Shapes(
    extraSmall = RoundedCornerShape(12.dp),
    small = RoundedCornerShape(12.dp),
    medium = RoundedCornerShape(14.dp),
    large = RoundedCornerShape(18.dp),
    extraLarge = RoundedCornerShape(28.dp),
)

/** A button's label: one weight everywhere. */
@Composable
private fun Label(content: @Composable RowScope.() -> Unit): @Composable RowScope.() -> Unit = {
    ProvideTextStyle(LocalTextStyle.current.copy(fontWeight = FontWeight.SemiBold)) { content() }
}

/** The screen's one main action: filled in the tint. */
@Composable
fun PrimaryButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    content: @Composable RowScope.() -> Unit,
) {
    val c = polaris
    Button(
        onClick = onClick,
        modifier = modifier.heightIn(min = Dimens.control),
        enabled = enabled,
        colors = ButtonDefaults.buttonColors(containerColor = c.tint, contentColor = if (c.isNight) c.navy else Color.White),
        content = Label(content),
    )
}

/** A second action that still wants weight: a wash of the tint. */
@Composable
fun TonalButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    content: @Composable RowScope.() -> Unit,
) {
    val c = polaris
    FilledTonalButton(
        onClick = onClick,
        modifier = modifier.heightIn(min = Dimens.control),
        enabled = enabled,
        colors = ButtonDefaults.filledTonalButtonColors(containerColor = c.tint.copy(alpha = if (c.isNight) 0.22f else 0.12f), contentColor = c.tint),
        content = Label(content),
    )
}

/** An action beside the main one, or a control that opens a menu: an outline in [tone]. */
@Composable
fun OutlineButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    tone: Color = polaris.tint,
    contentPadding: PaddingValues = ButtonDefaults.ContentPadding,
    content: @Composable RowScope.() -> Unit,
) {
    OutlinedButton(
        onClick = onClick,
        modifier = modifier.heightIn(min = Dimens.control),
        enabled = enabled,
        colors = ButtonDefaults.outlinedButtonColors(contentColor = tone),
        // The edge is what says it can be tapped, so it keeps the outline's full 3:1 against the page.
        border = BorderStroke(1.dp, if (enabled) MaterialTheme.colorScheme.outline else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.12f)),
        contentPadding = contentPadding,
        content = Label(content),
    )
}

/** The quietest action: words in the tint (or [tone]), still a full-height target. */
@Composable
fun QuietButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    tone: Color = polaris.tint,
    contentPadding: PaddingValues = ButtonDefaults.TextButtonContentPadding,
    content: @Composable RowScope.() -> Unit,
) {
    // With no padding at its ends (a link in running text) the round ends would cut into the words
    // once they wrap, so such a button is square.
    val flush = contentPadding.calculateLeftPadding(LayoutDirection.Ltr) == 0.dp
    TextButton(
        onClick = onClick,
        modifier = modifier.heightIn(min = Dimens.control),
        enabled = enabled,
        shape = if (flush) RectangleShape else ButtonDefaults.textShape,
        colors = ButtonDefaults.textButtonColors(contentColor = tone),
        contentPadding = contentPadding,
        content = Label(content),
    )
}

/**
 * One of a few choices shown together (days of the week): the same height and round ends as the
 * buttons it sits beside, filled with a wash of the tint when chosen.
 */
@Composable
fun ChoiceChip(selected: Boolean, onClick: () -> Unit, label: String, modifier: Modifier = Modifier) {
    val c = polaris
    FilterChip(
        selected = selected,
        onClick = onClick,
        label = { Text(label, fontWeight = FontWeight.SemiBold, maxLines = 1) },
        modifier = modifier.heightIn(min = Dimens.control),
        shape = CircleShape,
        colors = FilterChipDefaults.filterChipColors(
            labelColor = c.ink,
            selectedContainerColor = c.tint.copy(alpha = if (c.isNight) 0.3f else 0.14f),
            selectedLabelColor = c.ink,
        ),
        border = FilterChipDefaults.filterChipBorder(enabled = true, selected = selected, borderColor = MaterialTheme.colorScheme.outline),
    )
}

/** An icon before a button's label, at the one size and gap. */
@Composable
fun ButtonIcon(@DrawableRes id: Int) {
    Symbol(id, null, Modifier.size(Dimens.buttonIcon))
    Spacer(Modifier.width(Dimens.buttonIconGap))
}

/** An icon after a button's label (it opens a menu, or another app): the same size, closer in, as it belongs to the word. */
@Composable
fun ButtonTrailingIcon(@DrawableRes id: Int) {
    Spacer(Modifier.width(4.dp))
    Symbol(id, null, Modifier.size(Dimens.buttonIcon))
}

/**
 * One choice of a few, side by side. Every segment is as tall as the tallest, so a label that
 * wraps (large text, a narrow screen) never leaves its neighbours shorter.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun <T> SegmentedChoice(choices: List<Pair<T, String>>, current: T, modifier: Modifier = Modifier, enabled: Boolean = true, pick: (T) -> Unit) {
    SingleChoiceSegmentedButtonRow(modifier.fillMaxWidth().height(IntrinsicSize.Max)) {
        choices.forEachIndexed { index, (value, label) ->
            SegmentedButton(
                selected = value == current,
                onClick = { pick(value) },
                shape = SegmentedButtonDefaults.itemShape(index, choices.size),
                modifier = Modifier.heightIn(min = Dimens.control).fillMaxHeight(),
                enabled = enabled,
                label = { Text(label, textAlign = TextAlign.Center) },
            )
        }
    }
}

/**
 * The top of a full page (Settings, Alerts, a picker, the licences): back, the title, and
 * whatever the page acts with at the far end. One style for every page's title. A page shown
 * beside its list has no back ([onBack] null): its title starts at the page's edge.
 */
@Composable
fun PageBar(
    title: String,
    back: String?,
    onBack: (() -> Unit)?,
    modifier: Modifier = Modifier,
    @DrawableRes backIcon: Int = R.drawable.sym_arrow_back,
    /** A long title, set a size smaller so it takes fewer lines. */
    long: Boolean = false,
    /** A title of the person's own (an alert's name): every line of it shows, never an ellipsis. */
    whole: Boolean = false,
    actions: @Composable RowScope.() -> Unit = {},
) {
    Row(modifier.fillMaxWidth().heightIn(min = 56.dp).padding(start = 4.dp, end = 4.dp, top = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        if (onBack != null) IconButton(onClick = onBack) { Symbol(backIcon, back) } else Spacer(Modifier.width(Dimens.page - 4.dp))
        Text(
            title,
            Modifier.weight(1f).padding(end = 12.dp).semantics { heading() },
            style = if (long) MaterialTheme.typography.titleMedium else MaterialTheme.typography.titleLarge,
            color = polaris.ink,
            maxLines = if (whole) Int.MAX_VALUE else 2,
            overflow = TextOverflow.Ellipsis,
        )
        actions()
    }
}
