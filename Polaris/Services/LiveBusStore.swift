import Foundation
import Observation
import SwiftUI

/// A bus line (or set of acceptable bus lines on the same corridor) seen from a stop: the ride
/// you're taking (from where you get on to where you get off), or a line leaving a stop near you.
struct BusWatch: Hashable, Sendable {
    /// One line tracked inside a `BusWatch`, with its own stop coordinates when an acceptable
    /// alternative leaves from an adjacent stop.
    struct WatchedLine: Hashable, Sendable {
        var lineID: String
        var lineName: String
        var color: RGB?
        var from: Coordinate
        var to: Coordinate?
        var headsign: String?
    }

    /// TfL's id for the primary line ("25", "n25").
    var lineID: String
    /// Display name ("25", "N25", "SL11").
    var lineName: String
    var color: RGB?
    var from: Coordinate
    var to: Coordinate?
    var headsign: String?
    /// The letter on the stop's flag, where the plan has it.
    var platform: String?
    /// Other acceptable bus lines serving this same trip leg (e.g. 380 alongside 244), capped at 4.
    var alternatives: [WatchedLine] = []

    /// Primary line followed by any deduplicated acceptable alternatives (at most 5 lines total).
    var allLines: [WatchedLine] {
        var seen: Set<String> = [lineID]
        var list = [WatchedLine(lineID: lineID, lineName: lineName, color: color, from: from, to: to, headsign: headsign)]
        for alt in alternatives where seen.insert(alt.lineID).inserted {
            list.append(alt)
            if list.count >= 5 { break }
        }
        return list
    }

    var isMultiLine: Bool { !alternatives.isEmpty }

    /// Stable sorted key for TfL's batched arrivals endpoint & 30-second shared throttle.
    var arrivalsKey: String { allLines.map(\.lineID).sorted().joined(separator: ",") }

    init(lineID: String, lineName: String? = nil, color: RGB? = nil, from: Coordinate, to: Coordinate?,
         headsign: String? = nil, platform: String? = nil, alternatives: [WatchedLine] = []) {
        self.lineID = lineID
        self.lineName = lineName ?? lineID.uppercased()
        self.color = color
        self.from = from
        self.to = to
        self.headsign = headsign
        self.platform = platform
        var seen: Set<String> = [lineID]
        let deduped = alternatives.filter { seen.insert($0.lineID).inserted }.prefix(4)
        self.alternatives = deduped.sorted { TfLBusStops.naturalLineSort($0.lineName, $1.lineName) }
    }

    init?(leg: Leg, extraLines: [Leg.AlternativeLine] = []) {
        guard leg.mode == .bus, let id = TfLBuses.lineID(leg.line), let start = leg.start else { return nil }
        var seen: Set<String> = [id]
        var alts: [WatchedLine] = []
        for alt in (leg.alternativeLines ?? []) + extraLines {
            guard let altID = TfLBuses.lineID(alt.line), seen.insert(altID).inserted else { continue }
            alts.append(WatchedLine(
                lineID: altID,
                lineName: alt.line,
                color: alt.lineColor ?? leg.lineColor ?? LineColors.color(line: alt.line, mode: .bus),
                from: alt.start ?? start,
                to: alt.end ?? leg.end,
                headsign: alt.headsign
            ))
            if alts.count >= 4 { break }
        }
        self.init(lineID: id, lineName: leg.line, color: leg.lineColor, from: start, to: leg.end,
                  headsign: leg.headsign, platform: leg.platform, alternatives: alts)
    }

    init?(nearby line: NearbyLine) {
        guard line.mode == .bus, let id = TfLBuses.lineID(line.line) else { return nil }
        self.init(lineID: id, lineName: line.line, color: line.lineColor, from: line.stopCoordinate, to: nil,
                  headsign: line.headsign.isEmpty ? nil : line.headsign)
    }

    /// Whether this watch tracks the same primary leg even if additional alternative lines were added later.
    func samePrimary(as other: BusWatch) -> Bool {
        lineID == other.lineID && from == other.from && to == other.to
    }

    /// Which way along which route the watch means, and the stops it's from and to.
    static func resolve(_ watch: BusWatch, in routes: [TfLBuses.Route]) -> (route: TfLBuses.Route, stop: Int, end: Int?)? {
        resolve(WatchedLine(lineID: watch.lineID, lineName: watch.lineName, color: watch.color,
                            from: watch.from, to: watch.to, headsign: watch.headsign), in: routes)
    }

    /// The same for one of the watch's lines. Another line you could take leaves from your own stop
    /// where it calls there, whichever stop near it the timetable happened to list it at; failing
    /// that, from one round the corner.
    static func resolve(_ line: WatchedLine, for watch: BusWatch, in routes: [TfLBuses.Route]) -> (route: TfLBuses.Route, stop: Int, end: Int?)? {
        guard line.lineID != watch.lineID else { return resolve(line, in: routes) }
        var here = line
        here.from = watch.from
        return resolve(here, in: routes, stopLimit: sameStop) ?? resolve(line, in: routes, stopLimit: 220)
    }

    /// Sources put one stop up to this far apart.
    static let sameStop: Double = 60

    /// Resolves one line (primary or acceptable alternative) against its TfL route sequences.
    static func resolve(_ line: WatchedLine, in routes: [TfLBuses.Route], stopLimit: Double = 120) -> (route: TfLBuses.Route, stop: Int, end: Int?)? {
        let wanted = line.headsign.map(words) ?? []
        return routes.compactMap { route -> (TfLBuses.Route, Int, Int?, Double)? in
            guard let stop = route.nearestStop(to: line.from, within: stopLimit) else { return nil }
            var score = stop.distance
            var end: Int?
            if let to = line.to {
                // It has to call where you get off, after where you get on.
                guard let found = route.nearestStop(to: to, within: 250, after: stop.index) else { return nil }
                end = found.index
                score += found.distance
            } else if !wanted.isEmpty {
                // Stops either side of the road, or a bus station's stands, sit close together;
                // where it's going tells them apart: somewhere on the way, not just the end
                // ("City of London" is the 25 west, through City Thameslink).
                let ahead = route.stops[(stop.index + 1)...].reduce(into: Set<String>()) { $0.formUnion(words($1.name)) }
                if !wanted.isDisjoint(with: ahead) { score -= 150 }
            }
            // A stop at the very end is where it stops, not where it leaves from.
            if stop.index == route.stops.count - 1 { score += 200 }
            return (route, stop.index, end, score)
        }
        .min { $0.3 < $1.3 }
        .map { ($0.0, $0.1, $0.2) }
    }

    /// The words in a place name that say where it is, without the ones every stop has.
    static func words(_ name: String) -> Set<String> {
        let common: Set<String> = ["the", "and", "for", "via", "london", "station", "stn", "bus", "road", "street",
                                   "lane", "avenue", "stop", "centre", "center", "park", "high", "upper", "lower",
                                   "north", "south", "east", "west", "new"]
        return Set(name.lowercased().split { !$0.isLetter }.map(String.init).filter { $0.count >= 3 && !common.contains($0) })
    }
}

/// A bus stop pressed on the map: every live route approaching it, or one chosen line focused.
struct BusStopWatch: Hashable, Sendable {
    var stop: BusStop
    /// Nil shows every approaching route at this stop; non-nil focuses one TfL line id ("380").
    var selectedLineID: String? = nil
}

/// Which departures somebody on their way to a stop could still catch. The one rule for it: the map,
/// the departures and Go all ask here, so none offers a bus another says is too soon.
struct BusReach: Hashable, Sendable {
    /// A bus stop, as the walk on from it to another is measured: where it is, and the letter on its flag.
    struct Stop: Hashable, Sendable {
        var at: Coordinate
        var letter: String?

        init(_ at: Coordinate, platform: String?) {
            self.at = at
            letter = platform.flatMap(Departure.flag)
        }

        /// The walk on to another; nothing where it's the same stop by another name.
        func walk(to other: Stop) -> TimeInterval { Departure.extraWalk(from: self, to: other) }
    }

    /// A stop you're at or could be at: buses from any other are a walk on from there.
    private struct Place: Hashable, Sendable {
        var stop: Stop?
        /// The soonest one worth running for is due, or worth hurrying for where that says more.
        var from: Date
        /// When you'd be there at a walk: due before this, it's a run.
        var walking: Date
        /// At the stop already, there's nothing to run for but another line's stop.
        var isThere: Bool

        func walk(to other: Stop?) -> TimeInterval {
            guard let stop, let other else { return 0 }
            return stop.walk(to: other)
        }
        func canCatch(_ due: Date, at other: Stop?) -> Bool { due >= from.addingTimeInterval(walk(to: other)) }
        func canWalk(_ due: Date, at other: Stop?) -> Bool {
            let walk = walk(to: other)
            return isThere && walk <= BusReach.atStop || due >= walking.addingTimeInterval(walk)
        }
    }

    private var places: [Place]

    /// - Parameters:
    ///   - ready: when you'd be there at a walk.
    ///   - run: how much sooner a run would have you there.
    ///   - stop: where that is. Without it every bus is taken to leave from there.
    init(ready: Date, run: TimeInterval = 0, now: Date, at stop: Stop? = nil) {
        places = [Place(stop: stop, from: Self.soonest(ready: ready, run: run), walking: Self.halfMinute(ready),
                        isThere: ready <= now.addingTimeInterval(Self.atStop))]
    }

    /// The same, from another stop too: whichever gets you to a bus sooner.
    func or(_ other: BusReach) -> BusReach {
        var both = self
        both.places += other.places
        return both
    }

    func canCatch(due: Date, at stop: Stop? = nil) -> Bool { places.contains { $0.canCatch(due, at: stop) } }
    /// A run would do it, and a walk wouldn't.
    func needsRun(due: Date, at stop: Stop? = nil) -> Bool { canCatch(due: due, at: stop) && !places.contains { $0.canWalk(due, at: stop) } }

