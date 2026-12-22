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
    }

    static let refreshEvery: TimeInterval = 30

    private var routes: [String: [TfLBuses.Route]] = [:]
    private var routeRequests: [String: Task<[TfLBuses.Route]?, Never>] = [:]
    private var arrivals: [String: Arrivals] = [:]
    private var arrivalRequests: [String: Task<Void, any Error>] = [:]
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
        return Arrivals(predictions: known.flatMap(\.predictions), at: oldest)
    }

    /// Every bus's times on these lines. Lines answered in the last half minute aren't asked for again.
    func arrivals(_ lineIDs: [String], appKey: String?) async throws -> Arrivals {
        let now = clock()
        let isStale = { [arrivals] (id: String) in arrivals[id].map { now.timeIntervalSince($0.at) >= Self.refreshEvery } ?? true }
        let stale = lineIDs.filter(isStale)
        let joining = stale.compactMap { arrivalRequests[$0] }
        let missing = stale.filter { arrivalRequests[$0] == nil }
        if !missing.isEmpty {
            let request = Task {
                defer { for id in missing { arrivalRequests[id] = nil } }
                let data = try await data(for: TfLBuses.arrivalsRequest(lineIDs: missing, appKey: appKey), appKey: appKey)
                let parsed = try await Self.parseArrivals(data)
                let at = clock()
                // One line asked for alone is its own, whatever TfL calls it in the answer.
                let byLine = Dictionary(grouping: parsed) { missing.count == 1 || $0.lineID.isEmpty ? missing[0] : $0.lineID }
                for id in missing { arrivals[id] = Arrivals(predictions: byLine[id] ?? [], at: at) }
            }
            for id in missing { arrivalRequests[id] = request }
            try await request.value
        }
        for request in joining { try await request.value }
        let known = lineIDs.compactMap { arrivals[$0] }
        return Arrivals(predictions: known.flatMap(\.predictions), at: known.map(\.at).min() ?? now)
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
