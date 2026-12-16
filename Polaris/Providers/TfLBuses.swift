import Foundation

/// Where London's buses are. TfL doesn't publish bus GPS, only each bus's predicted
/// arrival at the stops ahead of it (Countdown), so a bus is placed between the
/// stop it last passed and the one it's due at next, by how soon it's due. That's
/// how other London apps draw them too. One request per line (or per batch of
/// vehicles approaching a stop) every 30 seconds while on screen (TfL caches it
/// that long anyway), about 25–45 KB.
enum TfLBuses {
    /// One direction of a bus route: its stops in order and the road it takes.
    struct Route: Hashable, Sendable {
        var lineID: String
        var direction: String
        var stops: [Stop]
        var path: [Coordinate]
        /// Each stop's distance along `path`, rising, or nil where the path and stops disagree.
        var stopAlong: [Double]?

        struct Stop: Hashable, Sendable {
            var id: String
            var name: String
            /// The letter on the flag ("V"), when it has one.
            var letter: String?
            var coordinate: Coordinate
        }

        func index(of stopID: String) -> Int? { stops.firstIndex { $0.id == stopID } }

        /// The stop nearest a point, if one is close enough to be it.
        func nearestStop(to point: Coordinate, within limit: Double = 120, after: Int = -1) -> (index: Int, distance: Double)? {
            stops.indices.filter { $0 > after }
                .map { ($0, stops[$0].coordinate.distance(to: point)) }
                .filter { $0.1 <= limit }
                .min { $0.1 < $1.1 }
        }

        /// Distance in metres along `path` at `fraction` of the way from `from` to `to`, when snapped.
        func distanceAlong(between from: Int, and to: Int, fraction: Double) -> Double? {
            let f = min(max(fraction, 0), 1)
            guard let along = stopAlong, along.indices.contains(from), along.indices.contains(to),
                  along[to] > along[from] else { return nil }
            return along[from] + (along[to] - along[from]) * f
        }

        /// The point `fraction` of the way from one stop to the next, along the road where it can.
        func point(between from: Int, and to: Int, fraction: Double) -> (coordinate: Coordinate, heading: Double?) {
            let f = min(max(fraction, 0), 1)
            if let distance = distanceAlong(between: from, and: to, fraction: f) {
                return Geometry.point(at: distance, on: path)
            }
            let (a, b) = (stops[from].coordinate, stops[to].coordinate)
            let c = Coordinate(latitude: a.latitude + (b.latitude - a.latitude) * f, longitude: a.longitude + (b.longitude - a.longitude) * f)
            return (c, Geometry.bearing(from: a, to: b))
        }

        /// The stretch of road leading into `stopIndex` (up to `stopsBack` stops behind it),
        /// so approaching buses visibly travel along their street corridor even over a journey.
        func approachPath(to stopIndex: Int, stopsBack: Int = 8) -> [Coordinate] {
            guard stops.indices.contains(stopIndex), stopIndex > 0 else { return [] }
            let startStop = max(0, stopIndex - stopsBack)
            if let along = stopAlong, along.indices.contains(startStop), along.indices.contains(stopIndex),
               along[stopIndex] > along[startStop] {
                return Geometry.slice(path, from: along[startStop], to: along[stopIndex])
            }
            return Array(stops[startStop...stopIndex].map(\.coordinate))
        }

        /// The stretch of road from your boarding stop (`stopIndex`) to your alighting stop
        /// (`endIndex`), used for boarding/alighting detection when riding an alternative bus whose
        /// streets differ from the primary leg's geometry.
        func legPath(from stopIndex: Int, to endIndex: Int?) -> [Coordinate] {
            guard stops.indices.contains(stopIndex) else { return [] }
            let last = min(stops.count - 1, endIndex ?? (stops.count - 1))
            guard last > stopIndex else { return [] }
            if let along = stopAlong, along.indices.contains(stopIndex), along.indices.contains(last),
               along[last] > along[stopIndex] {
                return Geometry.slice(path, from: along[stopIndex], to: along[last])
            }
            return Array(stops[stopIndex...last].map(\.coordinate))
        }
    }

