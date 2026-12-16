import Foundation
import Observation
import SwiftUI

/// A bus line seen from one stop: the ride you're taking (from where you get on to
/// where you get off), or a line leaving a stop near you.
struct BusWatch: Hashable, Sendable {
    /// TfL's id for the line ("25", "n25").
    var lineID: String
    /// Display name ("25", "N25", "SL11").
    var lineName: String
    var color: RGB?
    var from: Coordinate
    var to: Coordinate?
    var headsign: String?

    init(lineID: String, lineName: String? = nil, color: RGB? = nil, from: Coordinate, to: Coordinate?, headsign: String? = nil) {
        self.lineID = lineID
        self.lineName = lineName ?? lineID.uppercased()
        self.color = color
        self.from = from
        self.to = to
        self.headsign = headsign
    }

    init?(leg: Leg) {
        guard leg.mode == .bus, let id = TfLBuses.lineID(leg.line), let start = leg.start else { return nil }
        self.init(lineID: id, lineName: leg.line, color: leg.lineColor, from: start, to: leg.end, headsign: leg.headsign)
    }

    init?(nearby line: NearbyLine) {
        guard line.mode == .bus, let id = TfLBuses.lineID(line.line) else { return nil }
        self.init(lineID: id, lineName: line.line, color: line.lineColor, from: line.stopCoordinate, to: nil,
                  headsign: line.headsign.isEmpty ? nil : line.headsign)
    }

