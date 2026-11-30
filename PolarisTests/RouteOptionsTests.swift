import Foundation
import Testing
@testable import Polaris

/// Options on the routes page and the searches it causes: the order and rules apply as they
/// change, the time once when Options closes, nothing when the page has gone, and a trip is
/// searched once, never stale. These drive the same types and calls the page uses.
@MainActor
struct RouteOptionsTests {
    private let ten = Calendar.current.date(bySettingHour: 10, minute: 0, second: 0, of: .now)!
    private let eleven = Calendar.current.date(bySettingHour: 11, minute: 0, second: 0, of: .now)!
    private let quarterPast = Calendar.current.date(bySettingHour: 11, minute: 15, second: 0, of: .now)!

    private func settings() -> AppSettings {
        let name = "RouteOptionsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return AppSettings(defaults: defaults)
    }

    private func trip(to name: String = "B") -> JourneyQuery {
        JourneyQuery(origin: Place(name: "A", coordinate: .init(latitude: 51.5, longitude: -0.1)),
                     destination: Place(name: name, coordinate: .init(latitude: 51.51, longitude: -0.02)), time: .leaveNow)
    }

    // MARK: Options

    @Test func theTimeAppliesOnceWhenOptionsCloses() async {
        let model = RouteOptionsModel(settings: settings())
        let run = RouteSearchRun()
        var query = trip(), starts: [JourneyQuery] = []
        await run.run(query, resolve: { $0 }, start: { starts.append($0) })
        model.show(current: query.time)
        model.pick(.depart, now: ten)
        model.setDate(eleven)
        model.setDate(quarterPast)
        #expect(!run.needsSearch(query), "nothing applies while Options is up")
        #expect(model.dismissed(pageStays: true, applyingTo: &query))
        #expect(query.time == .departAt(quarterPast))
        // The page's task: one search for the changed trip.
        if run.needsSearch(query) { await run.run(query, resolve: { $0 }, start: { starts.append($0) }) }
        #expect(starts.count == 2, "the first trip, then one for the new time")
        // Another close signal (the binding and a push both firing): nothing more.
        #expect(!model.dismissed(pageStays: true, applyingTo: &query))
        #expect(!run.needsSearch(query))
    }

    @Test func showingAgainKeepsThePendingTime() {
        let model = RouteOptionsModel(settings: settings())
        model.show(current: .leaveNow)
        model.pick(.arrive, now: ten)
        // Its button tapped again beside the panel, or the sheet rebuilt as a panel by a fold.
        model.show(current: .leaveNow)
        #expect(model.time == .arriveBy(ten))
        #expect(model.isShowing)
    }

    @Test func goingBackAppliesNothing() {
        let model = RouteOptionsModel(settings: settings())
        var query = trip()
        model.show(current: query.time)
        model.pick(.depart, now: ten)
        #expect(!model.dismissed(pageStays: false, applyingTo: &query))
        #expect(query.time == .leaveNow, "a popped page searches nothing")
        #expect(!model.isShowing)
    }

    @Test func closingUnchangedChangesNothing() {
        let model = RouteOptionsModel(settings: settings())
        var query = trip()
        model.show(current: query.time)
        model.pick(.arrive, now: ten)
        model.pick(.now)
        #expect(!model.dismissed(pageStays: true, applyingTo: &query))
    }

    @Test func pickingAKindKeepsTheWheel() {
        let model = RouteOptionsModel(settings: settings())
        model.pick(.depart, now: ten)
        model.setDate(eleven)
        model.pick(.arrive, now: ten)
        #expect(model.time == .arriveBy(eleven))
        model.pick(.now)
        model.setDate(eleven)
        #expect(model.time == .leaveNow, "leave now has no wheel")
    }

    @Test func orderAndRulesApplyAsTheyChange() {
        let settings = settings()
        let model = RouteOptionsModel(settings: settings)
        model.settings.sortOrder = .fastest
        model.settings.routeFilter.maxChanges = 0
        #expect(settings.sortOrder == .fastest && settings.routeFilter.maxChanges == 0)
        #expect(!model.isUsual)
    }

    @Test func resetPutsAllThreeBackAndIsOffWhenUsual() {
        let settings = settings()
        let model = RouteOptionsModel(settings: settings)
        #expect(model.isUsual)
        settings.sortOrder = .leastWalking
        #expect(!model.isUsual, "a sort alone counts")
        model.pick(.depart, now: ten)
        settings.routeFilter.avoided.insert(.bus)
        model.reset()
        #expect(model.isUsual)
        #expect(model.time == .leaveNow && settings.sortOrder == .best && settings.routeFilter.activeCount == 0)
    }

    // MARK: Searches

    /// Waits for a location fix, as the page does for Current Location.
    private func slowFix(_ trip: JourneyQuery) async -> JourneyQuery {
        try? await Task.sleep(for: .milliseconds(150))
        return trip
    }

    @Test func aSearchCutShortSearchesWhenAskedAgain() async {
        let run = RouteSearchRun()
        var starts: [JourneyQuery] = []
        let first = trip()
        await run.run(first, resolve: { $0 }, start: { starts.append($0) })
        var later = first
        later.time = .departAt(ten)
        // A route opened while it waits for a fix: the page's task is cancelled.
        let waiting = Task { await run.run(later, resolve: slowFix, start: { starts.append($0) }) }
        await Task.yield()
        #expect(run.isWaiting, "the list says it's asking, over the old routes")
        waiting.cancel()
        await waiting.value
        #expect(starts == [first])
        #expect(run.needsSearch(later), "back on the page, the new trip still searches")
        await run.run(later, resolve: { $0 }, start: { starts.append($0) })
        #expect(starts == [first, later])
        #expect(!run.isWaiting)
    }

    @Test func aSlowSearchNeverStartsAfterANewerOne() async {
        let run = RouteSearchRun()
        var starts: [JourneyQuery] = []
        let before = trip(to: "B"), swapped = trip(to: "C")
        // A pull to refresh waiting on a fix, then From and To swapped.
        let refresh = Task { await run.run(before, resolve: slowFix, start: { starts.append($0) }) }
        await Task.yield()
        await run.run(swapped, resolve: { $0 }, start: { starts.append($0) })
        await refresh.value
        #expect(starts == [swapped], "the stale trip never searches")
        #expect(!run.needsSearch(swapped))
    }
}
