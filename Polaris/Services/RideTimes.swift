import Foundation
import Observation

/// Live bus times for the rides on show, before you press Go: a route's page follows every bus ride
/// leaving soon, and the results the best route's, so the times are there when the page opens.
/// Separate from what the map is following: picking out a walk or a train on the map doesn't
/// switch a bus's times off.
@MainActor @Observable
final class RideTimes {
    enum State: Equatable {
        /// Asking, with nothing yet.
        case loading
        /// TfL is following buses for the ride.
        case live
        /// TfL answered, and has none coming.
        case noBuses
        /// TfL couldn't be asked, or its last answer is too old to go by.
        case unavailable
        /// Not a line, or not a stop, TfL runs buses from: there is nothing live to miss.
        case notTfL
    }

    private struct Key: Hashable {
        var lineID: String
        var from: Coordinate
        var to: Coordinate?

        init(_ watch: BusWatch) { (lineID, from, to) = (watch.lineID, watch.from, watch.to) }
    }

    private(set) var snapshots: [BusSnapshot] = []
    /// Rides TfL couldn't be asked about the last time.
    private var failed: Set<Key> = []
    private var loading: Set<Key> = []
    /// Rides whose lines TfL answered it has no route for.
    private var elsewhere: Set<Key> = []
    @ObservationIgnored private let feed: TfLBusFeed
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private let sleeper: @Sendable (TimeInterval) async -> Void

    init(feed: TfLBusFeed, clock: @escaping @Sendable () -> Date, sleeper: @escaping @Sendable (TimeInterval) async -> Void) {
        self.feed = feed
        self.clock = clock
        self.sleeper = sleeper
    }

    /// TfL looks about half an hour ahead, so there's nothing to ask about a ride further off.
    static let ahead: TimeInterval = 35 * 60

    func snapshot(_ watch: BusWatch) -> BusSnapshot? { snapshots.first { $0.watch.samePrimary(as: watch) } }

    func state(_ watch: BusWatch, at now: Date) -> State {
        let key = Key(watch)
        if let snapshot = snapshot(watch), snapshot.isFresh(at: now), !snapshot.lines.isEmpty {
            return snapshot.approaching(at: now).isEmpty ? .noBuses : .live
        }
        if elsewhere.contains(key) { return .notTfL }
        // Nothing asked yet is on its way, not missing.
        return failed.contains(key) ? .unavailable : loading.contains(key) || snapshot(watch) == nil ? .loading : .unavailable
    }

    /// Keeps these rides' times fresh until cancelled.
    func follow(_ watches: [BusWatch], appKey: String?) async {
        guard !watches.isEmpty else { return }
        while !Task.isCancelled {
            await refresh(watches, appKey: appKey)
            await sleeper(TfLBusFeed.refreshEvery)
        }
    }

    /// One look at TfL for these rides. The planned line's buses show as soon as they're in; the other
    /// lines you could take join as each one's route is found.
    func refresh(_ watches: [BusWatch], appKey: String?) async {
        #if DEBUG
        if Demo.offline { return }
        #endif
        let keys = Set(watches.map(Key.init))
        // Only rides seen lately are kept: a page left and opened again starts with what it had.
        snapshots.removeAll { snapshot in
            !keys.contains(Key(snapshot.watch)) && !snapshot.isFresh(at: clock())
        }
        loading.formUnion(keys)
        defer { loading.subtract(keys) }
        // The planned lines' times alongside their routes: two waits become one.
        let primaries = unique(watches.map(\.lineID))
        async let early: Void = ask(primaries, for: watches, appKey: appKey)
        await withTaskGroup(of: Void.self) { group in
            var waiting = lines(watches)[...]
            for _ in 0..<4 {
                guard let next = waiting.popFirst() else { break }
                group.addTask { await self.resolve(next, for: watches, appKey: appKey) }
            }
            while await group.next() != nil {
                if let next = waiting.popFirst() { group.addTask { await self.resolve(next, for: watches, appKey: appKey) } }
            }
        }
        await early
        guard !Task.isCancelled else { return }
        for watch in watches {
            let answered = (snapshot(watch)?.lines.isEmpty ?? true) && watch.allLines.allSatisfy { feed.knowsRoute($0.lineID) }
            if answered { elsewhere.insert(Key(watch)) } else { elsewhere.remove(Key(watch)) }
        }
        // Only lines TfL has a route for: one it doesn't know makes it refuse them all.
        await ask(unique(watches.flatMap { watch in watch.allLines.map(\.lineID).filter { snapshot(watch)?.lines[$0] != nil } }),
                  for: watches, appKey: appKey, final: true)
    }

    private func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// Every line to look up, the planned ones first.
    private func lines(_ watches: [BusWatch]) -> [String] {
        unique(watches.map(\.lineID) + watches.flatMap { $0.allLines.map(\.lineID) })
    }

    private func resolve(_ lineID: String, for watches: [BusWatch], appKey: String?) async {
        let found = await feed.bothWays(lineID, appKey: appKey).routes
        for watch in watches {
            guard let index = watch.allLines.firstIndex(where: { $0.lineID == lineID }) else { continue }
            let item = watch.allLines[index]
            // Another line may leave from a stop round the corner.
            guard let match = BusWatch.resolve(item, in: found, stopLimit: index == 0 ? 120 : 220) else { continue }
            update(watch) { $0.lines[lineID] = .init(line: item, route: match.route, stopIndex: match.stop, endIndex: match.end) }
        }
    }

    private func ask(_ lineIDs: [String], for watches: [BusWatch], appKey: String?, final: Bool = false) async {
        guard !lineIDs.isEmpty else {
            if final { failed.formUnion(watches.map(Key.init)) }
            return
        }
        do {
            let answer = try await feed.arrivals(lineIDs, appKey: appKey)
            for watch in watches {
                let ids = Set(watch.allLines.map(\.lineID)).intersection(lineIDs)
                guard !ids.isEmpty else { continue }
                failed.remove(Key(watch))
                update(watch) { snapshot in
                    guard snapshot.updatedAt.map({ answer.at >= $0 }) ?? true else { return }
                    let mine = answer.predictions.filter { $0.lineID.isEmpty || ids.contains($0.lineID) }
                    // Lines not asked for this time keep the times they had.
                    let others = snapshot.predictions.filter { !ids.contains($0.lineID) && !$0.lineID.isEmpty }
                    snapshot.predictions = BusSnapshot.merged(mine + others, over: snapshot.predictions, at: answer.at)
                    snapshot.updatedAt = answer.at
                }
            }
        } catch {
            if final { failed.formUnion(watches.map(Key.init)) }
        }
    }

    private func update(_ watch: BusWatch, _ change: (inout BusSnapshot) -> Void) {
        if let index = snapshots.firstIndex(where: { $0.watch.samePrimary(as: watch) }) {
            var snapshot = snapshots[index]
            if snapshot.watch != watch {
                let keep = Set(watch.allLines.map(\.lineID))
                snapshot.watch = watch
                snapshot.lines = snapshot.lines.filter { keep.contains($0.key) }
            }
            change(&snapshot)
            if snapshot != snapshots[index] { snapshots[index] = snapshot }
        } else {
            var snapshot = BusSnapshot(watch: watch)
            change(&snapshot)
            snapshots.append(snapshot)
        }
    }
}
