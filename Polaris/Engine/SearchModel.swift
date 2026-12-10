import Foundation
import Observation

enum ProviderStatus: Equatable {
    case loading
    case done(Int)
    case failed(String)
    case off(String)
}

/// One search across every enabled source. Results merge in as each source
/// answers, so the fast ones show while the slow ones are still working.
@MainActor @Observable
final class SearchModel {
    private(set) var query: JourneyQuery?
    private(set) var statuses: [ProviderID: ProviderStatus] = [:]
    /// Every source's journeys, merged; the view ranks them by the chosen order.
    private(set) var journeys: [Journey] = []
    private(set) var appleEstimate: AppleEstimate?
    /// TfL's reports on the network, checked against every source's journeys.
    private(set) var network: NetworkStatus?
    /// TfL's status is still on its way: the search isn't over until it's in (or has failed), so
    /// the top pick isn't remembered before delays can move it.
    private(set) var checkingNetwork = false
    /// From and to are the same place (or within `samePlaceDistance`): nothing to plan, nothing asked.
    private(set) var alreadyThere = false
    /// When this list's search started: how old its times are (`StaleResults`).
    private(set) var searchedAt: Date?
    private var found: [Journey] = []
    private var task: Task<Void, Never>?
    private let usage: GoogleUsage

    init(usage: GoogleUsage = .shared) { self.usage = usage }

    /// The network's status is the same for every search for a few minutes.
    private static var cachedNetwork: (at: Date, status: NetworkStatus)?
    nonisolated static let networkFreshFor: TimeInterval = 3 * 60
    /// How long a board still mentions what the last status said. Only while it's fresh
    /// (`networkFreshFor`) does it strike a departure as not running; after that it reports when
    /// TfL said so. Boards never ask TfL themselves: they use what the last search fetched.
    static let networkMarksFor: TimeInterval = 30 * 60
    /// Closer than this, the start and the end are the same place.
    nonisolated static let samePlaceDistance: Double = 100

    /// The network status a board marks its departures with, and when TfL gave it, if a search
    /// fetched one lately.
    static func networkForBoards(now: Date = .now) -> (status: NetworkStatus, checked: Date)? {
        #if DEBUG
        if Demo.disrupted { return (Demo.disruptedNetwork, now) }
        #endif
        guard let cached = cachedNetwork, now.timeIntervalSince(cached.at) < networkMarksFor else { return nil }
        return (cached.status, cached.at)
    }

    /// Nothing to plan: the trip starts where it ends.
    nonisolated static func isSamePlace(_ query: JourneyQuery) -> Bool {
        query.origin.coordinate.distance(to: query.destination.coordinate) < samePlaceDistance
    }

    /// The route that led each recent search, by trip and order, so the next search a few minutes
    /// later keeps it first unless something material changed (`JourneyRanker.rank(keeping:)`).
    private static var leads: [String: (signature: String, at: Date)] = [:]
    static let leadKeptFor: TimeInterval = 15 * 60

    nonisolated static func leadKey(_ query: JourneyQuery, sort: SortOrder) -> String {
        let place = { (c: Coordinate) in String(format: "%.3f,%.3f", c.latitude, c.longitude) }
        let time: String = switch query.time {
        case .leaveNow: "now"
        case .departAt(let date): "d\(Int(date.timeIntervalSince1970 / 600))"
        case .arriveBy(let date): "a\(Int(date.timeIntervalSince1970 / 600))"
        }
        return [place(query.origin.coordinate), place(query.destination.coordinate), time, sort.rawValue].joined(separator: "|")
    }

    static func lastLead(for query: JourneyQuery, sort: SortOrder, now: Date = .now) -> String? {
        guard let lead = leads[leadKey(query, sort: sort)], now.timeIntervalSince(lead.at) < leadKeptFor else { return nil }
        return lead.signature
    }

    static func remember(lead signature: String, for query: JourneyQuery, sort: SortOrder, now: Date = .now) {
        leads = leads.filter { now.timeIntervalSince($0.value.at) < leadKeptFor }
        leads[leadKey(query, sort: sort)] = (signature, now)
    }

    var isSearching: Bool { Self.isStillSearching(statuses, checkingNetwork: checkingNetwork) }

    nonisolated static func isStillSearching(_ statuses: [ProviderID: ProviderStatus], checkingNetwork: Bool) -> Bool {
        checkingNetwork || statuses.values.contains(.loading)
    }

    /// A status this old is as good as a new one: what a search would use without asking again.
    nonisolated static func isFresh(checked: Date, now: Date) -> Bool { now.timeIntervalSince(checked) < networkFreshFor }

