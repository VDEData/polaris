import Foundation

/// What place search lists as you type: TfL's stations and Apple's suggestions, in one order.
///
/// - Stations lead when the query looks like one ("Paddington", "Canary Wharf station"), else
///   they follow Apple's first suggestion. A station only half matching ("Felixstowe" for "tower")
///   is left out unless you asked for a station.
/// - Apple's own entry for a station listed above ("Canary Wharf, London, England", once for
///   each of its three stations, when you typed "Canary Wharf station") goes: the station rows
///   say which is which.
/// - Apple's identical rows become one, which opens all of them to choose between.
enum PlaceSuggestions {
    typealias Station = StationSearch.Station

    /// One of Apple's suggestions, by its place in Apple's list.
    struct Item: Hashable, Sendable {
        var title: String
        var subtitle: String
    }

    enum Row: Hashable, Identifiable {
        case station(Station)
        /// Apple's suggestion; more than one index when identical rows were merged.
        case place(Item, indices: [Int])

        var id: String {
            switch self {
            case .station(let station): "station-\(station.id)"
            case .place(_, let indices): "place-\(indices.map(String.init).joined(separator: ","))"
            }
        }
    }

    static let maxStations = 5

    @MainActor
    static func rows(query: String, stations: [Station], items: [Item], near here: Coordinate? = nil) -> [Row] {
        let ranked = rank(stations, query: query, near: here)
        let stationRows = ranked.map(Row.station)
        let placeRows = merge(items, without: ranked, transit: StationSearch.isTransitQuery(query))
        guard !stationRows.isEmpty else { return placeRows }
        let leads = StationSearch.isTransitQuery(query) || ranked.contains { match($0.name, query) == .exact }
        if leads || placeRows.isEmpty { return stationRows + placeRows }
        return Array(placeRows.prefix(1)) + stationRows + placeRows.dropFirst()
    }

    // MARK: Stations

    enum Match: Int, Comparable {
        case exact, wordStart, elsewhere
        static func < (a: Match, b: Match) -> Bool { a.rawValue < b.rawValue }
    }

    /// How a station's name matches what's typed: "Paddington" is exact for "paddington"
    /// (and so is "London Paddington"), "Stratford High Street" starts a word, "Felixstowe"
    /// only contains "tow". Words like "station" are left out of both, so "Battersea Power
    /// Station" is exact for "battersea power".
    @MainActor
    static func match(_ name: String, _ query: String) -> Match {
        guard let query = StationSearch.query(from: query) else { return .elsewhere }
        let wanted = key(query)
        let words = key(name).split(separator: " ").map(String.init).filter { !StationSearch.transitWords.contains($0) }
        var names = [words.joined(separator: " ")]
        if names[0].hasPrefix("london ") { names.append(String(names[0].dropFirst(7))) }
        if names.contains(wanted) { return .exact }
        for start in words.indices where words[start...].joined(separator: " ").hasPrefix(wanted) { return .wordStart }
        return .elsewhere
    }

    /// Lower case, brackets dropped, punctuation as spaces: "Stratford (London)" → "stratford".
    static func key(_ name: String) -> String {
        var name = name.lowercased()
        while let open = name.firstIndex(of: "("), let close = name[open...].firstIndex(of: ")") { name.removeSubrange(open...close) }
        return name.replacingOccurrences(of: "&", with: " and ")
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Best matches first, then the nearest; half matches only when a station was asked for.
    @MainActor
    static func rank(_ stations: [Station], query: String, near here: Coordinate?) -> [Station] {
        let transit = StationSearch.isTransitQuery(query)
        let scored = stations.enumerated().map { (offset: $0.offset, station: $0.element, match: match($0.element.name, query)) }
            .filter { transit || $0.match < .elsewhere }
        let sorted = scored.sorted { a, b in
            if a.match != b.match { return a.match < b.match }
            if let here {
                let da = a.station.coordinate.distance(to: here), db = b.station.coordinate.distance(to: here)
                if abs(da - db) > 1 { return da < db }
            }
            return a.offset < b.offset
        }
        return Array(sorted.map(\.station).prefix(maxStations))
    }

    // MARK: Apple's suggestions

    /// Apple's rows with identical ones merged, less those that are a station listed above: one
    /// it calls a station, or, when you asked for a station, one with a listed station's name.
    @MainActor
    static func merge(_ items: [Item], without stations: [Station], transit: Bool = false) -> [Row] {
        let stationKeys = Set(stations.flatMap { station -> [String] in
            let name = key(station.name)
            return name.hasPrefix("london ") ? [name, String(name.dropFirst(7))] : [name]
        })
        var rows: [(item: Item, indices: [Int])] = []
        for (index, item) in items.enumerated() {
            if isStation(item.title) || transit, stationKeys.contains(stationKey(item.title)) { continue }
            if let same = rows.firstIndex(where: { same($0.item, item) }) {
                rows[same].indices.append(index)
            } else {
                rows.append((item, [index]))
            }
        }
        return rows.map { Row.place($0.item, indices: $0.indices) }
    }

    /// "Canary Wharf Station", "Paddington Underground Station": Apple naming a station.
    static func isStation(_ title: String) -> Bool {
        let words = Set(key(title).split(separator: " ").map(String.init))
        return !words.isDisjoint(with: ["station", "underground", "dlr", "overground", "tube"])
    }

    /// An Apple station title as a station row's key: "London Paddington Station" → "paddington".
    /// One ending comes off, as from TfL's names: "Battersea Power Station Underground Station"
    /// is the station, "Battersea Power Station" the place.
    static func stationKey(_ title: String) -> String {
        var name = key(title)
        if let ending = stationEndings.first(where: { name.hasSuffix(" " + $0) }) { name.removeLast(ending.count + 1) }
        if name.hasPrefix("london ") { name.removeFirst(7) }
        return name
    }

    /// How Apple ends a station's name, longest first: "underground station" before "station".
    static let stationEndings: [String] = {
        let kinds = ["underground", "overground", "dlr", "tube", "rail", "railway", "elizabeth line"]
        return kinds.map { "\($0) station" } + ["station"] + kinds
    }()

    private static func same(_ a: Item, _ b: Item) -> Bool {
        a.title.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(b.title.trimmingCharacters(in: .whitespaces)) == .orderedSame
            && a.subtitle.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(b.subtitle.trimmingCharacters(in: .whitespaces)) == .orderedSame
    }
}
