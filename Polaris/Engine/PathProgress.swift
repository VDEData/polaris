import Foundation

/// Where someone is along a path: how far they've come, how far is left, and
/// how far they've strayed from it. Flat-earth maths, fine over a walk.
struct PathProgress: Equatable, Sendable {
    var distanceFromPath: Double
    var distanceAlong: Double
    var remaining: Double

    static func locate(_ point: Coordinate, on path: [Coordinate]) -> PathProgress? {
        guard let first = path.first else { return nil }
        guard path.count > 1 else {
            let d = point.distance(to: first)
            return PathProgress(distanceFromPath: d, distanceAlong: 0, remaining: 0)
        }
        let project = Projection(origin: point)
        let xy = path.map(project.metres)
        var best = (distance: Double.infinity, along: 0.0)
        var travelled = 0.0
        for i in 1..<xy.count {
            let (a, b) = (xy[i - 1], xy[i])
            let (dx, dy) = (b.x - a.x, b.y - a.y)
            let length = (dx * dx + dy * dy).squareRoot()
            // The point itself sits at the origin.
            let t = length > 0 ? max(0, min(1, -(a.x * dx + a.y * dy) / (length * length))) : 0
            let (px, py) = (a.x + t * dx, a.y + t * dy)
            let distance = (px * px + py * py).squareRoot()
            if distance < best.distance { best = (distance, travelled + t * length) }
            travelled += length
        }
        return PathProgress(distanceFromPath: best.distance, distanceAlong: best.along, remaining: max(0, travelled - best.along))
    }

    /// The point `metres` along a path, clamped to its ends.
    static func point(along metres: Double, on path: [Coordinate]) -> Coordinate? {
        guard let first = path.first else { return nil }
        var left = max(0, metres)
        for (a, b) in zip(path, path.dropFirst()) {
            let piece = length(of: [a, b])
            if piece > 0, left <= piece {
                let t = left / piece
                return Coordinate(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                  longitude: a.longitude + (b.longitude - a.longitude) * t)
            }
            left -= piece
        }
        return path.last ?? first
    }

    /// The part of a path before the point `metres` along it, and that point.
    static func path(_ path: [Coordinate], upTo metres: Double) -> [Coordinate] {
        var cut: [Coordinate] = [], travelled = 0.0
        for (index, point) in path.enumerated() {
            if index > 0 { travelled += length(of: [path[index - 1], point]) }
            guard travelled < metres else { break }
            cut.append(point)
        }
        return cut + [point(along: metres, on: path)].compactMap { $0 }
    }

    static func length(of path: [Coordinate]) -> Double {
        guard let first = path.first else { return 0 }
        let project = Projection(origin: first)
        return zip(path, path.dropFirst()).reduce(0) { total, pair in
            let (a, b) = (project.metres(pair.0), project.metres(pair.1))
            return total + ((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y)).squareRoot()
        }
    }

    /// Forward bearing in degrees `[0, 360)` of `path` at `metres` along it.
    static func bearing(along metres: Double, on path: [Coordinate]) -> Double? {
        guard path.count > 1, let first = path.first else { return nil }
        let project = Projection(origin: first)
        let target = max(0, metres)
        var travelled = 0.0
        var lastBearing: Double?
        for (aCoord, bCoord) in zip(path, path.dropFirst()) {
            let (a, b) = (project.metres(aCoord), project.metres(bCoord))
            let (dx, dy) = (b.x - a.x, b.y - a.y)
            let piece = (dx * dx + dy * dy).squareRoot()
            guard piece > 0.5 else { continue }
            let deg = atan2(dx, dy) * 180 / .pi
            let bearing = deg < 0 ? deg + 360 : deg
            lastBearing = bearing
            if travelled + piece >= target { return bearing }
            travelled += piece
        }
        return lastBearing
    }

    /// Smallest angular difference between two headings in degrees `[0, 180]`.
    static func angleDifference(_ a: Double, _ b: Double) -> Double {
        let diff = abs(a - b).truncatingRemainder(dividingBy: 360)
        return diff > 180 ? 360 - diff : diff
    }

    /// Equirectangular metres around an origin.
    private struct Projection {
        var origin: Coordinate

        func metres(_ c: Coordinate) -> (x: Double, y: Double) {
            let k = cos(origin.latitude * .pi / 180)
            return ((c.longitude - origin.longitude) * 111_320 * k, (c.latitude - origin.latitude) * 110_540)
        }
    }
}

/// A walking route with turn-by-turn steps (from MapKit, or a source's bare path).
struct WalkRoute: Hashable, Sendable {
    struct Step: Hashable, Sendable {
        /// "Turn right onto Pentonville Road". Describes the turn at the step's start.
        var instruction: String
        var distance: Double
    }

    var path: [Coordinate]
    var steps: [Step]
    var distance: Double
    var expectedTime: TimeInterval

    /// What to do next from a point along the route, and how far ahead it is.
    func guidance(at along: Double) -> (instruction: String?, distance: Double) {
        let total = steps.reduce(0) { $0 + $1.distance }
        guard total > 0, !steps.isEmpty else { return (nil, max(0, distance - along)) }
        // Step lengths from MapKit don't quite sum to the drawn path.
        let scale = distance / total
        var end = 0.0
        for (index, step) in steps.enumerated() {
            end += step.distance * scale
            if along < end - 5 {
                let next = steps.dropFirst(index + 1).first { !$0.instruction.isEmpty }
                return (next?.instruction, max(0, end - along))
            }
        }
        return (nil, max(0, distance - along))
    }
}

/// How a walk lines up with the vehicle at the end of it.
struct Connection: Equatable, Sendable {
    enum Verdict: Equatable, Sendable { case comfortable, tight, missing }

    /// When you'd be on the platform (or at the stop).
    var ready: Date
    /// How long before it leaves; negative if you'd miss it.
    var spare: TimeInterval

    var verdict: Verdict {
        if spare >= 120 { .comfortable } else if spare >= 0 { .tight } else { .missing }
    }

    /// Ordinary walking pace; a measured one replaces it while moving.
    static let walkingSpeed = 1.35