    /// One prediction: this bus at this stop at this time.
    struct Prediction: Hashable, Sendable {
        var vehicleID: String
        var stopID: String
        var direction: String
        var destination: String
        var expected: Date
        /// TfL's lowercase line id when carried by the response (used for multi-line vehicle feeds).
        var lineID: String = ""
    }

    /// A bus on the map.
    struct Bus: Identifiable, Hashable, Sendable {
        /// Its registration, which is all TfL calls it.
        var id: String
        var coordinate: Coordinate
        /// Degrees from north, the way it's going.
        var heading: Double?
        var destination: String
        /// The stop it's due at next, by index into the route's stops.
        var nextStop: Int
        /// When it's due at each stop ahead, by stop id.
        var due: [String: Date]
        /// Not started yet: at the first stop, or laying over there.
        var waiting = false
        /// Metres along `route.path`, when snapped to the road, for smooth forward gliding.
        var alongPath: Double? = nil
        /// TfL's lowercase line id ("380") and display name ("380") when tracked across multiple lines.
        var lineID: String = ""
        var lineName: String = ""
    }

    /// The lines TfL runs as buses: the name as people say it, in TfL's form ("N25" is "n25").
    static func lineID(_ line: String?) -> String? {
        guard let line else { return nil }
        let id = Journey.normalise(line)
        return id.isEmpty || id.count > 5 ? nil : id
    }

    static func routeRequest(_ lineID: String, direction: String, appKey: String?) -> URLRequest {
        request("Line/\(lineID)/Route/Sequence/\(direction)", appKey: appKey)
    }

    static func arrivalsRequest(_ lineID: String, appKey: String?) -> URLRequest {
        arrivalsRequest(lineIDs: [lineID], appKey: appKey)
    }

    /// Single batched TfL Countdown arrivals request for one or more bus lines (`Line/244,380/Arrivals`),
    /// keeping multi-bus live tracking inside the same 1-request-per-30-s budget as single-line tracking.
    static func arrivalsRequest(lineIDs: [String], appKey: String?) -> URLRequest {
        var seen = Set<String>()
        let unique = lineIDs.compactMap { raw -> String? in
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            return id
        }
        let joined = unique.isEmpty ? "" : unique.joined(separator: ",")
        return request("Line/\(joined)/Arrivals", appKey: appKey)
    }

    private static func request(_ path: String, appKey: String?) -> URLRequest {
        var components = URLComponents(string: "https://api.tfl.gov.uk/\(path)")!
        if let appKey, !appKey.isEmpty { components.queryItems = [URLQueryItem(name: "app_key", value: appKey)] }
        return URLRequest(url: components.url!)
    }

    // MARK: Parsing

    /// Every way the route runs in one direction (most have one; some have short workings).
    static func parseRoutes(_ data: Data) throws -> [Route] {
        let response = try HTTP.decode(RouteDTO.self, from: data)
        let lines: [[Coordinate]] = response.lineStrings.compactMap { string in
            guard let json = string.data(using: .utf8),
                  let nested = try? JSONDecoder().decode([[[Double]]].self, from: json) else { return nil }
            let points = nested.flatMap { $0 }.compactMap { $0.count >= 2 ? Coordinate(latitude: $0[1], longitude: $0[0]) : nil }
            return points.count > 1 ? points : nil
        }
        return response.stopPointSequences.compactMap { sequence in
            let stops = sequence.stopPoint.compactMap { stop -> Route.Stop? in
                guard let lat = stop.lat, let lon = stop.lon else { return nil }
                // Bus stop names are already as the flag says ("Stratford City Bus Station").
                return Route.Stop(id: stop.id, name: stop.name.trimmingCharacters(in: .whitespaces),
                                  letter: stop.stopLetter.flatMap { $0.isEmpty || $0.hasPrefix("->") ? nil : $0 },
                                  coordinate: Coordinate(latitude: lat, longitude: lon))
            }
            guard stops.count > 1 else { return nil }
            // The drawn line these stops sit on best.
            let fitted = lines.map { line in (line, Geometry.snap(stops.map(\.coordinate), to: line)) }
                .min { $0.1.error < $1.1.error }
            let along = fitted.flatMap { $0.1.error < 40 ? $0.1.along : nil }
            return Route(lineID: response.lineId, direction: sequence.direction ?? response.direction ?? "",
                         stops: stops, path: fitted?.0 ?? stops.map(\.coordinate), stopAlong: along)
        }
    }

