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
        let known = snapshot(watch)
        if let known, known.lines.keys.contains(where: { known.isFresh($0, at: now) }) {
            if !known.approaching(at: now).isEmpty { return .live }
            // None is only true with an answer about every line, and none failed since.
            if known.failed.isEmpty, known.lines.keys.allSatisfy({ known.isFresh($0, at: now) }) { return .noBuses }
        }
        if elsewhere.contains(key) { return .notTfL }
        // Nothing asked yet is on its way, not missing.
        return known.map { $0.failed.isEmpty } ?? true && (loading.contains(key) || known == nil) ? .loading : .unavailable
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
        for watch in watches { take(watch) }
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
        guard !Task.isCancelled else { return }
        for watch in watches {
            guard let item = watch.allLines.first(where: { $0.lineID == lineID }) else { continue }
            guard let match = BusWatch.resolve(item, for: watch, in: found) else { continue }
            update(watch) { snapshot in
                guard snapshot.watch.allLines.contains(where: { $0.lineID == lineID }) else { return }
                snapshot.lines[lineID] = .init(line: item, route: match.route, stopIndex: match.stop, endIndex: match.end)
            }
        }
    }

    private func ask(_ lineIDs: [String], for watches: [BusWatch], appKey: String?, final: Bool = false) async {
        // The first look may be cut short by a line TfL doesn't know; the last says what's missing.
        func couldNotAsk(_ ids: Set<String>) {
            guard final else { return }
            for watch in watches {
                let mine = Set(watch.allLines.map(\.lineID))
                // With no line's route known, nothing could be asked for the ride at all.
                let missing = snapshot(watch)?.lines.isEmpty ?? true ? mine : mine.intersection(ids)
                if !missing.isEmpty { update(watch) { $0.failed.formUnion(missing) } }
            }
        }
        guard !lineIDs.isEmpty else { return couldNotAsk([]) }
        do {
            let answer = try await feed.arrivals(lineIDs, appKey: appKey)
            guard !Task.isCancelled else { return }
            for watch in watches {
                let ids = Set(watch.allLines.map(\.lineID)).intersection(answer.answered.keys)
                guard !ids.isEmpty else { continue }
                update(watch) { snapshot in
                    let newer = ids.filter { id in snapshot.answered[id].map { answer.answered[id]! >= $0 } ?? true }
                    snapshot.failed.subtract(newer)
                    guard !newer.isEmpty else { return }
                    let mine = answer.predictions.filter { $0.lineID.isEmpty || newer.contains($0.lineID) }
                    // Lines not answered for this time keep the times they had.
                    let others = snapshot.predictions.filter { !newer.contains($0.lineID) && !$0.lineID.isEmpty }
                    snapshot.predictions = BusSnapshot.merged(mine + others, over: snapshot.predictions, at: answer.at)
                    for id in newer { snapshot.answered[id] = answer.answered[id] }
                }
            }
            couldNotAsk(Set(lineIDs).subtracting(answer.answered.keys))
        } catch {
            couldNotAsk(Set(lineIDs))
        }
    }

    /// The lines to follow for a ride, as last asked. An answer still on its way for an earlier list
    /// fills in what it can and doesn't bring that list back.
    private func take(_ watch: BusWatch) {
        guard let index = snapshots.firstIndex(where: { $0.watch.samePrimary(as: watch) }), snapshots[index].watch != watch else { return }
        let keep = Set(watch.allLines.map(\.lineID))
        snapshots[index].watch = watch
        snapshots[index].lines = snapshots[index].lines.filter { keep.contains($0.key) }
    }

    private func update(_ watch: BusWatch, _ change: (inout BusSnapshot) -> Void) {
        if let index = snapshots.firstIndex(where: { $0.watch.samePrimary(as: watch) }) {
            var snapshot = snapshots[index]
            change(&snapshot)
            if snapshot != snapshots[index] { snapshots[index] = snapshot }
        } else {
            var snapshot = BusSnapshot(watch: watch)
            change(&snapshot)
            snapshots.append(snapshot)
        }
    }
}
