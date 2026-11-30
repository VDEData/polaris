import Foundation
import Testing
@testable import Polaris

/// Options on the routes page: the order and rules apply as they change, the time once when
/// Options closes, and all of it lives on the page's model, so a rebuilt sheet finds it.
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

    private var query: JourneyQuery {
        JourneyQuery(origin: Place(name: "A", coordinate: .init(latitude: 51.5, longitude: -0.1)),
                     destination: Place(name: "B", coordinate: .init(latitude: 51.51, longitude: -0.02)), time: .leaveNow)
    }

    /// What the page does on each close (Done, swipe down, panel closed, a route opened): ask the
    /// model once; a true answer is the one search.
    private func close(_ model: RouteOptionsModel, _ query: inout JourneyQuery, searches: inout Int) {
        if model.close(applyingTo: &query) { searches += 1 }
    }

    @Test func theTimeAppliesOnceWhenOptionsCloses() {
        let model = RouteOptionsModel(settings: settings())
        var trip = query, searches = 0
        model.open(with: trip.time)
        model.pick(.depart, now: ten)
        model.setDate(eleven)
        model.setDate(quarterPast)
        #expect(trip.time == .leaveNow, "nothing applies while Options is open")
        close(model, &trip, searches: &searches)
        #expect(trip.time == .departAt(quarterPast))
        #expect(searches == 1, "the wheel's steps are one search, on close")
        // A second close signal (the panel's onClose and the binding both firing): nothing more.
        close(model, &trip, searches: &searches)
        #expect(searches == 1)
    }

    @Test func closingUnchangedSearchesNothing() {
        let model = RouteOptionsModel(settings: settings())
        var trip = query, searches = 0
        model.open(with: trip.time)
        model.pick(.arrive, now: ten)
        model.pick(.now)
        close(model, &trip, searches: &searches)
        #expect(searches == 0, "back to leave now is no change")
    }

    @Test func aRebuiltSheetFindsThePendingTime() {
        let model = RouteOptionsModel(settings: settings())
        model.open(with: .leaveNow)
        model.pick(.arrive, now: ten)
        // The sheet is rebuilt as a panel: it reads the same page-owned model.
        let rebuilt = RouteOptionsSheet(model: model)
        #expect(rebuilt.model.time == .arriveBy(ten))
        #expect(rebuilt.model.kind == .arrive)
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
}
