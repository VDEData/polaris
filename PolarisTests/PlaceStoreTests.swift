import Foundation
import Testing
@testable import Polaris

/// Recents: every place picked, From and To included, once each, newest first, eight at most.
@MainActor
struct PlaceStoreTests {
    static func store() throws -> PlaceStore {
        let suite = "PlaceStoreTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return PlaceStore(defaults: defaults)
    }

    static let museum = Place(name: "The British Museum", subtitle: "Great Russell Street, London",
                              coordinate: .init(latitude: 51.5194, longitude: -0.1270))
    static let tower = Place(name: "Tower of London", subtitle: "London EC3N",
                             coordinate: .init(latitude: 51.5081, longitude: -0.0759))

    @Test func fromAndToPicksAreRemembered() throws {
        let places = try Self.store()
        // Where to, then To changed on Results, then From changed: all three are recents.
        let kingsCross = Place(name: "King's Cross", coordinate: .init(latitude: 51.5308, longitude: -0.1238))
        places.remember(Self.museum)
        places.remember(Self.tower)
        places.remember(kingsCross)
        #expect(places.recents.map(\.name) == ["King's Cross", "Tower of London", "The British Museum"])
    }

    @Test func thePlacePickedAgainMovesToTheTop() throws {
        let places = try Self.store()
        places.remember(Self.museum)
        places.remember(Self.tower)
        // The same museum as Apple's map item spells it: another address, a few metres off.
        var again = Self.museum
        again.id = UUID()
        again.subtitle = "Directors House, Great Russell Street, London"
        again.coordinate.latitude += 0.0002
        places.remember(again)
        #expect(places.recents.map(\.name) == ["The British Museum", "Tower of London"])
        #expect(places.recents.first?.subtitle == again.subtitle)
    }

    @Test func sameNamedStationsStaySeparate() throws {
        let places = try Self.store()
        let stations = try StationSearchTests.stations("canary-wharf").map(\.place)
        stations.forEach(places.remember)
        #expect(places.recents.count == 3)
        #expect(places.recents.compactMap { $0.lines?.first?.name } == ["DLR", "Elizabeth line", "Jubilee"])
    }

    @Test func eightAtMost() throws {
        let places = try Self.store()
        for index in 0..<12 {
            places.remember(Place(name: "Place \(index)", coordinate: .init(latitude: 51.5 + Double(index) * 0.01, longitude: -0.1)))
        }
        #expect(PlaceStore.recentsLimit == 8)
        #expect(places.recents.count == 8)
        #expect(places.recents.first?.name == "Place 11")
        #expect(places.recents.last?.name == "Place 4")
    }

    @Test func yourLocationAndHomeAndWorkAreNotRecents() throws {
        let places = try Self.store()
        places.home = Self.museum
        places.work = Self.tower
        places.remember(.currentLocation(.init(latitude: 51.52, longitude: -0.12)))
        places.remember(Self.museum)
        places.remember(Self.tower)
        #expect(places.recents.isEmpty)
    }

    @Test func recentsLastAcrossLaunches() throws {
        let suite = "PlaceStoreTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let jubilee = try StationSearchTests.stations("canary-wharf")[0].place
        PlaceStore(defaults: defaults).remember(jubilee)
        let reopened = PlaceStore(defaults: defaults)
        #expect(reopened.recents.map(\.name) == ["Canary Wharf"])
        #expect(reopened.recents.first?.lines == jubilee.lines)
    }

    /// Recents saved before stations had lines still load.
    @Test func placesSavedWithoutLinesStillLoad() throws {
        let json = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Bank","subtitle":"London","coordinate":{"latitude":51.513,"longitude":-0.089},"isCurrentLocation":false}]"#
        let places = try JSONDecoder().decode([Place].self, from: Data(json.utf8))
        #expect(places.first?.name == "Bank")
        #expect(places.first?.lines == nil)
    }
}
