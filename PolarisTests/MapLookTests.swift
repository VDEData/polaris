import Foundation
import Testing
@testable import Polaris

/// The map's look: standard until chosen, and the choice survives a relaunch.
@MainActor
struct MapLookTests {
    private func defaults() -> UserDefaults {
        let name = "MapLookTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func aNewInstallGetsTheStandardMap() {
        #expect(AppSettings(defaults: defaults()).mapStyle == .standard)
    }

    @Test func satelliteIsRememberedAcrossLaunches() {
        let d = defaults()
        AppSettings(defaults: d).mapStyle = .satellite
        #expect(AppSettings(defaults: d).mapStyle == .satellite, "a fresh settings object, as at the next launch")
        AppSettings(defaults: d).mapStyle = .standard
        #expect(AppSettings(defaults: d).mapStyle == .standard)
    }

    @Test func anUnknownStoredValueFallsBackToStandard() {
        let d = defaults()
        d.set("terrain", forKey: "mapStyle")
        #expect(AppSettings(defaults: d).mapStyle == .standard)
    }

    @Test func choosingALookCountsAsPriorUse() {
        let d = defaults()
        AppSettings(defaults: d).mapStyle = .satellite
        #expect(FirstRun.facts(defaults: d, keychain: { _ in .notFound }).hasPriorData,
                "an install that chose a map look has been used: no setup step")
    }
}
