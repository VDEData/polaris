import Foundation

/// TfL Unified API Journey Planner: London's official planner, including National
/// Rail in and around London. Works without a key at 50 requests/minute.
struct TfLProvider: JourneyProvider {
    let id = ProviderID.tfl
    var appKey: String?

    struct Variant: Sendable {
        var preference: String
        var label: String
    }

    static let variants = [
        Variant(preference: "leasttime", label: "Fastest"),
        Variant(preference: "leastinterchange", label: "Fewer changes"),
        Variant(preference: "leastwalking", label: "Less walking"),
    ]

    func journeys(for query: JourneyQuery, deep: Bool, onAnswer: @escaping @Sendable ([Journey]) async -> Void) async throws -> [Journey] {
        try await fanOut(deep ? Self.variants : [Self.variants[0]], onAnswer: onAnswer) { variant in
            let data: Data
            do { data = try await HTTP.data(for: request(query, preference: variant.preference)) } catch { throw Self.answered(error) }
            return try Self.parse(data, variant: variant.label)
        }
    }

    /// TfL answers 404 where it has no journey between the two places: an answer, not a failure.
    static func answered(_ error: any Error) -> any Error {
        error as? ProviderError == .http(404) ? ProviderError.noRoutes : error
    }

    func request(_ query: JourneyQuery, preference: String) -> URLRequest {
        var components = URLComponents(string: "https://api.tfl.gov.uk/Journey/JourneyResults/\(query.origin.coordinate.pair)/to/\(query.destination.coordinate.pair)")!
        var items = [URLQueryItem(name: "journeyPreference", value: preference)]
        if query.time != .leaveNow {
            let c = Time.londonComponents(query.time.date)
            items.append(URLQueryItem(name: "date", value: String(format: "%04d%02d%02d", c.year!, c.month!, c.day!)))
            items.append(URLQueryItem(name: "time", value: String(format: "%02d%02d", c.hour!, c.minute!)))
            items.append(URLQueryItem(name: "timeIs", value: query.time.isArriveBy ? "Arriving" : "Departing"))
        }
        if let appKey, !appKey.isEmpty { items.append(URLQueryItem(name: "app_key", value: appKey)) }
        components.queryItems = items
        return URLRequest(url: components.url!)
    }

    static func parse(_ data: Data, variant: String) throws -> [Journey] {
        let response = try HTTP.decode(Response.self, from: data)
        guard let journeys = response.journeys, !journeys.isEmpty else { throw ProviderError.noRoutes }
        return journeys.compactMap { j in
            guard let start = Time.londonLocal(j.startDateTime), let end = Time.londonLocal(j.arrivalDateTime) else { return nil }
            let legs = j.legs.compactMap(leg)
            return Journey(
                departure: start, arrival: end, legs: legs,
                sources: [SourceTag(provider: .tfl, variant: variant)],
                fare: j.fare?.totalCost.flatMap { $0 > 0 ? String(format: "£%.2f", Double($0) / 100) : nil },
                hasDisruption: j.legs.contains { $0.isDisrupted == true })
        }
    }

    private static func leg(_ l: Response.Leg) -> Leg? {
        guard let dep = Time.londonLocal(l.departureTime), let arr = Time.londonLocal(l.arrivalTime) else { return nil }
        let option = l.routeOptions?.first
        let lineID = option?.lineIdentifier?.id
        var mode = mode(l.mode?.id)
        // The planner calls a river bus "Boat RB1"; the line, as TfL and other sources name it, is "RB1".
        let lineName = mode == .ferry ? option?.lineIdentifier?.name ?? option?.name : option?.name
        let rawLine = lineName.flatMap { $0.isEmpty ? nil : $0 }
        mode = mode.refined(line: rawLine, agency: nil)
        let line = mode.isTransit ? rawLine : nil
        let path = (l.path?.lineString?.data(using: .utf8)).flatMap { try? JSONDecoder().decode([[Double]].self, from: $0) } ?? []
        var coords = path.compactMap { $0.count == 2 ? Coordinate(latitude: $0[0], longitude: $0[1]) : nil }
        if mode == .bus { coords = reaching(coords, from: l.departurePoint?.coordinate, to: l.arrivalPoint?.coordinate) }
        let realtime = l.scheduledDepartureTime != nil && l.scheduledDepartureTime != l.departureTime
        // Keep any additional bus/transit routeOptions TfL returned for this same leg.
        var alternatives: [Leg.AlternativeLine] = []
        if mode == .bus, let extraOptions = l.routeOptions?.dropFirst(), !extraOptions.isEmpty {
            var seen = Set(line.map { [Journey.normalise($0)] } ?? [])
            for extra in extraOptions {
                guard let name = extra.name, !name.isEmpty else { continue }
                let key = Journey.normalise(name)
                guard seen.insert(key).inserted else { continue }
                alternatives.append(Leg.AlternativeLine(
                    line: name,
                    lineColor: LineColors.color(line: extra.lineIdentifier?.id ?? name, mode: mode),
                    headsign: extra.directions?.first,
                    fromName: cleanName(l.departurePoint?.commonName),
                    start: coords.first,
                    end: coords.last
                ))
                if alternatives.count >= 4 { break }
            }
        }
        return Leg(
            mode: mode, line: line,
            lineColor: mode.isTransit ? LineColors.color(line: lineID ?? line, mode: mode) : nil,
            headsign: option?.directions?.first,
            fromName: cleanName(l.departurePoint?.commonName),
            toName: cleanName(l.arrivalPoint?.commonName),
            departure: dep, arrival: arr,
            stopCount: mode.isTransit ? l.path?.stopPoints?.count : nil,
            distanceMeters: l.distance,
            path: coords,
            isRealtime: realtime,
            platform: l.departurePoint?.platformName.flatMap { $0.isEmpty ? nil : $0 },
            // stopPoints ends with the alighting stop.
            intermediateStops: mode.isTransit ? Array((l.path?.stopPoints ?? []).compactMap { $0.name.map(cleanName) }.dropLast()) : [],
            alternativeLines: alternatives.isEmpty ? nil : alternatives,
            reports: mode.isTransit ? reports(l, line: line ?? mode.label) : nil)
    }

