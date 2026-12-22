import Foundation

/// TfL's bus routes and arrival times, asked for once however many screens want them: the map, a
/// route's page, the results and Go share this. Routes are kept while the app runs; a line's
/// arrivals for 30 seconds, as long as TfL itself keeps them. A request already on its way is
/// joined rather than repeated, and finishes even if the screen that asked has gone.
@MainActor
final class TfLBusFeed {
    typealias Transport = @Sendable (URLRequest) async throws -> Data

    struct BudgetExhausted: Error {}

    struct Arrivals: Sendable {
        var predictions: [TfLBuses.Prediction]
        /// When TfL answered: the oldest, where the lines were asked for at different times.
        var at: Date
        /// The same for each line it answered about; one missing couldn't be asked.
        var answered: [String: Date] = [:]
    }

    static let refreshEvery: TimeInterval = 30

    private var routes: [String: [TfLBuses.Route]] = [:]
    private var routeRequests: [String: Task<[TfLBuses.Route]?, Never>] = [:]
    private var arrivals: [String: Arrivals] = [:]
    private var arrivalRequests: [String: Task<Void, any Error>] = [:]
    /// Lines TfL failed to answer about, and when it was asked: not again within the half minute.
    private var failures: [String: (at: Date, error: any Error)] = [:]
    private let transport: Transport
    private let budget: TfLRequestBudget
    private let clock: @Sendable () -> Date

    init(transport: @escaping Transport, budget: TfLRequestBudget, clock: @escaping @Sendable () -> Date) {
        self.transport = transport
        self.budget = budget
        self.clock = clock
    }

    func data(for request: URLRequest, appKey: String?) async throws -> Data {
        guard budget.take(appKey: appKey, now: clock()) else { throw BudgetExhausted() }
        return try await transport(request)
    }

    /// Requests TfL would still take this minute.
    func remaining(appKey: String?) -> Int { budget.remaining(appKey: appKey, now: clock()) }

    // MARK: Routes

    /// A line's route in one direction, or nil when TfL couldn't be asked.
    func route(_ lineID: String, _ direction: String, appKey: String?) async -> [TfLBuses.Route]? {
        let key = "\(lineID)|\(direction)"
        if let known = routes[key] { return known }
        if let request = routeRequests[key] { return await request.value }
        let request = Task { () -> [TfLBuses.Route]? in
            defer { routeRequests[key] = nil }
            do {
                let data = try await data(for: TfLBuses.routeRequest(lineID, direction: direction, appKey: appKey), appKey: appKey)
                let parsed = try await Self.parseRoutes(data)
                routes[key] = parsed
                return parsed
            } catch ProviderError.http(let code) where (400..<500).contains(code) && code != 429 {
                // TfL's way of saying there's no such route that way: an answer, not worth asking again.
                routes[key] = []
                return []
            } catch {
                return nil
            }
        }
        routeRequests[key] = request
        return await request.value
    }

    /// Both ways along a line. `complete` only when both answered: with one missing, a stop that
    /// isn't found may be on the other.
    func bothWays(_ lineID: String, appKey: String?) async -> (routes: [TfLBuses.Route], complete: Bool) {
        async let outbound = route(lineID, "outbound", appKey: appKey)
        async let inbound = route(lineID, "inbound", appKey: appKey)
        let (out, back) = await (outbound, inbound)
        return ((out ?? []) + (back ?? []), out != nil && back != nil)
    }

    func knowsRoute(_ lineID: String) -> Bool { routes["\(lineID)|outbound"] != nil && routes["\(lineID)|inbound"] != nil }

    // MARK: Arrivals

    /// What TfL last said about these lines, if it's under half a minute old for every one of them.
    func recent(_ lineIDs: [String]) -> Arrivals? {
        let now = clock()
        let known = lineIDs.compactMap { arrivals[$0] }
        guard !known.isEmpty, known.count == lineIDs.count, let oldest = known.map(\.at).min(),
              now.timeIntervalSince(oldest) < Self.refreshEvery else { return nil }
        return joined(lineIDs, known: known, at: oldest)
    }

