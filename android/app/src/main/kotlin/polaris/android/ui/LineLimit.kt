package polaris.android.ui

import androidx.compose.runtime.Composable
import androidx.compose.ui.platform.LocalDensity

/** How many lines a row's words may take: [lines] at ordinary sizes, as many as they need in large text. */
@Composable
fun lineLimit(lines: Int): Int = lineLimit(lines, LocalDensity.current.fontScale)

fun lineLimit(lines: Int, fontScale: Float): Int = if (fontScale >= 1.3f) Int.MAX_VALUE else lines
