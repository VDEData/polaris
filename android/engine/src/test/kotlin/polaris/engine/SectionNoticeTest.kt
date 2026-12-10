package polaris.engine

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * One status per line, naming the part of the line it covers, and only on rides that use it.
 * TfL gives a line two statuses at once when parts of it differ ("Severe delays between Earl's
 * Court and Edgware Road … MINOR DELAYS on the rest of the line"), both carrying the same words.
 * Mirrors the model tests in SectionNoticeTests.swift.
 */
class SectionNoticeTest {
    private val afternoon = iso("2026-11-08T16:00:00Z")

    /** While the recorded week's District status was current. */
    private val districtWeek = iso("2026-11-09T15:00:00Z")

    private fun ride(line: String, from: String, to: String, via: List<String> = emptyList(), at: Instant = afternoon) =
        Leg(mode = LegMode.tube, line = line, fromName = from, toName = to, departure = at, arrival = at.plusSeconds(600), intermediateStops = via)

    private fun week() = NetworkStatus.parse(Fixtures.bytes("tfl-line-status-week.json"), "[]".toByteArray())

    private val centralWords = "Central Line: Severe delays between White City and Ealing Broadway / West Ruislip and between Leytonstone and Epping / Hainault via Newbury Park MINOR DELAYS on the rest of the line due to an earlier signal failure at Queensway. Tickets are being accepted on London Buses, Elizabeth Line, Chiltern Railways and Greater Anglia services via any reasonable route."

    private val central = NetworkStatus(
        listOf(
            NetworkStatus.Line("Central", "central", 6, "Severe Delays", centralWords, false, emptyList()),
            NetworkStatus.Line("Central", "central", 9, "Minor Delays", centralWords, false, emptyList()),
        ),
        emptyList(),
    )

    private val branch = listOf("Hillingdon", "Ickenham", "Ruislip", "Ruislip Manor", "Eastcote")
    private val piccadillyWords = "Piccadilly Line: No service between Rayners Lane and Uxbridge while we fix a signal failure. Use the Metropolitan line. GOOD SERVICE on the rest of the line."

    /** The offline demo's Piccadilly suspension (Swift's `Demo.disruptedNetwork`), listed at its stations. */
    private fun piccadilly(withStations: Boolean = true) = NetworkStatus(
        listOf(NetworkStatus.Line("Piccadilly", "piccadilly", 3, "Part Suspended", piccadillyWords, false, emptyList())),
        if (!withStations) emptyList() else (listOf("Uxbridge") + branch).map { name ->
            NetworkStatus.Stop(
                name, NetworkStatus.stationKey(name), LegMode.tube, false,
                "PICCADILLY LINE: No service between Rayners Lane and Uxbridge while we fix a signal failure. Use the Metropolitan line.",
                null, "piccadilly",
            )
        },
    )

    /** A Central status with one named stretch, and what TfL says of the rest of the line. */
    private fun central(rest: String): NetworkStatus {
        val words = "Central Line: Severe delays between White City and Ealing Broadway due to a signal failure. $rest"
        val lines = mutableListOf(NetworkStatus.Line("Central", "central", 6, "Severe Delays", words, false, emptyList()))
        if (rest.startsWith("MINOR")) lines += NetworkStatus.Line("Central", "central", 9, "Minor Delays", words, false, emptyList())
        return NetworkStatus(lines, emptyList())
    }

    /** Inside White City to Ealing Broadway without calling at either end: it can't be placed, so the stretch is told. */
    private val insideTheStretch get() = ride("Central", "North Acton", "West Acton")

    @Test fun aRideTheStretchMayHoldKeepsItsStatusNamed() {
        val notices = central("MINOR DELAYS on the rest of the line.").notices(insideTheStretch)
        assertEquals(listOf("Severe delays on the Central"), notices.map { it.title })
        assertEquals(ServiceNotice.Severity.delays, notices.first().severity)
        assertEquals("White City to Ealing Broadway", notices.first().section)
    }

    @Test fun aRideTheStretchMayHoldKeepsItsStatusWhenTheRestRunsWell() {
        val notices = central("GOOD SERVICE on the rest of the line.").notices(insideTheStretch)
        assertEquals(listOf("Severe delays on the Central"), notices.map { it.title })
        assertEquals("White City to Ealing Broadway", notices.first().section)
    }

    @Test fun readsEachPartOfTheMessage() {
        val clauses = NetworkStatus.clauses(centralWords)
        val severe = clauses.first { it.status == "severe delays" }
        assertEquals(listOf(listOf("White City"), listOf("Leytonstone")), severe.sections.map { it.from })
        assertEquals(listOf(listOf("Ealing Broadway", "West Ruislip"), listOf("Epping", "Hainault")), severe.sections.map { it.to })
        assertEquals(listOf("Newbury Park"), severe.via)
        assertEquals(true, clauses.first { it.status == "minor delays" }.isRest)

        // A stray comma after "between", as TfL wrote it on a quieter day.
        val quiet = NetworkStatus.clauses("Central Line: Minor delays between North Acton and Ealing Broadway / West Ruislip and between, Leytonstone and Epping / Hainault via Newbury Park due to train cancellations. GOOD SERVICE on the rest of the line.")
        assertEquals(listOf(listOf("North Acton"), listOf("Leytonstone")), quiet.first().sections.map { it.from })
        assertTrue(quiet.any { it.status == "good service" && it.isRest })

        val northern = NetworkStatus.clauses("Northern Line: Minor delays between Camden Town and Kennington via Charing Cross due to a points failure at Kennington. GOOD SERVICE on the rest of the line.")
        assertEquals("Camden Town to Kennington", northern.first().sections.first().text)
        assertEquals(listOf("Charing Cross"), northern.first().via)

        // No section named: the whole line.
        assertEquals(emptyList(), NetworkStatus.clauses("Bakerloo Line: Severe delays while we fix a signal failure at Baker Street.").first().sections)
    }

    @Test fun aRideThroughTheSevereStretchGetsThatAloneNamed() {
        val through = ride("District", "Earl's Court", "Edgware Road", listOf("High Street Kensington", "Notting Hill Gate", "Bayswater", "Paddington"), districtWeek)
        val notices = week().notices(through)
        assertEquals(1, notices.size)
        assertEquals("Severe delays on the District", notices.first().title)
        assertEquals("Earl's Court to Edgware Road", notices.first().section)
        assertEquals(ServiceNotice.Severity.delays, notices.first().severity)
    }

    /** Victoria to Tower Hill calls at neither end: unplaceable without station order, so the severe status, named. */
    @Test fun aRideThatCantBePlacedGetsTheWorstStatusWithItsStretch() {
        val east = ride(
            "District", "Victoria", "Tower Hill",
            listOf("St. James's Park", "Westminster", "Embankment", "Temple", "Blackfriars", "Mansion House", "Cannon Street", "Monument"), districtWeek,
        )
        val notices = week().notices(east)
        assertEquals(listOf("Severe delays on the District"), notices.map { it.title })
        assertEquals(ServiceNotice.Severity.delays, notices.first().severity)
        assertEquals("Earl's Court to Edgware Road", notices.first().section)
    }

    @Test fun theCriticsCentralRidesEachGetOneStatus() {
        val ealing = central.notices(
            ride(
                "Central", "Ealing Broadway", "Bank",
                listOf(
                    "West Acton", "North Acton", "East Acton", "White City", "Shepherd's Bush", "Holland Park", "Notting Hill Gate",
                    "Queensway", "Lancaster Gate", "Marble Arch", "Bond Street", "Oxford Circus", "Tottenham Court Road", "Holborn",
                    "Chancery Lane", "St. Paul's",
                ),
            ),
        )
        assertEquals(1, ealing.size)
        assertEquals(ServiceNotice.Severity.delays, ealing.first().severity)
        assertEquals("Ealing Broadway to White City", ealing.first().section)
        for (leg in listOf(
            ride("Central", "Bond Street", "Notting Hill Gate", listOf("Marble Arch", "Lancaster Gate", "Queensway")),
            ride("Central", "Liverpool Street", "Notting Hill Gate", listOf("Bank", "St. Paul's", "Chancery Lane", "Holborn")),
            ride("Central", "Holborn", "Liverpool Street", listOf("Chancery Lane", "St. Paul's", "Bank")),
        )) {
            // Touching no end of either severe stretch, each can't be placed: the worst status once, named.
            val notices = central.notices(leg)
            assertEquals(listOf("Severe delays on the Central"), notices.map { it.title }, leg.fromName)
            assertEquals("White City to Ealing Broadway / West Ruislip and Leytonstone to Epping / Hainault", notices.first().section, leg.fromName)
        }
        // Passing an end mid-ride rides part of the stretch; so does starting at one end.
        assertEquals(
            ServiceNotice.Severity.delays,
            central.notices(ride("Central", "Stratford", "Woodford", listOf("Leyton", "Leytonstone", "Snaresbrook", "South Woodford"))).first().severity,
        )
        assertEquals(
            ServiceNotice.Severity.delays,
            central.notices(ride("Central", "West Ruislip", "Hanger Lane", listOf("Ruislip Gardens", "South Ruislip", "Northolt", "Greenford", "Perivale"))).first().severity,
        )
    }

    @Test fun aMinorStretchTheRideMayBeOnIsToldWithItsStretch() {
        val status = NetworkStatus.parse(Fixtures.bytes("tfl-line-status.json"), Fixtures.bytes("tfl-stop-disruptions.json"))
        val south = status.notices(ride("Jubilee", "London Bridge", "Canary Wharf", listOf("Bermondsey", "Canada Water")))
        assertEquals(listOf("Minor delays on the Jubilee"), south.map { it.title })
        assertEquals("Wembley Park to Stanmore", south.first().section)
        val north = status.notices(
            ride(
                "Jubilee", "Baker Street", "Stanmore",
                listOf(
                    "St. John's Wood", "Swiss Cottage", "Finchley Road", "West Hampstead", "Kilburn", "Willesden Green", "Dollis Hill",
                    "Neasden", "Wembley Park", "Kingsbury", "Queensbury", "Canons Park",
                ),
            ),
        )
        assertEquals(listOf("Minor delays on the Jubilee"), north.map { it.title })
        assertEquals("Wembley Park to Stanmore", north.first().section)
    }

    @Test fun aStretchNamedViaAStationCountsThatStation() {
        val words = "Northern Line: Minor delays between Camden Town and Kennington via Charing Cross due to a points failure at Kennington. GOOD SERVICE on the rest of the line."
        val status = NetworkStatus(listOf(NetworkStatus.Line("Northern", "northern", 9, "Minor Delays", words, false, emptyList())), emptyList())
        assertEquals(
            1,
            status.notices(
                ride("Northern", "Euston", "Waterloo", listOf("Warren Street", "Goodge Street", "Tottenham Court Road", "Leicester Square", "Charing Cross", "Embankment")),
            ).size,
        )
        // The Bank branch touches no end of it: it can't be placed, so it is told, the stretch named.
        assertEquals(
            listOf("Camden Town to Kennington"),
            status.notices(ride("Northern", "Euston", "Moorgate", listOf("King's Cross St. Pancras", "Angel", "Old Street"))).map { it.section },
        )
    }

    @Test fun aClosureTheStationsListIsntOnARideElsewhereOnTheLine() {
        val status = piccadilly()
        assertTrue(status.notices(ride("Piccadilly", "Russell Square", "Holborn")).isEmpty())
        val into = status.notices(ride("Piccadilly", "Uxbridge", "Acton Town", branch + listOf("Rayners Lane", "South Harrow")))
        assertEquals(1, into.size)
        assertEquals(ServiceNotice.Severity.closed, into.first().severity)
        assertEquals("Uxbridge to Rayners Lane", into.first().section)
    }

    @Test fun aSuspensionIsAlwaysAClosure() {
        val notices = piccadilly(withStations = false).notices(ride("Piccadilly", "Rayners Lane", "Acton Town", listOf("South Harrow", "Sudbury Hill")))
        assertEquals(1, notices.size)
        assertEquals(true, notices.first().isClosure)
        assertEquals("Rayners Lane to Uxbridge", notices.first().section)
    }
}
