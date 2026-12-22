import Foundation
import Observation

/// Tile-backed viewport cache of bus stops for the map: fetches London stops from TfL per
/// ~1.1 km grid tile so every corner of the visible map is covered, evicts tile stops and tile
/// coverage together so returning to an evicted area cleanly refetches, and respects the shared
/// keyless TfL request budget.
@MainActor @Observable
final class BusStopStore {
    typealias Transport = @Sendable (URLRequest) async throws -> Data

    /// Revision bumped whenever cached stops change, so `MapCanvas` updates cleanly.
    private(set) var version = 0
    /// Cached stops per grid tile; evicting a tile drops both its stops and its coverage together.
    private var tiles: [BusStopVisibility.GridTile: TileEntry] = [:]
    private var tileOrder: [BusStopVisibility.GridTile] = []
    /// Directly resolved or registered stops (e.g. from tapping a Journey bus stop).
    private var pinnedStops: [String: BusStop] = [:]
    private let transport: Transport
    private let budget: TfLRequestBudget
    private let clock: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private struct TileEntry {
        var stops: [BusStop]
        var fetchedAt: Date
    }

    /// 64 tiles ≈ 77 km² of London kept in memory at once (comfortably covers large tall/wide
    /// viewports and surrounding pan headroom without evicting visible corners).
    static let maxCachedTiles = 64
    static let tileFreshFor: TimeInterval = 30 * 60

    init(
        transport: @escaping Transport = { try await HTTP.data(for: $0) },
        budget: TfLRequestBudget = .shared,
        clock: @escaping @Sendable () -> Date = { .now },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.transport = transport
        self.budget = budget
        self.clock = clock
        self.sleep = sleep
    }

    /// Every unique bus stop currently cached across tiles and pinned stops.
    var cachedStops: [String: BusStop] {
        var merged = pinnedStops
        for entry in tiles.values {
            for stop in entry.stops {
                merged[stop.id] = stop
            }
        }
        return merged
    }

    /// Visible bus stops for `region`, combining cached TfL stops with non-London fallback stops
    /// keyed by the exact same `BusStop.nearbyStopID` identity (never merging opposite road sides).
    func visibleStops(
        in region: BusStopVisibility.VisibleRegion,
        enabled: Bool,
        previouslyShownIDs: Set<String> = [],
        nearbyFallback: [NearbyLine] = []
    ) -> BusStopVisibility.Result {
        _ = version
        var poolByID = cachedStops
        if !TfLBusStops.isInLondon(region.center) || poolByID.isEmpty {
            for stop in BusStop.fromNearby(nearbyFallback) where poolByID[stop.id] == nil {
                poolByID[stop.id] = stop
            }
        }
        return BusStopVisibility.select(
            from: Array(poolByID.values),
            in: region,
            enabled: enabled,
            previouslyShownIDs: previouslyShownIDs
        )
    }

    /// Loads all uncovered TfL grid tiles intersecting `region`, charging each request against the
    /// live clock immediately before dispatch. If the keyless budget is temporarily exhausted on a
    /// stationary viewport, publishes loaded centre tiles, waits for the next slot (cancelling
    /// cleanly if the rider pans away), and resumes fetching the remaining tiles.
    func loadIfNeeded(
        for region: BusStopVisibility.VisibleRegion,
        appKey: String?,
        now fixedNow: Date? = nil,
        resumeWhenBudgetFrees: Bool = true
    ) async {
        #if DEBUG
        if Demo.offline { return }
        #endif
        guard region.metersPerPoint <= BusStopVisibility.maxAutoMetersPerPoint else { return }

        let currentTime: () -> Date = { fixedNow ?? self.clock() }
        let needed = BusStopVisibility.tiles(covering: region).filter { tile in
            TfLBusStops.isInLondon(tile.center) && !isFresh(tile: tile, now: currentTime())
        }
        guard !needed.isEmpty else { return }

        var pendingPublish = 0
        var idx = 0
        while idx < needed.count {
            guard !Task.isCancelled else { break }
            let tile = needed[idx]
            let dispatchNow = currentTime()
            if isFresh(tile: tile, now: dispatchNow) {
                idx += 1
                continue
            }
            // Pins are only the map filling in: they leave room for the live buses someone asks for.
            guard budget.take(appKey: appKey, now: dispatchNow, leavingReserve: true) else {
                if pendingPublish > 0 {
                    version += 1
                    pendingPublish = 0
                }
                guard resumeWhenBudgetFrees else { break }
                let delay = budget.nextAvailableDelay(appKey: appKey, now: dispatchNow, leavingReserve: true)
                guard delay > 0 else { break }
                do {
                    try await sleep(delay)
                } catch {
                    break
                }
                continue
            }
            let request = TfLBusStops.stopsRequest(center: tile.center, radius: BusStopVisibility.GridTile.fetchRadiusMeters, appKey: appKey)
            do {
                let data = try await transport(request)
                guard !Task.isCancelled else { break }
                let stops = try TfLBusStops.parseStops(data)
                store(stops, for: tile, at: currentTime())
                pendingPublish += 1
                if pendingPublish >= 4 {
                    version += 1
                    pendingPublish = 0
                }
            } catch {
                // Keep previously cached tiles; the next pan will retry this tile.
            }
            idx += 1
        }
        if pendingPublish > 0 { version += 1 }
    }

