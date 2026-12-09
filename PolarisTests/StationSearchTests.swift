import Foundation
import Testing
@testable import Polaris

/// TfL's place search, against answers recorded from `StopPoint/Search` (no key).
@MainActor
struct StationSearchTests {
    static func stations(_ fixture: String) throws -> [StationSearch.Station] {
        try StationSearch.parse(ProviderParsingTests.fixture("tfl-stop-search-\(fixture)"))
    }

    static func names(_ station: StationSearch.Station) -> [String] { station.lines.map(\.name) }

    @Test func canaryWharfIsThreeStationsEachWithItsLine() throws {
        let stations = try Self.stations("canary-wharf")
        #expect(stations.map(\.name) == ["Canary Wharf", "Canary Wharf", "Canary Wharf"])
        #expect(stations.map(Self.names) == [["Jubilee"], ["Elizabeth line"], ["DLR"]])
        #expect(stations.map(\.kind) == ["Underground station", "Elizabeth line station", "DLR station"])
        #expect(stations[0].lines[0].color != nil)
    }

    @Test func paddingtonMergesTheElizabethLinesOwnEntryIntoTheMainLineStation() throws {
        let stations = try Self.stations("paddington")
        #expect(stations.map(\.id) == ["910GPADTON", "940GZZLUPAC", "940GZZLUPAH"])
        #expect(stations.map(\.name) == ["London Paddington", "Paddington", "Paddington (H&C Line)"])
        #expect(stations.map(Self.names) == [["Elizabeth line", "Rail"], ["Bakerloo", "Circle", "District"], ["Circle", "Hammersmith & City"]])
    }

    @Test func liverpoolStreetKeepsItsOvergroundLineByName() throws {
        let stations = try Self.stations("liverpool-street")
        #expect(stations.map(\.id) == ["910GLIVST", "940GZZLULVT"])
        #expect(Self.names(stations[0]) == ["Elizabeth line", "Weaver", "Rail"])
        #expect(Self.names(stations[1]) == ["Central", "Circle", "Hammersmith & City", "Metropolitan"])
        #expect(stations[0].lines[1].mode == .overground)
    }

    @Test func edgwareRoadsTwoStationsKeepTheirBrackets() throws {
        let stations = try Self.stations("edgware-road")
        #expect(stations.map(\.name) == ["Edgware Road (Bakerloo)", "Edgware Road (Circle Line)"])
        #expect(stations.map(Self.names) == [["Bakerloo"], ["Circle", "District", "Hammersmith & City"]])
    }

    @Test func aStationSavedKeepsItsLinesAndSaysWhatItIs() throws {
        let jubilee = try Self.stations("canary-wharf")[0].place
        #expect(jubilee.name == "Canary Wharf")
        #expect(jubilee.subtitle == "Underground station · Jubilee")
        #expect(jubilee.lines?.map(\.name) == ["Jubilee"])
        let dlr = try Self.stations("canary-wharf")[2].place
        #expect(dlr.subtitle == "DLR station")
        let paddington = try Self.stations("paddington")[0].place
        #expect(paddington.subtitle == "Rail station · Elizabeth line")
    }

    @Test func stationsUnknownToTheTableStillGetTheirMode() {
        let lines = StationSearch.lines(id: "940GZZLUNEW", name: "New Underground Station", modes: ["tube", "overground"])
        #expect(lines.map(\.name) == ["Underground", "Overground"])
        #expect(lines.map(\.mode) == [.tube, .overground])
    }

    @Test func emptyOrBrokenAnswersAreNoStations() throws {
        #expect(try StationSearch.parse(Data(#"{"query":"x","total":0,"matches":[]}"#.utf8)).isEmpty)
        #expect(try StationSearch.parse(Data(#"{"query":"x"}"#.utf8)).isEmpty)
        #expect(throws: (any Error).self) { try StationSearch.parse(Data("<html>".utf8)) }
    }

    @Test func busStopsAndHubsAreLeftOut() throws {
        let json = #"""
        {"matches":[
          {"id":"HUBPAD","name":"Paddington","lat":51.5,"lon":-0.17,"modes":["tube","national-rail"],"icsId":"1"},
          {"id":"490000173RF","name":"Paddington Station","lat":51.5,"lon":-0.17,"modes":["bus"],"icsId":"2"},
          {"id":"940GZZLUPAC","name":"Paddington Underground Station","lat":51.5,"lon":-0.17,"modes":["tube","bus"],"icsId":"3"}
        ]}
        """#
        let stations = try StationSearch.parse(Data(json.utf8))
        #expect(stations.map(\.id) == ["940GZZLUPAC"])
        #expect(stations[0].modes == ["tube"])
    }

    @Test func theQueryDropsWordsTfLDoesNotMatch() {
        #expect(StationSearch.query(from: "Canary Wharf station") == "canary wharf")
        #expect(StationSearch.query(from: "  Paddington Underground Stn ") == "paddington")
        #expect(StationSearch.query(from: "King's Cross St. Pancras") == "king's cross st pancras")
        #expect(StationSearch.query(from: "Hammersmith & City") == "hammersmith & city")
        #expect(StationSearch.query(from: "station") == nil)
        #expect(StationSearch.query(from: "pa") == nil)
    }

    @Test func transitQueries() {
        #expect(StationSearch.isTransitQuery("Canary Wharf station"))
        #expect(StationSearch.isTransitQuery("bank DLR"))
        #expect(!StationSearch.isTransitQuery("Paddington"))
        #expect(!StationSearch.isTransitQuery("Stationers Hall"))
    }

    @Test func theRequestCarriesTheKeyOnlyWhenThereIsOne() throws {
        let keyless = try #require(StationSearch.request("canary wharf", appKey: nil)?.url?.absoluteString)
        #expect(keyless.hasPrefix("https://api.tfl.gov.uk/StopPoint/Search/canary%20wharf?"))
        #expect(keyless.contains("modes=tube,dlr,elizabeth-line,overground,tram,national-rail"))
        #expect(keyless.contains("maxResults=12"))
        #expect(!keyless.contains("app_key"))
        #expect(try #require(StationSearch.request("bank", appKey: "")?.url?.absoluteString).contains("app_key") == false)
        #expect(try #require(StationSearch.request("bank", appKey: "k")?.url?.absoluteString).contains("app_key=k"))
        // A slash typed in a name can't change the path.
        #expect(try #require(StationSearch.request("a/b", appKey: nil)?.url?.absoluteString).contains("/StopPoint/Search/a%2Fb?"))
    }

    @Test func aShortQueryAsksNothing() async {
        #expect(await StationSearch.stations(matching: "pa", appKey: nil).isEmpty)
        #expect(StationSearch.isCached("pa"))
    }
}
