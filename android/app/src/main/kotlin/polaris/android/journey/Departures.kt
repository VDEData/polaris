package polaris.android.journey

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import polaris.android.R
import polaris.android.ui.Dimens
import polaris.android.ui.PolarisColors
import polaris.android.ui.Symbol
import polaris.android.ui.modeIcon
import polaris.android.ui.polaris
import polaris.android.ui.shortLineName
import polaris.android.ui.toColor
import polaris.engine.JourneyMap
import polaris.engine.LegMode
import polaris.engine.Loadable
import polaris.engine.RGB
import polaris.engine.ServiceAlert
import polaris.engine.Strip
import java.time.Instant
import kotlin.math.roundToInt

/** The time now, moving on every [seconds], for countdowns and "gone". */
@Composable
fun ticking(seconds: Long = 20): Instant {
    val now by produceState(Instant.now()) {
        while (true) {
            delay(seconds * 1000)
            value = Instant.now()
        }
    }
    return now
}

/** "26 min", "1 h 05", as iOS's `minutesText`. */
@Composable
fun durationText(seconds: Double): String {
    val minutes = Strip.roundAway(seconds / 60)
    return if (minutes < 60) stringResource(R.string.journey_duration_minutes, minutes)
    else stringResource(R.string.journey_duration_hours, minutes / 60, "%02d".format(java.util.Locale.ROOT, minutes % 60))
}

/** "+3 min", "−2 min". */
@Composable
fun signedText(minutes: Int): String =
    if (minutes >= 0) stringResource(R.string.strip_later, minutes) else stringResource(R.string.strip_sooner, -minutes)

/** A line's label for a departure (no leg to hand): mode icon plus its name, in its colour. */
@Composable
fun DeparturePill(mode: LegMode, line: String, color: RGB?, modifier: Modifier = Modifier) {
    val c = polaris
    val own = color ?: JourneyMap.unknownLine
    val ink = if (own.luminance < 0.6) Color.White else PolarisColors.Navy
    val pale = if (c.isNight) own.luminance < 0.2 else own.luminance > 0.7
    Row(
        modifier
            .background(own.toColor(), RoundedCornerShape(6.dp))
            .then(if (pale) Modifier.border(if (c.isNight) 1.dp else 0.5.dp, if (c.isNight) Color.White.copy(alpha = 0.35f) else c.hairline, RoundedCornerShape(6.dp)) else Modifier)
            .heightIn(min = 24.dp)
            .padding(horizontal = 7.dp, vertical = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Symbol(modeIcon(mode), null, Modifier.size(14.dp), tint = ink)
        Text(shortLineName(line), color = ink, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold, maxLines = 1, softWrap = false)
    }
}

/** The small green dot for times from a live feed. */
@Composable
fun LiveDot(modifier: Modifier = Modifier) {
    val label = stringResource(R.string.journey_live)
    Box(modifier.size(7.dp).background(polaris.live, CircleShape).semantics { contentDescription = label })
}

/** Why a board or nearby list couldn't load, in words. */
@Composable
fun reasonText(reason: Loadable.Reason): String = stringResource(
    when (reason) {
        Loadable.Reason.offline -> R.string.board_offline
        Loadable.Reason.notAnswering -> R.string.board_not_answering
        Loadable.Reason.failed -> R.string.board_failed
    },
)

/** An operator's status line ("Minor delays"), opening to the full message (iOS's `AlertLine`). */
@Composable
fun AlertLine(alert: ServiceAlert, modifier: Modifier = Modifier, minor: Boolean = false) {
    val c = polaris
    // One with nothing more to say than its heading doesn't open.
    val more = alert.detail?.takeIf { it.isNotBlank() && it.trim() != alert.header.trim() }
    var expanded by rememberSaveable(alert.header, alert.detail) { mutableStateOf(false) }
    val turned by animateFloatAsState(if (expanded) 180f else 0f, label = "chevron")
    val hint = stringResource(R.string.journey_read_notice)
    Row(
        Modifier.fillMaxWidth()
            .then(if (more != null) Modifier.clickable(role = Role.Button, onClickLabel = if (expanded) null else hint) { expanded = !expanded }.heightIn(min = Dimens.control) else Modifier)
            .then(modifier).padding(vertical = 4.dp),
        verticalAlignment = if (expanded) Alignment.Top else Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Symbol(if (minor) R.drawable.sym_info else R.drawable.sym_warning, null, Modifier.size(16.dp).padding(top = 1.dp), tint = if (minor) c.inkSoft else c.warning)
        Column(Modifier.weight(1f, fill = false), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(alert.header, style = MaterialTheme.typography.labelLarge, color = c.ink)
            if (expanded && more != null) Text(more, style = MaterialTheme.typography.bodySmall, color = c.inkSoft)
        }
        if (more != null) Symbol(R.drawable.sym_keyboard_arrow_down, null, Modifier.size(18.dp).graphicsLayer { rotationZ = turned }, tint = c.inkSoft)
    }
}

/** "350 m", "1.2 km". */
@Composable
fun distanceText(metres: Double): String =
    if (metres < 1000) stringResource(R.string.journey_metres, ((metres / 10).roundToInt() * 10))
    else stringResource(R.string.journey_kilometres, "%.1f".format(java.util.Locale.UK, metres / 1000))