    /// Time from the station door to the platform, which walking routes stop short of.
    static func platformTime(_ mode: LegMode) -> TimeInterval {
        switch mode {
        case .bus, .coach, .tram: 30
        case .tube, .elizabeth, .dlr, .overground, .rail: 90
        default: 60
        }
    }

    /// A measured speed as a pace on foot, no slower than a stroll: a run counts as no more than most can keep up. Nil where
    /// you're standing, or going faster than anybody runs for a bus.
    static func pace(_ speed: Double?) -> Double? { speed.flatMap { $0 > 0.6 && $0 <= 5 ? min(max($0, 0.8), 3) : nil } }

    static func make(remaining: Double, speed: Double?, now: Date, departure: Date, mode: LegMode) -> Connection {
        let pace = speed.map { min(max($0, 0.8), 3) } ?? walkingSpeed
        let ready = now.addingTimeInterval(remaining / pace + platformTime(mode))
        return Connection(ready: ready, spare: departure.timeIntervalSince(ready))
    }
}

/// Which leg of a journey you're on, worked out from the clock and where you are.
enum TripProgress {
    /// Within this of a final walk's end, you've arrived.
    static let arrivedDistance: Double = 40

    /// Walk completion radius: larger stations have concourse pins well away from entrances and
    /// escalators where GPS drops out, whereas bus stops sit at the pavement. Clamped to a fraction
    /// of the walk's own length so short in-station transfers (e.g. 44 m between Tube platforms)
    /// are never skipped the moment you alight from the incoming train. Never under 20 m to a stop
    /// on a street, though: a good fix is that far out, and a few steps must be able to end.
    static func walkArrivedDistance(for leg: Leg, to nextMode: LegMode?) -> Double {
        let base: Double = switch nextMode {
        case nil: arrivedDistance
        case .bus, .coach, .tram: 55
        case .tube, .rail, .overground, .elizabeth, .dlr: 75
        default: 45
        }
        guard nextMode != nil, let start = leg.start, let end = leg.end else { return base }
        let span = start.distance(to: end)
        guard span > 1 else { return base }
        let least: Double = switch nextMode {
        case .bus, .coach, .tram: 20
        default: 0
        }
        return min(base, max(span * 0.35, least))
    }

    /// Where to start when a trip begins: the first leg not yet over.
    static func initialLeg(_ journey: Journey, now: Date) -> Int {
        journey.legs.firstIndex { $0.arrival > now } ?? max(0, journey.legs.count - 1)
    }

    /// Within this of where a ride gets off, you're there, whatever the clock says.
    static let alightedDistance: Double = 60

    /// As `alightedDistance`, for the ride's kind: a bus stop is a pole, a station is a building,
    /// and the stop's coordinate can sit a hundred metres from the platform you're on.
    static func alightedDistance(for mode: LegMode) -> Double {
        switch mode {
        case .bus, .coach, .tram: alightedDistance
        default: 150
        }
    }

    /// How close to a ride's boarding stop counts as "still at the start": tighter for buses (so a
    /// bus stopped at lights 100 m past the stop isn't treated as still waiting there) and clamped
    /// on very short rides so the origin guard never swallows the destination.
    static func atStartDistance(for leg: Leg) -> Double {
        let base: Double = switch leg.mode {
        case .bus, .coach, .tram: 65
        default: 150
        }
        if let start = leg.start, let end = leg.end {
            let span = start.distance(to: end)
            if span > 10 { return min(base, span * 0.45) }
        }
        return base
    }

    /// Within this of a ride's drawn path you may still be on it: roads are drawn close, rails less so.
    static func corridor(for mode: LegMode) -> Double {
        [.bus, .coach, .tram].contains(mode) ? 140 : 220
    }

    /// Speed (m/s) above which a vehicle near its alighting stop is still cruising rather than
    /// letting passengers off.
    static func cruisingSpeed(for mode: LegMode) -> Double {
        switch mode {
        case .bus, .coach, .tram: 5.0
        default: 8.0
        }
    }

    /// Moves on past legs that are done. A walk is done when you reach its end; a
    /// ride when you're at its stop off (and not cruising past at speed), or, once you're on it
    /// with no fresh GPS fix (underground), when it's due in. Fresh GPS showing you still mid-ride
    /// far from your stop overrides the timetable so a delayed bus or surface train never kicks
    /// you off mid-journey. A ride you haven't got on (`boarded` false: no tap, not seen riding)
    /// never ends by the clock.
    static func advance(_ journey: Journey, from start: Int, now: Date, location: Coordinate?, rideArrival: Date? = nil,
                        arrivals: [Date]? = nil, boarded: Bool = true, speed: Double? = nil, accuracy: Double? = nil) -> Int {
        var index = start
        while index < journey.legs.count - 1 {
            let due = (index == start ? rideArrival : nil) ?? arrivals?[safe: index]
            let nextMode = journey.legs[safe: index + 1]?.mode
            guard finished(journey.legs[index], now: now, location: location, due: due, boarded: index == start && boarded,
                           nextMode: nextMode, speed: speed, accuracy: accuracy, isAfterRide: index > 0) else { break }
            index += 1
        }
        return index
    }

