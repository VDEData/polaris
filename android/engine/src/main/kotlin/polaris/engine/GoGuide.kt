package polaris.engine

import java.time.Instant

// Ported from Polaris/Engine/GoGuide.swift: what Go works out about where you are on the trip, apart
// from the words (the app's resources).

/**
 * A departure you were at the stop for. The same one by its leg, time and service: its board may
 * correct the rest of what it says ([service]) while you wait.
 */
class Waited(val leg: Int, val departure: Instant, val service: Departure? = null) {
    override fun equals(other: Any?) =
        other is Waited && leg == other.leg && departure == other.departure && service?.id == other.service?.id
    override fun hashCode() = (leg * 31 + departure.hashCode()) * 31 + (service?.id?.hashCode() ?: 0)
    override fun toString() = "Waited($leg, $departure, ${service?.id})"
}

object GoGuide {
    /** Nearer than this, two platforms are one station whatever each is called. */
    private const val BESIDE_METRES = 100.0
    /** Further apart than this, two stops of one name are a street walk. */
    private const val STATION_METRES = 300.0

    /**
     * A walk between two rides inside one station: two stops beside each other, or one station by
     * name and not far apart. Names keep what's in brackets, which is how TfL tells apart two
     * stations of one name ("Edgware Road (Bakerloo)"), and "Underground Station" against "Rail
     * Station" is two stations however close. Never with a bus, tram or boat: their stops are
     * outside. Never on a way TfL planned ([source]): it gives a change inside a station no walk at
     * all, so its walk between two rides is a walk.
     */
    fun isChange(journey: Journey, index: Int, source: ProviderID? = journey.sources.firstOrNull()?.provider): Boolean {
        val legs = journey.legs
        if (index <= 0 || index + 1 >= legs.size || legs[index].mode.isTransit || source == ProviderID.tfl) return false
        val before = legs[index - 1]
        val after = legs[index + 1]
        if (!before.mode.isTrain || !after.mode.isTrain) return false
        val (from, fromKind) = station(before.toName)
        val (to, toKind) = station(after.fromName)
        if (fromKind != null && toKind != null && fromKind != toKind) return false
        val apart = before.end?.let { end -> after.start?.let { end.distance(it) } }
        if (apart != null && apart < BESIDE_METRES) return true
        return from == to && (apart ?: 0.0) < STATION_METRES
    }

    /** A station's name to compare by, brackets kept, and the kind of station it says it is, if it says. */
    private fun station(name: String): Pair<String, String?> {
        var bare = name.lowercase().trim()
        val kind = listOf(" underground station", " rail station", " dlr station").firstOrNull { bare.endsWith(it) }
        bare = bare.removeSuffix(kind ?: " station").replace("&", "and")
        return bare.filter { it.isLetterOrDigit() || it == '(' || it == ')' } to kind
    }
}
