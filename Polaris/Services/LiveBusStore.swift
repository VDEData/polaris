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
         headsign: String? = nil, alternatives: [WatchedLine] = []) {
        self.lineID = lineID
        self.lineName = lineName ?? lineID.uppercased()
        self.color = color
        self.from = from
        self.to = to
        self.headsign = headsign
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
                  headsign: leg.headsign, alternatives: alts)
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

    func clear() {
        buses = []
        polylines = []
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
    private struct ResolvedLine {
        var line: BusWatch.WatchedLine
        var route: TfLBuses.Route
        var stopIndex: Int
        var endIndex: Int?
    }

    private(set) var watch: BusWatch?
    private(set) var route: TfLBuses.Route?
    /// The stop you're watching from, and where you'd get off (primary line).
    private(set) var stopIndex: Int?
    private(set) var endIndex: Int?
    /// Resolved TfL routes for all watched lines (primary + acceptable alternatives), keyed by `lineID`.
    private var resolvedLines: [String: ResolvedLine] = [:]
    private(set) var predictions: [TfLBuses.Prediction] = []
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

    struct StopFraming: Equatable, Sendable {
        var key: String
        var targets: [Coordinate]
    }

    /// Cached TfL routes by `"\(lineID)|\(direction)"` for the lifetime of the app.
    private var routesByKey: [String: [TfLBuses.Route]] = [:]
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
    private let transport: Transport
    private let budget: TfLRequestBudget
    private let clock: @Sendable () -> Date
    private let sleeper: @Sendable (TimeInterval) async -> Void

    static let refreshEvery: TimeInterval = 30
    /// Background polling interval during an active Go bus leg (well inside TfL's budget).
    static let backgroundRefreshEvery: TimeInterval = 45
    /// Match TfL's 30-second cache window on failures too, avoiding rapid retry loops during outages.
    static let retryAfterFailure: TimeInterval = 30
    /// Predictions older than this are treated as stale so Go falls back to the timetable instead
    /// of trusting frozen pre-lock estimates.
    static let maxFreshness: TimeInterval = 120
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
        self.transport = transport
        self.budget = budget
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
            guard let resolved = resolvedLines[watched.lineID] else { continue }
            for var bus in TfLBuses.buses(on: resolved.route, from: predictions, at: queryNow, observedAt: lastObservedAt)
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

    struct Approach: Identifiable, Hashable {
        var bus: TfLBuses.Bus
        var due: Date
        /// 0 when your stop is its next.
        var stopsAway: Int
        /// The stop it's coming up to.
        var near: String
        /// TfL lowercase line id ("380") and display name ("380") for multi-bus summaries.
        var lineID: String = ""
        var lineName: String = ""
        /// Boarding stop details for this line so multi-bus summaries can note when an alternative
        /// leaves from a nearby stop or different stop flag.
        var stopName: String = ""
        var stopLetter: String? = nil
        var stopCoordinate: Coordinate? = nil

        var id: String { bus.id }
    }

    struct StopApproach: Identifiable, Hashable, Sendable {
        var arrival: TfLBusStops.StopArrival
        var coordinate: Coordinate?
        var stopsAway: Int?
        var nearStop: String?
        var waiting: Bool = false

        var id: String { arrival.id }
    }

    /// The buses to draw in journey/line mode: every one on the road, and of those still to start,
    /// only the one about to (the rest would pile up at the first stop). On multi-bus watches,
    /// matches `publishSingleLineRender` by excluding buses already well past your alighting stop.
    var drawn: [TfLBuses.Bus] {
        guard let watch else { return [] }
        let multi = watch.isMultiLine
        var all: [TfLBuses.Bus] = []
        for watched in watch.allLines {
            guard let resolved = resolvedLines[watched.lineID] else { continue }
            let rawAll = TfLBuses.buses(on: resolved.route, from: predictions, at: now, observedAt: lastObservedAt)
            let candidate = multi
                ? rawAll.filter { $0.nextStop <= (resolved.endIndex ?? resolved.stopIndex) + 1 || $0.id == selectedVehicleID }
                : rawAll
            all.append(contentsOf: Self.filterDrawn(candidate, on: resolved.route, at: now, selectedID: selectedVehicleID).map {
                var copy = $0
                copy.lineID = watched.lineID
                copy.lineName = watched.lineName
                return copy
            })
        }
        return all
    }

    private static func filterDrawn(_ all: [TfLBuses.Bus], on route: TfLBuses.Route?, at now: Date, selectedID: String? = nil) -> [TfLBuses.Bus] {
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
                || $0.id == selectedID
                || ($0.id == leaving?.id && startTime($0) < now.addingTimeInterval(10 * 60))
        }
    }

    /// Buses still to reach your stop across all acceptable lines, soonest first.
    var approaching: [Approach] { approaching(at: now) }

    func approaching(at queryNow: Date) -> [Approach] {
        guard let watch else { return [] }
        var seen = Set<String>()
        var result: [Approach] = []
        for watched in watch.allLines {
            guard let resolved = resolvedLines[watched.lineID] else { continue }
            let boardingStop = resolved.route.stops[resolved.stopIndex]
            let stopID = boardingStop.id
            for var bus in TfLBuses.buses(on: resolved.route, from: predictions, at: queryNow, observedAt: lastObservedAt) {
                guard bus.nextStop <= resolved.stopIndex,
                      let due = bus.due[stopID], due > queryNow.addingTimeInterval(-20),
                      seen.insert(bus.id).inserted else { continue }
                bus.lineID = watched.lineID
                bus.lineName = watched.lineName
                result.append(Approach(
                    bus: bus, due: due, stopsAway: resolved.stopIndex - bus.nextStop,
                    near: resolved.route.stops[bus.nextStop].name,
                    lineID: watched.lineID, lineName: watched.lineName,
                    stopName: boardingStop.name, stopLetter: boardingStop.letter,
                    stopCoordinate: boardingStop.coordinate
                ))
            }
        }
        return result.sorted { $0.due < $1.due }
    }

    /// A ride's departure board from TfL's live times, across the primary bus line and any acceptable
    /// alternatives on show: the buses still to reach your stop, with each bus's real line and when
    /// it gets you off. Nil when this isn't the watched leg, data is stale, or TfL has no matching bus.
    func board(for ride: Leg, timetable: DepartureBoard?, preferred: String? = nil, at queryNow: Date? = nil) -> DepartureBoard? {
        let moment = queryNow ?? now
        guard let watch, let rideWatch = BusWatch(leg: ride), watch.samePrimary(as: rideWatch),
              isFresh(at: moment), !resolvedLines.isEmpty else { return nil }
        let approaches = approaching(at: moment)
        guard !approaches.isEmpty else { return nil }
        if !watch.isMultiLine, let route, let stopIndex {
            return Self.board(for: ride, approaching: approaches, route: route, stop: stopIndex, end: endIndex,
                              timetable: timetable, preferred: preferred)
        }
        // Multi-bus live board: each approaching bus uses its own resolved route, stop, and alighting ETA.
        let primaryStopName = route.flatMap { r in stopIndex.map { r.stops[$0].name } } ?? ride.fromName
        var rideTimeByLine: [String: TimeInterval] = [:]
        for approach in approaches {
            guard rideTimeByLine[approach.lineID] == nil,
                  let resolved = resolvedLines[approach.lineID],
                  let endIdx = resolved.endIndex else { continue }
            let offID = resolved.route.stops[endIdx].id
            if let offDue = approach.bus.due[offID] {
                rideTimeByLine[approach.lineID] = offDue.timeIntervalSince(approach.due)
            }
        }
        let departures = approaches.compactMap { approach -> Departure? in
            guard let resolved = resolvedLines[approach.lineID] else { return nil }
            let stop = resolved.route.stops[resolved.stopIndex]
            let offDue = resolved.endIndex.flatMap { approach.bus.due[resolved.route.stops[$0].id] }
            let duration = rideTimeByLine[approach.lineID] ?? ride.duration
            let lineName = approach.lineName.isEmpty ? (ride.line ?? "") : approach.lineName
            return Departure(
                id: "tfl-\(approach.bus.id)", line: lineName, mode: .bus,
                lineColor: resolved.line.color ?? ride.lineColor,
                headsign: approach.bus.destination, stopName: stop.name, stopCoordinate: stop.coordinate,
                scheduled: approach.due, expected: approach.due, isRealtime: true, isCancelled: false,
                platform: stop.letter, arrivalThere: offDue ?? approach.due.addingTimeInterval(duration)
            )
        }
        let target = timetable?.planned?.expected ?? ride.departure
        let primaryKey = ride.line.map(Journey.normalise)
        // Prefer the previously chosen bus, then a primary-line bus near the planned departure
        // (so an earlier alternative bus the rider can't reach on foot never overrides the catchable
        // planned bus as "yours"), falling back to the soonest catchable bus at or after `target`.
        let yours: Departure? = preferred.flatMap { id in departures.first { $0.id == "tfl-\(id)" } }
            ?? departures.filter {
                primaryKey != nil && Journey.normalise($0.line) == primaryKey
                    && $0.expected >= target.addingTimeInterval(-4 * 60)
                    && $0.expected <= target.addingTimeInterval(6 * 60)
            }.min { abs($0.expected.timeIntervalSince(target)) < abs($1.expected.timeIntervalSince(target)) }
            ?? departures.filter { $0.expected >= target }
                .min { $0.expected < $1.expected }
            ?? departures.filter { $0.expected >= target.addingTimeInterval(-4 * 60) }
                .min { abs($0.expected.timeIntervalSince(target)) < abs($1.expected.timeIntervalSince(target)) }
        guard let yours else { return nil }
        return DepartureBoard(stopName: primaryStopName, departures: departures, plannedID: yours.id,
                              alerts: timetable?.alerts ?? [])
    }

    /// The board from buses on the way. "Yours" is the bus you've been told about if
    /// it's still coming, else the one nearest the timetable's time (or the first
    /// after it, when the timetabled one has gone or never ran).
    static func board(for ride: Leg, approaching: [Approach], route: TfLBuses.Route, stop: Int, end: Int?,
                      timetable: DepartureBoard?, preferred: String?) -> DepartureBoard? {
        let stopOff = end.map { route.stops[$0].id }
        // TfL only looks about half an hour ahead, so a later bus may have no time at
        // your stop off yet: give it as long as the ride takes on one that has.
        let rideTime = stopOff.flatMap { off in
            approaching.lazy.compactMap { a in a.bus.due[off].map { $0.timeIntervalSince(a.due) } }.first
        } ?? ride.duration
        let departures = approaching.map { approach in
            let lineName = approach.lineName.isEmpty ? (ride.line ?? "") : approach.lineName
            return Departure(id: "tfl-\(approach.bus.id)", line: lineName, mode: .bus, lineColor: ride.lineColor,
                             headsign: approach.bus.destination, stopName: route.stops[stop].name,
                             stopCoordinate: route.stops[stop].coordinate, scheduled: approach.due, expected: approach.due,
                             isRealtime: true, isCancelled: false, platform: route.stops[stop].letter,
                             arrivalThere: stopOff.flatMap { approach.bus.due[$0] } ?? approach.due.addingTimeInterval(rideTime))
        }
        let target = timetable?.planned?.expected ?? ride.departure
        let yours = preferred.flatMap { id in departures.first { $0.id == "tfl-\(id)" } }
            ?? departures.filter { $0.expected >= target.addingTimeInterval(-4 * 60) }
                .min { abs($0.expected.timeIntervalSince(target)) < abs($1.expected.timeIntervalSince(target)) }
        guard let yours else { return nil }
        return DepartureBoard(stopName: route.stops[stop].name, departures: departures, plannedID: yours.id,
                              alerts: timetable?.alerts ?? [])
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

    private func budgetedData(for request: URLRequest, appKey: String?) async throws -> Data {
        guard budget.take(appKey: appKey, now: clock()) else {
            throw BudgetExhausted()
        }
        return try await transport(request)
    }

    private struct BudgetExhausted: Error {}

    /// Resolves any watched lines not yet in `resolvedLines`, throttling retries per line to
    /// `refreshEvery` (30 s) so transient failures recover on later polling cycles without bursting TfL.
    private func resolve(_ watch: BusWatch, appKey: String?) async -> Bool {
        let all = watch.allLines
        let moment = clock()
        var anyFound = false
        for (index, item) in all.enumerated() {
            if resolvedLines[item.lineID] != nil {
                anyFound = true
                continue
            }
            if permanentlyUnmatchedLines.contains(item.lineID) {
                anyFound = true
                continue
            }
            if let lastAttempt = lastResolveAttemptByLine[item.lineID],
               moment.timeIntervalSince(lastAttempt) < Self.refreshEvery {
                continue
            }
            lastResolveAttemptByLine[item.lineID] = moment
            let found = await routesForBothDirections(lineID: item.lineID, appKey: appKey)
            guard !Task.isCancelled, self.watch == watch else { return false }
            if !found.isEmpty { anyFound = true }
            let limit: Double = index == 0 ? 120 : 220
            if let match = BusWatch.resolve(item, in: found, stopLimit: limit) {
                resolvedLines[item.lineID] = ResolvedLine(line: item, route: match.route, stopIndex: match.stop, endIndex: match.end)
            } else if !found.isEmpty {
                permanentlyUnmatchedLines.insert(item.lineID)
            }
        }
        if let primary = resolvedLines[watch.lineID] {
            route = primary.route
            stopIndex = primary.stopIndex
            endIndex = primary.endIndex
        } else if let fallback = resolvedLines.values.first {
            route = fallback.route
            stopIndex = fallback.stopIndex
            endIndex = fallback.endIndex
        }
        guard !resolvedLines.isEmpty else {
            problem = anyFound ? "Couldn't find this stop on TfL's route for the line." : "TfL has no live times for this line."
            return false
        }
        return true
    }

    private func routesForBothDirections(lineID: String, appKey: String?) async -> [TfLBuses.Route] {
        async let outbound = fetchRoutes(lineID: lineID, direction: "outbound", appKey: appKey)
        async let inbound = fetchRoutes(lineID: lineID, direction: "inbound", appKey: appKey)
        return (await outbound) + (await inbound)
    }

    private func fetchRoutes(lineID: String, direction: String, appKey: String?) async -> [TfLBuses.Route] {
        let key = "\(lineID)|\(direction)"
        if let cached = routesByKey[key] { return cached }
        guard let data = try? await budgetedData(for: TfLBuses.routeRequest(lineID, direction: direction, appKey: appKey), appKey: appKey),
              let parsed = try? TfLBuses.parseRoutes(data) else { return [] }
        if !parsed.isEmpty { routesByKey[key] = parsed }
        return parsed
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
            let fresh = try TfLBuses.parseArrivals(
                try await budgetedData(for: TfLBuses.arrivalsRequest(lineIDs: lineIDs, appKey: appKey), appKey: appKey)
            )
            guard !Task.isCancelled, self.watch == watch else { return Self.refreshEvery }
            let now = clock()
            // Keep times already passed from the last answer, so a bus moves on from the
            // stop it just left rather than jumping back to guessing.
            let current = Set(fresh.map { "\($0.lineID)|\($0.vehicleID)|\($0.stopID)" })
            let passed = predictions.filter { $0.expected <= now && $0.expected > now.addingTimeInterval(-300)
                && !current.contains("\($0.lineID)|\($0.vehicleID)|\($0.stopID)") }
            predictions = fresh + passed
            updatedAt = now
            lastObservedAt = now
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
            return Self.refreshEvery
        } catch {
            guard !Task.isCancelled, self.watch == watch else { return Self.refreshEvery }
            // Always record the error so once existing ETAs expire during an outage, the UI shows
            // the outage message rather than claiming "No buses on the way".
            problem = error is BudgetExhausted ? "Live buses will show in a moment." : "Couldn't reach TfL for live buses."
            return Self.retryAfterFailure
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
                let arrivalData = try await budgetedData(for: TfLBusStops.stopArrivalsRequest(stop.id, appKey: appKey), appKey: appKey)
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
                problem = error is BudgetExhausted ? "Live buses will show in a moment." : "Couldn't reach TfL for live buses."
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
            let data = try await budgetedData(for: request, appKey: appKey)
            return try TfLBuses.parseArrivals(data)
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
        var rendered: [BusRenderState.Bus] = []
        var seen = Set<String>()
        let multi = watch.isMultiLine

        for item in watch.allLines {
            guard let entry = resolvedLines[item.lineID] else { continue }
            let rawAll = TfLBuses.buses(on: entry.route, from: predictions, at: tick, observedAt: lastObservedAt)
            // On multi-bus journey watches, show buses approaching your stop (or currently on your leg
            // / selected) so distant buses miles past your destination don't clutter the map.
            let candidate = multi
                ? rawAll.filter { $0.nextStop <= (entry.endIndex ?? entry.stopIndex) + 1 || $0.id == selectedVehicleID }
                : rawAll
            let raw = Self.filterDrawn(candidate, on: entry.route, at: tick, selectedID: selectedVehicleID)
            let routeKey = "\(item.lineID)|\(entry.route.direction)"
            let stopID = entry.route.stops[entry.stopIndex].id
            let color = item.color ?? LineColors.color(line: item.lineName, mode: .bus)

            for rawBus in raw where seen.insert(rawBus.id).inserted {
                let bus = motion.smooth(rawBus, on: entry.route, routeKey: routeKey, at: tick)
                let due: Date? = if bus.nextStop <= entry.stopIndex, let d = bus.due[stopID], d > tick.addingTimeInterval(-20) {
                    d
                } else {
                    nil
                }
                let away = due != nil ? max(0, entry.stopIndex - bus.nextStop) : nil
                let near = entry.route.stops.indices.contains(bus.nextStop) ? entry.route.stops[bus.nextStop].name : nil
                rendered.append(BusRenderState.Bus(
                    id: bus.id, lineID: item.lineID, lineName: item.lineName, color: color,
                    coordinate: bus.coordinate, heading: bus.heading, destination: bus.destination,
                    dueAtStop: due, stopsAway: away, nearStop: near, waiting: bus.waiting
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
        let busRed = LineColors.color(line: nil, mode: .bus)
        let arrivalsByVehicle = Dictionary(grouping: stopArrivals, by: \.vehicleID)
        var rendered: [BusRenderState.Bus] = []
        var seen = Set<String>()

        for (routeKey, entry) in activeStopRoutes {
            let stopID = entry.route.stops[entry.stopIndex].id
            let rawBuses = TfLBuses.buses(on: entry.route, from: stopPredictions, at: tick, observedAt: lastObservedAt)
            let filtered: [TfLBuses.Bus]
            if stopWatch.selectedLineID != nil {
                filtered = Self.filterDrawn(rawBuses, on: entry.route, at: tick, selectedID: selectedVehicleID)
            } else {
                // In All-lines mode show buses approaching this stop (not already passed).
                filtered = Self.filterDrawn(rawBuses.filter { $0.nextStop <= entry.stopIndex },
                                            on: entry.route, at: tick, selectedID: selectedVehicleID)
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
