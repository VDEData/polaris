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
        #expect(run.searched == query, "nothing applies while Options is up")
        #expect(model.dismissed(pageStays: true, applyingTo: &query, now: ten))
        #expect(query.time == .departAt(quarterPast))
        // The page's task, run on every change of trip: one search for the changed one.
        await run.run(query, resolve: { $0 }, start: { starts.append($0) })
        #expect(starts.count == 2, "the first trip, then one for the new time")
        // Another close signal (the binding and a push both firing): nothing more.
        #expect(!model.dismissed(pageStays: true, applyingTo: &query, now: ten))
        await run.run(query, resolve: { $0 }, start: { starts.append($0) })
        #expect(starts.count == 2, "asked again for a trip already searched: nothing more")
    }

    @Test func showingAgainKeepsThePendingTime() {
        let model = RouteOptionsModel(settings: settings())
        model.show(current: .leaveNow)
        // Arrive by starts an hour ahead (an arrival now has already passed).
        model.pick(.arrive, now: ten)
        // Its button tapped again beside the panel, or the sheet rebuilt as a panel by a fold.
        model.show(current: .leaveNow)
        #expect(model.time == .arriveBy(eleven))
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

    /// Stands in for the location fix: the search waits on it until the test opens it, and says
    /// when it has started waiting, so nothing depends on the order tasks happen to run in.
    @MainActor private final class Fix {
        private var opened: [CheckedContinuation<Void, Never>] = []
        private var reached: [CheckedContinuation<Void, Never>] = []
        private(set) var waiting = 0

        func resolve(_ trip: JourneyQuery) async -> JourneyQuery {
            waiting += 1
            reached.forEach { $0.resume() }
            reached = []
            await withCheckedContinuation { opened.append($0) }
            return trip
        }

        /// Returns once a search is waiting on the fix.
        func untilWaiting() async {
            guard waiting == 0 else { return }
            await withCheckedContinuation { reached.append($0) }
        }

        func open() {
            opened.forEach { $0.resume() }
            opened = []
        }
    }

    // Waits on a gate: a regression fails here instead of hanging the run.
    @Test(.timeLimit(.minutes(1))) func aSearchCutShortSearchesWhenAskedAgain() async {
        let run = RouteSearchRun()
        var starts: [JourneyQuery] = []
        let first = trip()
        await run.run(first, resolve: { $0 }, start: { starts.append($0) })
        var later = first
        later.time = .departAt(ten)
        let fix = Fix()
        // A route opened while it waits for a fix: the page's task is cancelled.
        let waiting = Task { await run.run(later, resolve: fix.resolve, start: { starts.append($0) }) }
        await fix.untilWaiting()
        #expect(run.isWaiting, "the list says it's asking, over the old routes")
        waiting.cancel()
        fix.open()
        await waiting.value
        #expect(starts == [first])
        // Back on the page, the task runs again for the same trip and it searches.
        await run.run(later, resolve: { $0 }, start: { starts.append($0) })
        #expect(starts == [first, later])
        #expect(!run.isWaiting)
    }

    // Waits on a gate: a regression fails here instead of hanging the run.
    @Test(.timeLimit(.minutes(1))) func aSlowSearchNeverStartsAfterANewerOne() async {
        let run = RouteSearchRun()
        var starts: [JourneyQuery] = []
        let before = trip(to: "B"), swapped = trip(to: "C")
        let fix = Fix()
        // A pull to refresh waiting on a fix, then From and To swapped.
        let refresh = Task { await run.run(before, again: true, resolve: fix.resolve, start: { starts.append($0) }) }
        await fix.untilWaiting()
        await run.run(swapped, resolve: { $0 }, start: { starts.append($0) })
        fix.open()
        await refresh.value
        #expect(starts == [swapped], "the stale trip never searches")
        #expect(run.searched == swapped)
    }

    // Waits on a gate: a regression fails here instead of hanging the run.
    @Test(.timeLimit(.minutes(1))) func aSwapAndASwapBackInsideTheWaitLeavesNothingWaiting() async {
        let run = RouteSearchRun()
        var starts: [JourneyQuery] = []
        let a = trip(to: "B"), b = trip(to: "C")
        await run.run(a, resolve: { $0 }, start: { starts.append($0) })
        let fix = Fix()
        // Swapped: B waits on a fix. Swapped back before it comes: the page's task for A runs.
        let waitingForB = Task { await run.run(b, resolve: fix.resolve, start: { starts.append($0) }) }
        await fix.untilWaiting()
        #expect(run.isWaiting)
        waitingForB.cancel()
        await run.run(a, resolve: { $0 }, start: { starts.append($0) })
        #expect(!run.isWaiting, "A's routes are showing and A is the trip: nothing to wait for")
        fix.open()
        await waitingForB.value
        #expect(starts == [a], "A isn't searched twice, B never")
        #expect(!run.isWaiting)
    }

    // Waits on a gate: a regression fails here instead of hanging the run.
    @Test(.timeLimit(.minutes(1))) func aRefreshDuringTheFirstWaitJoinsIt() async {
        let run = RouteSearchRun()
        var starts: [JourneyQuery] = []
        let a = trip()
        let fix = Fix()
        let opening = Task { await run.run(a, resolve: fix.resolve, start: { starts.append($0) }) }
        await fix.untilWaiting()
        let refresh = Task { await run.run(a, again: true, resolve: fix.resolve, start: { starts.append($0) }) }
        // Until the refresh has joined the wait: a condition, not the order tasks run in.
        while run.joins == 0 { await Task.yield() }
        fix.open()
        await opening.value
        await refresh.value
        #expect(starts == [a], "one search for the one trip")
        #expect(fix.waiting == 1, "one fix asked for")
    }
}
