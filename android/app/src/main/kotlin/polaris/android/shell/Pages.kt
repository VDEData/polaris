package polaris.android.shell

import androidx.annotation.StringRes
import androidx.navigation3.runtime.NavKey
import kotlinx.serialization.Serializable
import polaris.android.R
import polaris.engine.JourneyQuery
import polaris.engine.Snapshot
import java.util.UUID

/**
 * The sheet's pages. Keys are small and serialisable, so Android can keep the stack across the
 * process being stopped: places and times, never journeys (those are kept by [polaris.android.app.SearchArchive]).
 */
@Serializable
data object HomePage : NavKey

/** The routes for one trip. [id] names this page's search, kept in the archive under it. */
@Serializable
data class ResultsPage(val query: String, val id: String = UUID.randomUUID().toString()) : NavKey {
    constructor(query: JourneyQuery) : this(Snapshot.encode(query))

    val journeyQuery: JourneyQuery? get() = Snapshot.decodeQuery(query)
}

/** One route from a results page: the journey page. */
@Serializable
data class JourneyPage(val searchId: String, val journeyId: String) : NavKey

/** The full departure board for one ride of a route, from its journey page. */
@Serializable
data class BoardPage(val searchId: String, val journeyId: String, val legId: String) : NavKey {
    /** The page it was opened from. */
    val route: JourneyPage get() = JourneyPage(searchId, journeyId)
}

/**
 * Where a ride's open departures are: a page on a phone and open tall, a card beside their route on
 * the map half when wide ([docked]).
 */
internal data class OpenDepartures(val pages: List<NavKey>, val docked: BoardPage?) {
    /** The same departures once the window has room for the card ([docks]), or no longer has. */
    fun placed(docks: Boolean): OpenDepartures {
        val top = pages.lastOrNull()
        return when {
            docked != null && docked.route !in pages -> copy(docked = null)
            docks && top is BoardPage && pages.getOrNull(pages.size - 2) == top.route -> OpenDepartures(pages.dropLast(1), top)
            !docks && docked != null && top == docked.route -> OpenDepartures(pages + docked, null)
            else -> this
        }
    }
}

/** A line leaving a stop near you, from Home's "Leaving near you" ([polaris.engine.NearbyLine.id] and its stop). */
@Serializable
data class LinePage(val lineId: String, val stopName: String) : NavKey

/** A pressed bus stop on the map: live approaching buses, route filter chips, opposite-stop switcher. */
@Serializable
data class BusStopPage(val stopJson: String, val initialLine: String? = null) : NavKey {
    constructor(stop: polaris.engine.BusStop, initialLine: String? = null) : this(polaris.engine.BusStop.encode(stop), initialLine)

    val stop: polaris.engine.BusStop? get() = polaris.engine.BusStop.decode(stopJson)
}

/** Go: the live trip ([polaris.android.trip.TripSession] holds it; the page only shows it). */
@Serializable
data object GoPage : NavKey

/** The full departures of one of the trip's rides, from Go: in the sheet or the card, with the map still showing the way. */
@Serializable
data class GoBoardPage(val legId: String) : NavKey

internal val NavKey.isGo: Boolean get() = this is GoPage || this is GoBoardPage

/** What a place search is for, and so where its pick goes. Saved, so a search open during a rotation stays open. */
@Serializable
sealed interface SearchFor {
    /** The search's heading, resolved where it is shown. */
    @get:StringRes val title: Int
    val allowsCurrentLocation: Boolean get() = false

    @Serializable data object Destination : SearchFor { override val title get() = R.string.search_title_destination }
    /** The start for a trip whose start couldn't be found. */
    @Serializable data class Origin(val destination: String) : SearchFor { override val title get() = R.string.search_title_origin }
    @Serializable data object Home : SearchFor { override val title get() = R.string.search_title_home }
    @Serializable data object Work : SearchFor { override val title get() = R.string.search_title_work }
    /** A results page's start or end. */
    /** [near] is the trip's other end as "lat,lon" when the search opened, to bias the answers. */
    @Serializable data class ResultsEnd(val page: String, val isOrigin: Boolean, val near: String? = null) : SearchFor {
        override val title get() = if (isOrigin) R.string.trip_from else R.string.trip_to
        override val allowsCurrentLocation get() = true
    }
}