    /// Whether this leg is over: a walk at its end, a ride at its stop off (when not cruising past
    /// at speed), or a ride you're on when it's due in — unless fresh, accurate GPS proves you're
    /// still aboard along the route or moving at vehicle speed. Coarse fixes (> 65 m, e.g. station
    /// Wi-Fi) never block clock completion, and an accurate walking fix away from the route or near
    /// a large station finishes after a short grace period. A walk of nothing is over once you're
    /// anywhere about its stop, or off the ride before it with no fix to say otherwise.
    static func finished(_ leg: Leg, now: Date, location: Coordinate?, due: Date? = nil, boarded: Bool,
                         nextMode: LegMode? = nil, speed: Double? = nil, accuracy: Double? = nil, isAfterRide: Bool = false) -> Bool {
        let usable = accuracy.map { $0 <= 65 } ?? true
        if leg.mode.isTransit {
            let atStart = location.flatMap { here in leg.start.map { here.distance(to: $0) < atStartDistance(for: leg) } } ?? false
            if usable, !atStart, let location, let end = leg.end,
               location.distance(to: end) < alightedDistance(for: leg.mode) {
                if let speed, speed > cruisingSpeed(for: leg.mode) { return false }
                return true
            }
            let deadline = due ?? leg.arrival
            if usable, let location {
                // Accurate GPS shows you're still moving at vehicle speed or clearly mid-route
                // short of your alighting stop: do not kick you off by timetable clock.
                if let speed, speed >= 3.5 { return false }
                let shortMargin = max(200.0, alightedDistance(for: leg.mode))
                if leg.path.count > 1, let progress = PathProgress.locate(location, on: leg.path) {
                    if progress.distanceFromPath <= corridor(for: leg.mode) && progress.remaining > shortMargin {
                        return false
                    }
                } else if let end = leg.end, location.distance(to: end) > shortMargin {
                    return false
                }
                // Accurate fix near a big station or already walked off the route (e.g. 220 m out
                // of King's Cross exit at 1 m/s): allow clock completion after a 2-minute grace.
                return boarded && now >= deadline.addingTimeInterval(120)
            }
            // No fix (underground) or coarse fix (> 65 m, station Wi-Fi): let the clock finish it.
            return boarded && now >= deadline.addingTimeInterval(-30)
        }
        let isNothing = nextMode != nil && leg.isNoWalk
        guard usable, let location, let end = leg.end else { return isNothing && isAfterRide }
        let reach = if isNothing, let nextMode { alightedDistance(for: nextMode) } else { walkArrivedDistance(for: leg, to: nextMode) }
        return location.distance(to: end) < reach
    }

    /// Still at the stop after the ride should have left (`departure`, where it's
    /// known live): you missed it. Uses mode-aware stop radius and ignores moving riders.
    static func missed(_ leg: Leg, now: Date, location: Coordinate?, departure: Date? = nil, speed: Double? = nil) -> Bool {
        guard leg.mode.isTransit, now > (departure ?? leg.departure).addingTimeInterval(60),
              let location, let start = leg.start else { return false }
        if let speed, speed >= 3.0 { return false }
        return location.distance(to: start) < atStartDistance(for: leg)
    }
}

/// Notices you're already on a ride — an earlier bus/train, a bus crawling in London traffic, or
/// Go started once aboard — while rejecting pedestrians walking parallel, GPS drift, and opposite
/// direction movement. Underground there's no fix, so the buttons take over.
struct BoardingDetector {
    private struct Sample {
        var at: Date
        var leg: Int
        var pathKey: String
        var along: Double
        var speed: Double?
    }

    private var samples: [Sample] = []
    private var lastFixAt: Date?

    /// Mode-aware corridor width: buses hug streets (65 m for urban canyons); rail polylines from
    /// planners can cut chords across curves (140 m).
    static func onLineDistance(for mode: LegMode) -> Double {
        switch mode {
        case .bus, .coach, .tram: 65
        case .tube, .rail, .overground, .elizabeth, .dlr: 140
        default: 80
        }
    }

    static func pastStart(for mode: LegMode, pathLength: Double) -> Double {
        let base: Double = switch mode {
        case .bus, .coach, .tram: 60
        default: 100
        }
        return pathLength > 0 ? max(40, min(base, pathLength * 0.3)) : base
    }

    static func maxAccuracy(for mode: LegMode) -> Double {
        switch mode {
        case .bus, .coach, .tram: 55
        default: 75
        }
    }

    /// Legacy constants retained for reference and tests.
    static let onLineDistance: Double = 65
    static let pastStart: Double = 100
    /// Average speed along the line that walking (or running for it) doesn't reach.
    static let ridingSpeed: Double = 3.5
    static let minimumProgress: Double = 50
    /// Sustained slow-bus traffic speed (above brisk 1.6 m/s walking).
    static let slowBusSpeed: Double = 2.2
    static let slowBusProgress: Double = 200
    /// Corroborated by a live TfL bus that just left your stop and tracks alongside you.
    static let corroboratedBusSpeed: Double = 1.75
    static let corroboratedBusProgress: Double = 85

    /// Convenience wrapper for tests that pass bare coordinates.
    mutating func ride(_ journey: Journey, from first: Int, location: Coordinate?, now: Date) -> Int? {
        ride(journey, from: first, through: nil, coordinate: location, at: now, speed: nil, course: nil,
             accuracy: nil, corroboratedLeg: nil)
    }

