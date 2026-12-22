import Foundation

/// Shared rolling-minute request guard for keyless TfL calls (TfL allows 50 req/min without an
/// `app_key`). Keeps headroom for Journey Planner and network status checks; bypassed whenever
/// the user provides a TfL key.
@MainActor
final class TfLRequestBudget {
    static let shared = TfLRequestBudget(reserve: 12)

    /// Conservative cap under TfL's 50 req/min keyless limit so journey searches and status checks
    /// always keep ample headroom even during heavy panning.
    static let keylessLimitPerMinute = 36
    static let windowSeconds: TimeInterval = 60

    private let limit: Int
    /// Slots kept for what someone asked to see, live buses above all: a call that says it is
    /// `leavingReserve` (the map's stop pins, loaded as it is moved about) is refused these.
    let reserve: Int
    private let clock: @Sendable () -> Date
    private var timestamps: [Date] = []

    init(limit: Int = TfLRequestBudget.keylessLimitPerMinute, reserve: Int = 0, clock: @escaping @Sendable () -> Date = { .now }) {
        self.limit = limit
        self.reserve = reserve
        self.clock = clock
    }

    /// Consumes one slot if allowed. Always succeeds when an `appKey` is supplied.
    func take(appKey: String?, now: Date? = nil, leavingReserve: Bool = false) -> Bool {
        if let appKey, !appKey.isEmpty { return true }
        let t = now ?? clock()
        prune(at: t)
        guard timestamps.count < allowed(leavingReserve) else { return false }
        timestamps.append(t)
        return true
    }

    /// Number of keyless slots still available in the current rolling minute.
    func remaining(appKey: String?, now: Date? = nil) -> Int {
        if let appKey, !appKey.isEmpty { return Int.max }
        let t = now ?? clock()
        prune(at: t)
        return max(0, limit - timestamps.count)
    }

    /// Seconds until the next keyless request slot becomes free (`0` when available now), for the
    /// same kind of call as `take`.
    func nextAvailableDelay(appKey: String?, now: Date? = nil, leavingReserve: Bool = false) -> TimeInterval {
        if let appKey, !appKey.isEmpty { return 0 }
        let t = now ?? clock()
        prune(at: t)
        // The one whose minute has to be up before the count is back under what's allowed.
        let over = timestamps.count - allowed(leavingReserve)
        guard over >= 0, over < timestamps.count else { return 0 }
        return max(0.05, Self.windowSeconds - t.timeIntervalSince(timestamps[over]))
    }

    private func allowed(_ leavingReserve: Bool) -> Int { leavingReserve ? max(1, limit - reserve) : limit }

    func reset() {
        timestamps.removeAll()
    }

    private func prune(at now: Date) {
        timestamps.removeAll { now.timeIntervalSince($0) >= Self.windowSeconds }
    }
}

/// Citymapper-style zoom-adaptive visibility, tile grid decomposition, and screen-point spatial
/// decluttering for bus stops on the map.
enum BusStopVisibility {
    /// Fixed geographic tile (~1,100 m square at London's latitude). Each tile's corner is ~778 m
    /// from its centre, so one TfL `radius = 820 m` request guarantees 100% corner-to-corner coverage.
    struct GridTile: Hashable, Sendable {
        var latIndex: Int
        var lonIndex: Int

        /// ~1,100 m in latitude and longitude at 51.5° N.
        static let latStep: Double = 0.00995
        static let lonStep: Double = 0.01588
        /// Fetch radius covering all four corners of the tile (`hypot(550, 550) ≈ 778 m < 820 m`).
        static let fetchRadiusMeters: Int = 820

        var center: Coordinate {
            Coordinate(
                latitude: (Double(latIndex) + 0.5) * Self.latStep,
                longitude: (Double(lonIndex) + 0.5) * Self.lonStep
            )
        }
    }

    struct VisibleRegion: Equatable, Sendable {
        var center: Coordinate
        var latDelta: Double
        var lonDelta: Double
        /// Actual uncovered map width & height in screen points, so pin spacing stays consistent
        /// across standard iPhones, the short Duo cover, and wide-open Duo panes.
        var widthPoints: Double = 390
        var heightPoints: Double = 420

        var latMeters: Double { max(1, latDelta * 110_540) }
        var lonMeters: Double { max(1, lonDelta * 111_320 * max(0.1, cos(center.latitude * .pi / 180))) }

        /// Shorter visible dimension of the map in metres.
        var spanMeters: Double { min(latMeters, lonMeters) }

        /// Ground metres per screen point on the uncovered map.
        var metersPerPoint: Double {
            let w = max(1, widthPoints)
            let h = max(1, heightPoints)
            return max(latMeters / h, lonMeters / w)
        }

        func contains(_ point: Coordinate, padFraction: Double = 0.08) -> Bool {
            let halfLat = latDelta * (0.5 + padFraction)
            let halfLon = lonDelta * (0.5 + padFraction)
            return abs(point.latitude - center.latitude) <= halfLat
                && abs(point.longitude - center.longitude) <= halfLon
        }
    }

