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

    /// TfL's answer for "battersea power", as it came (no key).
    static let battersea = #"""
    {"matches":[{"id":"940GZZBPSUST","name":"Battersea Power Station Underground Station","lat":51.479932,"lon":-0.142142,"modes":["tube"],"icsId":"1002195"}]}
    """#

    /// One ending comes off TfL's name, not two: Battersea Power Station keeps its "Station".
    @Test func onlyOneEndingComesOffAName() throws {
        let stations = try StationSearch.parse(Data(Self.battersea.utf8))
        #expect(stations.map(\.name) == ["Battersea Power Station"])
        #expect(stations.first?.place.subtitle == "Underground station · Northern")
        #expect(StationSearch.cleanName("Battersea Power Station Underground Station") == "Battersea Power Station")
        #expect(StationSearch.cleanName("Canary Wharf DLR Station") == "Canary Wharf")
        #expect(StationSearch.cleanName("Stratford (London) Rail Station") == "Stratford (London)")
        #expect(StationSearch.cleanName("Paddington (H&C Line)-Underground") == "Paddington (H&C Line)")
        #expect(StationSearch.cleanName("Wimbledon Tram Stop") == "Wimbledon")
        #expect(StationSearch.cleanName("Canary Wharf") == "Canary Wharf")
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

    @Test func aShortQueryAsksNothing() async throws {
        let tfl = try FakeTfL()
        let finder = StationSearch.Finder { try await tfl.answer($0) }
        #expect(await finder.stations(matching: "pa", appKey: nil).isEmpty)
        #expect(finder.isCached("pa"))
        #expect(await tfl.count == 0)
    }

    // MARK: Requests

    /// Typing "canary wharf" a letter at a time, each letter cutting off the last, asks once.
    @Test func typingAsksOnceWhenItPauses() async throws {
        let tfl = try FakeTfL()
        let finder = StationSearch.Finder { try await tfl.answer($0) }
        var typing: Task<[StationSearch.Station]?, Never>?
        for text in ["can", "cana", "canar", "canary", "canary ", "canary w", "canary wh", "canary wha", "canary whar", "canary wharf"] {
            typing?.cancel()
            typing = Task { await finder.settled(text, appKey: nil, pause: .milliseconds(100)) }
        }
        let found = await typing?.value
        #expect(found?.count == 3)
        #expect(await tfl.count == 1)
        #expect(await tfl.paths == ["/StopPoint/Search/canary wharf"])
    }

    /// The same station asked for again, however it is written, comes from memory.
    @Test func theSameQueryAgainAsksNothing() async throws {
        let tfl = try FakeTfL()
        let finder = StationSearch.Finder { try await tfl.answer($0) }
        #expect(await finder.stations(matching: "canary wharf", appKey: nil).count == 3)
        #expect(finder.isCached("Canary Wharf station "))
        #expect(await finder.settled("Canary Wharf station ", appKey: nil, pause: .seconds(60))?.count == 3)
        #expect(await finder.stations(matching: "canary  wharf", appKey: nil).count == 3)
        #expect(await tfl.count == 1)
    }

    /// Typing on after a request went out ("canary wharf", then " station") cancels the view's
    /// task. The answer still arrives and is kept, so coming back to the same query asks nothing.
    @Test func aRequestCutOffByTypingStillFillsTheCache() async throws {
        let tfl = try FakeTfL(holding: true)
        let finder = StationSearch.Finder { try await tfl.answer($0) }
        let typing = Task { await finder.stations(matching: "canary wharf", appKey: nil) }
        while await tfl.count == 0 { await Task.yield() }
        typing.cancel()
        await tfl.release()
        _ = await typing.value
        #expect(await finder.stations(matching: "Canary Wharf station", appKey: nil).count == 3)
        #expect(await tfl.count == 1)
    }

    /// A second search for a query already being asked waits for that answer.
    @Test func twoSearchesForOneQueryShareTheRequest() async throws {
        let tfl = try FakeTfL(holding: true)
        let finder = StationSearch.Finder { try await tfl.answer($0) }
        let first = Task { await finder.stations(matching: "canary wharf", appKey: nil) }
        while await tfl.count == 0 { await Task.yield() }
        let second = Task { await finder.stations(matching: "Canary Wharf station", appKey: nil) }
        for _ in 0..<20 { await Task.yield() }
        #expect(finder.isCached("canary wharf"))
        await tfl.release()
        #expect(await first.value.count == 3)
        #expect(await second.value.count == 3)
        #expect(await tfl.count == 1)
    }

    /// A failed request isn't kept: the same query asks again.
    @Test func aFailureIsNoStationsAndAsksAgainLater() async throws {
        let tfl = try FakeTfL(failing: true)
        let finder = StationSearch.Finder { try await tfl.answer($0) }
        #expect(await finder.stations(matching: "canary wharf", appKey: nil).isEmpty)
        #expect(!finder.isCached("canary wharf"))
        #expect(await finder.stations(matching: "canary wharf", appKey: nil).isEmpty)
        #expect(await tfl.count == 2)
    }
}

/// TfL's place search, offline: answers with the recorded Canary Wharf search, counts the
/// requests, and can hold them until released. A held request whose task is cancelled fails,
/// as URLSession's does.
actor FakeTfL {
    private(set) var paths: [String] = []
    private var holding: Bool
    private let failing: Bool
    private var held: [CheckedContinuation<Void, Never>] = []
    private let recorded: Data

    init(holding: Bool = false, failing: Bool = false) throws {
        self.holding = holding
        self.failing = failing
        recorded = try ProviderParsingTests.fixture("tfl-stop-search-canary-wharf")
    }

    var count: Int { paths.count }

    func answer(_ request: URLRequest) async throws -> Data {
        paths.append(request.url?.path ?? "")
        if holding { await withCheckedContinuation { held.append($0) } }
        try Task.checkCancellation()
        if failing { throw ProviderError.http(429) }
        return recorded
    }

    func release() {
        holding = false
        held.forEach { $0.resume() }
        held = []
    }
}
