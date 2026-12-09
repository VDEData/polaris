import Foundation

/// Stations matching what's typed, from TfL's place search: one request per settled query
/// (`PlaceSearchView` waits for typing to pause), each answer kept for the session. Every
/// station comes with its lines (`StationLines` for the Underground and Overground, its modes
/// for the rest) so same-named stations can be told apart. TfL off, unreachable or rate
/// limited (no key): no stations, never an error, and search shows Apple's places alone.
@MainActor
enum StationSearch {
    struct Station: Hashable, Sendable, Identifiable {
        var id: String
        /// As people say it: "Canary Wharf", "Edgware Road (Bakerloo)", "London Paddington".
        var name: String
        var coordinate: Coordinate
        var lines: [Place.Line]
        /// TfL's interchange id: stations sharing one are one place to its planner.
        var icsId: String?
        var modes: [String]

        /// What it is: "Underground station", "Rail station".
        var kind: String {
            if modes.contains("national-rail") { return "Rail station" }
            if modes.contains("tube") { return "Underground station" }
            if modes.contains("overground") { return "Overground station" }
            if modes.contains("elizabeth-line") { return "Elizabeth line station" }
            if modes.contains("dlr") { return "DLR station" }
            if modes.contains("tram") { return "Tram stop" }
            return "Station"
        }

        /// Saved with its lines, so Home, Work and Recents still say which Canary Wharf it is.
        var place: Place {
            let names = lines.map(\.name).filter { !kind.hasPrefix($0) && $0 != "Rail" && $0 != "Underground" }
            let subtitle = names.isEmpty ? kind : "\(kind) · \(names.joined(separator: ", "))"
            return Place(name: name, subtitle: subtitle, coordinate: coordinate, lines: lines)
        }
    }

    /// The modes searched: every kind of station, no bus stops (Apple finds streets and stops).
    static let modes = NetworkStatus.modes

    /// What to ask TfL for what's typed: the station's name without "station" and the like,
    /// which TfL's search doesn't match. Nil when too short to be worth a request.
    static func query(from text: String) -> String? {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'&-")).inverted)
            .filter { !$0.isEmpty && !transitWords.contains($0) }
        let query = words.joined(separator: " ")
        return query.count >= 3 ? query : nil
    }

    /// Words that say a place is a station, so it leads the list.
    static let transitWords: Set<String> = ["station", "stn", "underground", "tube", "rail", "railway", "overground", "dlr", "tram", "stop"]

    static func isTransitQuery(_ text: String) -> Bool {
        text.lowercased().components(separatedBy: CharacterSet.letters.inverted).contains { transitWords.contains($0) }
    }

    static func request(_ query: String, appKey: String?) -> URLRequest? {
        guard let path = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?&"))),
              var components = URLComponents(string: "https://api.tfl.gov.uk/StopPoint/Search/\(path)") else { return nil }
        var items = [URLQueryItem(name: "modes", value: modes), URLQueryItem(name: "includeHubs", value: "false"),
                     URLQueryItem(name: "maxResults", value: "12")]
        if let appKey, !appKey.isEmpty { items.append(URLQueryItem(name: "app_key", value: appKey)) }
        components.queryItems = items
        return components.url.map { URLRequest(url: $0) }
    }

    // MARK: Asking

    private static var cache: [String: [Station]] = [:]
    private static var cacheOrder: [String] = []

    /// The stations for a settled query: cached, else one request. Never throws: a failure is
    /// no stations (and isn't kept, so the same query asks again later).
    static func stations(matching text: String, appKey: String?) async -> [Station] {
        guard let query = query(from: text) else { return [] }
        if let cached = cache[query] { return cached }
        guard let request = request(query, appKey: appKey),
              let data = try? await HTTP.data(for: request),
              let stations = try? parse(data) else { return [] }
        cache[query] = stations
        cacheOrder.append(query)
        if cacheOrder.count > 60 { cache[cacheOrder.removeFirst()] = nil }
        return stations
    }

    /// Whether `stations(matching:)` would answer from memory, without a request.
    static func isCached(_ text: String) -> Bool { query(from: text).map { cache[$0] != nil } ?? true }

    // MARK: Reading TfL's answer

    struct Response: Decodable {
        var matches: [Match]?

        struct Match: Decodable {
            var id: String
            var name: String
            var lat: Double
            var lon: Double
            var modes: [String]?
            var icsId: String?
        }
    }

    /// TfL's matches as stations, each with its lines. A station whose lines are all on another
    /// with the same interchange id is that one (the Elizabeth line's own entry for Paddington,
    /// inside London Paddington), so it is merged into it.
    nonisolated static func parse(_ data: Data) throws -> [Station] {
        let response = try HTTP.decode(Response.self, from: data)
        var stations: [Station] = []
        for match in response.matches ?? [] where !match.id.hasPrefix("HUB") {
            let modes = (match.modes ?? []).filter { $0 != "bus" }
            guard !modes.isEmpty, !stations.contains(where: { $0.id == match.id }) else { continue }
            stations.append(Station(id: match.id, name: cleanName(match.name),
                                    coordinate: Coordinate(latitude: match.lat, longitude: match.lon),
                                    lines: lines(id: match.id, name: match.name, modes: modes),
                                    icsId: match.icsId, modes: modes))
        }
        return stations.filter { station in
            !stations.contains { other in
                other.id != station.id && other.icsId != nil && other.icsId == station.icsId
                    && Set(station.lines).isSubset(of: Set(other.lines)) && other.lines.count > station.lines.count
            }
        }
    }

    /// "Canary Wharf Underground Station" → "Canary Wharf"; "Paddington (H&C Line)-Underground"
    /// → "Paddington (H&C Line)". The words in brackets stay: they are TfL's way of telling
    /// Edgware Road's two stations apart.
    nonisolated static func cleanName(_ name: String) -> String {
        var name = name
        for suffix in ["-Underground", " Tram Stop"] where name.hasSuffix(suffix) { name.removeLast(suffix.count) }
        return TfLProvider.cleanName(name)
    }

    /// The badges for a station: its Underground and Overground lines by name, one each for
    /// the Elizabeth line, the DLR and trams, and "Rail" for main-line trains. A station TfL
    /// lists that `StationLines` doesn't know yet gets its mode alone ("Underground").
    nonisolated static func lines(id: String, name: String, modes: [String]) -> [Place.Line] {
        let named = StationLines.byStation[id] ?? []
        let overground = named.filter { LineColors.overgroundLines.contains(Journey.normalise($0)) }
        let tube = named.filter { !overground.contains($0) }
        var lines: [Place.Line] = []
        if modes.contains("tube") {
            lines += tube.isEmpty ? [Place.Line(mode: .tube, name: "Underground")] : tube.map { Place.Line(mode: .tube, name: $0) }
        }
        if modes.contains("elizabeth-line") { lines.append(Place.Line(mode: .elizabeth, name: "Elizabeth line")) }
        if modes.contains("overground") {
            lines += overground.isEmpty ? [Place.Line(mode: .overground, name: "Overground")] : overground.map { Place.Line(mode: .overground, name: $0) }
        }
        if modes.contains("dlr") { lines.append(Place.Line(mode: .dlr, name: "DLR")) }
        if modes.contains("tram") { lines.append(Place.Line(mode: .tram, name: "Tram")) }
        if modes.contains("national-rail") { lines.append(Place.Line(mode: .rail, name: "Rail")) }
        return lines
    }
}