    struct Result: Equatable, Sendable {
        var stops: [BusStop]
        /// Street zoom: show the TfL stop flag letter ("K", "S") directly on each pin.
        var showsLetters: Bool
        /// True when bus stops are enabled but the map is zoomed out past the auto-hide threshold.
        var isZoomedOut: Bool
    }

    /// Auto-hide above ~5.5 m/pt (~2,150 m across a 390 pt phone; ~1,650 m on a 300 pt cover map).
    static let maxAutoMetersPerPoint: Double = 5.5
    /// Street scale: show flag letters and keep opposite sides of the road separate (~620 m across 390 pt).
    static let streetMetersPerPoint: Double = 1.6
    /// Minimum centre-to-centre visual spacing between distinct pins, in screen points.
    static let normalMinSpacingPoints: Double = 30
    /// Minimum spacing allowed at close street zoom between opposite sides of the same street
    /// (24 pt > 22 pt pin badge width so opposing badges never overlap; closer siblings remain
    /// one tap away via `StopSheet`'s Opposite / Nearby stop switcher).
    static let oppositeSideMinSpacingPoints: Double = 24

    /// All grid tiles intersecting `region`, ordered nearest the viewport centre first so the
    /// middle of the screen populates first while outer corners fill in under the shared budget.
    static func tiles(covering region: VisibleRegion) -> [GridTile] {
        let minLat = region.center.latitude - region.latDelta / 2
        let maxLat = region.center.latitude + region.latDelta / 2
        let minLon = region.center.longitude - region.lonDelta / 2
        let maxLon = region.center.longitude + region.lonDelta / 2

        let latStart = Int(floor(minLat / GridTile.latStep))
        let latEnd = Int(floor(maxLat / GridTile.latStep))
        let lonStart = Int(floor(minLon / GridTile.lonStep))
        let lonEnd = Int(floor(maxLon / GridTile.lonStep))

        let count = (latEnd - latStart + 1) * (lonEnd - lonStart + 1)
        guard count > 0, count <= 64 else { return [] }

        var all: [GridTile] = []
        all.reserveCapacity(count)
        for la in latStart...latEnd {
            for lo in lonStart...lonEnd {
                all.append(GridTile(latIndex: la, lonIndex: lo))
            }
        }
        all.sort { $0.center.distance(to: region.center) < $1.center.distance(to: region.center) }
        return all
    }

    /// Selects non-overlapping bus stops in `region` using screen-point spacing.
    /// - Parameter previouslyShownIDs: Stops already on screen, given a small preference during
    ///   panning so neighbouring stops don't flicker back and forth.
    static func select(
        from pool: [BusStop],
        in region: VisibleRegion,
        enabled: Bool,
        previouslyShownIDs: Set<String> = []
    ) -> Result {
        guard enabled else {
            return Result(stops: [], showsLetters: region.metersPerPoint <= streetMetersPerPoint, isZoomedOut: false)
        }
        let mpp = region.metersPerPoint
        if mpp > maxAutoMetersPerPoint {
            return Result(stops: [], showsLetters: false, isZoomedOut: true)
        }

        let inView = pool.filter { region.contains($0.coordinate) }
        guard !inView.isEmpty else {
            return Result(stops: [], showsLetters: mpp <= streetMetersPerPoint, isZoomedOut: false)
        }

        let showsLetters = mpp <= streetMetersPerPoint
        let normalSpacingMeters = normalMinSpacingPoints * mpp
        let oppositeSpacingMeters = showsLetters ? (oppositeSideMinSpacingPoints * mpp) : normalSpacingMeters
        let cap = showsLetters ? 42 : (mpp <= 3.0 ? 32 : 22)

        // Rank by route count (busier hubs win when decluttering), gently preferring stops already
        // on screen so panning stays visually calm, with distance to the map centre breaking ties.
        let ranked = inView.sorted { a, b in
            if !showsLetters, a.lines.count != b.lines.count {
                return a.lines.count > b.lines.count
            }
            let aKept = previouslyShownIDs.contains(a.id)
            let bKept = previouslyShownIDs.contains(b.id)
            if aKept != bKept { return aKept }
            if a.lines.count != b.lines.count { return a.lines.count > b.lines.count }
            let da = a.coordinate.distance(to: region.center)
            let db = b.coordinate.distance(to: region.center)
            if abs(da - db) > 5 { return da < db }
            return a.id < b.id
        }

        var kept: [BusStop] = []
        kept.reserveCapacity(min(cap, ranked.count))
        for stop in ranked {
            if kept.count >= cap { break }
            let collides = kept.contains { existing in
                let d = existing.coordinate.distance(to: stop.coordinate)
                let isOppositePair = showsLetters
                    && existing.name == stop.name
                    && existing.id != stop.id
                let minSpacing = isOppositePair ? oppositeSpacingMeters : normalSpacingMeters
                return d < minSpacing
            }
            if !collides {
                kept.append(stop)
            }
        }
        return Result(stops: kept, showsLetters: showsLetters, isZoomedOut: false)
    }
}