    func search(_ query: JourneyQuery, settings: AppSettings) {
        searchedAt = .now
        task?.cancel()
        // The cancelled search's status check won't clear it.
        checkingNetwork = false
        self.query = query
        found = []
        journeys = []
        appleEstimate = nil
        network = nil
        statuses = [:]
        alreadyThere = Self.isSamePlace(query)
        // Already there: no source is asked anything.
        guard !alreadyThere else { return }
        #if DEBUG
        if Demo.disrupted {
            let stale = TimesDemo.takeStale()
            found = TimesDemo.folding(TimesDemo.retimed(Demo.disruptedJourneys(query), for: query, stale: stale))
            if stale { searchedAt = Date.now.addingTimeInterval(-9 * 60) }
            network = Demo.disruptedNetwork
            statuses = [.google: .off("Turned off"), .tfl: .done(found.filter { $0.providers.contains(.tfl) }.count),
                        .transitous: .done(found.filter { $0.providers.contains(.transitous) }.count), .apple: .off("Turned off")]
            publish()
            return
        }
        #endif

        // Google within its free monthly allowance: every deep-search way under 700 this month,
        // one under 900, none past that.
        let google = Self.googlePlan(enabled: settings.isEnabled(.google), hasKey: settings.googleKey != nil,
                                     deep: settings.deepSearch, allowance: usage.allowance, now: .now)
        let googleRequests = if case .ask(let n) = google { n } else { 0 }
        let providers: [any JourneyProvider] = [
            GoogleRoutesProvider(apiKey: settings.googleKey, maxRequests: googleRequests),
            TfLProvider(appKey: settings.tflKey),
            TransitousProvider(),
        ]
        for provider in providers {
            if provider.id == .google, case .off(let why) = google { statuses[provider.id] = .off(why) }
            else if !settings.isEnabled(provider.id) { statuses[provider.id] = .off("Turned off") }
            else { statuses[provider.id] = .loading }
        }
        if statuses[.google] == .loading { usage.spend(googleRequests) }
        statuses[.apple] = settings.isEnabled(.apple) ? .loading : .off("Turned off")

        let deep = settings.deepSearch
        let checksNetwork = settings.isEnabled(.tfl)
        checkingNetwork = checksNetwork
        let tflKey = settings.tflKey
        let active = providers.filter { statuses[$0.id] == .loading }
        task = Task {
            await withTaskGroup(of: Void.self) { group in
                for provider in active {
                    group.addTask {
                        let result: Result<[Journey], any Error>
                        do { result = .success(try await provider.journeys(for: query, deep: deep)) } catch { result = .failure(error) }
                        await self.receive(result, from: provider.id)
                    }
                }
                if statuses[.apple] == .loading {
                    group.addTask { await self.estimateWithApple(query) }
                }
                if checksNetwork {
                    group.addTask { await self.loadNetwork(appKey: tflKey) }
                }
            }
        }
    }

    private func receive(_ result: Result<[Journey], any Error>, from provider: ProviderID) {
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let new):
            found += new
            publish()
            statuses[provider] = .done(new.count)
        case .failure(let error):
            statuses[provider] = .failed(Self.describe(error))
        }
    }

    private func publish() {
        let merged = JourneyMerger.merge(found)
        guard let network else {
            journeys = merged
            return
        }
        journeys = merged.map { journey in
            var journey = journey
            journey.notices = network.notices(for: journey)
            return journey
        }
    }

    private func loadNetwork(appKey: String?) async {
        let status = await Self.networkStatus(appKey: appKey)
        // A newer search has its own check under way.
        guard !Task.isCancelled else { return }
        // Without it the routes still show, just unchecked.
        if let status {
            network = status
            publish()
        }
        checkingNetwork = false
    }

    enum GooglePlan: Equatable, Sendable { case ask(Int), off(String) }
    /// What a search asks Google: every deep-search way under 700 this month, one under 900, none past.
    nonisolated static func googlePlan(enabled: Bool, hasKey: Bool, deep: Bool, allowance: GoogleAllowance, now: Date) -> GooglePlan {
        guard enabled else { return .off("Turned off") }
        guard hasKey else { return .off("Add a key in Settings") }
        let requests = allowance.searchRequests(deep: deep, variants: GoogleRoutesProvider.variants.count, now: now)
        return requests > 0 ? .ask(requests) : .off("Free allowance used this month")
    }

    /// TfL's network status, shared by searches and re-plans: two requests, kept 3 minutes.
    static func networkStatus(appKey: String?) async -> NetworkStatus? {
        if let cached = cachedNetwork, Date.now.timeIntervalSince(cached.at) < networkFreshFor { return cached.status }
        guard let status = try? await NetworkStatus.fetch(appKey: appKey) else { return nil }
        cachedNetwork = (.now, status)
        return status
    }

    private func estimateWithApple(_ query: JourneyQuery) async {
        do {
            let estimate = try await AppleEstimator.estimate(query)
            guard !Task.isCancelled else { return }
            appleEstimate = estimate
            statuses[.apple] = .done(1)
        } catch {
            // A search replaced since: its failure isn't the new one's.
            guard !Task.isCancelled else { return }
            statuses[.apple] = .failed(Self.describe(error))
        }
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? ProviderError { return error.errorDescription ?? "Failed" }
        if (error as? URLError)?.code == .notConnectedToInternet { return "Offline" }
        if (error as? URLError)?.code == .timedOut { return "Timed out" }
        return "No routes"
    }
}