    /// The soonest that's offered.
    static func soonest(ready: Date, run: TimeInterval = 0) -> Date { halfMinute(ready.addingTimeInterval(-max(run, PlannedTrip.hurry))) }
    /// One you've taken is kept a minute past that, so it isn't dropped as its time shifts. Never
    /// less than it was offered by.
    static func kept(ready: Date, run: TimeInterval = 0) -> Date { min(soonest(ready: ready, run: run), ready.addingTimeInterval(-run - PlannedTrip.hurry)) }

    /// This near to being at a stop, you're there.
    static let atStop: TimeInterval = 30

    /// To the half minute, so the map isn't told of every second.
    private static func halfMinute(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 30).rounded(.down) * 30)
    }
}

extension BusSnapshot.Approach {
    /// The stop it's coming to, which may not be the ride's own.
    var stop: BusReach.Stop? { stopCoordinate.map { BusReach.Stop($0, platform: stopLetter) } }
}

extension Leg {
    /// The stop a bus ride leaves from.
    var stop: BusReach.Stop? { mode == .bus ? start.map { BusReach.Stop($0, platform: platform) } : nil }
}

extension Departure {
    /// The stop a bus leaves from.
    var stop: BusReach.Stop? { mode == .bus ? BusReach.Stop(stopCoordinate, platform: platform) : nil }
}

/// How much room a bus takes on the map, about where it is, in points: as `BusMarker` draws it.
enum BusTag {
    static func width(_ line: String) -> CGFloat { line.count <= 2 ? 42 : line.count == 3 ? 48 : 54 }
    static let height: CGFloat = 24
    /// The pill sits this far up from where the bus is, its minutes hanging under it.
    private static let lift: CGFloat = 9

    static func pill(_ line: String, at point: CGPoint) -> CGRect {
        CGRect(x: point.x - width(line) / 2, y: point.y - lift - height / 2, width: width(line), height: height)
    }

    /// "12 min", the widest it says.
    static func minutes(at point: CGPoint, isAbove: Bool = false) -> CGRect {
        CGRect(x: point.x - 23, y: point.y + (isAbove ? -46 : 8), width: 46, height: 18)
    }

    static func dot(at point: CGPoint) -> CGRect { CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14) }

    // MARK: Beside the road

    /// Its line and minutes in one, on the end of a line from where the bus is.
    static func aside(_ line: String, at point: CGPoint, by offset: CGSize) -> CGRect {
        let width = asideWidth(line)
        return CGRect(x: point.x + offset.width - width / 2, y: point.y + offset.height - asideHeight / 2, width: width, height: asideHeight)
    }

    static func asideWidth(_ line: String) -> CGFloat { width(line) + 50 }
    static let asideHeight: CGFloat = 22

    /// Where it can go, the nearest first: over and under the bus, and off to each side.
    static func asides(_ line: String) -> [CGSize] { places[width(line)] ?? places(width(line)) }

    /// Worked out once for each width there is: every crowded bus asks at every move.
    private static let places = Dictionary(uniqueKeysWithValues: ["9", "380", "SL11"].map { (width($0), places(width($0))) })
    private static func places(_ width: CGFloat) -> [CGSize] {
        let across = (width + 50) / 2 + 4
        let places = [-36, 34, -62, 60, -88, 86].flatMap { y in [0, across, -across, across * 1.7, -across * 1.7].map { CGSize(width: $0, height: y) } }
            + [across + 22, -across - 22].map { CGSize(width: $0, height: 0) }
        return places.enumerated().sorted { a, b in
            let (far, near) = (hypot(a.element.width, a.element.height), hypot(b.element.width, b.element.height))
            return far == near ? a.offset < b.offset : far < near
        }.map(\.element)
    }
}

/// Map render state isolated from `LiveBusStore`'s sheet properties so motion ticks update only
/// `LiveBusRoutesLayer` and `LiveBusMarkersLayer`, never triggering `StopSheet` body evaluations.
@MainActor @Observable
final class BusRenderState {
    struct Bus: Identifiable, Hashable, Sendable {
        var id: String
        var lineID: String
        var lineName: String
        var color: RGB?
        var coordinate: Coordinate
        var heading: Double?
        var destination: String
        var dueAtStop: Date?
        var stopsAway: Int?
        var nearStop: String?
        var waiting: Bool
        /// The stop it's coming to, which may not be the ride's own.
        var stop: BusReach.Stop?
    }

    struct RouteOverlay: Identifiable, Hashable, Sendable {
        var id: String
        var coordinates: [Coordinate]
        var color: RGB?
        /// Subtle dashed corridor for approaching routes; solid translucent line for a focused route.
        var dashed: Bool
    }

    var buses: [Bus] = []
    var polylines: [RouteOverlay] = []
    /// Updated on the 2-second UI cadence for minute countdown labels on markers.
    var labelNow: Date = .now
    /// TfL hasn't answered for a while: these are where the buses last were, not where they are.
    var isStale = false

    /// The buses worth showing somebody on their way to a stop, or at it: every one still coming that
    /// they could catch, soonest first, whichever they're going for. The one you had in mind is only
    /// ever the best guess. Yours and one you've tapped are always among them.
    static func catchable(_ buses: [Bus], yours: String?, selected: String?, reach: BusReach?) -> [Bus] {
        let next = Set(buses.filter { bus in bus.dueAtStop.map { reach?.canCatch(due: $0, at: bus.stop) ?? true } ?? false }
            .sorted { ($0.dueAtStop ?? .distantFuture, $0.id) < ($1.dueAtStop ?? .distantFuture, $1.id) }.prefix(most).map(\.id))
        return buses.filter { next.contains($0.id) || $0.id == yours || $0.id == selected }
    }

    /// More than this and it's a map of buses.
    static let most = 8

    /// The next couple you could get on before yours, or at all where none is yours.
    func sooner(than yours: Bus?, reach: BusReach?) -> [Bus] {
        guard !isStale else { return [] }
        let before = yours.map { $0.dueAtStop ?? .distantPast } ?? .distantFuture
        return Array(Self.catchable(buses, yours: nil, selected: nil, reach: reach)
            .filter { $0.id != yours?.id && $0.dueAtStop ?? .distantFuture < before }
            .sorted { ($0.dueAtStop ?? .distantFuture, $0.id) < ($1.dueAtStop ?? .distantFuture, $1.id) }.prefix(2))
    }

    /// Aboard, only yours: when the ones behind reach the stop you've left is nothing to you. Until
    /// it's known which is yours, any of them may be, so they're all there, saying only their line.
    static func aboard(_ buses: [Bus], yours: String?, selected: String?) -> [Bus] {
        guard buses.contains(where: { $0.id == yours }) else { return buses }
        return buses.filter { $0.id == yours || $0.id == selected }
    }

    /// With no word from TfL they're where they last were, and which you could catch isn't known: only
    /// yours. Where that was never known, the ones that were on show stay.
    static func lastSeen(_ buses: [Bus], yours: String?, selected: String?, drawn: Set<String>) -> [Bus] {
        let kept = buses.filter { $0.id == yours || $0.id == selected }
        return kept.isEmpty ? buses.filter { drawn.contains($0.id) } : kept
    }

    /// How much a bus on a route's map says: when it's due, which line it is, or only that it's there.
    enum Mark: Equatable, Sendable {
        /// Its line and its minutes, which go over it where something's in the way under it.
        case due(isAbove: Bool)
        /// Both in a tag beside the road, this far from it, where there's no room for them on it. Its
        /// line starts at `from`, the edge of whatever the bus is under, or at a dot where it's clear.
        case aside(by: CGSize, from: CGSize, hasDot: Bool)
        case line, dot
    }

    /// More tags than this beside the road and they hide the map.
    static let mostAside = 3

