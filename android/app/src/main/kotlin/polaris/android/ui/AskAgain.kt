package polaris.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import polaris.android.R

/** An action as wide as the card it closes ("Show 3 more", "Try again"): all of the row takes the tap. */
@Composable
fun RowButton(label: String, modifier: Modifier = Modifier, symbol: Int? = null, enabled: Boolean = true, onClick: () -> Unit) {
    QuietButton(onClick = onClick, modifier = modifier.fillMaxWidth(), enabled = enabled) {
        if (symbol != null) ButtonIcon(symbol)
        Text(label)
    }
}

/**
 * Why there are no departures to show, over the button that asks again (iOS's `AskAgain`): off
 * until asking would do anything ([ready]), and a spinner while it is.
 */
@Composable
fun AskAgain(why: String, button: String, asking: Boolean, ready: Boolean, askingLabel: String, onAsk: () -> Unit) {
    val c = polaris
    Column(Modifier.fillMaxWidth()) {
        Text(why, Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp), style = MaterialTheme.typography.bodyMedium, color = c.inkSoft)
        HorizontalDivider(Modifier.padding(horizontal = 12.dp), color = c.hairline)
        if (asking) {
            Box(Modifier.fillMaxWidth().heightIn(min = Dimens.control), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(Modifier.size(20.dp).semantics { contentDescription = askingLabel }, strokeWidth = 2.dp)
            }
        } else {
            RowButton(button, symbol = R.drawable.sym_refresh, enabled = ready, onClick = onAsk)
        }
    }
}
