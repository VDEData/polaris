package polaris.engine

import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import java.time.Instant

/**
 * Live bus times for the rides on show, before you press Go: a route's page follows every bus ride
 * leaving soon. Separate from what the map is following (picking out a walk or a train there doesn't
 * switch a bus's times off), but both ask through the one [TfLBusFeed], so TfL is asked once.
 * Ported from Polaris/Services/RideTimes.swift.
 */
class RideTimes(private val feed: TfLBusFeed) {
    @Suppress("EnumEntryName")
    enum class State {
        /** Asking, with nothing yet. */
        loading,
        /** TfL is following buses for the ride. */
        live,
        /** TfL answered, and has none coming. */
        noBuses,
        /** TfL couldn't be asked, or its last answer is too old to go by. */
        unavailable,
        /** Not a line, or not a stop, TfL runs buses from: there is nothing live to miss. */
        notTfL,
    }

    private data class Times(val rides: List<BusRide> = emptyList(), val asking: Int = 0)

    private val times = MutableStateFlow(Times())
    private val _version = MutableStateFlow(0)

    /** Bumped whenever what's known of a ride's buses changes, for screens to read again. */
    val version: StateFlow<Int> = _version.asStateFlow()

    private fun ride(watch: BusWatch): BusRide? = times.value.rides.firstOrNull { it.watch.samePrimary(watch) }

    /** What TfL last said for the ride, however old. */
    fun snapshot(watch: BusWatch): BusSnapshot? = ride(watch)?.snapshot

    fun state(watch: BusWatch, now: Instant): State {
        // Nothing asked yet is on its way, not missing.
        val ride = ride(watch) ?: return State.loading
        val snapshot = ride.snapshot?.takeIf { it.isFresh(now) }
        if (snapshot != null && snapshot.approaching(now).isNotEmpty()) return State.live
        // Its lines exist, or some do, but none calls at this stop.
        if (watch.allLines.all { line -> line.lineID in ride.noMatch || ride.found[line.lineID]?.let { it.stopIndex == null } == true }) return State.notTfL
        // None is only true with an answer about every line, and no failure since.
        if (snapshot != null && !ride.isLoading && ride.problem == null && snapshot.lines.all { it.stop == null || snapshot.isFresh(it, now) }) return State.noBuses
        return if (ride.problem == null && (times.value.asking > 0 || ride.isLoading)) State.loading else State.unavailable
    }

    /** Seconds until there will be newer times for these rides than [refresh] just had. */
    fun waitSeconds(watches: List<BusWatch>): Double = feed.waitSeconds(watches.flatMap { watch -> watch.allLines.map { it.lineID } }.distinct())

    /**
     * One look at TfL for these rides. The planned lines' buses show as soon as they're in; the other
     * lines you could take join as each one's route is found.
     */
    suspend fun refresh(watches: List<BusWatch>, appKey: String?, now: Instant) {
        if (watches.isEmpty()) return
        times.update { before ->
            val wanted = watches.map { watch -> before.rides.firstOrNull { it.watch.samePrimary(watch) }?.continuing(watch) ?: BusRide(watch) }
            // Only rides seen lately are kept: a page left and opened again starts with what it had.
            val others = before.rides.filter { ride -> watches.none { it.samePrimary(ride.watch) } && ride.snapshot?.isFresh(now) == true }
            Times(wanted + others, before.asking + 1)
        }
        _version.update { it + 1 }
        try {
            feed.reader().use { reader ->
                coroutineScope {
                    val rides = watches.mapNotNull(::ride)
                    val (planned, others) = rides.flatMap { ride -> ride.missing.map { it to (it.lineID == ride.watch.lineID) } }
                        .groupBy({ it.first.lineID }, { it.second }).entries.partition { (_, isPlanned) -> true in isPlanned }
                    val room = Semaphore(LOOKUPS_AT_ONCE)
                    fun lookFor(lineID: String) = launch {
                        val known = room.withPermit { reader.routes(lineID, appKey) }
                        change(watches) { ride -> ride.missing.firstOrNull { it.lineID == lineID }?.let { ride.looking(it, known) } ?: ride }
                    }
                    // The planned lines first, then the times, then the rest: if TfL's limit is reached
                    // part way, it's the others that wait.
                    planned.forEach { lookFor(it.key) }
                    val asking = async { reader.times(rides.flatMap { ride -> ride.watch.allLines.map { it.lineID }.filter { it !in ride.noMatch } }.distinct(), appKey) }
                    others.forEach { lookFor(it.key) }
                    val heard = asking.await()
                    change(watches) { ride ->
                        val ids = ride.watch.allLines.map { it.lineID }.toSet()
                        ride.hearing(heard.copy(answers = heard.answers.filterKeys { it in ids }))
                    }
                }
            }
        } finally {
            times.update { it.copy(asking = it.asking - 1) }
            _version.update { it + 1 }
        }
    }

    private fun change(watches: List<BusWatch>, change: (BusRide) -> BusRide) {
        times.update { before -> before.copy(rides = before.rides.map { ride -> if (watches.any { it.samePrimary(ride.watch) }) change(ride) else ride }) }
        _version.update { it + 1 }
    }

    companion object {
        /** TfL looks about half an hour ahead, so there's nothing to ask about a ride further off. */
        const val AHEAD_SECONDS = 35 * 60L
        private const val LOOKUPS_AT_ONCE = 4
    }
}
