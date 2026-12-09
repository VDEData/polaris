import Foundation

/// Stations matching what's typed, from TfL's place search: one request per settled query
/// (`settled` waits for typing to pause), each answer kept for the session. Every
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

        /// Saved with its lines and id, so Home, Work and Recents still say which Canary Wharf it
        /// is, and keep Stratford's Underground and DLR stations apart.
        var place: Place {
            let names = lines.map(\.name).filter { !kind.hasPrefix($0) && $0 != "Rail" && $0 != "Underground" }
            let subtitle = names.isEmpty ? kind : "\(kind) · \(names.joined(separator: ", "))"
            return Place(name: name, subtitle: subtitle, coordinate: coordinate, lines: lines, stationId: id)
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

    /// What the app asks with: one `Finder` for the session.
    static let shared = Finder()

    static func stations(matching text: String, appKey: String?) async -> [Station] {
        await shared.stations(matching: text, appKey: appKey)
    }

    static func isCached(_ text: String) -> Bool { shared.isCached(text) }

    static func settled(_ text: String, appKey: String?) async -> [Station]? {
        await shared.settled(text, appKey: appKey)
    }

    /// Asks TfL and keeps its answers. Tests give it a network of their own.
    @MainActor
    final class Finder {
        typealias Transport = @Sendable (URLRequest) async throws -> Data

        private let transport: Transport
        private var cache: [String: [Station]] = [:]
        private var cacheOrder: [String] = []
        /// Requests on their way, by query.
        private var asking: [String: Task<[Station]?, Never>] = [:]

        init(transport: @escaping Transport = { try await HTTP.data(for: $0) }) {
            self.transport = transport
        }

        /// The stations for a settled query: cached, else one request. Never throws: a failure
        /// is no stations (and isn't kept, so the same query asks again later).
        func stations(matching text: String, appKey: String?) async -> [Station] {
            guard let query = StationSearch.query(from: text) else { return [] }
            if let cached = cache[query] { return cached }
            let request = asking[query] ?? ask(query, appKey: appKey)
            return await request.value ?? []
        }

        /// One request for a query, in a task of its own: typing on cancels the search that
        /// started it, not the request, so its answer is still kept, and a second search for the
        /// same query waits for it rather than asking again.
        private func ask(_ query: String, appKey: String?) -> Task<[Station]?, Never> {
            let transport = transport
            let task = Task {
                var found: [Station]?
                if let request = StationSearch.request(query, appKey: appKey), let data = try? await transport(request) {
                    found = try? StationSearch.parse(data)
                }
                self.finish(query, found)
                return found
            }
            asking[query] = task
            return task
        }

        private func finish(_ query: String, _ found: [Station]?) {
            asking[query] = nil
            guard let found else { return }
            cache[query] = found
            cacheOrder.append(query)
            if cacheOrder.count > 60 { cache[cacheOrder.removeFirst()] = nil }
        }

        /// Whether `stations(matching:)` would answer without a new request: from memory, or
        /// from the one already on its way.
        func isCached(_ text: String) -> Bool {
            StationSearch.query(from: text).map { cache[$0] != nil || asking[$0] != nil } ?? true
        }

        /// What search lists as you type: the stations once typing pauses (at once when they're
        /// known), or nil when typing went on first and the caller's task was cancelled.
        func settled(_ text: String, appKey: String?, pause: Duration = .milliseconds(400)) async -> [Station]? {
            if !isCached(text) {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled else { return nil }
            }
            let found = await stations(matching: text, appKey: appKey)
            return Task.isCancelled ? nil : found
        }
    }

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
    /// → "Paddington (H&C Line)". One ending comes off, so "Battersea Power Station Underground
    /// Station" keeps its own "Station". The words in brackets stay: they are TfL's way of
    /// telling Edgware Road's two stations apart.
    nonisolated static func cleanName(_ name: String) -> String {
        let endings = ["-Underground", " Underground Station", " Rail Station", " DLR Station", " Tram Stop", " Station"]
        guard let ending = endings.first(where: { name.hasSuffix($0) }) else { return name }
        return String(name.dropLast(ending.count))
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