    /// When asking about these lines again would bring anything new: half a minute after TfL's last
    /// answer, whoever asked for it. Two screens that go by this change together.
    func due(_ lineIDs: [String], asked: Date) -> Date {
        let known = lineIDs.compactMap { arrivals[$0]?.at }.filter { asked.timeIntervalSince($0) < Self.refreshEvery }
        return (known.min() ?? asked).addingTimeInterval(Self.refreshEvery)
    }

    private func joined(_ lineIDs: [String], known: [Arrivals], at: Date) -> Arrivals {
        Arrivals(predictions: known.flatMap(\.predictions), at: at, answered: known.reduce(into: [:]) { $0.merge($1.answered) { $1 } })
    }

    /// Every bus's times on these lines. Lines asked for in the last half minute aren't asked for
    /// again, whether TfL answered or not. Throws when it has answered about none of them.
    func arrivals(_ lineIDs: [String], appKey: String?) async throws -> Arrivals {
        let now = clock()
        let isStale = { [arrivals] (id: String) in arrivals[id].map { now.timeIntervalSince($0.at) >= Self.refreshEvery } ?? true }
        let stale = lineIDs.filter(isStale)
        let joining = stale.compactMap { arrivalRequests[$0] }
        var missing = stale.filter { arrivalRequests[$0] == nil }
        let resting = missing.filter { id in failures[id].map { now.timeIntervalSince($0.at) < Self.refreshEvery } ?? false }
        missing.removeAll(where: resting.contains)
        var problem = resting.lazy.compactMap { [failures] in failures[$0]?.error }.first
        if !missing.isEmpty {
            let request = ask(missing, at: now, appKey: appKey)
            for id in missing { arrivalRequests[id] = request }
            do { try await request.value } catch { problem = error }
        }
        for request in joining {
            do { try await request.value } catch { problem = error }
        }
        // An old answer isn't passed off as one just given.
        let known = lineIDs.compactMap { id in arrivals[id].flatMap { now.timeIntervalSince($0.at) < Self.refreshEvery ? $0 : nil } }
        if known.isEmpty, let problem { throw problem }
        return joined(lineIDs, known: known, at: known.map(\.at).min() ?? now)
    }

    private func ask(_ lineIDs: [String], at asked: Date, appKey: String?) -> Task<Void, any Error> {
        Task {
            defer { for id in lineIDs { arrivalRequests[id] = nil } }
            do {
                let data = try await data(for: TfLBuses.arrivalsRequest(lineIDs: lineIDs, appKey: appKey), appKey: appKey)
                let parsed = try await Self.parseArrivals(data)
                // One line asked for alone is its own, whatever TfL calls it in the answer.
                let byLine = Dictionary(grouping: parsed) { lineIDs.count == 1 || $0.lineID.isEmpty ? lineIDs[0] : $0.lineID }
                answered(lineIDs, with: byLine)
            } catch ProviderError.http(let code) where (400..<500).contains(code) && code != 429 {
                // It doesn't know the line, so nothing runs on it. Among several it won't say which
                // (and refuses them all), so they can each be asked for again.
                guard lineIDs.count == 1 else { throw ProviderError.http(code) }
                answered(lineIDs, with: [:])
            } catch {
                // An allowance that's spent asked TfL nothing.
                if !(error is BudgetExhausted) { for id in lineIDs { failures[id] = (asked, error) } }
                throw error
            }
        }
    }

    private func answered(_ lineIDs: [String], with predictions: [String: [TfLBuses.Prediction]]) {
        let at = clock()
        for id in lineIDs {
            arrivals[id] = Arrivals(predictions: predictions[id] ?? [], at: at, answered: [id: at])
            failures[id] = nil
        }
    }

    /// Waits for any request already on its way for these lines, then gives what's recent.
    func settled(_ lineIDs: [String]) async -> Arrivals? {
        for request in lineIDs.compactMap({ arrivalRequests[$0] }) { try? await request.value }
        return recent(lineIDs)
    }

    // MARK: Reading them

    // A busy line's answer is a hundred kilobytes and four hundred times, every half minute, while
    // buses glide on the map: read off the main thread.
    @concurrent nonisolated static func parseArrivals(_ data: Data) async throws -> [TfLBuses.Prediction] {
        try TfLBuses.parseArrivals(data)
    }

    @concurrent private nonisolated static func parseRoutes(_ data: Data) async throws -> [TfLBuses.Route] {
        try TfLBuses.parseRoutes(data)
    }
}
