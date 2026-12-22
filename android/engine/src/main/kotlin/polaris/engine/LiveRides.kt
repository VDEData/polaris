package polaris.engine

import java.time.Instant

/**
 * What live vehicle data can tell a trip about its rides, asked for one ride at a time (the plan's
 * own leg). Go's rules use the answers and nothing else about where they come from, so a feed can be
 * added here without touching them. Every answer has a way to say "not known", and [None] is that.
 *
 * A live departure's id starts with [LIVE]: that is how Go tells the same bus, first timed by the
 * timetable and then by the feed, from the next one.
 */
interface LiveRides {
    data class Stops(val left: Int, val next: String?)

    /** Keeps this ride's live data coming: called at every look while it's the ride you're at, on or walking to. */
    suspend fun follow(ride: Leg, now: Instant) {}
    /** This ride's board, with live times where there are any; [timetable] is the one already loaded. */
    fun board(ride: Leg, timetable: DepartureBoard?, now: Instant): DepartureBoard? = timetable
    /** When the vehicle you're on ([on], where Go knows which) gets to your stop. */
    fun arrival(ride: Leg, on: Departure?, now: Instant): Instant? = null
    /** Stops left to yours on the vehicle you're on, and the next one's name. */
    fun stops(ride: Leg, on: Departure?, now: Instant): Stops? = null
    /** The vehicle you're seen on, as the departure it was: another line's than [on], when you took that instead. */
    fun aboard(ride: Leg, on: Departure?, now: Instant): Departure? = null
    /** A vehicle of this ride has just left your stop and is moving along with [fix]. */
    fun movesWithYou(ride: Leg, fix: LiveTrip.Fix, now: Instant): Boolean = false
    /** The roads this ride's acceptable other lines take between the same stops. */
    fun roads(ride: Leg): List<BoardingDetector.RoadPath> = emptyList()

    /** No live data: the timetable's boards, the clock and your fixes. */
    object None : LiveRides

    companion object {
        const val LIVE = "tfl-"
    }
}

/** Timed by a live feed rather than the timetable. */
val Departure.isLive: Boolean get() = id.startsWith(LiveRides.LIVE)