    /// The ride you're on, among transit legs in `first...(through ?? last)`, once you've shown it.
    /// Deduplicates repeated reads of the same sensor timestamp (`at`) so stale fixes never distort speed.
    /// For multi-bus legs, `alternatePaths` supplies the stop-to-stop TfL road paths of acceptable
    /// alternative lines so catching a bus that uses a different street still auto-boards cleanly.
    /// `boardingAt` is the stop you're taking a ride from, where that isn't its own: along its road as
    /// far as there you may only be running for it.
    mutating func ride(_ journey: Journey, from first: Int, through lastIndex: Int? = nil,
                       coordinate: Coordinate?, at fixAt: Date, speed: Double?, course: Double?,
                       accuracy: Double?, corroboratedLeg: Int? = nil,
                       alternatePaths: [Int: [(id: String, path: [Coordinate])]] = [:],
                       boardingAt: (ride: Int, stop: Coordinate)? = nil) -> Int? {
        samples.removeAll { fixAt.timeIntervalSince($0.at) > 120 }
        guard let coordinate, first < journey.legs.count else { return nil }
        if let lastFixAt, fixAt <= lastFixAt { return nil }
        lastFixAt = fixAt

        let upper = min(lastIndex ?? (journey.legs.count - 1), journey.legs.count - 1)
        guard first <= upper else { return nil }

        for index in first...upper {
            let leg = journey.legs[index]
            guard leg.mode.isTransit else { continue }
            if let accuracy, accuracy > Self.maxAccuracy(for: leg.mode) { continue }

            var candidates: [(id: String, path: [Coordinate])] = []
            if leg.path.count > 1 { candidates.append(("primary", leg.path)) }
            if let extras = alternatePaths[index] {
                candidates.append(contentsOf: extras.filter { $0.path.count > 1 })
            }
            guard !candidates.isEmpty else { continue }

            let maxDist = Self.onLineDistance(for: leg.mode)
            let matched: (id: String, path: [Coordinate], progress: PathProgress)? = candidates.compactMap { item in
                let pathLength = PathProgress.length(of: item.path)
                var minStart = Self.pastStart(for: leg.mode, pathLength: pathLength)
                if let boardingAt, boardingAt.ride == index, let stop = PathProgress.locate(boardingAt.stop, on: item.path), stop.distanceFromPath <= maxDist {
                    minStart += min(stop.distanceAlong, pathLength / 2)
                }
                guard let progress = PathProgress.locate(coordinate, on: item.path),
                      progress.distanceFromPath <= maxDist,
                      progress.distanceAlong >= minStart, progress.remaining > 30 else { return nil }
                return (item.id, item.path, progress)
            }.min { $0.progress.distanceFromPath < $1.progress.distanceFromPath }
            guard let matched else { continue }
            let progress = matched.progress

            // If we have a reliable moving course, reject movement opposite to the route's direction.
            if let course, course >= 0, (speed ?? 0) >= 1.5,
               let pathBearing = PathProgress.bearing(along: progress.distanceAlong, on: matched.path),
               PathProgress.angleDifference(course, pathBearing) > 85 {
                continue
            }

            let prior = samples.filter { $0.leg == index && $0.pathKey == matched.id }
            defer { samples.append(Sample(at: fixAt, leg: index, pathKey: matched.id, along: progress.distanceAlong, speed: speed)) }

            // 1. Fast vehicle movement (any mode).
            let speedAllowsFast = speed.map { $0 >= 2.2 } ?? true
            if speedAllowsFast, prior.contains(where: { sample in
                let seconds = fixAt.timeIntervalSince(sample.at)
                let gained = progress.distanceAlong - sample.along
                return seconds >= 6 && gained >= Self.minimumProgress && gained / seconds >= Self.ridingSpeed
            }) {
                return index
            }

            // 2. Slow-traffic London bus / tram boarding.
            if [.bus, .coach, .tram].contains(leg.mode) {
                // 2a. Corroborated by a live TfL bus moving past your stop alongside you.
                if corroboratedLeg == index, prior.count >= 2, progress.distanceAlong >= 90,
                   prior.contains(where: { sample in
                       let seconds = fixAt.timeIntervalSince(sample.at)
                       let gained = progress.distanceAlong - sample.along
                       return seconds >= 12 && gained >= Self.corroboratedBusProgress
                           && gained / seconds >= Self.corroboratedBusSpeed
                   }) {
                    return index
                }
                // 2b. Sustained forward bus crawl in heavy traffic (well above 1.6 m/s brisk walk).
                if prior.count >= 3, progress.distanceAlong >= 240,
                   prior.contains(where: { sample in
                       let seconds = fixAt.timeIntervalSince(sample.at)
                       let gained = progress.distanceAlong - sample.along
                       return seconds >= 25 && gained >= Self.slowBusProgress
                           && gained / seconds >= Self.slowBusSpeed
                   }) {
                    return index
                }
            }
        }
        return nil
    }

    mutating func reset() {
        samples.removeAll()
        lastFixAt = nil
    }
}

/// Watches fresh GPS while you're riding a surface vehicle to spot two real-world events:
/// - **Early alighting**: you got off a stop or two early and started walking away from the route.
/// - **Overshoot**: you reached your alighting stop without getting off and kept riding past it.
struct AlightingDetector: Sendable {
    enum Event: Equatable, Sendable {
        case alightedEarly
        case overshot
    }

    private var legID: UUID?
    private var lastFixAt: Date?
    private var maxAlong: Double = 0
    private var wasNearEndAt: Date?
    private var offRoute: [(at: Date, coordinate: Coordinate, distFromPath: Double)] = []

    mutating func reset() {
        legID = nil
        lastFixAt = nil
        maxAlong = 0
        wasNearEndAt = nil
        offRoute.removeAll()
    }

    mutating func update(leg: Leg, coordinate: Coordinate, at fixAt: Date, speed: Double?, accuracy: Double?,
                         path: [Coordinate]? = nil) -> Event? {
        let routePath = (path?.count ?? 0) > 1 ? path! : leg.path
        guard leg.mode.isTransit, routePath.count > 1, let start = leg.start, let end = leg.end else { return nil }
        if let accuracy, accuracy > 50 { return nil }
        if legID != leg.id {
            reset()
            legID = leg.id
        }
        if let lastFixAt, fixAt <= lastFixAt { return nil }
        lastFixAt = fixAt

        guard let progress = PathProgress.locate(coordinate, on: routePath) else { return nil }
        if progress.distanceFromPath <= 85 {
            maxAlong = max(maxAlong, progress.distanceAlong)
        }

        let distToEnd = coordinate.distance(to: end)
        let nearRadius = max(TripProgress.alightedDistance(for: leg.mode), 100)
        if distToEnd <= nearRadius {
            wasNearEndAt = wasNearEndAt ?? fixAt
            offRoute.removeAll()
            return nil
        }

        // Overshoot: came right by the alighting stop, then carried on past it at vehicle speed.
        if let nearAt = wasNearEndAt, fixAt.timeIntervalSince(nearAt) <= 120, distToEnd > 200 {
            let movingFast = (speed ?? 0) >= 4.0 || (distToEnd > 260 && fixAt.timeIntervalSince(nearAt) <= 60)
            if movingFast {
                return .overshot
            }
        }

        // Early alighting (surface road modes only — rail/Overground polylines cut wide chords):
        // requires moving well along the ride, then genuinely walking further away off-route
        // (rules out stationary traffic or parallel crawling buses on a diversion).
        let isSurfaceRoad = [.bus, .coach, .tram].contains(leg.mode)
        let distFromStart = coordinate.distance(to: start)
        let walkingSpeed = speed.map { $0 >= 0.4 && $0 <= 2.6 } ?? true
        if isSurfaceRoad, maxAlong >= 150, distFromStart >= 150, progress.distanceFromPath > 90, walkingSpeed {
            offRoute.removeAll { fixAt.timeIntervalSince($0.at) > 90 }
            offRoute.append((fixAt, coordinate, progress.distanceFromPath))
            if offRoute.count >= 3, let first = offRoute.first, fixAt.timeIntervalSince(first.at) >= 18 {
                let dt = fixAt.timeIntervalSince(first.at)
                let moved = first.coordinate.distance(to: coordinate)
                let avgSpeed = moved / max(dt, 1)
                let diverging = progress.distanceFromPath >= first.distFromPath + 15
                if moved >= 25, avgSpeed >= 0.5, avgSpeed <= 2.6, diverging {
                    return .alightedEarly
                }
            }
        } else if progress.distanceFromPath <= 60 || (speed ?? 0) > 2.6 {
            offRoute.removeAll()
        }
        return nil
    }
}

