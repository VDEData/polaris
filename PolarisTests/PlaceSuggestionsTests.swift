import Foundation
import Testing
@testable import Polaris

/// The order and merging of what place search lists: TfL's stations (recorded answers) with
/// rows shaped as Apple's completer gives them.
@MainActor
struct PlaceSuggestionsTests {
    typealias Row = PlaceSuggestions.Row
    typealias Item = PlaceSuggestions.Item

    static func stations(_ fixture: String) throws -> [StationSearch.Station] {
        try StationSearchTests.stations(fixture)
    }

    /// A row as text: "S:<station id>" or "P:<title>|<subtitle>×<rows merged>".
    static func describe(_ rows: [Row]) -> [String] {
        rows.map { row in
            switch row {
            case .station(let station): "S:\(station.id)"
            case .place(let item, let indices): "P:\(item.title)|\(item.subtitle)" + (indices.count > 1 ? "×\(indices.count)" : "")
            }
        }
    }

    static func station(_ id: String, _ name: String, at coordinate: Coordinate = .init(latitude: 51.5, longitude: -0.1)) -> StationSearch.Station {
        .init(id: id, name: name, coordinate: coordinate, lines: [.init(mode: .rail, name: "Rail")], icsId: nil, modes: ["national-rail"])
    }

    // MARK: Stations lead

