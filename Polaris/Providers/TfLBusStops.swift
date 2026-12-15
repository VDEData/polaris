import Foundation

/// A bus stop shown on the map: its flag letter, direction, lines, and where it sits.
struct BusStop: Identifiable, Hashable, Codable, Sendable {
    /// TfL's NaPTAN stop id ("490004816S"), or a synthetic id outside London (`nearby:...`).
    var id: String
    var name: String
    /// The letter on the bus stop flag ("K", "S", "ZA"), when it has one.
    var letter: String?
    /// Compass direction buses leave in ("N", "S", "E", "W", "NE", ...).
    var compass: String?
    /// Where buses from this stop head ("Woolwich", "Thamesmead Town Centre").
    var towards: String?
    var coordinate: Coordinate
    /// Bus lines calling at this stop, in natural order ("25", "96", "380", "N1", "SL11").
    var lines: [String]
    /// True for London stops backed by TfL's live StopPoint/Vehicle feeds.
    var isTfL: Bool

    /// Short title for the navigation bar ("Stop S" when it has a letter, else "Bus stop" so the
    /// stop's full name isn't repeated right below in the sheet header).
    var barTitle: String { letter.map { "Stop \($0)" } ?? "Bus stop" }

    /// Subtitle under the stop's name: "Stop S · towards Woolwich", "Towards Woolwich", or compass.
    var directionText: String? {
        var parts: [String] = []
        if let letter { parts.append("Stop \(letter)") }
        if let towards, !towards.isEmpty {
            parts.append(parts.isEmpty ? "Towards \(towards)" : "towards \(towards)")
        } else if let compass, let bound = Self.compassWord(compass) {
            parts.append(bound)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Direction line without repeating the stop letter when the navigation bar already shows `barTitle`.
    var subtitleDirectionText: String? {
        if let towards, !towards.isEmpty { return "Towards \(towards)" }
        if let compass, let bound = Self.compassWord(compass) { return bound }
        return nil
    }

    static func compassWord(_ code: String) -> String? {
        switch code.uppercased() {
        case "N": "Northbound"
        case "NE": "North-eastbound"
        case "E": "Eastbound"
        case "SE": "South-eastbound"
        case "S": "Southbound"
        case "SW": "South-westbound"
        case "W": "Westbound"
        case "NW": "North-westbound"
        default: nil
        }
    }

    static func compassDegrees(_ code: String) -> Double? {
        switch code.uppercased() {
        case "N": 0
        case "NE": 45
        case "E": 90
        case "SE": 135
        case "S": 180
        case "SW": 225
        case "W": 270
        case "NW": 315
        default: nil
        }
    }

    /// Smallest angular separation (`0...180` degrees) between two compass point codes.
    static func compassAngleDifference(_ a: String?, _ b: String?) -> Double? {
        guard let a, let b, let degA = compassDegrees(a), let degB = compassDegrees(b) else { return nil }
        let raw = abs(degA - degB).truncatingRemainder(dividingBy: 360)
        return min(raw, 360 - raw)
    }

    /// Canonical identity for a non-London fallback stop from Transitous's nearby departures,
    /// keeping opposite sides of the road (~15–30 m apart) distinct on both the map and the sheet.
    static func nearbyStopID(name: String, coordinate: Coordinate) -> String {
        let latBucket = Int((coordinate.latitude * 10_000).rounded())
        let lonBucket = Int((coordinate.longitude * 10_000).rounded())
        return "nearby:\(name)|\(latBucket)|\(lonBucket)"
    }

    /// Fallback bus stops built from Transitous's nearby departures outside London.
    static func fromNearby(_ nearby: [NearbyLine]) -> [BusStop] {
        let busLines = nearby.filter { $0.mode == .bus || $0.mode == .coach }
        var grouped: [String: (name: String, coordinate: Coordinate, lines: Set<String>, headsigns: [String])] = [:]
        for item in busLines {
            let id = nearbyStopID(name: item.stopName, coordinate: item.stopCoordinate)
            var entry = grouped[id] ?? (item.stopName, item.stopCoordinate, [], [])
            entry.lines.insert(item.line)
            if !item.headsign.isEmpty, !entry.headsigns.contains(item.headsign) {
                entry.headsigns.append(item.headsign)
            }
            grouped[id] = entry
        }
        return grouped.map { id, entry in
            let towards = entry.headsigns.prefix(2).joined(separator: " or ")
            return BusStop(id: id, name: entry.name, letter: nil, compass: nil,
                           towards: towards.isEmpty ? nil : towards, coordinate: entry.coordinate,
                           lines: entry.lines.sorted(by: TfLBusStops.naturalLineSort), isTfL: false)
        }
    }
}

/// Bus stops around the visible map and live arrivals at a pressed stop, from TfL's StopPoint API.
enum TfLBusStops {
    /// One live bus heading to the pressed stop, from `StopPoint/{id}/Arrivals`.
    struct StopArrival: Identifiable, Hashable, Sendable {
        var vehicleID: String
        /// TfL's lowercase line id ("380", "n25", "sl11").
        var lineID: String
        /// Display name as people read it ("380", "N25", "SL11").
        var lineName: String
        var direction: String
        var destination: String
        var expected: Date
        var towards: String?

        var id: String { "\(vehicleID)|\(lineID)|\(Int(expected.timeIntervalSince1970))" }
    }

    /// Greater London TfL bus network bounds: outside this box we skip TfL requests cleanly.
    static func isInLondon(_ coordinate: Coordinate) -> Bool {
        (51.24...51.74).contains(coordinate.latitude) && (-0.56...0.36).contains(coordinate.longitude)
    }

    /// Bus stops within `radius` metres of `center`. `categories=Direction` keeps `Towards` and
    /// `CompassPoint` while dropping bulky facility metadata (~3.5x smaller responses).
    static func stopsRequest(center: Coordinate, radius: Int, appKey: String?) -> URLRequest {
        var components = URLComponents(string: "https://api.tfl.gov.uk/StopPoint")!
        var items = [
            URLQueryItem(name: "lat", value: String(format: "%.5f", center.latitude)),
            URLQueryItem(name: "lon", value: String(format: "%.5f", center.longitude)),
            URLQueryItem(name: "radius", value: String(min(max(radius, 100), 1000))),
            URLQueryItem(name: "stopTypes", value: "NaptanPublicBusCoachTram"),
            URLQueryItem(name: "returnLines", value: "true"),
            URLQueryItem(name: "modes", value: "bus"),
            URLQueryItem(name: "categories", value: "Direction"),
        ]
        if let appKey, !appKey.isEmpty { items.append(URLQueryItem(name: "app_key", value: appKey)) }
        components.queryItems = items
        return URLRequest(url: components.url!)
    }

    /// Live arrivals at one TfL bus stop across every route serving it.
    static func stopArrivalsRequest(_ stopID: String, appKey: String?) -> URLRequest {
        let encoded = stopID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? stopID
        return request("StopPoint/\(encoded)/Arrivals", appKey: appKey)
    }

    /// Upcoming stop predictions for a batch of vehicles (`Vehicle/{ids}/Arrivals`),
    /// so we can place every bus approaching a multi-route stop in one compact request.
    static func vehicleArrivalsRequest(_ vehicleIDs: [String], appKey: String?) -> URLRequest? {
        let clean = vehicleIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !clean.isEmpty else { return nil }
        let joined = clean.joined(separator: ",")
        let encoded = joined.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? joined
        return request("Vehicle/\(encoded)/Arrivals", appKey: appKey)
    }

    private static func request(_ path: String, appKey: String?) -> URLRequest {
        var components = URLComponents(string: "https://api.tfl.gov.uk/\(path)")!
        if let appKey, !appKey.isEmpty { components.queryItems = [URLQueryItem(name: "app_key", value: appKey)] }
        return URLRequest(url: components.url!)
    }

    // MARK: Parsing

    /// Parses TfL's `StopPoint` radius response into active bus stops. Drops set-down-only
    /// stands with no departing bus lines and normalises `->E` style indicators into compass codes.
    static func parseStops(_ data: Data) throws -> [BusStop] {
        let response = try HTTP.decode(StopPointsDTO.self, from: data)
        var seen = Set<String>()
        var stops: [BusStop] = []
        for sp in response.stopPoints ?? [] {
            let id = (sp.naptanId ?? sp.id).trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty, seen.insert(id).inserted,
                  let lat = sp.lat, let lon = sp.lon else { continue }
            let rawLines = (sp.lines ?? []).compactMap { line -> String? in
                let name = (line.name ?? line.id ?? "").trimmingCharacters(in: .whitespaces)
                return TfLBuses.lineID(name) != nil ? name : nil
            }
            let lines = Array(Set(rawLines)).sorted(by: naturalLineSort)
            // Set-down / alighting-only stands (like Stratford's 490012904Z) have no departing lines.
            guard !lines.isEmpty else { continue }

            let rawLetter = sp.stopLetter?.trimmingCharacters(in: .whitespaces)
            let letter: String?
            var compass = sp.additionalProperties?.first { $0.key == "CompassPoint" }?.value?.trimmingCharacters(in: .whitespaces)
            if let rawLetter, !rawLetter.isEmpty {
                if rawLetter.hasPrefix("->") {
                    letter = nil
                    if compass == nil || compass?.isEmpty == true {
                        compass = String(rawLetter.dropFirst(2))
                    }
                } else {
                    letter = rawLetter
                }
            } else {
                letter = nil
            }
            let towards = sp.additionalProperties?.first { $0.key == "Towards" }?.value?.trimmingCharacters(in: .whitespaces)
            stops.append(BusStop(
                id: id,
                name: sp.commonName.trimmingCharacters(in: .whitespaces),
                letter: letter,
                compass: compass?.isEmpty == false ? compass : nil,
                towards: towards?.isEmpty == false ? towards : nil,
                coordinate: Coordinate(latitude: lat, longitude: lon),
                lines: lines,
                isTfL: true
            ))
        }
        return stops
    }

    static func parseStopArrivals(_ data: Data) throws -> [StopArrival] {
        try HTTP.decode([StopArrivalDTO].self, from: data).compactMap { a in
            guard let vehicle = a.vehicleId, !vehicle.isEmpty,
                  let lineName = a.lineName ?? a.lineId,
                  let lineID = TfLBuses.lineID(a.lineId ?? lineName),
                  let expected = Time.iso(a.expectedArrival) else { return nil }
            let trimmedName = lineName.trimmingCharacters(in: .whitespaces)
            let towards = a.towards?.trimmingCharacters(in: .whitespaces)
            return StopArrival(
                vehicleID: vehicle,
                lineID: lineID,
                lineName: trimmedName.isEmpty ? lineID.uppercased() : trimmedName,
                direction: a.direction ?? "",
                destination: (a.destinationName ?? "").trimmingCharacters(in: .whitespaces),
                expected: expected,
                towards: towards?.isEmpty == false ? towards : nil
            )
        }
        .sorted { $0.expected < $1.expected }
    }

    /// Natural order for bus route names: numeric routes first (25, 96, 380), then letter-prefixed
    /// routes (N1, N25, SL11) sorted numerically within their prefix.
    static func naturalLineSort(_ a: String, _ b: String) -> Bool {
        let aNum = Int(a), bNum = Int(b)
        switch (aNum, bNum) {
        case let (x?, y?): return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    // MARK: DTOs

    private struct StopPointsDTO: Decodable {
        var stopPoints: [StopPointDTO]?
    }

    private struct StopPointDTO: Decodable {
        var id: String
        var naptanId: String?
        var commonName: String
        var stopLetter: String?
        var lat: Double?
        var lon: Double?
        var lines: [LineDTO]?
        var additionalProperties: [PropertyDTO]?

        struct LineDTO: Decodable {
            var id: String?
            var name: String?
        }

        struct PropertyDTO: Decodable {
            var key: String?
            var value: String?
        }
    }

    private struct StopArrivalDTO: Decodable {
        var vehicleId: String?
        var lineId: String?
        var lineName: String?
        var direction: String?
        var destinationName: String?
        var expectedArrival: String?
        var towards: String?
    }
}