    /// What each bus on a route's map is drawn as, so that no two run into each other and none is cut
    /// off at the edge. Yours comes first and one you've tapped next, and both always say when they're
    /// due; then the soonest, while there's room: with its minutes, on the road or in a tag beside it,
    /// or its line's name alone, or a dot. One whose dot would sit on another's words isn't drawn until
    /// you're nearer in.
    /// - Parameters:
    ///   - points: where each is on the screen.
    ///   - before: what each was last drawn as: a tag stays put while it can, not hopping about as
    ///     the buses move.
    ///   - view: the part of the map that shows, where that's known.
    ///   - covered: what sits over it, the map's own buttons.
    ///   - keepingOff: the stop, and you, which minutes keep off.
    ///   - saysDue: false aboard, when the minutes to the stop behind you say nothing.
    static func marks(_ buses: [Bus], at points: [String: CGPoint], yours: String?, selected: String?, in view: CGRect? = nil,
                      covered: [CGRect] = [], keepingOff places: [CGPoint] = [], before: [String: Mark] = [:], saysDue: Bool = true) -> [String: Mark] {
        var marks: [String: Mark] = [:]
        var taken: [CGRect] = []
        let rings = places.map { CGRect(x: $0.x - 9, y: $0.y - 9, width: 18, height: 18) }
        func isOffPlaces(_ rect: CGRect) -> Bool { !rings.contains { $0.intersects(rect) } }
        func isFree(_ rect: CGRect) -> Bool { !taken.contains { $0.intersects(rect) } }
        /// Whole, or so far off that none of it shows.
        func isWhole(_ rect: CGRect) -> Bool {
            (view.map { $0.contains(rect) || !$0.intersects(rect) } ?? true) && !covered.contains { $0.intersects(rect) }
        }

        /// On the road whatever's in the way, its minutes on the better side.
        func due(_ bus: Bus, at point: CGPoint) {
            let (under, over) = (BusTag.minutes(at: point), BusTag.minutes(at: point, isAbove: true))
            let isAbove = !(isOffPlaces(under) && isWhole(under)) && isWhole(over)
            marks[bus.id] = .due(isAbove: isAbove)
            taken += [BusTag.pill(bus.lineName, at: point), isAbove ? over : under]
        }
        /// On the road where there's room for its line and its minutes.
        func dueWithRoom(_ bus: Bus, at point: CGPoint) -> Bool {
            let pill = BusTag.pill(bus.lineName, at: point)
            guard isFree(pill), isWhole(pill), let isAbove = [false, true].first(where: { isAbove in
                let rect = BusTag.minutes(at: point, isAbove: isAbove)
                return isFree(rect) && isWhole(rect) && isOffPlaces(rect)
            }) else { return false }
            marks[bus.id] = .due(isAbove: isAbove)
            taken += [pill, BusTag.minutes(at: point, isAbove: isAbove)]
            return true
        }
        var dots: [CGRect] = []
        /// Where a line out from the bus comes clear of what it's under; nil where it would cross
        /// another's words. It can pass a dot.
        func start(from point: CGPoint, to offset: CGSize) -> CGSize? {
            let words = taken.filter { !dots.contains($0) }
            let under = words.filter { $0.contains(point) }, over = words.filter { !$0.contains(point) }
            var start: CGSize?
            for step in 0...24 {
                let part = CGFloat(step) / 24, by = CGSize(width: offset.width * part, height: offset.height * part)
                let at = CGPoint(x: point.x + by.width, y: point.y + by.height)
                if over.contains(where: { $0.contains(at) }) { return nil }
                if start == nil, !under.contains(where: { $0.contains(at) }) { start = by }
            }
            return start
        }

        /// In a tag beside the road, where there's room for one.
        func isAside(_ bus: Bus, at point: CGPoint) -> Bool {
            guard view.map({ $0.contains(point) }) ?? true else { return false }
            var offsets = BusTag.asides(bus.lineName)
            if case .aside(let last, _, _) = before[bus.id] { offsets.insert(last, at: 0) }
            let free = offsets.lazy.compactMap { offset -> (CGSize, CGSize)? in
                let rect = BusTag.aside(bus.lineName, at: point, by: offset)
                guard view?.contains(rect) ?? true, isFree(rect), isWhole(rect), isOffPlaces(rect), let start = start(from: point, to: offset) else { return nil }
                return (offset, start)
            }.first
            guard let (offset, start) = free else { return false }
            let hasDot = isFree(BusTag.dot(at: point))
            marks[bus.id] = .aside(by: offset, from: start, hasDot: hasDot)
            taken.append(BusTag.aside(bus.lineName, at: point, by: offset))
            if hasDot {
                dots.append(BusTag.dot(at: point))
                taken.append(BusTag.dot(at: point))
            }
            return true
        }

        if let bus = buses.first(where: { $0.id == yours }) {
            if let point = points[bus.id] { due(bus, at: point) } else { marks[bus.id] = .due(isAbove: false) }
        }
        // Tapped with yours beside it: off to the side, not over yours. With no minutes to say there's
        // nothing to put there, so it's a dot, or under yours, until they're apart.
        if let bus = buses.first(where: { $0.id == selected && $0.id != yours }) {
            if let point = points[bus.id] {
                let says = saysDue && bus.dueAtStop != nil
                if !dueWithRoom(bus, at: point), !(says && isAside(bus, at: point)) {
                    if says || isFree(BusTag.pill(bus.lineName, at: point)) { due(bus, at: point) } else if isFree(BusTag.dot(at: point)) {
                        marks[bus.id] = .dot
                        taken.append(BusTag.dot(at: point))
                    }
                }
            } else {
                marks[bus.id] = .due(isAbove: false)
            }
        }
        let yoursAndTapped = taken
        var aside = 0
        let others = buses.filter { marks[$0.id] == nil }
            .sorted { ($0.dueAtStop ?? .distantFuture, $0.id) < ($1.dueAtStop ?? .distantFuture, $1.id) }
        for bus in others {
            guard let point = points[bus.id] else { continue }
            let pill = BusTag.pill(bus.lineName, at: point), says = saysDue && bus.dueAtStop != nil
            if says, dueWithRoom(bus, at: point) { continue }
            if says, aside < mostAside, isAside(bus, at: point) {
                aside += 1
                continue
            }
            if isFree(pill), isWhole(pill) {
                marks[bus.id] = .line
                taken.append(pill)
                continue
            }
            // It can lap the end of another's pill, but not its words, and nothing of yours.
            let dot = BusTag.dot(at: point)
            guard isFree(dot.insetBy(dx: 4, dy: 4)), !yoursAndTapped.contains(where: { $0.intersects(dot) }) else { continue }
            marks[bus.id] = .dot
            taken.append(dot)
        }
        return marks
    }

    func clear() {
        buses = []
        polylines = []
        isStale = false
    }

    /// Too long without an answer to go on moving: they stop where they were, without their
    /// minutes, and after a few minutes more they go.
    func hold(for age: TimeInterval) {
        guard age < 5 * 60 else { return buses = [] }
        guard !isStale else { return }
        isStale = true
        buses = buses.map { var bus = $0; bus.dueAtStop = nil; bus.stopsAway = nil; return bus }
    }
}

/// Live buses on the map: either one watched bus line (from a journey, Go, or a nearby line) or
/// a pressed bus stop showing every approaching bus moving smoothly along its road. Polling runs
/// concurrently so slow TfL responses never freeze animation, and keyless requests stay inside the
/// shared rolling-minute `TfLRequestBudget`.
@MainActor @Observable
final class LiveBusStore {
    typealias Transport = @Sendable (URLRequest) async throws -> Data

    /// Isolated map render state read only by `LiveBusRoutesLayer` and `LiveBusMarkersLayer` (never read by sheets).
    let render = BusRenderState()

    // MARK: Journey / line watch state (Journey / Go / LineSheet — supports primary + alternative bus lines)
    private typealias ResolvedLine = BusSnapshot.Line
    typealias Approach = BusSnapshot.Approach

    private(set) var watch: BusWatch?
    private(set) var route: TfLBuses.Route?
    /// The stop you're watching from, and where you'd get off (primary line).
    private(set) var stopIndex: Int?
    private(set) var endIndex: Int?
    /// Resolved TfL routes for all watched lines (primary + acceptable alternatives), keyed by `lineID`.
    private var resolvedLines: [String: ResolvedLine] = [:]
    private(set) var predictions: [TfLBuses.Prediction] = []
    /// When TfL last answered about each of them.
    private var lineAnswers: [String: Date] = [:]
    private(set) var updatedAt: Date?
    private(set) var problem: String?
    private(set) var now = Date.now

    // MARK: Whole-stop watch state (StopSheet)
    private(set) var stopWatch: BusStopWatch?
    private(set) var stopArrivals: [TfLBusStops.StopArrival] = []
    private(set) var stopApproaches: [StopApproach] = []
    /// Snapshot of the currently selected vehicle for `StopSheet`'s banner (updated on UI ticks,
    /// keeping `StopSheet` isolated from `render.buses`).
    private(set) var selectedBus: BusRenderState.Bus?
    /// Coordinates to frame once buses first land for a `(stop, filter)` key (read by `StopSheet`).
    private(set) var stopFraming: StopFraming?
    /// Vehicle tapped on the map or in the sheet, highlighted for emphasis.
    var selectedVehicleID: String? {
        didSet { syncSelectedBus() }
    }
    /// The bus a route or Go is going for: drawn even while it waits to start behind another.
    @ObservationIgnored var yours: String?

    struct StopFraming: Equatable, Sendable {
        var key: String
        var targets: [Coordinate]
    }

    /// Live times for the rides on a route's page and in the results, apart from what the map follows.
    let rides: RideTimes
    /// TfL's answers, shared by both.
    private let feed: TfLBusFeed
    /// Resolved active routes for the current `stopWatch`, keyed by `"\(lineID)|\(direction)"`.
    private var activeStopRoutes: [String: (route: TfLBuses.Route, stopIndex: Int, lineName: String)] = [:]
    /// Latest predictions for vehicles in `stopWatch` mode.
    private var stopPredictions: [TfLBuses.Prediction] = []
    /// Freshness timestamp for `stopArrivals` so switching route chips reuses fresh stop arrivals.
    private var stopArrivalsFetched: (stopID: String, at: Date)?
    /// Short-lived cache of per-line arrivals (`Line/{id}/Arrivals`) so chip toggling doesn't refetch.
    private var cachedLineArrivals: [String: (at: Date, predictions: [TfLBuses.Prediction])] = [:]
    /// Short-lived cache of all-lines vehicle predictions per stop.
    private var cachedStopVehicles: (stopID: String, at: Date, predictions: [TfLBuses.Prediction])?
    private var lastObservedAt: Date?
    /// Vehicle tapped while untracked in "All" mode, carried across the switch to its route filter
    /// so the rider's selection isn't wiped while the line loads.
    private var pendingSelection: (stopID: String, lineID: String, vehicleID: String)?
    private var motion = BusMotionTracker()
    private let clock: @Sendable () -> Date
    private let sleeper: @Sendable (TimeInterval) async -> Void

    static let refreshEvery: TimeInterval = 30
    /// Background polling interval during an active Go bus leg (well inside TfL's budget).
    static let backgroundRefreshEvery: TimeInterval = 45
    /// Match TfL's 30-second cache window on failures too, avoiding rapid retry loops during outages.
    static let retryAfterFailure: TimeInterval = 30
    /// Predictions older than this are treated as stale so Go falls back to the timetable instead
    /// of trusting frozen pre-lock estimates.
    static let maxFreshness = BusSnapshot.maxFreshness
    /// Linear-animated motion tick while browsing stops/lines (smooth & light on CPU/battery).
    static let browseTickSeconds: TimeInterval = 0.8
    /// Calmer motion tick during Go trips to conserve battery over long journeys.
    static let goTickSeconds: TimeInterval = 1.6
    /// Sheet text refresh cadence (minutes & stop names don't need sub-second ticks).
    static let uiTickInterval: TimeInterval = 5
    private var lastBackgroundAttempt: Date?
    private var backgroundRefreshing = false
    private var foregroundSingleLineRunning = false
    /// Shared time-only arrivals throttle across foreground map polling, Go's background poller,
    /// and watch upgrades (e.g. `244` -> `244 + 380`), so upgrading or foregrounding never sends
    /// two TfL arrivals requests inside 30 seconds.
    private var arrivalsInFlight = false
    private var lastArrivalsAttempt: Date?
    /// Per-line route resolution throttle so transient lookup failures retry on later poll cycles
    /// without hammering TfL, while lines whose cached routes genuinely don't match aren't re-checked.
    private var lastResolveAttemptByLine: [String: Date] = [:]
    private var permanentlyUnmatchedLines: Set<String> = []