    /// "Paddington" offered a bear statue and no station.
    @Test func paddingtonListsItsStationsFirst() throws {
        let items = [Item(title: "Paddington Bear Statue", subtitle: "Paddington Station, London"),
                     Item(title: "Paddington", subtitle: "London, England"),
                     Item(title: "London Paddington Station", subtitle: "Praed Street, London")]
        let rows = PlaceSuggestions.rows(query: "Paddington", stations: try Self.stations("paddington"), items: items)
        #expect(Self.describe(rows) == ["S:910GPADTON", "S:940GZZLUPAC", "S:940GZZLUPAH",
                                        "P:Paddington Bear Statue|Paddington Station, London",
                                        "P:Paddington|London, England"])
    }

    /// "Canary Wharf station" gave three identical "Canary Wharf, London, England" rows.
    @Test func canaryWharfStationIsThreeTellableStationsAndNoIdenticalRows() throws {
        let same = Item(title: "Canary Wharf", subtitle: "London, England")
        let items = [same, same, same, Item(title: "Canary Wharf Pier", subtitle: "Westferry Circus, London")]
        let rows = PlaceSuggestions.rows(query: "Canary Wharf station", stations: try Self.stations("canary-wharf"), items: items)
        #expect(Self.describe(rows) == ["S:940GZZLUCYF", "S:910GCANWHRF", "S:940GZZDLCAN",
                                        "P:Canary Wharf Pier|Westferry Circus, London"])
    }

    @Test func withoutStationsIdenticalRowsBecomeOneThatOpensThemAll() {
        let same = Item(title: "Canary Wharf", subtitle: "London, England")
        let rows = PlaceSuggestions.rows(query: "Canary Wharf station", stations: [], items: [same, Item(title: "canary wharf ", subtitle: "London, England"), same])
        #expect(rows == [.place(same, indices: [0, 1, 2])])
    }

    @Test func edgwareRoadsTwoStationsBothShowAndApplesStationRowGoes() throws {
        let items = [Item(title: "Edgware Road", subtitle: "London"),
                     Item(title: "Edgware Road Station", subtitle: "Chapel Street, London")]
        let rows = PlaceSuggestions.rows(query: "edgware road", stations: try Self.stations("edgware-road"), items: items)
        #expect(Self.describe(rows) == ["S:940GZZLUERB", "S:940GZZLUERC", "P:Edgware Road|London"])
    }

    @Test func stratfordKeepsLondonsStationsAndDropsTheFarOnes() throws {
        let rows = PlaceSuggestions.rows(query: "Stratford", stations: try Self.stations("stratford"), items: [])
        #expect(Self.describe(rows) == ["S:910GSTFD", "S:940GZZLUSTD", "S:940GZZDLSTD", "S:940GZZDLSHS", "S:940GZZDLSIT"])
    }

    @Test func nearerStationsComeFirstAmongEqualMatches() throws {
        // Beside the DLR station: it comes first, then the Elizabeth line's (about 210 m away),
        // then the Jubilee line's (about 240 m).
        let here = Coordinate(latitude: 51.50484, longitude: -0.02100)
        let ranked = PlaceSuggestions.rank(try Self.stations("canary-wharf"), query: "canary wharf", near: here)
        #expect(ranked.map(\.id) == ["940GZZDLCAN", "910GCANWHRF", "940GZZLUCYF"])
    }

    /// Half a name finds the station by the start of its name; a far one of the same start goes last.
    @Test func halfANameNearRussellSquare() throws {
        let here = Coordinate(latitude: 51.5230, longitude: -0.1246)
        let ranked = PlaceSuggestions.rank(try Self.stations("padd"), query: "padd", near: here)
        #expect(ranked.first?.name.contains("Paddington") == true)
        #expect(ranked.last?.id == "910GPKWD")
    }

    @Test func atMostFiveStations() {
        let many = (0..<9).map { Self.station("S\($0)", "Bank") }
        #expect(PlaceSuggestions.rank(many, query: "bank", near: nil).count == PlaceSuggestions.maxStations)
    }

    // MARK: Stations follow

    @Test func aPartMatchFollowsApplesFirstSuggestion() throws {
        let items = [Item(title: "Liverpool", subtitle: "England"), Item(title: "Liverpool Road", subtitle: "London")]
        let rows = PlaceSuggestions.rows(query: "liverpool", stations: try Self.stations("liverpool-street"), items: items)
        #expect(Self.describe(rows) == ["P:Liverpool|England", "S:910GLIVST", "S:940GZZLULVT", "P:Liverpool Road|London"])
    }

    @Test func aStationOnlyContainingTheWordsIsLeftOutUnlessAStationWasAskedFor() {
        let felixstowe = Self.station("910GFLXSTOW", "Felixstowe")
        let items = [Item(title: "Tower of London", subtitle: "London EC3N")]
        #expect(Self.describe(PlaceSuggestions.rows(query: "tow", stations: [felixstowe], items: items)) == ["P:Tower of London|London EC3N"])
        #expect(Self.describe(PlaceSuggestions.rows(query: "tow station", stations: [felixstowe], items: items)).first == "S:910GFLXSTOW")
    }

    /// Searches that find no station list exactly what Apple did.
    @Test(arguments: ["Tower Bridg", "Buckingam Palace", "pharmacy"])
    func searchesWithoutStationsAreUnchanged(query: String) {
        let items = [Item(title: "\(query) one", subtitle: "London"), Item(title: "\(query) two", subtitle: "London"),
                     Item(title: query, subtitle: "Search Nearby")]
        let rows = PlaceSuggestions.rows(query: query, stations: [], items: items)
        #expect(rows == items.enumerated().map { Row.place($0.element, indices: [$0.offset]) })
    }

    @Test func aStationHalfMatchingAnotherSearchIsLeftOut() {
        // "Tower Hill" isn't what "Tower Bridg" is after.
        let rows = PlaceSuggestions.rows(query: "Tower Bridg", stations: [Self.station("940GZZLUTWH", "Tower Hill")],
                                         items: [Item(title: "Tower Bridge", subtitle: "London SE1")])
        #expect(Self.describe(rows) == ["P:Tower Bridge|London SE1"])
    }

    // MARK: Matching

    @Test func matching() {
        #expect(PlaceSuggestions.match("London Paddington", "paddington") == .exact)
        #expect(PlaceSuggestions.match("Paddington (H&C Line)", "Paddington station") == .exact)
        #expect(PlaceSuggestions.match("Stratford High Street", "stratford") == .wordStart)
        #expect(PlaceSuggestions.match("King's Cross St. Pancras", "pancras") == .wordStart)
        #expect(PlaceSuggestions.match("Felixstowe", "tow") == .elsewhere)
        #expect(PlaceSuggestions.match("Paddington", "pa") == .elsewhere)
    }

    @Test func applesStationTitlesAsStationKeys() {
        #expect(PlaceSuggestions.isStation("Canary Wharf DLR"))
        #expect(!PlaceSuggestions.isStation("Paddington Bear Statue"))
        #expect(PlaceSuggestions.stationKey("London Paddington Station") == "paddington")
        #expect(PlaceSuggestions.stationKey("Edgware Road (Bakerloo) Underground Station") == "edgware road")
    }

    @Test func rowIdsAreUnique() throws {
        let same = Item(title: "Canary Wharf", subtitle: "London, England")
        let rows = PlaceSuggestions.rows(query: "canary wharf", stations: try Self.stations("canary-wharf"),
                                         items: [Item(title: "Canary Wharf Pier", subtitle: "London"), same, same])
        #expect(Set(rows.map(\.id)).count == rows.count)
    }
}