    /// Alternative stops near the currently open stop (typically the opposite side of the road or
    /// neighbouring stands at a hub), computed from raw cached stops before map decluttering.
    struct StopAlternatives: Equatable, Sendable {
        /// Set only when there is a single sibling stand and it faces the opposite way (≥ 135°).
        /// Whenever multiple sibling stands exist, this stays `nil` so the menu exposes every stand.
        var opposite: BusStop?
        /// All qualifying nearby sibling stops (same normalised name within 100 m), opposite-facing
        /// stands first, then nearest first.
        var nearby: [BusStop]
    }

    /// Finds the opposite-side stop or nearby sibling stands for `stop` from cached stops before
    /// map decluttering. Offers a direct `opposite` button when there is exactly one alternative
    /// and it has a compass separation of at least 135° (e.g. Carronade Place S vs NE, 57 m apart);
    /// exposes all stands in `nearby` (opposite-facing first) whenever multiple stands exist so no
    /// sibling stand is ever hidden behind a direct swap button.
    func nearbyAlternatives(for stop: BusStop) -> StopAlternatives {
        _ = version
        let wantedName = Journey.normalise(stop.name)
        let stopLineIDs = Set(stop.lines.compactMap(TfLBuses.lineID))
        let sameName = cachedStops.values.filter { candidate in
            candidate.id != stop.id
                && candidate.coordinate.distance(to: stop.coordinate) <= 100
                && !wantedName.isEmpty
                && Journey.normalise(candidate.name) == wantedName
        }
        let sharingRoutes = sameName.filter { candidate in
            let candLines = Set(candidate.lines.compactMap(TfLBuses.lineID))
            return stopLineIDs.isEmpty || candLines.isEmpty || !stopLineIDs.isDisjoint(with: candLines)
        }
        let pool = sharingRoutes.isEmpty ? sameName : sharingRoutes
        let isOpposite: (BusStop) -> Bool = { candidate in
            guard let diff = BusStop.compassAngleDifference(stop.compass, candidate.compass) else { return false }
            return diff >= 135
        }
        let sorted = pool.sorted { a, b in
            let aOpp = isOpposite(a)
            let bOpp = isOpposite(b)
            if aOpp != bOpp { return aOpp }
            let da = a.coordinate.distance(to: stop.coordinate)
            let db = b.coordinate.distance(to: stop.coordinate)
            if abs(da - db) > 2 { return da < db }
            return (a.letter ?? a.id) < (b.letter ?? b.id)
        }
        guard !sorted.isEmpty else { return StopAlternatives(opposite: nil, nearby: []) }

        let directOpposite = (sorted.count == 1 && isOpposite(sorted[0])) ? sorted[0] : nil
        return StopAlternatives(opposite: directOpposite, nearby: sorted)
    }

    /// Resolves a London bus stop near `coordinate` (used when tapping a Journey's boarding or
    /// alighting bus stop on the map). Checks cached tiles first, then makes one tiny TfL lookup.
    func resolveStop(near coordinate: Coordinate, name: String, lineHint: String? = nil, appKey: String?, now fixedNow: Date? = nil) async -> BusStop? {
        if let cached = Self.bestMatch(in: Array(cachedStops.values), near: coordinate, name: name, lineHint: lineHint) {
            return cached
        }
        #if DEBUG
        if Demo.offline { return nil }
        #endif
        let dispatchNow = fixedNow ?? clock()
        guard TfLBusStops.isInLondon(coordinate), budget.take(appKey: appKey, now: dispatchNow) else { return nil }
        let request = TfLBusStops.stopsRequest(center: coordinate, radius: 150, appKey: appKey)
        guard let data = try? await transport(request),
              let fetched = try? TfLBusStops.parseStops(data) else { return nil }
        for stop in fetched { pinnedStops[stop.id] = stop }
        if !fetched.isEmpty { version += 1 }
        return Self.bestMatch(in: fetched, near: coordinate, name: name, lineHint: lineHint)
    }

    func register(_ stop: BusStop) {
        pinnedStops[stop.id] = stop
        version += 1
    }

    func isFresh(tile: BusStopVisibility.GridTile, now: Date) -> Bool {
        guard let entry = tiles[tile] else { return false }
        return now.timeIntervalSince(entry.fetchedAt) < Self.tileFreshFor
    }

    private func store(_ stops: [BusStop], for tile: BusStopVisibility.GridTile, at now: Date) {
        if tiles[tile] != nil {
            tileOrder.removeAll { $0 == tile }
        }
        tiles[tile] = TileEntry(stops: stops, fetchedAt: now)
        tileOrder.append(tile)
        while tileOrder.count > Self.maxCachedTiles {
            let evicted = tileOrder.removeFirst()
            tiles.removeValue(forKey: evicted)
        }
    }

    static func bestMatch(in candidates: [BusStop], near coordinate: Coordinate, name: String, lineHint: String?) -> BusStop? {
        let wantedLine = lineHint.flatMap(TfLBuses.lineID)
        let wantedName = Journey.normalise(name)
        return candidates
            .filter { $0.coordinate.distance(to: coordinate) <= 150 }
            .map { stop -> (stop: BusStop, score: Double) in
                var score = stop.coordinate.distance(to: coordinate)
                if let wantedLine, stop.lines.contains(where: { TfLBuses.lineID($0) == wantedLine }) {
                    score -= 60
                }
                if !wantedName.isEmpty, Journey.normalise(stop.name) == wantedName {
                    score -= 30
                }
                return (stop, score)
            }
            .min { $0.score < $1.score }?
            .stop
    }
}
