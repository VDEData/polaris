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

    /// Battersea Power Station is a station and a place. The station row is the station, Apple's
    /// row for the place stays, and Apple's own row for the station goes.
    @Test(arguments: ["battersea power", "Battersea Power Station"])
    func batterseaPowerStationIsAStationAndAPlace(query: String) throws {
        let stations = try StationSearch.parse(Data(StationSearchTests.battersea.utf8))
        let items = [Item(title: "Battersea Power Station", subtitle: "Circus Road West, London"),
                     Item(title: "Battersea Power Station Underground Station", subtitle: "Battersea Park Road, London")]
        let rows = PlaceSuggestions.rows(query: query, stations: stations, items: items)
        #expect(Self.describe(rows) == ["S:940GZZBPSUST", "P:Battersea Power Station|Circus Road West, London"])
    }

    /// The three stations called just Stratford, one interchange in London.
    static let stratfords: Set = ["910GSTFD", "940GZZLUSTD", "940GZZDLSTD"]

    /// "Stratford" finds nine stations: the three called Stratford first, nearest first, then the
    /// nearest of the rest. Five fit, so one of London's six goes: the farthest from you.
    @Test func stratfordKeepsTheNearestOfTheRest() throws {
        let stations = try Self.stations("stratford")
        func ids(near here: Coordinate) -> [String] {
            PlaceSuggestions.rows(query: "Stratford", stations: stations, items: [], near: here)
                .compactMap { if case .station(let station) = $0 { station.id } else { nil } }
        }
        // From Russell Square both Stratford Internationals stay, and High Street, farthest, goes.
        let central = ids(near: .init(latitude: 51.5230, longitude: -0.1246))
        #expect(Set(central.prefix(3)) == Self.stratfords)
        #expect(Array(central.dropFirst(3)) == ["940GZZDLSIT", "910GSTFODOM"])
        // Beside Stratford: High Street and Stratford International's rail station; its DLR
        // station, 77 m further, goes.
        let beside = ids(near: .init(latitude: 51.5419, longitude: -0.0034))
        #expect(beside == ["910GSTFD", "940GZZLUSTD", "940GZZDLSTD", "940GZZDLSHS", "910GSTFODOM"])
        // In Stratford-upon-Avon its own two stations follow London's three. Fenny Stratford,
        // between the two, never makes the five.
        let warwickshire = ids(near: .init(latitude: 52.1917, longitude: -1.7073))
        #expect(Set(warwickshire.prefix(3)) == Self.stratfords)
        #expect(Array(warwickshire.dropFirst(3)) == ["910GSOAV", "910GSOAVPWY"])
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
        // "Station" is left out of what's typed, so it is left out of the name too.
        #expect(PlaceSuggestions.match("Battersea Power Station", "battersea power") == .exact)
        #expect(PlaceSuggestions.match("Battersea Power Station", "Battersea Power Station") == .exact)
    }

    @Test func applesStationTitlesAsStationKeys() {
        #expect(PlaceSuggestions.isStation("Canary Wharf DLR"))
        #expect(!PlaceSuggestions.isStation("Paddington Bear Statue"))
        #expect(PlaceSuggestions.stationKey("London Paddington Station") == "paddington")
        #expect(PlaceSuggestions.stationKey("Edgware Road (Bakerloo) Underground Station") == "edgware road")
        #expect(PlaceSuggestions.stationKey("Paddington Underground Station") == "paddington")
        #expect(PlaceSuggestions.stationKey("Canary Wharf DLR") == "canary wharf")
        // One ending: Apple's station row keys to the station, its row for the place doesn't.
        #expect(PlaceSuggestions.stationKey("Battersea Power Station Underground Station") == "battersea power station")
        #expect(PlaceSuggestions.stationKey("Battersea Power Station") == "battersea power")
    }

    @Test func rowIdsAreUnique() throws {
        let same = Item(title: "Canary Wharf", subtitle: "London, England")
        let rows = PlaceSuggestions.rows(query: "canary wharf", stations: try Self.stations("canary-wharf"),
                                         items: [Item(title: "Canary Wharf Pier", subtitle: "London"), same, same])
        #expect(Set(rows.map(\.id)).count == rows.count)
    }
}
