package polaris.engine

import java.util.Locale

/**
 * A ride being watched for live buses and what's known of them so far: which of TfL's routes each of
 * its lines is, and what TfL last said about their buses. The map ([LiveBusStore]) and the page's
 * times ([RideTimes]) both work from it, so they can't match a line to different stops. It never
 * changes: each answer makes a new one.
 */
internal data class BusRide(
    val watch: BusWatch,
    /** The lines found on TfL's routes, by id. */
    val found: Map<String, BusSnapshot.Line> = emptyMap(),
    /** Lines TfL has no route for that does this ride, both ways asked: not looked for again. */
    val noMatch: Set<String> = emptySet(),
    /** Why a line isn't found yet, for those looked for without an answer. */
    val lookupProblems: Map<String, TfLBusFeed.Problem> = emptyMap(),
    val answers: Map<String, TfLBusFeed.Answer> = emptyMap(),
    val timesProblem: TfLBusFeed.Problem? = null,
    val heardBack: Boolean = false,
) {
    val snapshot: BusSnapshot? by lazy {
        val lines = watch.allLines.mapNotNull { line -> found[line.lineID]?.copy(line = line, answeredAt = answers[line.lineID]?.at) }
        val said = lines.mapNotNull { answers[it.line.lineID] }
        if (said.isEmpty()) null
        else BusSnapshot(watch, lines, said.flatMap { it.predictions }, said.maxOf { it.at }, said.flatMap { it.passed })
    }

    val missing: List<BusWatch.WatchedLine> get() = watch.allLines.filter { it.lineID !in found && it.lineID !in noMatch }

    /** TfL has no route for any of its lines that does this ride: nothing live to miss. */
    val isElsewhere: Boolean get() = watch.allLines.all { it.lineID in noMatch }

    /** Why something about it isn't known, where the last try came to nothing. */
    val problem: TfLBusFeed.Problem? get() = timesProblem ?: missing.firstNotNullOfOrNull { lookupProblems[it.lineID] }

    /** Until every line has been looked for and TfL has said something: before that, no buses means nothing. */
    val isLoading: Boolean get() = !heardBack || missing.any { it.lineID !in lookupProblems }

    /** What still holds for [next], the same ride with other lines or another time. */
    fun continuing(next: BusWatch): BusRide {
        if (next == watch) return this
        val same = next.allLines.filter { line ->
            watch.allLines.any { it.lineID == line.lineID && it.boarding == line.boarding && it.alighting == line.alighting }
        }.map { it.lineID }.toSet()
        return BusRide(next, found.filterKeys { it in same }, noMatch.intersect(same), lookupProblems.filterKeys { it in same },
            answers, timesProblem, heardBack)
    }

    /** With [line] looked for among its [known] routes. A line isn't given up on until both ways have been answered. */
    fun looking(line: BusWatch.WatchedLine, known: TfLBusFeed.Routes): BusRide {
        val isHalfKnown = known.problem != null
        val match = if (line.lineID == watch.lineID) plannedRoute(known.routes, line, requireAlighting = isHalfKnown)
        else otherRoute(known.routes, line, watch.boarding, requireAlighting = isHalfKnown)
        return when {
            match != null -> copy(found = found + (line.lineID to match), lookupProblems = lookupProblems - line.lineID)
            known.problem != null -> copy(lookupProblems = lookupProblems + (line.lineID to known.problem))
            else -> copy(noMatch = noMatch + line.lineID, lookupProblems = lookupProblems - line.lineID)
        }
    }

    /** With TfL's latest [times]. */
    fun hearing(times: TfLBusFeed.Times): BusRide = copy(answers = answers + times.answers, timesProblem = times.problem, heardBack = true)

    companion object {
        /** How far another line's stop can be from the ride's: the other side of a junction, not the next one along. */
        const val OTHER_BOARDING_METRES = 220.0
        const val ALIGHTING_METRES = 250.0
        /** Sources put one stop up to this far apart. */
        const val SAME_STOP_METRES = 60.0

        private fun plannedRoute(
            routes: List<TfLBuses.Route>,
            line: BusWatch.WatchedLine,
            requireAlighting: Boolean,
        ): BusSnapshot.Line? {
            if (routes.isEmpty()) return null
            val boarding = line.boarding
            val alighting = line.alighting
            if (boarding != null) {
                val scored = routes.mapNotNull { r ->
                    val b = r.nearestStop(boarding, within = 150.0) ?: return@mapNotNull null
                    val a = alighting?.let { r.nearestStop(it, within = ALIGHTING_METRES, after = b.first) }
                    // When the other direction hasn't been fetched yet due to rate limit/failure, don't
                    // lock onto a route that doesn't reach alighting after boarding.
                    if (requireAlighting && alighting != null && a == null) return@mapNotNull null
                    val score = b.second + (if (alighting != null && a == null) 500.0 else (a?.second ?: 0.0))
                    BusSnapshot.Line(line, r, b.first, a?.first) to score
                }
                scored.minByOrNull { it.second }?.let { return it.first }
                if (requireAlighting) return null
            }
            val hint = line.directionHint?.lowercase(Locale.ROOT)
            if (!hint.isNullOrBlank()) {
                routes.firstOrNull { r ->
                    r.stops.lastOrNull()?.name?.lowercase(Locale.ROOT)?.contains(hint) == true ||
                        hint.contains(r.stops.lastOrNull()?.name?.lowercase(Locale.ROOT) ?: "")
                }?.let { return BusSnapshot.Line(line, it, null, null) }
                if (requireAlighting) return null
            }
            return if (requireAlighting) null else BusSnapshot.Line(line, routes.first(), null, null)
        }

        /**
         * A line that wasn't the plan has to do the ride to count: it calls by the stop you get on at,
         * then by the one you get off at. It's caught from your [own] stop where it calls there,
         * whichever stop near it the timetable happened to list it at; failing that, from another in
         * the same cluster.
         */
        private fun otherRoute(routes: List<TfLBuses.Route>, line: BusWatch.WatchedLine, own: Coordinate?, requireAlighting: Boolean): BusSnapshot.Line? =
            own?.let { doingTheRide(routes, line, it, SAME_STOP_METRES, requireAlighting) }
                ?: line.boarding?.let { doingTheRide(routes, line, it, OTHER_BOARDING_METRES, requireAlighting) }

        private fun doingTheRide(
            routes: List<TfLBuses.Route>, line: BusWatch.WatchedLine, boarding: Coordinate, within: Double, requireAlighting: Boolean,
        ): BusSnapshot.Line? {
            val alighting = line.alighting
            if (alighting == null && requireAlighting) return null
            return routes.mapNotNull { route ->
                val on = route.nearestStop(boarding, within = within) ?: return@mapNotNull null
                val off = alighting?.let { route.nearestStop(it, within = ALIGHTING_METRES, after = on.first) ?: return@mapNotNull null }
                BusSnapshot.Line(line, route, on.first, off?.first) to on.second + (off?.second ?: 0.0)
            }.minByOrNull { it.second }?.first
        }
    }
}