/// Tells a bus on a diversion from someone who really got off it early: crawling round a side street
/// the two look alike, but only the bus then keeps up a speed nobody walks at.
struct StillAboardDetector: Sendable {
    static let duration: TimeInterval = 10
    /// Fixes further apart than this don't say what happened between them.
    static let longestGap: TimeInterval = 30

    private var moving: [(at: Date, coordinate: Coordinate)] = []

    mutating func reset() { moving.removeAll() }

    /// True once accurate fixes in a row have shown a vehicle's speed for `duration`.
    mutating func update(coordinate: Coordinate, at fixAt: Date, speed: Double?, accuracy: Double?) -> Bool {
        if let accuracy, accuracy > 50 { return false }
        let last = moving.last
        if let last, fixAt <= last.at { return false }
        if let speed, speed < BoardingDetector.ridingSpeed {
            moving.removeAll()
            return false
        }
        if let last {
            let seconds = fixAt.timeIntervalSince(last.at)
            if seconds > Self.longestGap || last.coordinate.distance(to: coordinate) / seconds < BoardingDetector.ridingSpeed {
                moving.removeAll()
            }
        }
        moving.append((fixAt, coordinate))
        guard moving.count >= 3, let first = moving.first else { return false }
        // Start to finish as well, so one stray fix there and back isn't a ride.
        let seconds = fixAt.timeIntervalSince(first.at)
        return seconds >= Self.duration && first.coordinate.distance(to: coordinate) / seconds >= BoardingDetector.ridingSpeed
    }
}

/// Confirms arrival at large buildings or indoor venues where the geocoded pin sits 40–90 m inside
/// the entrance: standing still / lingering near the destination for 30 s completes the trip.
struct ArrivalDwellDetector: Sendable {
    static let dwellRadius: Double = 90
    static let dwellDuration: TimeInterval = 30
    static let maxDrift: Double = 22

    private var anchor: (at: Date, coordinate: Coordinate)?
    private var samples = 0
    private var lastFixAt: Date?

    mutating func reset() {
        anchor = nil
        samples = 0
        lastFixAt = nil
    }

    mutating func update(coordinate: Coordinate, to target: Coordinate, at fixAt: Date, speed: Double?, accuracy: Double?) -> Bool {
        if let accuracy, accuracy > 55 { return false }
        if let lastFixAt, fixAt <= lastFixAt { return false }
        lastFixAt = fixAt

        guard coordinate.distance(to: target) <= Self.dwellRadius else {
            anchor = nil
            samples = 0
            return false
        }
        if let speed, speed >= 0.9 {
            anchor = (fixAt, coordinate)
            samples = 1
            return false
        }
        guard let existing = anchor else {
            anchor = (fixAt, coordinate)
            samples = 1
            return false
        }
        if existing.coordinate.distance(to: coordinate) > Self.maxDrift {
            anchor = (fixAt, coordinate)
            samples = 1
            return false
        }
        samples += 1
        return samples >= 2 && fixAt.timeIntervalSince(existing.at) >= Self.dwellDuration
    }
}

/// What missing a ride does to the whole journey: the next one instead, then each
/// later change, made or missed in turn. Times come from the plan, moved by what
/// the departure boards know (live delays, the next one's arrival); a later change
/// you'd miss takes the soonest one on its board that you can still make.
struct IfMissed: Equatable, Sendable {
    /// What you'd catch instead.
    var next: Departure
    /// Minutes later at the destination than if you make it; nil when a missed
    /// change has no board to say what comes after it.
    var cost: Int?
    /// Nothing on a missed change's board leaves late enough: at least this late.
    var costIsFloor = false
    /// The first later change you'd lose, or else the next one you'd still make.
    var connection: Leg?
    var losesConnection = false

    /// Extra time to change when the next ride is late, on top of any walk between.
    static let changeMargin: TimeInterval = 60

    static func make(_ journey: Journey, ride index: Int, board: (Leg) -> DepartureBoard?) -> IfMissed? {
        let ride = journey.legs[index]
        guard let rideBoard = board(ride), let planned = rideBoard.planned, let next = rideBoard.nextAfterPlanned else { return nil }
        let lateBy = rideBoard.arrivalDifference(next) ?? next.expected.timeIntervalSince(planned.expected)
        // How far the one you're going for sits from the leg's own time: its delay on the
        // plan, nothing on a re-timed journey whose leg is already that departure.
        let offset = planned.expected.timeIntervalSince(ride.departure)
        let made = follow(journey, after: index, from: ride.arrival.addingTimeInterval(offset), board: board, margin: 0)
        let missed = follow(journey, after: index, from: ride.arrival.addingTimeInterval(offset + lateBy),
                            board: board, margin: changeMargin)

        var result = IfMissed(next: next)
        if let lost = zip(made.changes, missed.changes).first(where: { $0.made && !$1.made }) {
            result.connection = lost.0.leg
            result.losesConnection = true
        } else if let kept = missed.changes.first, kept.made {
            result.connection = kept.leg
        }
        if let late = missed.arrival, let onTime = made.arrival {
            result.cost = Int((late.timeIntervalSince(onTime) / 60).rounded())
            result.costIsFloor = missed.isFloor
        }
        return result
    }

    private struct Path {
        var changes: [(leg: Leg, made: Bool)] = []
        var arrival: Date?
        var isFloor = false
    }

