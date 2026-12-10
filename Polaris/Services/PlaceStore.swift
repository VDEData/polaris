import Foundation
import Observation

/// Home, Work and recent places, kept in UserDefaults.
@MainActor @Observable
final class PlaceStore {
    var home: Place? { didSet { save(home, "home") } }
    var work: Place? { didSet { save(work, "work") } }
    private(set) var recents: [Place] { didSet { save(recents, "recents") } }

    static let recentsLimit = 8

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        home = Self.load("home", defaults)
        work = Self.load("work", defaults)
        recents = Self.load("recents", defaults) ?? []
    }

    /// Every place picked for a trip, from where-to, From and To alike, newest first. The same
    /// place picked again moves to the top rather than appearing twice. Your location isn't a
    /// place to come back to, and Home and Work have their own buttons.
    func remember(_ place: Place) {
        guard !place.isCurrentLocation, !Self.same(place, home), !Self.same(place, work) else { return }
        recents.removeAll { Self.same($0, place) }
        recents.insert(place, at: 0)
        recents = Array(recents.prefix(Self.recentsLimit))
    }

    func forget(_ place: Place) { recents.removeAll { $0.id == place.id } }

    /// One place however it was found: the same name within 100 m (Apple's suggestion and its
    /// map item spell the address differently), or exactly the same spot under another name.
    /// Stations go by their TfL id first, then by their lines: Stratford's Underground and DLR
    /// stations share a name 13 m apart and are still two places.
    nonisolated static func same(_ a: Place, _ b: Place?) -> Bool {
        guard let b else { return false }
        if let one = a.stationId, let other = b.stationId { return one == other }
        // Saved before stations kept their id: other lines, another station.
        if let one = a.lines, let other = b.lines, one != other { return false }
        let metres = a.coordinate.distance(to: b.coordinate)
        if metres < 2 { return true }
        return metres < 100 && a.name.caseInsensitiveCompare(b.name) == .orderedSame
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: "places.\(key)")
    }

    private static func load<T: Decodable>(_ key: String, _ defaults: UserDefaults) -> T? {
        defaults.data(forKey: "places.\(key)").flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}