    /// Preserves a tapped vehicle ID when `StopSheet` switches to its route filter to bring an
    /// untracked bus onto the map.
    func focusVehicleOnRouteSwitch(_ vehicleID: String, stopID: String, lineID: String) {
        pendingSelection = (stopID, lineID, vehicleID)
        selectedVehicleID = vehicleID
    }

    init(
        transport: @escaping Transport = { try await HTTP.data(for: $0) },
        budget: TfLRequestBudget = .shared,
        clock: @escaping @Sendable () -> Date = { .now },
        sleeper: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) {
        let feed = TfLBusFeed(transport: transport, budget: budget, clock: clock)
        self.feed = feed
        self.rides = RideTimes(feed: feed, clock: clock)
        self.clock = clock
        self.sleeper = sleeper
        self.now = clock()
    }

    var buses: [TfLBuses.Bus] { buses(at: now) }

    /// Every bus across all watched lines (primary + acceptable alternatives) evaluated at `queryNow`.
    func buses(at queryNow: Date) -> [TfLBuses.Bus] {
        guard let watch else { return [] }
        var seen = Set<String>()
        var all: [TfLBuses.Bus] = []
        for watched in watch.allLines {
            // One line's times gone old while another's were kept up say nothing about where its buses are.
            guard let resolved = resolvedLines[watched.lineID], isFresh(watched.lineID, at: queryNow) || !isFresh(at: queryNow) else { continue }
            for var bus in TfLBuses.buses(on: resolved.route, from: predictions, at: queryNow, observedAt: lineAnswers[watched.lineID] ?? lastObservedAt)
            where seen.insert(bus.id).inserted {
                bus.lineID = watched.lineID
                bus.lineName = watched.lineName
                all.append(bus)
            }
        }
        return all
    }

    /// Whether the current watch snapshot is fresh enough at `queryNow` to drive Go's timing.
    func isFresh(at queryNow: Date) -> Bool {
        guard let updatedAt else { return false }
        return queryNow.timeIntervalSince(updatedAt) <= Self.maxFreshness
    }

    /// The same for one line of it.
    private func isFresh(_ lineID: String, at queryNow: Date) -> Bool {
        lineAnswers[lineID].map { queryNow.timeIntervalSince($0) <= Self.maxFreshness } ?? isFresh(at: queryNow)
    }

    /// What the map's own watch knows, as the plain values every answer is worked out from.
    private var snapshot: BusSnapshot? {
        watch.map {
            var snapshot = BusSnapshot(watch: $0, lines: resolvedLines, predictions: predictions)
            snapshot.answered = lineAnswers
            return snapshot
        }
    }

    /// What TfL last said about a ride's buses, from the map's watch or the page's, whichever is newer.
    func snapshot(for ride: Leg, at queryNow: Date) -> BusSnapshot? {
        guard let watch = BusWatch(leg: ride) else { return nil }
        let own = snapshot.flatMap { $0.watch.samePrimary(as: watch) ? $0 : nil }
        return [own, rides.snapshot(watch)].compactMap { $0 }
            .filter { $0.isFresh(at: queryNow) && !$0.lines.isEmpty }
            .max { ($0.updatedAt ?? .distantPast, $0.lines.count) < ($1.updatedAt ?? .distantPast, $1.lines.count) }
    }

    struct StopApproach: Identifiable, Hashable, Sendable {
        var arrival: TfLBusStops.StopArrival
        var coordinate: Coordinate?
        var stopsAway: Int?
        var nearStop: String?
        var waiting: Bool = false

        var id: String { arrival.id }
    }

    /// Of the buses still to start, only the one about to: the rest would pile up at the first stop.
    /// Those `kept`, yours and one you've tapped, are there whatever they're doing.
    static func filterDrawn(_ all: [TfLBuses.Bus], on route: TfLBuses.Route?, at now: Date, kept: Set<String> = []) -> [TfLBuses.Bus] {
        guard let route, !route.stops.isEmpty else { return [] }
        let startTime: (TfLBuses.Bus) -> Date = { bus in
            if route.stops.indices.contains(bus.nextStop), let due = bus.due[route.stops[bus.nextStop].id] {
                return due
            }
            return bus.due[route.stops[0].id] ?? .distantFuture
        }
        let leaving = all.filter(\.waiting).min { startTime($0) < startTime($1) }
        return all.filter {
            !$0.waiting
                || kept.contains($0.id)
                || ($0.id == leaving?.id && startTime($0) < now.addingTimeInterval(10 * 60))
        }
    }

    /// Buses still to reach your stop across all acceptable lines, soonest first.
    var approaching: [Approach] { approaching(at: now) }

    func approaching(at queryNow: Date) -> [Approach] { snapshot?.approaching(at: queryNow) ?? [] }

    /// A ride's departures from TfL's live times, with the timetable's after them (`merging`),
    /// across the planned bus line and any others you could take. The planned one is `pick` while
    /// it's still coming, else the one the plan means. Nil when nobody is following this ride's buses, what they
    /// know is old, or TfL has no bus coming: the timetable stands.
    func board(for ride: Leg, timetable: DepartureBoard?, pick: DeparturePick? = nil, at queryNow: Date? = nil) -> DepartureBoard? {
        let moment = queryNow ?? now
        guard let live = snapshot(for: ride, at: moment)?.departures(for: ride, at: moment), !live.isEmpty else { return nil }
        return DepartureBoard.merging(live, for: ride, with: timetable, at: moment).going(for: pick)
    }

    private func resolved(for bus: TfLBuses.Bus) -> ResolvedLine? {
        if !bus.lineID.isEmpty, let entry = resolvedLines[bus.lineID] { return entry }
        if let watch, let primary = resolvedLines[watch.lineID] { return primary }
        return resolvedLines.values.first
    }

    /// When a bus reaches where you get off, if TfL has a time for it there.
    func arrival(of bus: TfLBuses.Bus) -> Date? {
        guard let entry = resolved(for: bus), let end = entry.endIndex else { return nil }
        return bus.due[entry.route.stops[end].id]
    }

    /// Remaining stops and next stop name on TfL's resolved route for a bus you're riding.
    func rideProgress(for bus: TfLBuses.Bus) -> (stopsLeft: Int, nextStopName: String?)? {
        guard let entry = resolved(for: bus), let end = entry.endIndex else { return nil }
        let left = max(0, end - bus.nextStop)
        let name = entry.route.stops.indices.contains(bus.nextStop) ? entry.route.stops[bus.nextStop].name : nil
        return (left, name)
    }

    /// Road path from boarding stop to alighting stop for a specific matched bus.
    func legPath(for bus: TfLBuses.Bus) -> [Coordinate]? {
        guard let entry = resolved(for: bus) else { return nil }
        let slice = entry.route.legPath(from: entry.stopIndex, to: entry.endIndex)
        return slice.count > 1 ? slice : nil
    }

    /// Stop-to-stop road paths for all resolved alternative bus lines on `watch` so boarding
    /// detection works when an alternative bus uses a different street from the primary leg.
    func alternateLegPaths(for watch: BusWatch) -> [(id: String, path: [Coordinate])] {
        guard let current = self.watch, current.samePrimary(as: watch) else { return [] }
        return watch.alternatives.compactMap { alt in
            guard let entry = resolvedLines[alt.lineID] else { return nil }
            let slice = entry.route.legPath(from: entry.stopIndex, to: entry.endIndex)
            return slice.count > 1 ? (alt.lineID, slice) : nil
        }
    }

    /// Distance from `bus` to `coordinate`, using along-route distance ONLY when the rider is
    /// actually close to that bus's road (<= 120 m) so a bus on a parallel street 400 m away never
    /// falsely projects to 0 m.
    private func distanceFromBus(_ bus: TfLBuses.Bus, to coordinate: Coordinate) -> Double {
        let direct = bus.coordinate.distance(to: coordinate)
        if let entry = resolved(for: bus),
           let located = PathProgress.locate(coordinate, on: entry.route.path),
           located.distanceFromPath <= 120,
           let busAlong = bus.alongPath {
            return min(direct, abs(busAlong - located.distanceAlong))
        }
        return direct
    }

    /// Whether `bus` has already passed its resolved boarding stop.
    private func hasDepartedStop(_ bus: TfLBuses.Bus) -> Bool {
        guard let entry = resolved(for: bus) else { return true }
        return bus.nextStop > entry.stopIndex
    }