    /// Travels the legs after `index`, reaching the end of that ride at `start`.
    private static func follow(_ journey: Journey, after index: Int, from start: Date,
                               board: (Leg) -> DepartureBoard?, margin: TimeInterval) -> Path {
        var path = Path()
        var at = start
        for leg in journey.legs.dropFirst(index + 1) {
            guard leg.mode.isTransit else {
                at = at.addingTimeInterval(leg.duration)
                continue
            }
            let known = board(leg)
            let delay = known?.planned.map { $0.expected.timeIntervalSince(leg.departure) } ?? 0
            if leg.departure.addingTimeInterval(delay) >= at.addingTimeInterval(margin) {
                path.changes.append((leg, true))
                at = leg.arrival.addingTimeInterval(delay)
                continue
            }
            path.changes.append((leg, false))
            guard let known else { return path }
            let running = known.departures.filter { !$0.isCancelled }
            let ready = at.addingTimeInterval(margin)
            let there = { (d: Departure) in d.arrivalThere ?? d.expected.addingTimeInterval(leg.duration) }
            if let catchable = running.filter({ $0.expected >= ready }).min(by: { there($0) < there($1) }) {
                at = there(catchable)
            } else {
                // Nothing on the board leaves late enough, so the one that does leaves after the board ends.
                let boardEnds = leg.departure.addingTimeInterval(DepartureProvider.boardSpan - DepartureProvider.boardLead)
                at = max(ready, boardEnds).addingTimeInterval(leg.duration)
                path.isFloor = true
            }
        }
        path.arrival = at
        return path
    }
}

/// What has really happened on a trip so far: which departure you got on, and when
/// you finished each leg. Go writes it as you go; `TripTimeline` re-times the rest from it.
struct TripLog: Codable, Equatable, Sendable {
    struct Boarding: Codable, Equatable, Sendable {
        var at: Date
        /// Off the ride's board, the one you got on, where there's a board to say.
        var departure: Departure?
    }

    /// When Go started.
    var began: Date
    /// By leg index. Stamped once, when you say so or Go sees you riding.
    var boardings: [Int: Boarding] = [:]
    /// When each leg was finished: off a ride, or at a walk's end.
    var ended: [Int: Date] = [:]

    /// Jumped back to a leg by hand: forget what happened from there on.
    mutating func rewind(to index: Int) {
        boardings = boardings.filter { $0.key < index }
        ended = ended.filter { $0.key < index }
    }

    /// Further than this from any departure on the board, the moment itself stands in.
    static let snapWindow: TimeInterval = 5 * 60

    /// The departure you got on at `at`: the one nearest that moment. Go hears it once
    /// you're aboard (you tap, or it sees you moving), so one that has just left
    /// counts as nearer than one still to come. One that left before `notBefore` can't be
    /// it: you were seen at the stop (or said you missed it) after it had gone.
    static func departure(boardedAt at: Date, on board: DepartureBoard?, notBefore: Date? = nil,
                          preferredLine: String? = nil) -> Departure? {
        guard let board else { return nil }
        let wanted = preferredLine.map(Journey.normalise)
        let distance = { (departure: Departure) -> TimeInterval in
            let gap = departure.expected.timeIntervalSince(at)
            let raw = gap > 0 ? gap * 1.5 : -gap
            // Tie-break gently toward the planned line on shared corridors when two trains leave together.
            let linePenalty: TimeInterval = wanted.map { Journey.normalise(departure.line) == $0 ? 0 : 20 } ?? 0
            return raw + linePenalty
        }
        let possible = board.departures.filter { departure in
            !departure.isCancelled && (notBefore.map { departure.expected.addingTimeInterval(30) >= $0 } ?? true)
        }
        guard let nearest = possible.min(by: { distance($0) < distance($1) }), distance(nearest) <= snapWindow else { return nil }
        return nearest
    }
}

/// The journey as it's really going: every leg re-timed from what you've done
/// (`TripLog`) and what the departure boards already held say, through to the
/// arrival. A ride you're on runs from the departure you got on; one ahead is the
/// planned departure while you're on plan, the soonest one there you can still make
/// once you're early or late, and a guess past what the boards know.
struct TripTimeline: Equatable, Sendable {
    struct Step: Equatable, Sendable {
        var departure: Date
        var arrival: Date
        /// For a ride: the departure off its board you're on, or the one you'll now catch.
        var service: Departure?
        /// Past what the boards know (or with none): a guess at the soonest it could be.
        var isEstimate = false
    }

    /// The plan with each leg's times replaced by the re-timed ones (same legs, same ids).
    var journey: Journey
    /// One per leg.
    var steps: [Step]

    /// When you'll get there now.
    var arrival: Date { journey.arrival }

    /// Time to change trains, where the plan leaves at least that much.
    static let changeMargin: TimeInterval = 60
    /// Within this of the plan, you're on it: keep the planned departure.
    static let onPlan: TimeInterval = 60
    /// A departure still counts as one you can catch until this long after its time (doors
    /// closing, a board a little behind). After that, standing at the stop means the next one.
    static let catchGrace: TimeInterval = 60

    /// How long it is to each of the stops the departures of the ride at hand leave from: from where you
    /// are, or with no fix by the plan's walk there. One rule for what's offered and what's gone for,
    /// whichever stop comes first.
    struct Ways: Equatable, Sendable {
        struct Way: Equatable, Sendable {
            var stop: BusReach.Stop
            var left: TimeInterval
        }
        var to: [Way]

        /// To a stop, by the shortest way: straight there, or on from another.
        func left(to stop: BusReach.Stop) -> TimeInterval { to.map { $0.left + $0.stop.walk(to: stop) }.min() ?? 0 }
    }