    /// A bus's line run on to its stops. TfL's can begin or end some way along the road (50 m at King's
    /// Cross), and where you board and get off is read from its ends. One that passes its stop is left.
    static func reaching(_ path: [Coordinate], from: Coordinate?, to: Coordinate?) -> [Coordinate] {
        guard path.count > 1 else { return path }
        func fallsShort(at end: Coordinate, of stop: Coordinate) -> Bool {
            let gap = end.distance(to: stop)
            return (15...200).contains(gap) && path.allSatisfy { $0.distance(to: stop) >= gap }
        }
        var reached = path
        if let from, fallsShort(at: path[0], of: from) { reached.insert(from, at: 0) }
        if let to, fallsShort(at: path[path.count - 1], of: to) { reached.append(to) }
        return reached
    }

    /// TfL's words about a ride, each message once. A flag with no words gives nothing to say.
    private static func reports(_ l: Response.Leg, line: String) -> [Leg.Report]? {
        var seen = Set<String>()
        let reports = (l.disruptions ?? []).compactMap { d -> Leg.Report? in
            guard let detail = d.description?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty,
                  seen.insert(detail).inserted else { return nil }
            let what = switch d.category {
            case "PlannedWork": "Planned work"
            case "RealTime": "Disruption"
            default: "Notice"
            }
            let isLine = d.type != "stopInfo"
            // "BANK AND MONUMENT STATIONS: …": which end of the ride it's about, if either.
            let opening = detail.prefix { $0 != ":" }.lowercased()
            let stop = [l.departurePoint, l.arrivalPoint].map { cleanName($0?.commonName) }
                .first { !$0.isEmpty && opening.contains($0.lowercased()) }
            if !isLine, let stop { return Leg.Report(title: "\(what) at \(stop)", detail: detail, isLine: false) }
            return Leg.Report(title: "\(what) \(what == "Notice" ? "for" : "on") the \(line)", detail: detail, isLine: isLine)
        }
        return reports.isEmpty ? nil : reports
    }

    static func mode(_ id: String?) -> LegMode {
        switch id {
        case "walking": .walk
        case "bus", "replacement-bus": .bus
        case "tube": .tube
        case "overground": .overground
        case "elizabeth-line": .elizabeth
        case "dlr": .dlr
        case "tram": .tram
        case "national-rail", "international-rail": .rail
        case "river-bus", "river-tour": .ferry
        case "cable-car": .cableCar
        case "coach": .coach
        case "cycle", "cycle-hire": .cycle
        default: .other
        }
    }

    static func cleanName(_ name: String?) -> String {
        let name = StopName.tidy(name ?? "")
        let short = StopName.short(name)
        // One ending comes off: "Battersea Power Station Underground Station" keeps its own
        // "Station", and a bus or coach station is its whole name.
        guard short == name, name.hasSuffix(" Station"),
              ![" Bus Station", " Coach Station", " Power Station"].contains(where: name.hasSuffix) else { return short }
        return String(name.dropLast(" Station".count))
    }

    struct Response: Decodable {
        var journeys: [JourneyDTO]?

        struct JourneyDTO: Decodable {
            var startDateTime: String?
            var arrivalDateTime: String?
            var legs: [Leg]
            var fare: Fare?
        }
        struct Fare: Decodable { var totalCost: Int? }
        struct Leg: Decodable {
            var departureTime: String?
            var arrivalTime: String?
            var scheduledDepartureTime: String?
            var departurePoint: Point?
            var arrivalPoint: Point?
            var path: Path?
            var routeOptions: [RouteOption]?
            var mode: Identifier?
            var isDisrupted: Bool?
            var disruptions: [Disruption]?
            var distance: Double?
        }
        struct Disruption: Decodable {
            var category: String?
            var type: String?
            var description: String?
        }
        struct Point: Decodable {
            var commonName: String?
            var platformName: String?
            var lat: Double?
            var lon: Double?

            var coordinate: Coordinate? {
                guard let lat, let lon else { return nil }
                return Coordinate(latitude: lat, longitude: lon)
            }
        }
        struct Path: Decodable {
            var lineString: String?
            var stopPoints: [Identifier]?
        }
        struct RouteOption: Decodable {
            var name: String?
            var directions: [String]?
            var lineIdentifier: Identifier?
        }
        struct Identifier: Decodable {
            var id: String?
            var name: String?
        }
    }
}