    static func parseArrivals(_ data: Data) throws -> [Prediction] {
        try HTTP.decode([ArrivalDTO].self, from: data).compactMap { a in
            guard let vehicle = a.vehicleId, !vehicle.isEmpty, let stop = a.naptanId,
                  let expected = Time.iso(a.expectedArrival) else { return nil }
            return Prediction(vehicleID: vehicle, stopID: stop, direction: a.direction ?? "",
                              destination: (a.destinationName ?? "").trimmingCharacters(in: .whitespaces),
                              expected: expected, lineID: lineID(a.lineId) ?? "")
        }
    }

    // MARK: Where they are

    /// Every bus on this route at `now`, placed between the stop it last passed and
    /// the one it's due at next. One still to start sits at the first stop, `waiting`.
    /// - Parameter observedAt: When these predictions were fetched; prevents buses crawling in
    ///   traffic on a fresh poll from freezing at `fraction == 0`.
    static func buses(on route: Route, from predictions: [Prediction], at now: Date, observedAt: Date? = nil) -> [Bus] {
        let index = Dictionary(route.stops.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let routeLineID = lineID(route.lineID) ?? route.lineID.lowercased()
        let byVehicle = Dictionary(grouping: predictions.filter {
            $0.direction == route.direction
                && ($0.lineID.isEmpty || $0.lineID == routeLineID)
                && index[$0.stopID] != nil
        }, by: \.vehicleID)
        return byVehicle.compactMap { vehicle, predictions -> Bus? in
            // In stop order; a bus's predictions only ever run forwards along the route.
            let calls = predictions.map { (stop: index[$0.stopID]!, at: $0.expected) }.sorted { $0.stop < $1.stop }
            guard let nextCall = calls.firstIndex(where: { $0.at > now }) else { return nil }
            let next = calls[nextCall]
            let fraction: Double
            let from: Int
            if nextCall > 0, calls[nextCall - 1].stop < next.stop {
                // It's passed a stop we had a time for: between the two times.
                let last = calls[nextCall - 1]
                from = last.stop
                let span = next.at.timeIntervalSince(last.at)
                fraction = span > 0 ? now.timeIntervalSince(last.at) / span : 1
            } else {
                guard next.stop > 0 else {
                    var waiting = bus(vehicle, at: route.stops[0].coordinate, heading: nil, next: 0,
                                      alongPath: route.stopAlong?.first, calls: calls, route: route, predictions: predictions)
                    waiting.waiting = true
                    return waiting
                }
                from = next.stop - 1
                // As long as the next stretch takes, scaled by road length when snapped.
                let following = calls.dropFirst(nextCall + 1).first
                let rawHop = following.map { $0.at.timeIntervalSince(next.at) / Double(max(1, $0.stop - next.stop)) } ?? 75
                let hop: Double
                if let following, let along = route.stopAlong,
                   along.indices.contains(from), along.indices.contains(next.stop), along.indices.contains(following.stop) {
                    let prevLen = along[next.stop] - along[from]
                    let nextPerStop = (along[following.stop] - along[next.stop]) / Double(max(1, following.stop - next.stop))
                    if prevLen > 20, nextPerStop > 20 {
                        let ratio = min(max(prevLen / nextPerStop, 0.5), 2.5)
                        hop = rawHop * ratio
                    } else {
                        hop = rawHop
                    }
                } else {
                    hop = rawHop
                }
                let span = min(max(hop, 30), 240)
                let remaining = next.at.timeIntervalSince(now)
                // TfL often omits the terminus stop 0 and emits stop 1 with 5–15 min to go while
                // the bus is still laying over at stop 0: treat it as waiting rather than piling up.
                if next.stop == 1, remaining > max(span * 2.0, 240) {
                    var waiting = bus(vehicle, at: route.stops[0].coordinate, heading: nil, next: 1,
                                      alongPath: route.stopAlong?.first, calls: calls, route: route, predictions: predictions)
                    waiting.waiting = true
                    return waiting
                }
                // On a fresh poll where a bus is crawling in slow traffic (remaining > span),
                // anchor the segment duration to the observed snapshot rather than freezing at 0.
                let effectiveSpan: Double
                if let observedAt {
                    let observedRemaining = next.at.timeIntervalSince(observedAt)
                    effectiveSpan = observedRemaining > span ? min(observedRemaining + 15, 360) : span
                } else {
                    effectiveSpan = span
                }
                fraction = 1 - min(1, remaining / effectiveSpan)
            }
            let point = route.point(between: from, and: next.stop, fraction: fraction)
            let along = route.distanceAlong(between: from, and: next.stop, fraction: fraction)
            return bus(vehicle, at: point.coordinate, heading: point.heading, next: next.stop,
                       alongPath: along, calls: calls, route: route, predictions: predictions)
        }
        .sorted { $0.nextStop > $1.nextStop }
    }

    private static func bus(_ vehicle: String, at coordinate: Coordinate, heading: Double?, next: Int,
                            alongPath: Double?, calls: [(stop: Int, at: Date)], route: Route, predictions: [Prediction]) -> Bus {
        let id = lineID(route.lineID) ?? route.lineID.lowercased()
        return Bus(id: vehicle, coordinate: coordinate, heading: heading, destination: predictions.first?.destination ?? "",
                   nextStop: next, due: Dictionary(calls.filter { $0.stop >= next }.map { (route.stops[$0.stop].id, $0.at) },
                                                   uniquingKeysWith: { a, _ in a }),
                   alongPath: alongPath, lineID: id, lineName: id.uppercased())
    }

    // MARK: DTOs

    private struct RouteDTO: Decodable {
        var lineId: String
        var direction: String?
        var lineStrings: [String]
        var stopPointSequences: [Sequence]

        struct Sequence: Decodable {
            var direction: String?
            var stopPoint: [StopDTO]
        }
        struct StopDTO: Decodable {
            var id: String
            var name: String
            var stopLetter: String?
            var lat: Double?
            var lon: Double?
        }
    }

    private struct ArrivalDTO: Decodable {
        var vehicleId: String?
        var naptanId: String?
        var lineId: String?
        var direction: String?
        var destinationName: String?
        var expectedArrival: String?
    }
}

/// Smooths each bus's distance along its road polyline across sub-second animation ticks and
/// 30-second TfL refreshes: prevents backward snaps when Countdown adds delay at a red light,
/// and glides forward smoothly instead of teleporting when a bus catches up.
struct BusMotionTracker: Sendable {
    private struct Tracked: Sendable {
        var routeKey: String
        var distanceAlong: Double
        var updatedAt: Date
    }

