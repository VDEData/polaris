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

    /// The trip changed and its search hasn't started yet: the list still shows the old trip's routes.
    var isWaiting: Bool { latest != nil && latest != searched }

    func needsSearch(_ query: JourneyQuery) -> Bool { query != searched }

    /// Resolves where you are, then starts the search for this trip, if it is still the one asked for.
    func run(_ query: JourneyQuery, resolve: (JourneyQuery) async -> JourneyQuery, start: (JourneyQuery) -> Void) async {
        latest = query
        let resolved = await resolve(query)
        guard !Task.isCancelled, latest == query else { return }
        start(resolved)
        searched = query
    }
}
