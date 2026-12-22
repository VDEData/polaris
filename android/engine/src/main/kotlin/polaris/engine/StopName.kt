package polaris.engine

/**
 * A stop's name as it reads on screen. Feeds spell out what kind of station it is ("King's Cross
 * St. Pancras Underground Station"), which the line beside it already says and which pushes the
 * name itself off the end of a row. Only for show: matching and telling a change inside a station
 * from a walk between two need the name as it came.
 */
object StopName {
    /**
     * Endings that only say what kind of station it is. A plain "Station" stays: it can be the
     * name on a bus stop's flag ("Euston Station") or part of the place ("Victoria Coach Station").
     */
    private val kinds = listOf(" Underground Station", "-Underground", " Rail Station", " DLR Station", " Tram Stop")
    private val gaps = Regex("[\\s\\p{Z}]+")

    fun short(name: String): String {
        val kind = kinds.firstOrNull { name.endsWith(it) } ?: return name
        return if (name.length > kind.length) name.dropLast(kind.length) else name
    }

    /** TfL pads some names out: "King's Cross Station   / York Way". */
    fun tidy(name: String): String = name.split(gaps).filter { it.isNotEmpty() }.joinToString(" ")
}