    /// Matches the TfL bus you're most likely riding across the primary and any acceptable alternative
    /// bus lines using route progress and proximity. Prefers buses that have passed your boarding stop
    /// over ones still approaching it, keeps hysteresis on a bunched corridor to avoid flip-flopping,
    /// and switches away if a previously locked bus diverges onto a parallel road while another
    /// acceptable departed bus is right alongside you.
    func matchBus(for watch: BusWatch, near coordinate: Coordinate?, preferredID: String?, chosenID: String?, at queryNow: Date) -> TfLBuses.Bus? {
        guard let current = self.watch, current.samePrimary(as: watch), isFresh(at: queryNow), !resolvedLines.isEmpty else { return nil }
        let all = buses(at: queryNow).filter { !$0.waiting }
        guard !all.isEmpty else { return nil }

        // Only consider buses plausibly between boarding and alighting (with 1-stop tolerance).
        let eligible = all.filter { bus in
            guard let entry = resolved(for: bus) else { return true }
            if bus.nextStop < max(0, entry.stopIndex - 1) { return false }
            if let end = entry.endIndex, bus.nextStop > end + 1 { return false }
            return true
        }
        let pool = eligible.isEmpty ? all : eligible
        let departed = pool.filter { hasDepartedStop($0) }

        if let preferredID, let locked = pool.first(where: { $0.id == preferredID }) {
            guard let coordinate else { return locked }
            let lockedDist = distanceFromBus(locked, to: coordinate)
            let lockedDeparted = hasDepartedStop(locked)
            let closestDeparted = departed
                .filter { $0.id != locked.id }
                .map { ($0, distanceFromBus($0, to: coordinate)) }
                .min { $0.1 < $1.1 }
            // If locked hasn't even passed the boarding stop yet while another departed bus is
            // right alongside the rider, switch to the departed bus.
            if !lockedDeparted, let other = closestDeparted, other.1 < 180 {
                return other.0
            }
            // Keep locked in a bunched convoy on the same road (<= 220 m), or when no other bus
            // is right beside you (<= 450 m). Switch if locked diverged (> 220 m) while another
            // departed bus is right on top of you (< 120 m).
            if lockedDist <= 220 { return locked }
            if let other = closestDeparted, other.1 < 120, other.1 + 80 < lockedDist {
                return other.0
            }
            if lockedDist <= 450 { return locked }
            if let closer = (departed.isEmpty ? pool : departed)
                .map({ ($0, distanceFromBus($0, to: coordinate)) })
                .filter({ $0.1 < 180 })
                .min(by: { $0.1 < $1.1 })?.0 {
                return closer
            }
            return nil
        }

        if let chosenID, let chosen = pool.first(where: { $0.id == chosenID }) {
            let stopIdx = resolved(for: chosen)?.stopIndex ?? 0
            if let coordinate {
                let chosenDist = distanceFromBus(chosen, to: coordinate)
                let closestDeparted = departed
                    .filter { $0.id != chosen.id }
                    .map { ($0, distanceFromBus($0, to: coordinate)) }
                    .min { $0.1 < $1.1 }
                if chosen.nextStop > stopIdx, chosenDist <= 260 {
                    // Only yield to a different departed bus if chosen is noticeably further away.
                    if let other = closestDeparted, other.1 < 120, chosenDist > 180 {
                        return other.0
                    }
                    return chosen
                }
                // Chosen hasn't reached the stop yet: only fall back to it if no departed bus is nearby.
                if chosen.nextStop >= stopIdx, chosenDist <= 260, (closestDeparted?.1 ?? .infinity) > 260 {
                    return chosen
                }
            } else if chosen.nextStop >= stopIdx {
                return chosen
            }
        }

        guard let coordinate else { return nil }
        if let bestDeparted = departed.map({ ($0, distanceFromBus($0, to: coordinate)) })
            .filter({ $0.1 <= 260 })
            .min(by: { $0.1 < $1.1 })?.0 {
            return bestDeparted
        }
        return pool.map { ($0, distanceFromBus($0, to: coordinate)) }
            .filter { $0.1 <= 260 }
            .min { $0.1 < $1.1 }?.0
    }

    /// Whether a fresh live TfL bus on any acceptable watched route has moved past your boarding stop
    /// and is tracking alongside `coordinate` — corroborating slow-traffic London bus boarding.
    func corroboratingBus(for watch: BusWatch, near coordinate: Coordinate, chosenID: String?, at queryNow: Date) -> TfLBuses.Bus? {
        guard let current = self.watch, current.samePrimary(as: watch), isFresh(at: queryNow), !resolvedLines.isEmpty else { return nil }
        let matched = buses(at: queryNow).compactMap { bus -> (TfLBuses.Bus, Double)? in
            guard !bus.waiting, hasDepartedStop(bus) else { return nil }
            let dist = distanceFromBus(bus, to: coordinate)
            guard dist <= 250 else { return nil }
            let bonus = (chosenID != nil && bus.id == chosenID) ? -60.0 : 0.0
            return (bus, dist + bonus)
        }
        return matched.min { $0.1 < $1.1 }?.0
    }

    /// Background-safe refresh called by Go while the phone is locked so live bus ETAs stay fresh
    /// within TfL's rate budget (at most once every 45 s). Never disrupts a pressed bus stop sheet,
    /// races an active foreground map poller, or bypasses the shared 30 s arrivals throttle on watch upgrades.
    func refreshForGo(_ watch: BusWatch, appKey: String?) async {
        #if DEBUG
        if Demo.offline { return }
        #endif
        guard !backgroundRefreshing, !arrivalsInFlight, !foregroundSingleLineRunning, stopWatch == nil else { return }
        let moment = clock()
        let sameExactWatch = self.watch == watch
        if sameExactWatch {
            if let updated = updatedAt, moment.timeIntervalSince(updated) < Self.backgroundRefreshEvery { return }
            if let last = lastBackgroundAttempt, moment.timeIntervalSince(last) < Self.backgroundRefreshEvery { return }
        }
        backgroundRefreshing = true
        defer { backgroundRefreshing = false }
        switchSingleLineWatch(to: watch, resetSelection: false)
        let resolvedAny = await resolve(watch, appKey: appKey)
        guard !Task.isCancelled, !foregroundSingleLineRunning, self.watch == watch else { return }
        if !predictions.isEmpty {
            publishSingleLineRender(watch: watch, at: clock())
        }
        guard resolvedAny else { return }
        // Enforce shared time-only 30 s arrivals throttle across watch upgrades before stamping
        // `lastBackgroundAttempt`, so a t=1 upgrade still polls as soon as t=30 arrives.
        let nowMoment = clock()
        if let last = lastArrivalsAttempt, nowMoment.timeIntervalSince(last) < Self.refreshEvery { return }
        lastBackgroundAttempt = nowMoment
        _ = await refreshSingleLine(watch, drawsFullRoute: false, tickSeconds: Self.goTickSeconds, appKey: appKey)
    }

    /// Switches `self.watch` cleanly: when upgrading the same leg with newly discovered alternative
    /// lines (e.g. `244` -> `244 + 380`), preserves already-resolved routes, live markers, and the
    /// shared arrivals throttle so buses never flicker out or double-poll TfL.
    private func switchSingleLineWatch(to watch: BusWatch, resetSelection: Bool) {
        guard self.watch != watch else { return }
        let isUpgrade = self.watch?.samePrimary(as: watch) == true
        clearStopModeState()
        self.watch = watch
        if isUpgrade {
            let keep = Set(watch.allLines.map(\.lineID))
            resolvedLines = resolvedLines.filter { keep.contains($0.key) }
            permanentlyUnmatchedLines = permanentlyUnmatchedLines.intersection(keep)
            lastResolveAttemptByLine = lastResolveAttemptByLine.filter { keep.contains($0.key) }
        } else {
            route = nil
            stopIndex = nil
            endIndex = nil
            resolvedLines = [:]
            predictions = []
            lineAnswers = [:]
            updatedAt = nil
            lastObservedAt = nil
            lastArrivalsAttempt = nil
            lastBackgroundAttempt = nil
            lastResolveAttemptByLine = [:]
            permanentlyUnmatchedLines = []
            motion.reset()
            render.clear()
            if resetSelection {
                selectedVehicleID = nil
                selectedBus = nil
            }
        }
    }

    // MARK: Running single-line / multi-bus watch

    /// Runs while the map shows `watch`: finds the route(s), then runs polling concurrently with the
    /// linear-animated motion loop so network latency never freezes moving markers. Transient route
    /// lookup failures retry on later polling cycles while keeping any healthy lines live.
    func run(_ watch: BusWatch, drawsFullRoute: Bool = true, isGoMode: Bool = false, appKey: String?) async {
        #if DEBUG
        if Demo.offline { return }
        #endif
        foregroundSingleLineRunning = true
        defer { foregroundSingleLineRunning = false }
        clearStopModeState()
        switchSingleLineWatch(to: watch, resetSelection: true)
        problem = nil
        let resolvedAny = await resolve(watch, appKey: appKey)
        guard !Task.isCancelled, self.watch == watch else { return }
        if resolvedAny {
            updateSingleLineOverlay(watch: watch, drawsFullRoute: drawsFullRoute)
            if !predictions.isEmpty {
                publishSingleLineRender(watch: watch, at: clock())
            }
        }

        let tickSeconds = isGoMode ? Self.goTickSeconds : Self.browseTickSeconds
        let poller = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.watch == watch {
                let wait = await self.refreshSingleLine(watch, drawsFullRoute: drawsFullRoute, tickSeconds: tickSeconds, appKey: appKey)
                await self.sleeper(wait)
            }
        }
        defer { poller.cancel() }

