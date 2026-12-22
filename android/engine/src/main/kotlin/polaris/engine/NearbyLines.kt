package polaris.engine

import java.time.Instant

/**
 * What "Leaving near you" and a line's page show of the nearby list as time passes. Ported from
 * Polaris/Views/HomeSheet.swift and Polaris/Views/LiveBusViews.swift. Plain, so it is tested on
 * the JVM; the app words it.
 */
object NearbyLines {
    /** Departures still to come: one that left more than 30 s ago is off the list, not "Now" for good. */
    fun stillToCome(departures: List<Departure>, now: Instant): List<Departure> = departures.filter { it.expected >= now.minusSeconds(30) }

    /**
     * The lines with something still to come, and only that: a row with no time on it says
     * nothing, so a line whose last departure the list knew of has gone is left out.
     */
    fun leaving(lines: List<NearbyLine>, now: Instant): List<NearbyLine> =
        lines.mapNotNull { line -> stillToCome(line.departures, now).takeIf { it.isNotEmpty() }?.let { line.copy(departures = it) } }

    /**
     * The line with [id] at [stopName] as [board] has it now, else as it was [opened]. Only the
     * same line at the same stop: the board follows you, and gives each line from whichever stop
     * is nearest.
     */
    fun latest(id: String, stopName: String, opened: NearbyLine?, board: List<NearbyLine>?): NearbyLine? =
        board?.firstOrNull { it.id == id && it.stopName == stopName } ?: opened

    /** What a line's page is called. */
    sealed interface Title {
        /** "Stop G". */
        data class Stop(val letter: String) : Title
        /** "Bus 73". */
        data class Bus(val line: String) : Title
        /** "Coach 025". */
        data class Coach(val line: String) : Title
        /** "Victoria line". */
        data class Line(val line: String) : Title
        /** The line's name as it is. */
        data class Name(val line: String) : Title
    }

    /** The stop's letter where there is one, else the line. The stop's name is in the header, where a long one has room. */
    fun title(line: NearbyLine, stopLetter: String?): Title = when {
        stopLetter != null -> Title.Stop(stopLetter)
        line.mode == LegMode.bus -> Title.Bus(line.line)
        line.mode == LegMode.coach -> Title.Coach(line.line)
        line.mode == LegMode.tube && !line.line.lowercase().endsWith("line") -> Title.Line(line.line)
        else -> Title.Name(line.line)
    }
}