    /// Which way along which route the watch means, and the stops it's from and to.
    static func resolve(_ watch: BusWatch, in routes: [TfLBuses.Route]) -> (route: TfLBuses.Route, stop: Int, end: Int?)? {
        let wanted = watch.headsign.map(words) ?? []
        return routes.compactMap { route -> (TfLBuses.Route, Int, Int?, Double)? in
            guard let stop = route.nearestStop(to: watch.from) else { return nil }
            var score = stop.distance
            var end: Int?
            if let to = watch.to {
                // It has to call where you get off, after where you get on.
                guard let found = route.nearestStop(to: to, within: 200, after: stop.index) else { return nil }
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

    // MARK: Single-line watch state (Journey / Go / LineSheet)
    private(set) var watch: BusWatch?
    private(set) var route: TfLBuses.Route?
    /// The stop you're watching from, and where you'd get off.
    private(set) var stopIndex: Int?
    private(set) var endIndex: Int?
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
    /// Shared arrivals throttle across foreground map polling and Go's background poller so
    /// switching between them never sends two TfL arrivals requests inside 30 seconds.
    private var arrivalsInFlight = false
    private var lastArrivalsAttempt: (lineID: String, at: Date)?

    /// Preserves a tapped vehicle ID when `StopSheet` switches to its route filter to bring an
    /// untracked bus onto the map.
    func focusVehicleOnRouteSwitch(_ vehicleID: String, stopID: String, lineID: String) {
        pendingSelection = (stopID, lineID, vehicleID)
        selectedVehicleID = vehicleID
    }

    init(
        transport: @escaping Transport = { try await HTTP.data(for: $0) },
        budget: TfLRequestBudget = .shared,
        clock: @escaping @Sendable () -> Date = { .now }
    ) {
        self.transport = transport
        self.budget = budget
        self.clock = clock
        self.now = clock()
    }

    var buses: [TfLBuses.Bus] { buses(at: now) }

    /// Every bus on the watched route evaluated at `queryNow` (so Go stays aligned with its own
    /// clock even while the foreground animation loop is paused).
    func buses(at queryNow: Date) -> [TfLBuses.Bus] {
        guard let route else { return [] }
        return TfLBuses.buses(on: route, from: predictions, at: queryNow, observedAt: lastObservedAt)
    }

    /// Whether the current single-line snapshot is fresh enough at `queryNow` to drive Go's timing.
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

    /// The buses to draw in single-line mode: every one on the road, and of those still to start,
    /// only the one about to (the rest would pile up at the first stop).
    var drawn: [TfLBuses.Bus] {
        Self.filterDrawn(buses, on: route, at: now)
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

    /// Buses still to reach your stop, soonest first (single-line mode).
    var approaching: [Approach] { approaching(at: now) }

    func approaching(at queryNow: Date) -> [Approach] {
        guard let route, let stopIndex else { return [] }
        let stopID = route.stops[stopIndex].id
        return buses(at: queryNow).compactMap { bus in
            guard bus.nextStop <= stopIndex, let due = bus.due[stopID], due > queryNow.addingTimeInterval(-20) else { return nil }
            return Approach(bus: bus, due: due, stopsAway: stopIndex - bus.nextStop, near: route.stops[bus.nextStop].name)
        }
        .sorted { $0.due < $1.due }
    }

    /// A ride's departure board from TfL's live times, for the bus line on show: the
    /// buses still to reach your stop, with when each gets you off. Nil when this
    /// isn't the line being watched, data is stale, or TfL has no bus near the timetable's.
    func board(for ride: Leg, timetable: DepartureBoard?, preferred: String? = nil, at queryNow: Date? = nil) -> DepartureBoard? {
        let moment = queryNow ?? now
        guard let watch, watch == BusWatch(leg: ride), isFresh(at: moment), let route, let stopIndex else { return nil }
        return Self.board(for: ride, approaching: approaching(at: moment), route: route, stop: stopIndex, end: endIndex,
                          timetable: timetable, preferred: preferred)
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
            Departure(id: "tfl-\(approach.bus.id)", line: ride.line ?? "", mode: .bus, lineColor: ride.lineColor,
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

    /// When a bus reaches where you get off, if TfL has a time for it there.
    func arrival(of bus: TfLBuses.Bus) -> Date? {
        guard let route, let endIndex else { return nil }
        return bus.due[route.stops[endIndex].id]
    }

    /// Remaining stops and next stop name on TfL's resolved route for a bus you're riding.
    func rideProgress(for bus: TfLBuses.Bus) -> (stopsLeft: Int, nextStopName: String?)? {
        guard let route, let endIndex else { return nil }
        let left = max(0, endIndex - bus.nextStop)
        let name = route.stops.indices.contains(bus.nextStop) ? route.stops[bus.nextStop].name : nil
        return (left, name)
    }

    /// Matches the TfL bus you're most likely riding using route progress and proximity rather than
    /// a blind one-time nearest-point lock. Re-evaluates if a previously locked bus drifts far away
    /// while another vehicle on the route is right alongside you.
    func matchBus(for watch: BusWatch, near coordinate: Coordinate?, preferredID: String?, chosenID: String?, at queryNow: Date) -> TfLBuses.Bus? {
        guard self.watch == watch, isFresh(at: queryNow), let route else { return nil }
        let all = buses(at: queryNow).filter { !$0.waiting }
        guard !all.isEmpty else { return nil }

        // Along-route distance of the rider when route geometry snaps cleanly.
        let riderAlong = coordinate.flatMap { PathProgress.locate($0, on: route.path)?.distanceAlong }
        let distanceToRider: (TfLBuses.Bus) -> Double = { bus in
            guard let coordinate else { return .infinity }
            let direct = bus.coordinate.distance(to: coordinate)
            if let riderAlong, let busAlong = bus.alongPath {
                return min(direct, abs(busAlong - riderAlong))
            }
            return direct
        }

        // Only consider buses plausibly between boarding and alighting (with 1-stop tolerance).
        let eligible = all.filter { bus in
            if let stopIndex, bus.nextStop < max(0, stopIndex - 1) { return false }
            if let endIndex, bus.nextStop > endIndex + 1 { return false }
            return true
        }
        let pool = eligible.isEmpty ? all : eligible

        if let preferredID, let locked = pool.first(where: { $0.id == preferredID }) {
            guard coordinate != nil else { return locked }
            let lockedDist = distanceToRider(locked)
            if lockedDist <= 450 { return locked }
            // Drifted far away: switch only if another bus is clearly closer to you.
            if let closer = pool.map({ ($0, distanceToRider($0)) }).filter({ $0.1 < 180 }).min(by: { $0.1 < $1.1 })?.0 {
                return closer
            }
            return nil
        }

        // Right after boarding, prefer the bus you were waiting for if it just passed your stop
        // and isn't contradicted by GPS.
        if let chosenID, let chosen = pool.first(where: { $0.id == chosenID }) {
            if let stopIndex, chosen.nextStop >= stopIndex, coordinate == nil || distanceToRider(chosen) <= 300 {
                return chosen
            }
        }

        guard coordinate != nil else { return nil }
        return pool.map { ($0, distanceToRider($0)) }
            .filter { $0.1 <= 260 }
            .min { $0.1 < $1.1 }?.0
    }

    /// Whether a fresh live TfL bus on this watched route has moved past your boarding stop and is
    /// tracking alongside `coordinate` — corroborating slow-traffic London bus boarding.
    func corroboratingBus(for watch: BusWatch, near coordinate: Coordinate, chosenID: String?, at queryNow: Date) -> TfLBuses.Bus? {
        guard self.watch == watch, isFresh(at: queryNow), let route, let stopIndex else { return nil }
        let riderAlong = PathProgress.locate(coordinate, on: route.path)?.distanceAlong
        let candidates = buses(at: queryNow).filter { !$0.waiting && $0.nextStop > stopIndex }
        let matched = candidates.compactMap { bus -> (TfLBuses.Bus, Double)? in
            let direct = bus.coordinate.distance(to: coordinate)
            let along = (riderAlong != nil && bus.alongPath != nil) ? abs(bus.alongPath! - riderAlong!) : direct
            let dist = min(direct, along)
            guard dist <= 250 else { return nil }
            let bonus = (chosenID != nil && bus.id == chosenID) ? -60.0 : 0.0
            return (bus, dist + bonus)
        }
        return matched.min { $0.1 < $1.1 }?.0
    }

    /// Background-safe single-line refresh called by Go while the phone is locked so live bus ETAs
    /// stay fresh within TfL's rate budget (at most once every 45 s). Never disrupts a pressed bus
    /// stop sheet or races an active foreground map poller.
    func refreshForGo(_ watch: BusWatch, appKey: String?) async {
        #if DEBUG
        if Demo.offline { return }
        #endif
        guard !backgroundRefreshing, !arrivalsInFlight, !foregroundSingleLineRunning, stopWatch == nil else { return }
        let moment = clock()
        if let updated = updatedAt, self.watch == watch, moment.timeIntervalSince(updated) < Self.backgroundRefreshEvery { return }
        if let last = lastBackgroundAttempt, moment.timeIntervalSince(last) < Self.backgroundRefreshEvery { return }
        if let last = lastArrivalsAttempt, last.lineID == watch.lineID,
           moment.timeIntervalSince(last.at) < Self.refreshEvery { return }
        backgroundRefreshing = true
        lastBackgroundAttempt = moment
        defer { backgroundRefreshing = false }
        if self.watch != watch {
            clearStopModeState()
            self.watch = watch
            route = nil
            stopIndex = nil
            endIndex = nil
            predictions = []
            updatedAt = nil
            lastObservedAt = nil
            motion.reset()
            render.clear()
        }
        guard await resolve(watch, appKey: appKey), !Task.isCancelled, self.watch == watch else { return }
        _ = await refreshSingleLine(watch, tickSeconds: Self.goTickSeconds, appKey: appKey)
    }

    // MARK: Running single-line watch

    /// Runs while the map shows `watch`: finds the route, then runs polling concurrently with the
    /// linear-animated motion loop so network latency never freezes moving markers.
    func run(_ watch: BusWatch, drawsFullRoute: Bool = true, isGoMode: Bool = false, appKey: String?) async {
        #if DEBUG
        if Demo.offline { return }
        #endif
        foregroundSingleLineRunning = true
        defer { foregroundSingleLineRunning = false }
        clearStopModeState()
        if self.watch != watch {
            self.watch = watch
            route = nil
            stopIndex = nil
            endIndex = nil
            predictions = []
            updatedAt = nil
            lastObservedAt = nil
            selectedVehicleID = nil
            selectedBus = nil
            motion.reset()
            render.clear()
        }
        problem = nil
        guard await resolve(watch, appKey: appKey), !Task.isCancelled, self.watch == watch else { return }
        updateSingleLineOverlay(watch: watch, drawsFullRoute: drawsFullRoute)

        let tickSeconds = isGoMode ? Self.goTickSeconds : Self.browseTickSeconds
        let poller = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.watch == watch {
                let wait = await self.refreshSingleLine(watch, tickSeconds: tickSeconds, appKey: appKey)
                try? await Task.sleep(for: .seconds(wait))
            }
        }
        defer { poller.cancel() }

        var lastUITick = Date.distantPast
        while !Task.isCancelled, self.watch == watch {
            let tick = clock()
            if !predictions.isEmpty {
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
            try? await Task.sleep(for: .seconds(tickSeconds))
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
        predictions = []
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

    private func resolve(_ watch: BusWatch, appKey: String?) async -> Bool {
        if route != nil { return true }
        let found = await routesForBothDirections(lineID: watch.lineID, appKey: appKey)
        guard !Task.isCancelled, self.watch == watch else { return false }
        if found.isEmpty {
            problem = "TfL has no live times for this line."
            return false
        }
        guard let match = BusWatch.resolve(watch, in: found) else {
            problem = "Couldn't find this stop on TfL's route for the line."
            return false
        }
        route = match.route
        stopIndex = match.stop
        endIndex = match.end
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
    private func refreshSingleLine(_ watch: BusWatch, tickSeconds: TimeInterval, appKey: String?) async -> TimeInterval {
        let attemptAt = clock()
        if arrivalsInFlight { return Self.refreshEvery }
        if let last = lastArrivalsAttempt, last.lineID == watch.lineID {
            let elapsed = attemptAt.timeIntervalSince(last.at)
            if elapsed < Self.refreshEvery {
                return max(1, Self.refreshEvery - elapsed)
            }
        }
        arrivalsInFlight = true
        lastArrivalsAttempt = (watch.lineID, attemptAt)
        defer { arrivalsInFlight = false }
        do {
            let fresh = try TfLBuses.parseArrivals(try await budgetedData(for: TfLBuses.arrivalsRequest(watch.lineID, appKey: appKey), appKey: appKey))
            guard !Task.isCancelled, self.watch == watch else { return Self.refreshEvery }
            let now = clock()
            // Keep times already passed from the last answer, so a bus moves on from the
            // stop it just left rather than jumping back to guessing.
            let current = Set(fresh.map { "\($0.vehicleID)|\($0.stopID)" })
            let passed = predictions.filter { $0.expected <= now && $0.expected > now.addingTimeInterval(-300)
                && !current.contains("\($0.vehicleID)|\($0.stopID)") }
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
        guard let route else {
            render.polylines = []
            return
        }
        let color = watch.color ?? LineColors.color(line: watch.lineName, mode: .bus)
        if drawsFullRoute {
            render.polylines = [BusRenderState.RouteOverlay(id: "line-\(watch.lineID)-\(route.direction)",
                                                            coordinates: route.path, color: color, dashed: false)]
        } else if let stopIndex {
            let approach = route.approachPath(to: stopIndex, stopsBack: 12)
            render.polylines = approach.count > 1
                ? [BusRenderState.RouteOverlay(id: "approach-\(watch.lineID)-\(route.direction)",
                                               coordinates: approach, color: color, dashed: true)]
                : []
        } else {
            render.polylines = []
        }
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
        guard self.watch == watch, let route else {
            if self.watch == watch { render.buses = [] }
            return
        }
        let raw = Self.filterDrawn(TfLBuses.buses(on: route, from: predictions, at: tick, observedAt: lastObservedAt),
                                   on: route, at: tick, selectedID: selectedVehicleID)
        let routeKey = "\(watch.lineID)|\(route.direction)"
        let stopID = stopIndex.map { route.stops[$0].id }
        let color = watch.color ?? LineColors.color(line: watch.lineName, mode: .bus)

        var rendered: [BusRenderState.Bus] = []
        rendered.reserveCapacity(raw.count)
        for rawBus in raw {
            let bus = motion.smooth(rawBus, on: route, routeKey: routeKey, at: tick)
            let due = stopID.flatMap { id -> Date? in
                guard let idx = stopIndex, bus.nextStop <= idx, let d = bus.due[id], d > tick.addingTimeInterval(-20) else { return nil }
                return d
            }
            let away = (due != nil && stopIndex != nil) ? max(0, stopIndex! - bus.nextStop) : nil
            let near = route.stops.indices.contains(bus.nextStop) ? route.stops[bus.nextStop].name : nil
            rendered.append(BusRenderState.Bus(
                id: bus.id, lineID: watch.lineID, lineName: watch.lineName, color: color,
                coordinate: bus.coordinate, heading: bus.heading, destination: bus.destination,
                dueAtStop: due, stopsAway: away, nearStop: near, waiting: bus.waiting
            ))
        }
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
