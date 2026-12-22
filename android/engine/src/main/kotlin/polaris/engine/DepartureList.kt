package polaris.engine

import java.time.Instant

/** Every departure of a ride, as its list shows them. Ported from BoardSheet in Polaris/Views/DepartureViews.swift. */
data class DepartureList(
    val departures: List<Departure>,
    /** What every one listed has in common, said once over the list and left off its rows. */
    val shared: Shared = Shared.of(departures),
) {
    data class Shared(
        /** Where they all go, and by which lines, where that says enough to leave both off the rows. */
        val lines: List<String>,
        val headsign: String?,
        val isOneLine: Boolean,
        val isOnePlatform: Boolean,
    ) {
        companion object {
            /** More lines than this don't read as a heading. */
            private const val MOST_LINES = 3

            fun of(departures: List<Departure>): Shared {
                val lines = departures.map { it.line }.distinct()
                // Named only when each says when it gets there: a row with nothing but a time is no use.
                val end = departures.map { it.headsign }.distinct().singleOrNull()?.takeIf { end ->
                    end.isNotEmpty() && departures.size > 1 && lines.size <= MOST_LINES && departures.all { it.arrivalThere != null }
                }
                return Shared(lines, end, lines.size == 1, departures.map { it.platform }.distinct().size == 1)
            }
        }
    }

    companion object {
        /** How many that have gone stay on the list, to see what you missed. */
        private const val GONE_KEPT = 2

        /** The last couple that have gone, then everything to come. */
        fun of(board: DepartureBoard?, now: Instant): DepartureList {
            val departures = board?.departures.orEmpty()
            return DepartureList(departures.drop(maxOf(0, departures.takeWhile { it.hasGone(now) }.size - GONE_KEPT)))
        }
    }
}
