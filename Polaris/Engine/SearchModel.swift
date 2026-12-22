import Foundation
import MapKit
import Observation

enum ProviderStatus: Equatable {
    case loading
    case done(Int)
    case failed(SourceFailure)
    case off(String)
}

/// Why a source gave no routes. The page says different things for a phone with no signal, a
/// planner that can't be reached and a trip nobody serves.
enum SourceFailure: Equatable, Sendable {
    /// The phone has no way out.
    case offline
    /// It answered: it has no routes for this trip.
    case noRoutes
    /// Asked, with no usable answer, and why: "Timed out", "Key rejected".
    case unreachable(String)

    init(_ error: any Error) {
        if let error = error as? ProviderError {
            self = error == .noRoutes ? .noRoutes : .unreachable(error.errorDescription ?? "Didn't answer")
        } else if let error = error as? URLError {
            self = error.meansOffline ? .offline : .unreachable(error.code == .timedOut ? "Timed out" : "Didn't answer")
        } else if (error as? MKError)?.code == .directionsNotFound {
            self = .noRoutes
        } else {
            self = .unreachable("Didn't answer")
        }
    }

    var words: String {
        switch self {
        case .offline: "Offline"
        case .noRoutes: "No routes"
        case .unreachable(let why): why
        }
    }
}

extension URLError {
    /// The phone couldn't get out at all, rather than the other end not answering. A name that
    /// can't be looked up is how a phone with a bar of signal and no data usually fails.
    var meansOffline: Bool {
        [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .cannotFindHost].contains(code)
    }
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
    private let asking: Dependencies
    /// The list is about to change for answers already in `found` (`publishSoon`).
    private var gathering: Task<Void, Never>?

    /// Who a search asks: a test's own sources stand in for the networks.
    struct Dependencies {
        /// The planners, given Google's key and how many requests it may have, and TfL's key.
        var providers: @MainActor (_ googleKey: String?, _ googleRequests: Int, _ tflKey: String?) -> [any JourneyProvider]
        var network: @MainActor (_ tflKey: String?) async -> NetworkStatus?
        var apple: @MainActor (JourneyQuery) async throws -> AppleEstimate
        /// How long a source's later answers gather before the list changes for them.
        var settling: Duration

        static let live = Dependencies(
            providers: { googleKey, googleRequests, tflKey in
                [GoogleRoutesProvider(apiKey: googleKey, maxRequests: googleRequests), TfLProvider(appKey: tflKey), TransitousProvider()]
            },
            network: { await SearchModel.networkStatus(appKey: $0) },
            apple: { try await AppleEstimator.estimate($0) },
            settling: .milliseconds(500))
    }

    init(usage: GoogleUsage = .shared, asking: Dependencies = .live) {
        self.usage = usage
        #if DEBUG
        self.asking = ScreenDemo.asking ?? asking
        #else
        self.asking = asking
        #endif
    }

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
        gathering?.cancel()
        gathering = nil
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
        let providers = asking.providers(settings.googleKey, googleRequests, settings.tflKey)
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
                        do {
                            result = .success(try await provider.journeys(for: query, deep: deep) { await self.receive($0) })
                        } catch { result = .failure(error) }
                        await self.finish(result, from: provider.id)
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

    /// Some of a source's journeys, while it may still have more coming: its status stays "loading"
    /// until the last. The first routes show at once; later ones a moment after, together, so the
    /// list isn't reordered for every one.
    private func receive(_ new: [Journey]) {
        guard !Task.isCancelled else { return }
        found += new
        if journeys.isEmpty { publish() } else { publishSoon() }
    }

    /// A source has said all it will.
    private func finish(_ result: Result<[Journey], any Error>, from provider: ProviderID) {
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let all):
            publish()
            statuses[provider] = .done(all.count)
        case .failure(let error):
            statuses[provider] = .failed(SourceFailure(error))
        }
    }

    private func publishSoon() {
        guard gathering == nil else { return }
        let settling = asking.settling
        gathering = Task {
            try? await Task.sleep(for: settling)
            guard !Task.isCancelled else { return }
            publish()
        }
    }

    private func publish() {
        gathering?.cancel()
        gathering = nil
        journeys = Self.keepingIDs(of: journeys, in: JourneyMerger.merge(found))
            .map { Self.noticed($0, network: network, linesChecked: !checkingNetwork) }
    }

    /// The journey with what TfL says about it: the network's status, then what came with its own
    /// rides, as information. That is the only word there is on a bus. For the Tube and trains the
    /// status knows which stretch of a line is hit, so what the journey says of a whole line is
    /// used only when the status was asked for and never came (`linesChecked`, with no `network`).
    nonisolated static func noticed(_ journey: Journey, network: NetworkStatus?, linesChecked: Bool) -> Journey {
        var journey = journey
        journey.notices = network?.notices(for: journey) ?? []
        let said = Set(journey.notices.map(Notices.key))
        for leg in journey.legs {
            let coveredByStatus = ![.bus, .coach, .ferry, .cableCar, .other].contains(leg.mode)
            for report in leg.reports ?? [] where !(report.isLine && coveredByStatus && (network != nil || !linesChecked)) {
                let notice = ServiceNotice(title: report.title, detail: report.detail, severity: .minor, source: .tfl, leg: leg.id)
                if !said.contains(Notices.key(notice)) { journey.notices.append(notice) }
            }
        }
        return journey
    }

    /// The journeys as merged now, each with the id its copy on screen already has: another source's
    /// copy taking the lead of a route leaves its card where it is, rather than swapping it for a new one.
    nonisolated static func keepingIDs(of shown: [Journey], in merged: [Journey]) -> [Journey] {
        guard !shown.isEmpty else { return merged }
        var left = shown
        var ids: [Int: UUID] = [:]
        // The same departure first, then one close enough to be merged with it.
        for match in [{ (a: Journey, b: Journey) in a.firstBoarding == b.firstBoarding && a.routeSignature == b.routeSignature }, JourneyMerger.isSame] {
            for i in merged.indices where ids[i] == nil {
                guard let j = left.firstIndex(where: { match($0, merged[i]) }) else { continue }
                ids[i] = left.remove(at: j).id
            }
        }
        var used = Set(ids.values)
        return merged.enumerated().map { i, journey in
            var journey = journey
            // One not on screen keeps its own id, unless a card above has taken it over.
            journey.id = ids[i] ?? (used.contains(journey.id) ? UUID() : journey.id)
            used.insert(journey.id)
            return journey
        }
    }

    private func loadNetwork(appKey: String?) async {
        let status = await asking.network(appKey)
        // A newer search has its own check under way.
        guard !Task.isCancelled else { return }
        // Without it the routes still show, just unchecked.
        network = status
        checkingNetwork = false
        publish()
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
            let estimate = try await asking.apple(query)
            guard !Task.isCancelled else { return }
            appleEstimate = estimate
            statuses[.apple] = .done(1)
        } catch {
            // A search replaced since: its failure isn't the new one's.
            guard !Task.isCancelled else { return }
            statuses[.apple] = .failed(SourceFailure(error))
        }
    }
}
