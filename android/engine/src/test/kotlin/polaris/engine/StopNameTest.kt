package polaris.engine

import kotlin.test.Test
import kotlin.test.assertEquals

class StopNameTest {
    @Test fun aStopsNameDropsOnlyWhatKindOfStationItIs() {
        assertEquals("King's Cross St. Pancras", StopName.short("King's Cross St. Pancras Underground Station"))
        assertEquals("Paddington (H&C Line)", StopName.short("Paddington (H&C Line)-Underground"))
        assertEquals("Stratford (London)", StopName.short("Stratford (London) Rail Station"))
        assertEquals("Canary Wharf", StopName.short("Canary Wharf DLR Station"))
        assertEquals("Wimbledon", StopName.short("Wimbledon Tram Stop"))
        // A bus stop is called what its flag says.
        assertEquals("Euston Station", StopName.short("Euston Station"))
        assertEquals("Victoria Coach Station", StopName.short("Victoria Coach Station"))
        assertEquals("Newington Green", StopName.short("Newington Green"))
    }

    @Test fun tflsPaddingComesOutOfAName() {
        assertEquals("King's Cross Station / York Way", StopName.tidy("King's Cross Station   / York Way "))
        assertEquals("Oxford Circus Station / Great Titchfield Street", TfLProvider.cleanName("Oxford Circus Station  / Great Titchfield Street"))
        // A bus stop on the map is named by the same rule as the page it opens.
        val stops = TfLBusStops.parseStops(
            """{"stopPoints":[{"id":"490000129A","commonName":"King's Cross Station   / York Way ","lat":51.53,"lon":-0.12,"lines":[{"id":"390","name":"390"}]}]}""".encodeToByteArray(),
        )
        assertEquals(listOf("King's Cross Station / York Way"), stops.map { it.name })
    }

    @Test fun oneEndingComesOffATfLName() {
        assertEquals("Battersea Power Station", TfLProvider.cleanName("Battersea Power Station Underground Station"))
        assertEquals("Battersea Power Station", TfLProvider.cleanName("Battersea Power Station"))
        assertEquals("Stratford City Bus Station", TfLProvider.cleanName("Stratford City Bus Station"))
        assertEquals("Victoria Coach Station", TfLProvider.cleanName("Victoria Coach Station"))
        assertEquals("Euston", TfLProvider.cleanName("Euston Station"))
        assertEquals("Bank", TfLProvider.cleanName("Bank Underground Station"))
        assertEquals("", TfLProvider.cleanName(null))
    }
}