        var lastUITick = Date.distantPast
        while !Task.isCancelled, self.watch == watch {
            let tick = clock()
            if !predictions.isEmpty, !resolvedLines.isEmpty {
                withAnimation(.linear(duration: tickSeconds)) {
                    publishSingleLineRender(watch: watch, at: tick)
                }
            }
            if tick.timeIntervalSince(lastUITick) >= Self.uiTickInterval {
                now = tick
                render.labelNow = tick
                syncSelectedBus()
                lastUITick = tick
            }
            await sleeper(tickSeconds)
        }
    }

    // MARK: Running whole-stop watch

    /// Runs while a pressed bus stop is open: keeps polling on a concurrent child task so moving
    /// buses glide continuously without pausing during TfL refreshes, and reuses fresh stop arrivals
    /// when toggling route filter chips.
    func runStop(_ stopWatch: BusStopWatch, appKey: String?) async {
        #if DEBUG
        if Demo.offline { return }
        #endif
        let sameStop = self.stopWatch?.stop.id == stopWatch.stop.id
        let sameFilter = self.stopWatch?.selectedLineID == stopWatch.selectedLineID
        clearSingleLineState()
        if !sameStop || !sameFilter {
            self.stopWatch = stopWatch
            if !sameStop {
                stopArrivals = []
                stopApproaches = []
                activeStopRoutes = [:]
                stopPredictions = []
                stopArrivalsFetched = nil
                selectedVehicleID = nil
                selectedBus = nil
                pendingSelection = nil
                stopFraming = nil
                motion.reset()
            } else {
                // Switching filter chip on the same stop: drop incompatible routes immediately so
                // motion ticks never flash buses from the previous filter, while carrying any
                // pending tapped-vehicle selection across the route switch.
                activeStopRoutes = [:]
                if let pending = pendingSelection,
                   pending.stopID == stopWatch.stop.id,
                   pending.lineID == stopWatch.selectedLineID {
                    selectedVehicleID = pending.vehicleID
                } else {
                    selectedVehicleID = nil
                }
                pendingSelection = nil
                selectedBus = nil
                stopFraming = nil
                rebuildStopApproaches(for: stopWatch, at: clock())
            }
            updatedAt = nil
            lastObservedAt = nil
            render.clear()
        }
        problem = nil
        guard stopWatch.stop.isTfL else {
            updatedAt = clock()
            return
        }

        let tickSeconds = Self.browseTickSeconds
        let poller = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.stopWatch == stopWatch {
                let wait = await self.refreshStop(stopWatch, tickSeconds: tickSeconds, appKey: appKey)
                try? await Task.sleep(for: .seconds(wait))
            }
        }
        defer { poller.cancel() }

        var lastUITick = Date.distantPast
        while !Task.isCancelled, self.stopWatch == stopWatch {
            let tick = clock()
            if !activeStopRoutes.isEmpty {
                withAnimation(.linear(duration: tickSeconds)) {
                    publishStopRender(stopWatch: stopWatch, at: tick)
                }
            }
            if tick.timeIntervalSince(lastUITick) >= Self.uiTickInterval {
                now = tick
                render.labelNow = tick
                rebuildStopApproaches(for: stopWatch, at: tick)
                syncSelectedBus()
                lastUITick = tick
            }
            try? await Task.sleep(for: .seconds(tickSeconds))
        }
    }

    func clear() {
        clearSingleLineState()
        clearStopModeState()
        updatedAt = nil
        lastObservedAt = nil
        problem = nil
        motion.reset()
        render.clear()
    }

    private func clearSingleLineState() {
        watch = nil
        route = nil
        stopIndex = nil
        endIndex = nil
        resolvedLines = [:]
        predictions = []
        lineAnswers = [:]
        lastArrivalsAttempt = nil
        lastBackgroundAttempt = nil
        lastResolveAttemptByLine = [:]
        permanentlyUnmatchedLines = []
    }

    private func clearStopModeState() {
        stopWatch = nil
        stopArrivals = []
        stopApproaches = []
        activeStopRoutes = [:]
        stopPredictions = []
        stopArrivalsFetched = nil
        selectedVehicleID = nil
        selectedBus = nil
        pendingSelection = nil
        stopFraming = nil
    }

    // MARK: Selecting vehicles for a busy stop

    /// Picks which approaching vehicles to live-track in "All" mode:
    /// Pass 1 guarantees representation for EVERY distinct approaching `(lineID, direction)` up to
    /// `maxVehicles` (never silently dropping a 7th route while slots remain).
    /// Pass 2 fills any remaining slots with the next soonest buses on those routes.
    static func selectTrackedVehicles(
        from arrivals: [TfLBusStops.StopArrival],
        at now: Date,
        maxVehicles: Int = 10
    ) -> (vehicleIDs: [String], routeKeys: [(lineID: String, direction: String, lineName: String)]) {
        let upcoming = arrivals.filter { $0.expected > now.addingTimeInterval(-20) && $0.expected < now.addingTimeInterval(45 * 60) }
        var chosenRoutes: [(lineID: String, direction: String, lineName: String)] = []
        var chosenRouteSet: Set<String> = []
        var vehicleIDs: [String] = []
        var vehicleSet: Set<String> = []

        // Pass 1: soonest bus of every distinct approaching route, up to maxVehicles.
        for arrival in upcoming {
            guard vehicleIDs.count < maxVehicles else { break }
            let rKey = "\(arrival.lineID)|\(arrival.direction)"
            guard chosenRouteSet.insert(rKey).inserted else { continue }
            chosenRoutes.append((arrival.lineID, arrival.direction, arrival.lineName))
            if vehicleSet.insert(arrival.vehicleID).inserted {
                vehicleIDs.append(arrival.vehicleID)
            }
        }

        // Pass 2: fill remaining vehicle slots with the next soonest buses on those routes.
        for arrival in upcoming where vehicleIDs.count < maxVehicles {
            let rKey = "\(arrival.lineID)|\(arrival.direction)"
            guard chosenRouteSet.contains(rKey), vehicleSet.insert(arrival.vehicleID).inserted else { continue }
            vehicleIDs.append(arrival.vehicleID)
        }

        return (vehicleIDs, chosenRoutes)
    }

    // MARK: Fetching & resolving

    /// Resolves any watched lines not yet in `resolvedLines`, up to four at a time, each joining the
    /// others as it's found. A line whose routes TfL couldn't give waits `refreshEvery` (30 s) before
    /// it's asked for again; one cut short (the watch grew, the app was left) is asked for at once,
    /// as the request itself carries on in the feed.
    private func resolve(_ watch: BusWatch, appKey: String?) async -> Bool {
        let moment = clock()
        var waiting = watch.allLines.enumerated().filter { _, item in
            guard resolvedLines[item.lineID] == nil, !permanentlyUnmatchedLines.contains(item.lineID) else { return false }
            guard !feed.knowsRoute(item.lineID), let lastAttempt = lastResolveAttemptByLine[item.lineID] else { return true }
            return moment.timeIntervalSince(lastAttempt) >= Self.refreshEvery
        }[...]
        await withTaskGroup(of: Void.self) { group in
            func next() {
                guard let (_, item) = waiting.popFirst() else { return }
                group.addTask { await self.resolve(item, of: watch, at: moment, appKey: appKey) }
            }
            for _ in 0..<4 { next() }
            while await group.next() != nil { next() }
        }
        guard !Task.isCancelled, self.watch == watch else { return false }
        if let primary = resolvedLines[watch.lineID] ?? watch.allLines.lazy.compactMap({ self.resolvedLines[$0.lineID] }).first {
            route = primary.route
            stopIndex = primary.stopIndex
            endIndex = primary.endIndex
        }
        guard !resolvedLines.isEmpty else {
            problem = !permanentlyUnmatchedLines.isEmpty ? "Couldn't find this stop on TfL's route for the line."
                : feed.remaining(appKey: appKey) == 0 ? "Live buses will show in a moment." : "TfL has no live times for this line."
            return false
        }
        return true
    }

    private func resolve(_ item: BusWatch.WatchedLine, of watch: BusWatch, at moment: Date, appKey: String?) async {
        let found = await feed.bothWays(item.lineID, appKey: appKey)
        guard !Task.isCancelled, self.watch == watch else { return }
        // With one way missing, a stop that isn't found (or is across the road, for a line opened
        // from a stop with nowhere to get off) may be on the other: it's looked up again.
        if let match = BusWatch.resolve(item, for: watch, in: found.routes), found.complete || match.end != nil {
            resolvedLines[item.lineID] = ResolvedLine(line: item, route: match.route, stopIndex: match.stop, endIndex: match.end)
        } else if found.complete, !found.routes.isEmpty {
            permanentlyUnmatchedLines.insert(item.lineID)
        } else {
            lastResolveAttemptByLine[item.lineID] = moment
        }
    }

    private func routesForBothDirections(lineID: String, appKey: String?) async -> [TfLBuses.Route] {
        await feed.bothWays(lineID, appKey: appKey).routes
    }

    private func fetchRoutes(lineID: String, direction: String, appKey: String?) async -> [TfLBuses.Route] {
        await feed.route(lineID, direction, appKey: appKey) ?? []
    }

    /// Returns the delay before the next poll (30 s on success, 30 s on failure).
    /// Retries any transiently unresolved lines on budgeted polling cycles, then fetches all resolved
    /// lines in ONE batched TfL Countdown request under the shared time-only 30 s throttle.
    private func refreshSingleLine(_ watch: BusWatch, drawsFullRoute: Bool, tickSeconds: TimeInterval, appKey: String?) async -> TimeInterval {
        let attemptAt = clock()
        if arrivalsInFlight { return Self.refreshEvery }
        if let last = lastArrivalsAttempt {
            let elapsed = attemptAt.timeIntervalSince(last)
            if elapsed < Self.refreshEvery {
                // Not asked again yet, but an answer may be in since: a page following the same ride
                // asked, or this did and was cut short before it could use it.
                let known = watch.allLines.map(\.lineID).filter { resolvedLines[$0] != nil }
                if let answer = await feed.settled(known), !Task.isCancelled, self.watch == watch,
                   updatedAt.map({ answer.at > $0 }) ?? true {
                    take(answer, for: watch, tickSeconds: tickSeconds)
                }
                return max(1, Self.refreshEvery - elapsed)
            }
        }
        // Retry any watched line whose route lookup transiently failed on an earlier cycle.
        let beforeResolvedCount = resolvedLines.count
        let hasPendingRetry = watch.allLines.contains { item in
            resolvedLines[item.lineID] == nil
                && !permanentlyUnmatchedLines.contains(item.lineID)
                && (lastResolveAttemptByLine[item.lineID].map { attemptAt.timeIntervalSince($0) >= Self.refreshEvery } ?? true)
        }
        if hasPendingRetry {
            _ = await resolve(watch, appKey: appKey)
            guard !Task.isCancelled, self.watch == watch else { return Self.refreshEvery }
            if resolvedLines.count != beforeResolvedCount {
                updateSingleLineOverlay(watch: watch, drawsFullRoute: drawsFullRoute)
            }
        }
        let lineIDs = watch.allLines.map(\.lineID).filter { resolvedLines[$0] != nil }
        guard !lineIDs.isEmpty else { return Self.retryAfterFailure }
        arrivalsInFlight = true
        lastArrivalsAttempt = clock()
        defer { arrivalsInFlight = false }
        do {
            let answer = try await feed.arrivals(lineIDs, appKey: appKey)
            guard !Task.isCancelled, self.watch == watch else { return Self.refreshEvery }
            take(answer, for: watch, tickSeconds: tickSeconds)
            // Someone else's answer may be a few seconds old already: ask again when it's due.
            return max(1, Self.refreshEvery - clock().timeIntervalSince(answer.at))
        } catch {
            guard !Task.isCancelled, self.watch == watch else { return Self.refreshEvery }
            // Always record the error so once existing ETAs expire during an outage, the UI shows
            // the outage message rather than claiming "No buses on the way".
            problem = error is TfLBusFeed.BudgetExhausted ? "Live buses will show in a moment." : "Couldn't reach TfL for live buses."
            return Self.retryAfterFailure
        }
    }

    /// New times from TfL: keeps the ones just passed, and moves the markers on to them.
    private func take(_ answer: TfLBusFeed.Arrivals, for watch: BusWatch, tickSeconds: TimeInterval) {
        let now = clock()
        // A line it couldn't be asked about keeps the times it had.
        let others = predictions.filter { !$0.lineID.isEmpty && answer.answered[$0.lineID] == nil }
        predictions = BusSnapshot.merged(answer.predictions + others, over: predictions, at: now)
        lineAnswers.merge(answer.answered) { $1 }
        updatedAt = answer.at
        lastObservedAt = answer.at
        lastArrivalsAttempt = answer.at
        problem = nil
        self.now = now
        render.labelNow = now
        if render.buses.isEmpty {
            publishSingleLineRender(watch: watch, at: now)
        } else {
            withAnimation(.linear(duration: tickSeconds)) {
                publishSingleLineRender(watch: watch, at: now)
            }
        }
    }

    /// Returns the delay before the next poll (30 s on success, 10 s on partial/total failure).
    private func refreshStop(_ stopWatch: BusStopWatch, tickSeconds: TimeInterval, appKey: String?) async -> TimeInterval {
        let stop = stopWatch.stop
        let startNow = clock()

        // Reuse fresh StopPoint arrivals when the user toggles route chips on the same stop.
        let freshArrivals: [TfLBusStops.StopArrival]
        if let fetched = stopArrivalsFetched, fetched.stopID == stop.id,
           startNow.timeIntervalSince(fetched.at) < Self.refreshEvery {
            freshArrivals = stopArrivals
        } else {
            do {
                let arrivalData = try await feed.data(for: TfLBusStops.stopArrivalsRequest(stop.id, appKey: appKey), appKey: appKey)
                let parsed = try TfLBusStops.parseStopArrivals(arrivalData)
                guard !Task.isCancelled, self.stopWatch == stopWatch else { return Self.refreshEvery }
                freshArrivals = parsed
                stopArrivals = parsed
                stopArrivalsFetched = (stop.id, clock())
                problem = nil
                // Publish live countdown rows immediately (<300 ms) while routes & positions load.
                let tick = clock()
                now = tick
                rebuildStopApproaches(for: stopWatch, at: tick)
            } catch {
                guard !Task.isCancelled, self.stopWatch == stopWatch else { return Self.refreshEvery }
                // Always record the outage even while older arrivals remain in memory; the sheet
                // displays valid rows first and transitions to this message once they expire.
                problem = error is TfLBusFeed.BudgetExhausted ? "Live buses will show in a moment." : "Couldn't reach TfL for live buses."
                return Self.retryAfterFailure
            }
        }

        let now = clock()
        let feedSucceeded: Bool
        if let focusedLine = stopWatch.selectedLineID {
            feedSucceeded = await refreshStopSingleLine(stop: stop, lineID: focusedLine, arrivals: freshArrivals, appKey: appKey, now: now)
        } else {
            feedSucceeded = await refreshStopAllLines(stop: stop, arrivals: freshArrivals, appKey: appKey, now: now)
        }
        guard !Task.isCancelled, self.stopWatch == stopWatch else { return Self.refreshEvery }

        let finishNow = clock()
        updatedAt = finishNow
        if feedSucceeded { lastObservedAt = finishNow }
        updateStopOverlays(stopWatch: stopWatch)
        if render.buses.isEmpty {
            publishStopRender(stopWatch: stopWatch, at: finishNow)
        } else {
            withAnimation(.linear(duration: tickSeconds)) {
                publishStopRender(stopWatch: stopWatch, at: finishNow)
            }
        }
        self.now = finishNow
        render.labelNow = finishNow
        rebuildStopApproaches(for: stopWatch, at: finishNow)
        syncSelectedBus()
        publishStopFramingIfNeeded(for: stopWatch)
        return feedSucceeded ? Self.refreshEvery : Self.retryAfterFailure
    }

    /// Focused single-line mode inside a pressed stop: fetches full route + all buses on that line.
    /// Returns false if the arrivals fetch failed (preserving last known live markers).
    private func refreshStopSingleLine(stop: BusStop, lineID: String, arrivals: [TfLBusStops.StopArrival], appKey: String?, now: Date) async -> Bool {
        let displayName = arrivals.first { $0.lineID == lineID }?.lineName
            ?? stop.lines.first { TfLBuses.lineID($0) == lineID }
            ?? lineID.uppercased()
        let hintDir = arrivals.first { $0.lineID == lineID && !$0.direction.isEmpty }?.direction

        let candidates: [TfLBuses.Route]
        if let hintDir {
            let directed = await fetchRoutes(lineID: lineID, direction: hintDir, appKey: appKey)
            candidates = directed.isEmpty ? await routesForBothDirections(lineID: lineID, appKey: appKey) : directed
        } else {
            candidates = await routesForBothDirections(lineID: lineID, appKey: appKey)
        }

        let fresh: [TfLBuses.Prediction]?
        if let cached = cachedLineArrivals[lineID], now.timeIntervalSince(cached.at) < Self.refreshEvery {
            fresh = cached.predictions
        } else {
            fresh = await fetchPredictions(TfLBuses.arrivalsRequest(lineID, appKey: appKey), appKey: appKey)
            if let fresh {
                cachedLineArrivals[lineID] = (now, fresh)
            }
        }
        guard !Task.isCancelled, self.stopWatch?.stop.id == stop.id, self.stopWatch?.selectedLineID == lineID else { return false }

        if let matched = Self.matchRoute(for: stop, in: candidates) {
            let key = "\(lineID)|\(matched.route.direction)"
            activeStopRoutes = [key: (matched.route, matched.stopIndex, displayName)]
        }
        // Only overwrite predictions on a successful fetch (an empty array [] is valid; nil is an error).
        if let fresh {
            mergeStopPredictions(fresh, now: now)
            return true
        }
        return false
    }

    /// All-lines mode inside a pressed stop: fetches `Vehicle/{ids}/Arrivals` in one compact call
    /// plus only uncached route sequences for those approaching buses.
    /// Returns false if the vehicle feed failed (preserving last known live markers).
    private func refreshStopAllLines(stop: BusStop, arrivals: [TfLBusStops.StopArrival], appKey: String?, now: Date) async -> Bool {
        let plan = Self.selectTrackedVehicles(from: arrivals, at: now)
        guard !plan.vehicleIDs.isEmpty else {
            activeStopRoutes = [:]
            stopPredictions = []
            return true
        }

        // Reuse fresh vehicle predictions if returning to "All" within the 30 s window.
        let fresh: [TfLBuses.Prediction]?
        if let cached = cachedStopVehicles, cached.stopID == stop.id, now.timeIntervalSince(cached.at) < Self.refreshEvery {
            fresh = cached.predictions
        } else if let req = TfLBusStops.vehicleArrivalsRequest(plan.vehicleIDs, appKey: appKey) {
            fresh = await fetchPredictions(req, appKey: appKey)
            if let fresh {
                cachedStopVehicles = (stop.id, now, fresh)
            }
        } else {
            fresh = []
        }

        var resolved: [String: (route: TfLBuses.Route, stopIndex: Int, lineName: String)] = [:]
        for item in plan.routeKeys {
            guard !Task.isCancelled, self.stopWatch?.stop.id == stop.id, self.stopWatch?.selectedLineID == nil else { return false }
            let key = "\(item.lineID)|\(item.direction)"
            if let existing = activeStopRoutes[key] {
                resolved[key] = existing
                continue
            }
            let candidates: [TfLBuses.Route]
            if !item.direction.isEmpty {
                let direct = await fetchRoutes(lineID: item.lineID, direction: item.direction, appKey: appKey)
                candidates = direct.isEmpty ? await routesForBothDirections(lineID: item.lineID, appKey: appKey) : direct
            } else {
                candidates = await routesForBothDirections(lineID: item.lineID, appKey: appKey)
            }
            if let matched = Self.matchRoute(for: stop, in: candidates) {
                let resolvedKey = "\(item.lineID)|\(matched.route.direction)"
                resolved[resolvedKey] = (matched.route, matched.stopIndex, item.lineName)
            }
        }

        guard !Task.isCancelled, self.stopWatch?.stop.id == stop.id, self.stopWatch?.selectedLineID == nil else { return false }
        if !resolved.isEmpty {
            activeStopRoutes = resolved
        }
        if let fresh {
            mergeStopPredictions(fresh, now: now)
            return true
        }
        return false
    }

    private func fetchPredictions(_ request: URLRequest, appKey: String?) async -> [TfLBuses.Prediction]? {
        do {
            let data = try await feed.data(for: request, appKey: appKey)
            return try await TfLBusFeed.parseArrivals(data)
        } catch {
            return nil
        }
    }

    private func mergeStopPredictions(_ fresh: [TfLBuses.Prediction], now: Date) {
        let current = Set(fresh.map { "\($0.vehicleID)|\($0.stopID)" })
        let passed = stopPredictions.filter { $0.expected <= now && $0.expected > now.addingTimeInterval(-300)
            && !current.contains("\($0.vehicleID)|\($0.stopID)") }
        stopPredictions = fresh + passed
    }

    /// Finds the route sequence calling at `stop` (exact NaPTAN id first, else closest stop within 120 m).
    nonisolated static func matchRoute(for stop: BusStop, in candidates: [TfLBuses.Route]) -> (route: TfLBuses.Route, stopIndex: Int)? {
        if let exact = candidates.compactMap({ r -> (TfLBuses.Route, Int)? in
            r.index(of: stop.id).map { (r, $0) }
        }).first {
            return exact
        }
        return candidates.compactMap { r -> (TfLBuses.Route, Int, Double)? in
            guard let near = r.nearestStop(to: stop.coordinate, within: 120) else { return nil }
            let penalty = near.index == r.stops.count - 1 ? 200.0 : 0.0
            return (r, near.index, near.distance + penalty)
        }
        .min { $0.2 < $1.2 }
        .map { ($0.0, $0.1) }
    }

    // MARK: Rendering & smooth motion publishing

    private func updateSingleLineOverlay(watch: BusWatch, drawsFullRoute: Bool) {
        var overlays: [BusRenderState.RouteOverlay] = []
        for (index, item) in watch.allLines.enumerated() {
            guard let entry = resolvedLines[item.lineID] else { continue }
            let color = item.color ?? LineColors.color(line: item.lineName, mode: .bus)
            if drawsFullRoute && index == 0 {
                overlays.append(BusRenderState.RouteOverlay(
                    id: "line-\(item.lineID)-\(entry.route.direction)",
                    coordinates: entry.route.path, color: color, dashed: false
                ))
            } else {
                let approach = entry.route.approachPath(to: entry.stopIndex, stopsBack: index == 0 ? 12 : 8)
                if approach.count > 1 {
                    overlays.append(BusRenderState.RouteOverlay(
                        id: "approach-\(item.lineID)-\(entry.route.direction)",
                        coordinates: approach, color: color, dashed: true
                    ))
                }
            }
        }
        render.polylines = overlays
    }

    private func updateStopOverlays(stopWatch: BusStopWatch) {
        let busRed = LineColors.color(line: nil, mode: .bus)
        if stopWatch.selectedLineID != nil {
            render.polylines = activeStopRoutes.map { key, entry in
                BusRenderState.RouteOverlay(id: "stop-line-\(key)", coordinates: entry.route.path, color: busRed, dashed: false)
            }
        } else {
            render.polylines = activeStopRoutes.compactMap { key, entry in
                let approach = entry.route.approachPath(to: entry.stopIndex, stopsBack: 8)
                guard approach.count > 1 else { return nil }
                return BusRenderState.RouteOverlay(id: "stop-approach-\(key)", coordinates: approach, color: busRed, dashed: true)
            }
        }
    }

    private func publishSingleLineRender(watch: BusWatch, at tick: Date) {
        guard self.watch == watch, !resolvedLines.isEmpty else {
            if self.watch == watch { render.buses = [] }
            return
        }
        let age = lastObservedAt.map { tick.timeIntervalSince($0) } ?? 0
        guard age <= Self.maxFreshness else { return render.hold(for: age) }
        render.isStale = false
        var rendered: [BusRenderState.Bus] = []
        var seen = Set<String>()
        let multi = watch.isMultiLine
        let known = snapshot
        let kept = Set([selectedVehicleID, yours].compactMap { $0 })

        for item in watch.allLines {
            guard let entry = resolvedLines[item.lineID], isFresh(item.lineID, at: tick) else { continue }
            let observedAt = lineAnswers[item.lineID] ?? lastObservedAt
            // Due since TfL's last answer, by our clock alone: at the stop until TfL says it has left.
            let placedAt = max(observedAt ?? tick, tick.addingTimeInterval(-TripTimeline.catchGrace))
            let boardingID = entry.route.stops[entry.stopIndex].id
            let stop = entry.route.stops[entry.stopIndex]
            let calls = BusReach.Stop(stop.coordinate, platform: stop.letter)
            let held = placedAt >= tick ? [:] : Dictionary(
                TfLBuses.buses(on: entry.route, from: predictions, at: placedAt, observedAt: observedAt)
                    .filter { $0.nextStop <= entry.stopIndex && $0.due[boardingID].map { $0 <= tick } ?? false }
                    .map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let rawAll = TfLBuses.buses(on: entry.route, from: predictions, at: tick, observedAt: observedAt).map { held[$0.id] ?? $0 }
            // On multi-bus journey watches, show buses approaching your stop (or currently on your leg
            // / selected) so distant buses miles past your destination don't clutter the map.
            let candidate = multi
                ? rawAll.filter { $0.nextStop <= (entry.endIndex ?? entry.stopIndex) + 1 || kept.contains($0.id) }
                : rawAll
            let raw = Self.filterDrawn(candidate, on: entry.route, at: tick, kept: kept)
            let routeKey = "\(item.lineID)|\(entry.route.direction)"
            let color = item.color ?? LineColors.color(line: item.lineName, mode: .bus)

            for rawBus in raw where seen.insert(rawBus.id).inserted {
                let bus = motion.smooth(rawBus, on: entry.route, routeKey: routeKey, at: tick)
                // One that turns before your stop off isn't one of yours coming, so it says no time.
                let due: Date? = if bus.nextStop <= entry.stopIndex, let d = bus.due[boardingID], d > tick.addingTimeInterval(-TripTimeline.catchGrace),
                                    !(known?.finishesShort(rawBus, on: entry) ?? false) {
                    d
                } else {
                    nil
                }
                let away = due != nil ? max(0, entry.stopIndex - bus.nextStop) : nil
                let near = entry.route.stops.indices.contains(bus.nextStop) ? entry.route.stops[bus.nextStop].name : nil
                rendered.append(BusRenderState.Bus(
                    id: bus.id, lineID: item.lineID, lineName: item.lineName, color: color,
                    coordinate: bus.coordinate, heading: bus.heading, destination: bus.destination,
                    dueAtStop: due, stopsAway: away, nearStop: near, waiting: bus.waiting, stop: calls
                ))
            }
        }
        rendered.sort { ($0.dueAtStop ?? .distantFuture) < ($1.dueAtStop ?? .distantFuture) }
        motion.prune(keeping: Set(rendered.map(\.id)))
        render.buses = rendered
    }

    private func publishStopRender(stopWatch: BusStopWatch, at tick: Date) {
        guard self.stopWatch == stopWatch else { return }
        guard !activeStopRoutes.isEmpty else {
            render.buses = []
            return
        }
        let age = lastObservedAt.map { tick.timeIntervalSince($0) } ?? 0
        guard age <= Self.maxFreshness else { return render.hold(for: age) }
        render.isStale = false
        let busRed = LineColors.color(line: nil, mode: .bus)
        let arrivalsByVehicle = Dictionary(grouping: stopArrivals, by: \.vehicleID)
        let kept = Set([selectedVehicleID].compactMap { $0 })
        var rendered: [BusRenderState.Bus] = []
        var seen = Set<String>()

        for (routeKey, entry) in activeStopRoutes {
            let stopID = entry.route.stops[entry.stopIndex].id
            let rawBuses = TfLBuses.buses(on: entry.route, from: stopPredictions, at: tick, observedAt: lastObservedAt)
            let filtered: [TfLBuses.Bus]
            if stopWatch.selectedLineID != nil {
                filtered = Self.filterDrawn(rawBuses, on: entry.route, at: tick, kept: kept)
            } else {
                // In All-lines mode show buses approaching this stop (not already passed).
                filtered = Self.filterDrawn(rawBuses.filter { $0.nextStop <= entry.stopIndex },
                                            on: entry.route, at: tick, kept: kept)
            }
            for rawBus in filtered where seen.insert(rawBus.id).inserted {
                let bus = motion.smooth(rawBus, on: entry.route, routeKey: routeKey, at: tick)
                let fallbackDue = arrivalsByVehicle[bus.id]?.first { $0.lineID == entry.route.lineID }?.expected
                let due = bus.nextStop <= entry.stopIndex ? (bus.due[stopID] ?? fallbackDue) : nil
                let validDue = due.flatMap { $0 > tick.addingTimeInterval(-20) ? $0 : nil }
                let away = validDue != nil ? max(0, entry.stopIndex - bus.nextStop) : nil
                let near = entry.route.stops.indices.contains(bus.nextStop) ? entry.route.stops[bus.nextStop].name : nil
                rendered.append(BusRenderState.Bus(
                    id: bus.id, lineID: entry.route.lineID, lineName: entry.lineName, color: busRed,
                    coordinate: bus.coordinate, heading: bus.heading, destination: bus.destination,
                    dueAtStop: validDue, stopsAway: away, nearStop: near, waiting: bus.waiting
                ))
            }
        }
        rendered.sort { ($0.dueAtStop ?? .distantFuture) < ($1.dueAtStop ?? .distantFuture) }
        motion.prune(keeping: Set(rendered.map(\.id)))
        render.buses = rendered
    }

    private func rebuildStopApproaches(for stopWatch: BusStopWatch, at tick: Date) {
        guard self.stopWatch == stopWatch else { return }
        let busByID = Dictionary(render.buses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let filtered = stopArrivals.filter { arrival in
            arrival.expected > tick.addingTimeInterval(-20)
                && (stopWatch.selectedLineID == nil || arrival.lineID == stopWatch.selectedLineID)
        }
        stopApproaches = filtered.map { arrival in
            let live = busByID[arrival.vehicleID]
            return StopApproach(
                arrival: arrival,
                coordinate: live?.coordinate,
                stopsAway: live?.stopsAway,
                nearStop: live?.nearStop,
                waiting: live?.waiting ?? false
            )
        }
    }

    private func syncSelectedBus() {
        guard let id = selectedVehicleID else {
            if selectedBus != nil { selectedBus = nil }
            return
        }
        let next = render.buses.first { $0.id == id }
        if selectedBus != next { selectedBus = next }
    }

    private func publishStopFramingIfNeeded(for stopWatch: BusStopWatch) {
        let key = "\(stopWatch.stop.id)|\(stopWatch.selectedLineID ?? "all")"
        guard stopFraming?.key != key else { return }
        if let selectedID = selectedVehicleID, let chosen = render.buses.first(where: { $0.id == selectedID }) {
            stopFraming = StopFraming(key: key, targets: [stopWatch.stop.coordinate, chosen.coordinate])
            return
        }
        let candidates = render.buses
            .filter { $0.dueAtStop != nil && !$0.waiting }
            .sorted { ($0.dueAtStop ?? .distantFuture) < ($1.dueAtStop ?? .distantFuture) }
        guard !candidates.isEmpty else { return }
        let near = candidates.filter { $0.coordinate.distance(to: stopWatch.stop.coordinate) <= 2_500 }.prefix(2)
        let targets: [Coordinate]
        if !near.isEmpty {
            targets = [stopWatch.stop.coordinate] + near.map(\.coordinate)
        } else if let closest = candidates.first, closest.coordinate.distance(to: stopWatch.stop.coordinate) <= 4_000 {
            targets = [stopWatch.stop.coordinate, closest.coordinate]
        } else {
            return
        }
        stopFraming = StopFraming(key: key, targets: targets)
    }
}
