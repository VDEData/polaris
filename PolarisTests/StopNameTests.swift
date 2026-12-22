import Testing
@testable import Polaris

struct StopNameTests {
    @Test func aStopsNameDropsOnlyWhatKindOfStationItIs() {
        #expect(StopName.short("King's Cross St. Pancras Underground Station") == "King's Cross St. Pancras")
        #expect(StopName.short("Paddington (H&C Line)-Underground") == "Paddington (H&C Line)")
        #expect(StopName.short("Stratford (London) Rail Station") == "Stratford (London)")
        #expect(StopName.short("Canary Wharf DLR Station") == "Canary Wharf")
        #expect(StopName.short("Wimbledon Tram Stop") == "Wimbledon")
        // A bus stop is called what its flag says.
        #expect(StopName.short("Euston Station") == "Euston Station")
        #expect(StopName.short("Victoria Coach Station") == "Victoria Coach Station")
        #expect(StopName.short("Newington Green") == "Newington Green")
    }

    @Test func tflsPaddingComesOutOfAName() {
        #expect(StopName.tidy("King's Cross Station   / York Way ") == "King's Cross Station / York Way")
        #expect(TfLProvider.cleanName("Oxford Circus Station  / Great Titchfield Street") == "Oxford Circus Station / Great Titchfield Street")
    }

    @Test func oneEndingComesOffATfLName() {
        #expect(TfLProvider.cleanName("Battersea Power Station Underground Station") == "Battersea Power Station")
        #expect(TfLProvider.cleanName("Battersea Power Station") == "Battersea Power Station")
        #expect(TfLProvider.cleanName("Stratford City Bus Station") == "Stratford City Bus Station")
        #expect(TfLProvider.cleanName("Victoria Coach Station") == "Victoria Coach Station")
        #expect(TfLProvider.cleanName("Euston Station") == "Euston")
        #expect(TfLProvider.cleanName("Bank Underground Station") == "Bank")
        #expect(TfLProvider.cleanName(nil) == "")
    }
}
