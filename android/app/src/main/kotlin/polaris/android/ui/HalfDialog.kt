package polaris.android.ui

import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.isSpecified
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.exclude
import androidx.compose.foundation.layout.ime
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import polaris.android.shell.LocalWindowLayout

/**
 * The app's dialogs. On a phone, Material's centred dialog. When the window is wide (an unfolded
 * phone), it opens on the leading half, over the card it belongs to, so its text never runs
 * across the fold. The title and the buttons stay put and the content between them scrolls.
 */
@Composable
fun HalfDialog(
    onDismissRequest: () -> Unit,
    title: String?,
    confirmButton: @Composable () -> Unit,
    dismissButton: (@Composable () -> Unit)? = null,
    /** Inside the dialog's edge; 0 for content that needs the full width (the date picker). */
    contentPadding: androidx.compose.ui.unit.Dp = 24.dp,
    /** For content too tall to scroll in what a short window leaves between the title and the buttons (the calendar): the whole dialog scrolls. */
    scrollsWhole: Boolean = false,
    content: @Composable () -> Unit,
) {
    val layout = LocalWindowLayout.current
    Dialog(onDismissRequest, DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        BoxWithConstraints(
            Modifier
                .fillMaxSize()
                // A plain tap outside dismisses; not a clickable, so TalkBack doesn't offer an unlabelled
                // full-screen button (back and the dialog's own buttons are its ways out).
                .pointerInput(onDismissRequest) { detectTapGestures { onDismissRequest() } }
                .windowInsetsPadding(WindowInsets.safeDrawing),
            contentAlignment = if (layout.wide) Alignment.CenterStart else Alignment.Center,
        ) {
            Surface(
                // Clicks inside the dialog don't dismiss it.
                modifier = Modifier
                    .then(if (layout.wide) Modifier.padding(start = 16.dp).width(layout.cardWidth) else Modifier.padding(24.dp).widthIn(max = 560.dp))
                    .pointerInput(Unit) { detectTapGestures { } },
                shape = MaterialTheme.shapes.extraLarge,
                color = MaterialTheme.colorScheme.surfaceContainerHigh,
                tonalElevation = 6.dp,
            ) {
                // Only the content scrolls, so the title and the buttons stay in view on a short window.
                // That holds only while the content keeps a few lines' height between them (measured:
                // what the window leaves after the title and buttons as they are at this text size).
                // With less (a wrapping title at large text on a phone on its side, the keyboard up),
                // the whole dialog scrolls instead.
                val density = LocalDensity.current
                var titleHeight by remember { mutableIntStateOf(0) }
                var buttonsHeight by remember { mutableIntStateOf(0) }
                val room = this@BoxWithConstraints.maxHeight - (if (layout.wide) 0.dp else 48.dp) - 48.dp - with(density) { (titleHeight + buttonsHeight).toDp() }
                val pinned = !scrollsWhole && room >= 120.dp * density.fontScale.coerceAtLeast(1f)
                val scroll = rememberScrollState()
                val line = MaterialTheme.colorScheme.outline
                Column((if (pinned) Modifier else Modifier.verticalScroll(scroll)).padding(vertical = 24.dp, horizontal = contentPadding)) {
                    title?.let {
                        Text(it, Modifier.onSizeChanged { size -> titleHeight = size.height }.padding(bottom = 16.dp).semantics { heading() }, style = MaterialTheme.typography.headlineSmall)
                    }
                    // One place for the content whichever part scrolls, so what is in it (a field with
                    // the keyboard up) is kept when the height changes. A line where more is above or
                    // below is the only sign that it scrolls.
                    Box(
                        if (pinned) Modifier.weight(1f, fill = false)
                            .drawWithContent {
                                drawContent()
                                val stroke = 1.dp.toPx()
                                if (scroll.canScrollBackward) drawLine(line, Offset(0f, stroke / 2), Offset(size.width, stroke / 2), stroke)
                                if (scroll.canScrollForward) drawLine(line, Offset(0f, size.height - stroke / 2), Offset(size.width, size.height - stroke / 2), stroke)
                            }
                            .verticalScroll(scroll)
                        else Modifier,
                    ) { content() }
                    Row(Modifier.fillMaxWidth().onSizeChanged { size -> buttonsHeight = size.height }.padding(top = 16.dp, end = if (contentPadding == 0.dp) 16.dp else 0.dp), horizontalArrangement = androidx.compose.foundation.layout.Arrangement.End) {
                        dismissButton?.invoke()
                        confirmButton()
                    }
                }
            }
        }
    }
}

/**
 * Whether a [HalfDialog] in this window has room for Material's upright time dial above its
 * buttons, with [above] of other content over it: one rule for every time dialog. It goes by the
 * window's measured height (the one the shell lays out from) less the system bars, the dialog's
 * own edges, its title and its buttons. Where it doesn't fit, and at large text, where the dial's
 * numbers crowd, the dialog asks for typed hours and minutes instead.
 */
@Composable
fun timeDialFits(above: Dp = 0.dp): Boolean {
    val layout = LocalWindowLayout.current
    val fontScale = LocalDensity.current.fontScale
    if (fontScale >= 1.5f) return false
    // The bars and cutouts, not the keyboard: the answer must not change as the keyboard comes and goes.
    val bars = WindowInsets.safeDrawing.exclude(WindowInsets.ime).asPaddingValues()
    val height = layout.height.takeIf { it.isSpecified } ?: androidx.compose.ui.platform.LocalConfiguration.current.screenHeightDp.dp
    val around = (if (layout.wide) 0.dp else 48.dp) + 48.dp // outside the dialog on a phone, and inside its edge
    val title = 32.dp * fontScale + 16.dp
    val buttons = 16.dp + 48.dp
    // The digits, the gap and the dial are 372 dp tall; a little over, so it is never a tight fit.
    return height - bars.calculateTopPadding() - bars.calculateBottomPadding() - around - title - buttons - above >= 400.dp
}