    /// The time itself on a whole minute, else the next whole minute.
    static func nextMinute(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.up) * 60)
    }

    /// The timeline before anything has happened.
    static func plan(_ journey: Journey) -> TripTimeline {
        TripTimeline(journey: journey, steps: journey.legs.map { Step(departure: $0.departure, arrival: $0.arrival) })
    }

    /// The same, with the plan's own times from the leg at `index` on, as guesses: no earlier than
    /// you'd be there for them.
    func asPlanned(_ plan: Journey, from index: Int) -> TripTimeline {
        var timeline = self
        let late = index > 0 ? max(0, steps[index - 1].arrival.timeIntervalSince(plan.legs[index].departure)) : 0
        for at in plan.legs.indices.dropFirst(index) {
            let leg = plan.legs[at]
            let step = Step(departure: leg.departure.addingTimeInterval(late), arrival: leg.arrival.addingTimeInterval(late), isEstimate: true)
            timeline.steps[at] = step
            timeline.journey.legs[at].departure = step.departure
            timeline.journey.legs[at].arrival = step.arrival
        }
        timeline.journey.arrival = timeline.steps.last?.arrival ?? timeline.journey.arrival
        return timeline
    }

    /// - Parameters:
    ///   - current: the leg you're on.
    ///   - liveArrival: when the vehicle you're on gets in, where the operator says (TfL's buses).
    ///   - walkLeft: on the walk you're on, seconds of walking left, from a fix.
    ///   - ways: how far each stop of the ride at hand is.
    ///   - aim: the stop the walk there is timed to, when it isn't the ride's own.
    ///   - insisted: rides whose board has the departure you chose yourself, kept while you can make it.
    ///   - held: rides you've been told which departure to go for, worth running for on the way there.
    static func make(_ plan: Journey, log: TripLog, current: Int, now: Date,
                     liveArrival: Date? = nil, walkLeft: TimeInterval? = nil, ways: Ways? = nil, aim: BusReach.Stop? = nil,
                     insisted: Set<UUID> = [], held: Set<UUID> = [],
                     board: (Leg) -> DepartureBoard?) -> TripTimeline {
        var steps: [Step] = []
        // When you're free to start the next leg.
        var ready: Date?
        // When the walk you're on could have you at the stop: it may not be time to set off yet.
        var soonest: Date?
        let atHand = plan.legs.indices.first { $0 >= current && plan.legs[$0].mode.isTransit }
        for (index, leg) in plan.legs.enumerated() {
            let step: Step
            if leg.mode.isTransit {
                step = ride(plan, index, log: log, current: current, now: now, ready: ready, soonest: soonest,
                            liveArrival: index == current ? liveArrival : nil,
                            ways: index == atHand ? ways : nil, aim: index == atHand ? aim : nil,
                            insisted: insisted.contains(leg.id),
                            held: held.contains(leg.id) || insisted.contains(leg.id), board: board)
                // Still aboard after it was due: the rest waits on it.
                ready = index == current && log.boardings[index] != nil && log.ended[index] == nil
                    ? max(step.arrival, now) : step.arrival
            } else {
                let start = ready ?? (index == current ? max(leg.departure, log.began) : leg.departure)
                var end = log.ended[index] ?? start.addingTimeInterval(leg.duration)
                // A fix showing more walking left than the plan allows moves it on. With no fix
                // (deep underground at a change) it keeps its planned time: stretching it with
                // the clock would push the next train back for as long as there's no signal.
                if log.ended[index] == nil, index == current, let walkLeft {
                    end = max(end, now.addingTimeInterval(walkLeft))
                }
                step = Step(departure: min(start, end), arrival: end)
                ready = end
                soonest = index == current ? min(end, now.addingTimeInterval(walkLeft ?? leg.duration)) : nil
            }
            steps.append(step)
        }
        // A leg already done can't have ended after the ride that followed it left (you
        // got on the one that had just gone): it ended by then.
        for index in steps.indices.dropFirst() where index - 1 < current && steps[index - 1].arrival > steps[index].departure {
            steps[index - 1].arrival = steps[index].departure
            steps[index - 1].departure = min(steps[index - 1].departure, steps[index].departure)
        }
        var journey = plan
        for (index, step) in steps.enumerated() {
            journey.legs[index].departure = step.departure
            journey.legs[index].arrival = step.arrival
        }
        if let first = steps.first, let last = steps.last {
            journey.departure = first.departure
            journey.arrival = last.arrival
        }
        return TripTimeline(journey: journey, steps: steps)
    }

    private static func ride(_ plan: Journey, _ index: Int, log: TripLog, current: Int, now: Date, ready: Date?, soonest arrive: Date?,
                             liveArrival: Date?, ways: Ways?, aim: BusReach.Stop?, insisted: Bool, held: Bool, board: (Leg) -> DepartureBoard?) -> Step {
        let leg = plan.legs[index]
        let ended = log.ended[index]
        // On it: from the departure you got on, or the moment you did.
        if let boarding = log.boardings[index] {
            let departure = boarding.departure?.expected ?? boarding.at
            let arrival = ended ?? liveArrival ?? boarding.departure?.arrivalThere ?? departure.addingTimeInterval(leg.duration)
            return Step(departure: departure, arrival: arrival, service: boarding.departure)
        }

        let known = board(leg)
        let running = known?.departures.filter { !$0.isCancelled } ?? []
        let planned = known?.planned.flatMap { $0.isCancelled ? nil : $0 }
        let timed = { (departure: Departure) in
            Step(departure: departure.expected,
                 arrival: departure.arrivalThere ?? departure.expected.addingTimeInterval(leg.duration), service: departure)
        }
        let asPlanned = planned.map(timed) ?? Step(departure: leg.departure, arrival: leg.arrival)
        // One from another stop is a longer walk than to where the walk there is timed to, or a shorter
        // one. At the stop, it's how far that is from you.
        let isChange = plan.legs[..<index].contains(where: \.mode.isTransit)
        let further = { (departure: Departure?) -> TimeInterval in
            guard let stop = departure?.stop else { return 0 }
            guard let ways else { return plan.walkOn(to: stop, for: index) - (aim.map { plan.walkOn(to: $0, for: index) } ?? 0) }
            return ways.left(to: stop) - (index == current ? 0 : (aim ?? leg.stop).map(ways.left(to:)) ?? 0)
        }
        // When you're at its stop, being where the walk is timed to at `time`.
        let at = { (time: Date, departure: Departure?) -> Date in time.addingTimeInterval(further(departure)) }
        // Whatever leaves from `from` and gets there first (consistently comparing arrivals).
        let first = { (departures: [Departure]) -> Step? in
            departures
                .min {
                    let a = $0.arrivalThere ?? $0.expected.addingTimeInterval(leg.duration)
                    let b = $1.arrivalThere ?? $1.expected.addingTimeInterval(leg.duration)
                    return (a, $0.expected) < (b, $1.expected)
                }
                .map(timed)
        }
        let soonest = { (from: Date) in first(running.filter { $0.expected >= at(from, $0) }) }
        // Nothing known leaves late enough: at least as late as the board reaches. A guess, so to
        // the next whole minute: it moves once a minute while you wait with no board, not with
        // every look at the clock (each one an update to the Lock Screen).
        let beyond = { (from: Date) -> Step in
            let boardEnds = known?.isOnlyYours ?? true ? from : leg.departure.addingTimeInterval(DepartureProvider.boardSpan - DepartureProvider.boardLead)
            let departure = nextMinute(max(from, boardEnds))
            return Step(departure: departure, arrival: departure.addingTimeInterval(leg.duration), isEstimate: true)
        }
        let plannedCancelled = known?.plannedID != nil && planned == nil
        // Its departures are listed past the plan's time and none of them is the plan's: that time is
        // the plan's word alone, so one that is listed comes before it, and without one it's a guess.
        let unlisted = known.map { $0.plannedID == nil && $0.lists(leg.departure, at: now) } ?? false
        let offPlan = plannedCancelled || unlisted
        let unsure = { () -> Step in
            var step = asPlanned
            step.isEstimate = true
            return step
        }

        var step: Step
        if index < current {
            // Passed without a word: as planned.
            step = asPlanned
        } else if index == current {
            // The ride you're at and not on (no tap, not seen riding): the planned one until it
            // has gone, then the next one you can still catch. Never one that has left: Go
            // doesn't know you're on it, so it can't promise the arrival it gives (underground,
            // where it can't see you, "I'm on it" times the trip from the train you're on).
            let isGone = now > asPlanned.departure.addingTimeInterval(catchGrace)
            // Known to be at one stop or between two, it's from where you are. Else, off the ride before,
            // one from the next stop along is as far a walk as it was before you got here.
            let canMake = { (departure: Departure) -> Bool in
                if ways != nil { return departure.expected >= at(now, departure).addingTimeInterval(-PlannedTrip.hurry) }
                guard isChange, let ready else { return true }
                return departure.expected >= ready.addingTimeInterval(further(departure) - PlannedTrip.hurry)
            }
            let isTooFar = planned.map { ways == nil ? !canMake($0) : $0.expected < BusReach.kept(ready: at(now, $0)) } ?? false
            if offPlan || isGone || isTooFar {
                step = first(running.filter { departure in
                    guard departure.expected >= now.addingTimeInterval(-catchGrace), canMake(departure) else { return false }
                    // Yours has gone from one stop: another stop's is a walk from there, since it left.
                    guard ways == nil, isGone, !isTooFar, let planned else { return true }
                    return departure.expected >= planned.expected.addingTimeInterval(departure.extraWalk(from: planned) - PlannedTrip.hurry)
                }) ?? (unlisted && !isGone ? unsure() : beyond(now))
            } else {
                step = asPlanned
            }
        } else if index == current + 1 && current == 0 && !plan.legs[current].mode.isTransit {
            // Walking to it from the start (you choose when to set off): the planned one until
            // it's gone, then the next you'll reach. You get on earlier ones by saying so. A
            // change you walk to after a ride is timed from that ride, below.
            let reach = max(now, ready ?? now)
            // One you've been going for is worth a run, at twice a walking pace; one that leaves before
            // you could be there however you hurry is no use to anybody.
            let there = max(now, arrive ?? reach)
            let atStop = at(there, planned)
            let run = held ? PlannedTrip.run(atStop.timeIntervalSince(now)) : 0
            let isTooFar = planned.map { $0.expected < BusReach.kept(ready: atStop, run: run) } ?? false
            let isGone = now > asPlanned.departure.addingTimeInterval(catchGrace)
            if offPlan || isTooFar || isGone {
                let from = isTooFar ? there : reach
                step = soonest(from) ?? (unlisted && !isGone ? unsure() : beyond(from))
            } else {
                step = asPlanned
            }
        } else {
            // A later ride: when you'd reach it against when the plan did.
            let before = ready ?? leg.departure
            let plannedAt = index > 0 ? plan.legs[index - 1].arrival : leg.departure
            let margin = min(changeMargin, max(0, leg.departure.timeIntervalSince(plannedAt)))
            let from = before.addingTimeInterval(margin)
            // The walk on to its stop, where it's another one.
            let walkOn = further(planned)
            let shift = before.timeIntervalSince(plannedAt)
            // On the walk to it now, and that could be a run.
            let onFoot = index == current + 1 ? arrive : nil
            let there = at(min(before, onFoot ?? before), planned)
            let run = onFoot == nil ? 0 : PlannedTrip.run(there.timeIntervalSince(now))
            // As tight as the plan had it is fine; running early, it can go before you're there.
            let leaves = min(from, leg.departure).addingTimeInterval(walkOn - 30)
            if unlisted {
                step = soonest(from) ?? (asPlanned.departure >= leaves ? unsure() : beyond(from))
            } else if abs(shift) < onPlan, !plannedCancelled, asPlanned.departure >= leaves {
                step = asPlanned
            } else if insisted, !plannedCancelled, asPlanned.departure >= BusReach.kept(ready: there, run: run) {
                // The one you chose, even if you'd have to hurry for it.
                step = asPlanned
            } else if shift < 0 {
                // Early: whatever you can now make that gets there first (never falling back to a cancelled train).
                step = soonest(from) ?? (plannedCancelled || asPlanned.departure < leaves ? beyond(from) : asPlanned)
            } else if asPlanned.departure >= from.addingTimeInterval(walkOn), !plannedCancelled {
                step = asPlanned
            } else {
                step = soonest(from) ?? beyond(from)
            }
        }
        if let ended {
            step.arrival = ended
            step.departure = min(step.departure, ended)
        }
        return step
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