    private var tracked: [String: Tracked] = [:]

    mutating func reset() {
        tracked.removeAll()
    }

    mutating func prune(keeping ids: Set<String>) {
        tracked = tracked.filter { ids.contains($0.key) }
    }

    mutating func smooth(_ bus: TfLBuses.Bus, on route: TfLBuses.Route, routeKey: String, at now: Date) -> TfLBuses.Bus {
        guard !bus.waiting, let target = bus.alongPath else {
            if let along = bus.alongPath {
                tracked[bus.id] = Tracked(routeKey: routeKey, distanceAlong: along, updatedAt: now)
            }
            return bus
        }
        guard let previous = tracked[bus.id], previous.routeKey == routeKey else {
            tracked[bus.id] = Tracked(routeKey: routeKey, distanceAlong: target, updatedAt: now)
            return bus
        }

        let dt = max(0, min(now.timeIntervalSince(previous.updatedAt), 5.0))
        let delta = target - previous.distanceAlong
        let rendered: Double
        if abs(delta) > 800 {
            // Bus reset to a new trip or loop: jump straight to the new position.
            rendered = target
        } else if delta < 0 {
            // Small ETA slip (traffic / red light): hold position cleanly instead of snapping backwards.
            rendered = delta > -300 ? previous.distanceAlong : target
        } else if dt <= 0 {
            rendered = previous.distanceAlong
        } else {
            // Normal road speed (up to 25 m/s) tracks 1:1; larger catch-up glides in ~1.8 s.
            let maxStep = max(25.0 * dt, delta * min(1.0, dt / 1.8))
            rendered = previous.distanceAlong + min(delta, maxStep)
        }

        tracked[bus.id] = Tracked(routeKey: routeKey, distanceAlong: rendered, updatedAt: now)
        let point = Geometry.point(at: rendered, on: route.path)
        var moved = bus
        moved.coordinate = point.coordinate
        moved.heading = point.heading
        moved.alongPath = rendered
        return moved
    }
}

/// Points and distances along a drawn line, in metres. Flat-earth maths, fine across a city.
enum Geometry {
    /// Each point's distance along `path`, taken in order so a route that comes back
    /// the same way doesn't put a later stop on the earlier pass; and how far off the
    /// worst one sits.
    static func snap(_ points: [Coordinate], to path: [Coordinate]) -> (along: [Double], error: Double) {
        guard path.count > 1, let origin = path.first else { return ([], .infinity) }
        let xy = path.map { metres($0, origin: origin) }
        var cumulative = [0.0]
        for i in 1..<xy.count { cumulative.append(cumulative[i - 1] + hypot(xy[i].x - xy[i - 1].x, xy[i].y - xy[i - 1].y)) }
        var along: [Double] = []
        var worst = 0.0
        var segment = 1
        for point in points {
            let p = metres(point, origin: origin)
            var best = (distance: Double.infinity, along: 0.0, segment: segment)
            // Look ahead from the last stop, a stretch at a time, rather than the whole route.
            for i in segment..<xy.count {
                let (a, b) = (xy[i - 1], xy[i])
                let (dx, dy) = (b.x - a.x, b.y - a.y)
                let length2 = dx * dx + dy * dy
                let t = length2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length2)) : 0
                let distance = hypot(a.x + t * dx - p.x, a.y + t * dy - p.y)
                if distance < best.distance - 0.5 { best = (distance, cumulative[i - 1] + t * length2.squareRoot(), i) }
                // Well past the stop and moving away: stop looking.
                if best.distance < 30, cumulative[i - 1] - best.along > 1500 { break }
            }
            along.append(best.along)
            worst = max(worst, best.distance)
            segment = best.segment
        }
        return (along, worst)
    }

    /// The point `distance` metres along `path`, and which way the path runs there.
    static func point(at distance: Double, on path: [Coordinate]) -> (coordinate: Coordinate, heading: Double?) {
        guard let origin = path.first else { return (Coordinate(latitude: 0, longitude: 0), nil) }
        var previous = origin
        var travelled = 0.0
        for next in path.dropFirst() {
            // Measured as `snap` measures, so distances from it land in the same place.
            let (a, b) = (metres(previous, origin: origin), metres(next, origin: origin))
            let length = hypot(b.x - a.x, b.y - a.y)
            if travelled + length >= distance, length > 0 {
                let f = (distance - travelled) / length
                return (Coordinate(latitude: previous.latitude + (next.latitude - previous.latitude) * f,
                                   longitude: previous.longitude + (next.longitude - previous.longitude) * f),
                        bearing(from: previous, to: next))
            }
            travelled += length
            previous = next
        }
        let last = path.suffix(2)
        return (previous, last.count == 2 ? bearing(from: last.first!, to: last.last!) : nil)
    }

    /// The sub-polyline of `path` between `start` and `end` metres along it.
    static func slice(_ path: [Coordinate], from start: Double, to end: Double) -> [Coordinate] {
        guard path.count > 1, end > start, let origin = path.first else { return [] }
        let startPoint = point(at: start, on: path).coordinate
        let endPoint = point(at: end, on: path).coordinate
        var result: [Coordinate] = [startPoint]
        var previous = origin
        var travelled = 0.0
        for next in path.dropFirst() {
            let (a, b) = (metres(previous, origin: origin), metres(next, origin: origin))
            travelled += hypot(b.x - a.x, b.y - a.y)
            if travelled > start, travelled < end {
                result.append(next)
            }
            previous = next
        }
        result.append(endPoint)
        return result
    }

    /// Degrees from north.
    static func bearing(from a: Coordinate, to b: Coordinate) -> Double {
        let p = metres(b, origin: a)
        let degrees = atan2(p.x, p.y) * 180 / .pi
        return degrees < 0 ? degrees + 360 : degrees
    }

    private static func metres(_ c: Coordinate, origin: Coordinate) -> (x: Double, y: Double) {
        let k = cos(origin.latitude * .pi / 180)
        return ((c.longitude - origin.longitude) * 111_320 * k, (c.latitude - origin.latitude) * 110_540)
    }
}
