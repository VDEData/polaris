import Foundation
import Testing
@testable import Polaris

/// The keyless allowance the map's stop pins share with live buses: pins never take the last of it.
@MainActor
struct TfLRequestBudgetTests {
    static let noon = Time.iso("2026-11-24T12:00:00Z")!

    @Test func pinsLeaveRoomForWhatYouAskFor() {
        let budget = TfLRequestBudget(limit: 36, reserve: 12)
        var pins = 0
        while budget.take(appKey: nil, now: Self.noon, leavingReserve: true) { pins += 1 }
        #expect(pins == 24)
        var live = 0
        while budget.take(appKey: nil, now: Self.noon) { live += 1 }
        #expect(live == 12, "live buses get the reserve")
        #expect(budget.remaining(appKey: nil, now: Self.noon) == 0)
    }

    @Test func theAppsOwnKeepsAReserve() {
        #expect(TfLRequestBudget.shared.reserve == 12)
        #expect(TfLRequestBudget().reserve == 0, "none unless asked for")
    }

    /// Refused for the reserve's sake, pins are told how long to wait, not "now".
    @Test func pinsWaitUntilTheReserveIsWholeAgain() {
        let budget = TfLRequestBudget(limit: 5, reserve: 2)
        for second in 0..<4 { #expect(budget.take(appKey: nil, now: Self.noon.addingTimeInterval(Double(second * 10)))) }
        // Four taken at 0, 10, 20 and 30 s: a fifth is free for a live bus, but pins may hold three.
        let now = Self.noon.addingTimeInterval(35)
        #expect(!budget.take(appKey: nil, now: now, leavingReserve: true))
        #expect(budget.nextAvailableDelay(appKey: nil, now: now) == 0)
        #expect(budget.nextAvailableDelay(appKey: nil, now: now, leavingReserve: true) == 35, "once the second of them is a minute old")
        #expect(budget.take(appKey: nil, now: now.addingTimeInterval(35), leavingReserve: true))
    }

    @Test func aKeyHasNoLimit() {
        let budget = TfLRequestBudget(limit: 1, reserve: 1)
        #expect(budget.take(appKey: "key", now: Self.noon, leavingReserve: true))
        #expect(budget.nextAvailableDelay(appKey: "key", now: Self.noon, leavingReserve: true) == 0)
    }

    /// The map's loader, stopped by the reserve, still brings in every tile, and never dips into it.
    @Test func theMapFillsInAroundTheReserve() async {
        let clock = Clock(Self.noon)
        let budget = TfLRequestBudget(limit: 3, reserve: 1, clock: { clock.now })
        let counter = Counter()
        let store = BusStopStore(transport: { _ in
            await counter.add()
            return Data("[]".utf8)
        }, budget: budget, clock: { clock.now }, sleep: { seconds in
            // While it waits there is always one left for a live bus.
            #expect(await budget.remaining(appKey: nil) >= 1)
            clock.now += seconds
        })
        let view = BusStopVisibility.VisibleRegion(center: Coordinate(latitude: 51.4907, longitude: 0.0690), latDelta: 0.015, lonDelta: 0.024,
                                                   widthPoints: 390, heightPoints: 420)
        await store.loadIfNeeded(for: view, appKey: nil)
        #expect(await counter.count == BusStopVisibility.tiles(covering: view).count)
        #expect(await counter.count >= 4)
    }

    final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }
    actor Counter {
        var count = 0
        func add() { count += 1 }
    }
}
