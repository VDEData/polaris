import Foundation
import Testing
@testable import Polaris

/// Options on the routes page: one value the page holds, changed in place, reset as a whole.
@MainActor
struct RouteOptionsTests {
    private let ten = Calendar.current.date(bySettingHour: 10, minute: 0, second: 0, of: .now)!
    private let eleven = Calendar.current.date(bySettingHour: 11, minute: 0, second: 0, of: .now)!

    /// The page's store for Options, as ResultsSheet's binding has it: the time in the query, the
    /// order and rules in settings. The sheet holds nothing, so rebuilding it reads the same value.
    private final class Store {
        var query = JourneyQuery(origin: Place(name: "A", coordinate: .init(latitude: 51.5, longitude: -0.1)),
                                 destination: Place(name: "B", coordinate: .init(latitude: 51.51, longitude: -0.02)),
                                 time: .leaveNow)
        var sort = SortOrder.best
        var filter = RouteFilter()
        var choices: RouteOptions.Choices {
            get { RouteOptions.Choices(time: query.time, sort: sort, filter: filter) }
            set { query.time = newValue.time; sort = newValue.sort; filter = newValue.filter }
        }
    }

    @Test func pickingAKindStartsFromNowOrKeepsTheWheel() {
        var choices = RouteOptions.Choices.usual
        choices.pick(.depart, now: ten)
        #expect(choices.time == .departAt(ten))
        choices.setDate(eleven)
        choices.pick(.arrive, now: ten)
        #expect(choices.time == .arriveBy(eleven), "switching kind keeps the time on the wheel")
        choices.pick(.now, now: ten)
        #expect(choices.time == .leaveNow)
    }

    @Test func theWheelDoesNothingAtLeaveNow() {
        var choices = RouteOptions.Choices.usual
        choices.setDate(eleven)
        #expect(choices.time == .leaveNow)
    }

    @Test func changesApplyAsMadeAndSurviveARebuild() {
        let store = Store()
        store.choices.pick(.arrive, now: ten)
        store.choices.sort = .fastest
        store.choices.filter.maxChanges = 0
        // Dismissing or rebuilding the sheet: it reads the store again and finds every change.
        let rebuilt = store.choices
        #expect(rebuilt.time == .arriveBy(ten))
        #expect(rebuilt.sort == .fastest)
        #expect(rebuilt.filter.maxChanges == 0)
        #expect(store.query.time == .arriveBy(ten), "the time is the trip's, applied without Done")
    }

    @Test func resetPutsAllThreeBackAndIsOffWhenUsual() {
        let store = Store()
        #expect(store.choices.isUsual, "nothing to reset")
        store.choices.sort = .leastWalking
        #expect(!store.choices.isUsual, "a sort alone counts")
        store.choices.pick(.depart, now: ten)
        store.choices.filter.avoided.insert(.bus)
        store.choices.reset()
        #expect(store.choices == .usual)
        #expect(store.query.time == .leaveNow && store.sort == .best && store.filter.activeCount == 0)
    }

    @Test func onlyATimeChangeWaitsForTheWheel() {
        let store = Store()
        var later = store.query
        later.time = .departAt(ten)
        #expect(later.hasSameTrip(as: store.query))
        var elsewhere = store.query
        elsewhere.destination = Place(name: "C", coordinate: .init(latitude: 51.4, longitude: 0))
        #expect(!elsewhere.hasSameTrip(as: store.query))
    }
}
