package polaris.android.ui

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.luminance
import polaris.android.journey.ChoiceState
import polaris.android.journey.time
import polaris.android.journey.words
import kotlin.test.Test
import kotlin.test.assertTrue

/** Words can be read over what's really behind them, by day and by night: 4.5 to 1, whatever state they tell of. */
class ContrastTest {
    private fun ratio(ink: Color, behind: Color): Double {
        val (light, dark) = listOf(ink.luminance(), behind.luminance()).sortedDescending()
        return (light + 0.05) / (dark + 0.05)
    }

    private fun assertReads(ink: Color, behind: Color, what: String) = ratio(ink, behind).let { assertTrue(it >= 4.5, "$what: %.2f to 1".format(it)) }

    private val palettes = listOf("day" to PolarisColors.day, "night" to PolarisColors.night)

    /** The departures control stands on the paper (a route's page) and on a surface (its card, and Go). */
    @Test fun everyDepartureOnTheControlCanBeRead() = palettes.forEach { (name, c) ->
        for ((where, ground) in listOf("paper" to c.paper, "surface" to c.surface)) for (state in ChoiceState.entries) for (isLate in listOf(false, true)) {
            val behind = if (state == ChoiceState.yours) c.chosen.compositeOver(ground) else ground
            assertReads(c.time(state, isLate, onChosen = true), behind, "$name, $where, $state, late $isLate: its time")
            assertReads(c.words(state), behind, "$name, $where, $state: what it means")
        }
    }

    /** Go's step button ("I'm on the 73"), on the sheet's paper or a question's card. */
    @Test fun aSecondActionCanBeRead() = palettes.forEach { (name, c) ->
        for ((where, ground) in listOf("paper" to c.paper, "surface" to c.surface)) assertReads(c.tint, c.tonal.compositeOver(ground), "$name, $where")
    }

    @Test fun everyRowOfTheFullListCanBeRead() = palettes.forEach { (name, c) ->
        for (state in ChoiceState.entries) for (isLate in listOf(false, true)) {
            val behind = if (state == ChoiceState.yours) c.chosenRow.compositeOver(c.surface) else c.surface
            assertReads(c.time(state, isLate), behind, "$name, $state, late $isLate: its time")
            assertReads(c.words(state), behind, "$name, $state: what it means")
            assertReads(c.inkSoft, behind, "$name, $state: its details")
        }
    }
}
