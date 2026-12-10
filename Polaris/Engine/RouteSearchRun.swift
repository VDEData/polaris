import Foundation

/// The routes page's searches: which trip the list's routes are for, and whether a newer trip is
/// still waiting (for a location fix) to be searched. A trip counts as searched only once its
/// search has started, so one cut short (the page left, or the trip changed again) searches when
/// it's next asked for, and a slow one never starts after a newer one.
@MainActor @Observable
final class RouteSearchRun {
    /// The trip whose search has started: the list shows its routes.
    private(set) var searched: JourneyQuery?
    /// The latest trip asked for, started or not.
    private(set) var latest: JourneyQuery?
    /// A trip waiting for its location fix; a second ask for it (a pull to refresh during the
    /// opening search's wait) waits on the same fix and starts nothing more.
    private var waiting: Waiting?
    /// How many asks joined a wait already running (for tests to wait on).
    private(set) var joins = 0

    private final class Waiting {
        let query: JourneyQuery
        let fix: Task<JourneyQuery, Never>
        var started = false
        init(query: JourneyQuery, fix: Task<JourneyQuery, Never>) {
            self.query = query
            self.fix = fix
        }
    }

    /// The trip changed and its search hasn't started yet: the list still shows the old trip's routes.
    var isWaiting: Bool { latest != nil && latest != searched }

    /// The trip the listed routes were searched for. While a changed trip waits for its search,
    /// that is still the old one, so its time is what a route's board reaches from; `asked` stands
    /// in before any search has started.
    func listed(_ asked: JourneyQuery) -> JourneyQuery { searched ?? asked }

    /// Asks for this trip. Already searched, it just becomes the latest again (a swap and a swap
    /// back inside a fix's wait); `again` searches it anyway (pull to refresh). Otherwise resolves
    /// where you are, then starts the search, if it is still the one asked for.
    func run(_ query: JourneyQuery, again: Bool = false,
             resolve: @escaping @MainActor (JourneyQuery) async -> JourneyQuery,
             start: (JourneyQuery) -> Void) async {
        latest = query
        guard again || query != searched else { return }
        let wait: Waiting
        if let waiting, waiting.query == query {
            wait = waiting
            joins += 1
        } else {
            wait = Waiting(query: query, fix: Task { await resolve(query) })
            waiting = wait
        }
        let resolved = await wait.fix.value
        if waiting === wait { waiting = nil }
        guard !Task.isCancelled, latest == query, !wait.started else { return }
        wait.started = true
        start(resolved)
        searched = query
    }
}
