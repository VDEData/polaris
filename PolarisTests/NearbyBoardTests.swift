import Foundation
import Testing
@testable import Polaris

/// "Leaving near you" and a line's page: only trains still to come, and one request a minute.
@MainActor
struct NearbyBoardTests {
    nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let here = Coordinate(latitude: 51.5230, longitude: -0.1246)

    static func line(_ name: String = "Victoria", to headsign: String = "Brixton Underground Station",
                     stop: String = "Warren Street Underground Station", leaving minutes: [Double]) -> NearbyLine {
        NearbyLine(line: name, mode: .tube, lineColor: nil, headsign: headsign, stopName: stop, stopCoordinate: here, distance: 120,
                   departures: minutes.map { minute in
                       let at = now.addingTimeInterval(minute * 60)
                       return Departure(id: "\(name) \(minute)", line: name, mode: .tube, lineColor: nil, headsign: headsign, stopName: stop,
                                        stopCoordinate: here, scheduled: at, expected: at, isRealtime: true, isCancelled: false)
                   })
    }

    // MARK: What is still to come

    @Test func linesWithNothingLeftAreLeftOut() {
        let gone = Self.line(leaving: [-8, -4, -1]), some = Self.line("Northern", leaving: [-5, 3])
        #expect(NearbyList.leaving([gone, some], now: Self.now).map(\.line) == ["Northern"])
        #expect(NearbyList.leaving([gone], now: Self.now).isEmpty)
        #expect(NearbyList.leaving([Self.line(leaving: [-0.4])], now: Self.now).count == 1, "one just due is still to come")
    }

    @Test func aLinesPageDropsWhatHasLeft() {
        let line = Self.line(leaving: [-8, -6, -0.4, 4])
        #expect(LineSheet.stillToCome(line.departures, now: Self.now).map(\.id) == ["Victoria -0.4", "Victoria 4.0"])
        #expect(LineSheet.stillToCome(Self.line(leaving: [-8, -6, -4]).departures, now: Self.now).isEmpty, "never three trains long gone, all 'Now'")
    }

    /// The page follows the board, but only for this line at this stop.
    @Test func aLinesPageReadsTheBoardAgain() {
        let opened = Self.line(leaving: [1])
        let fresh = Self.line(leaving: [12]), elsewhere = Self.line(stop: "Oxford Circus Underground Station", leaving: [5])
        #expect(LineSheet.latest(opened, in: [fresh]) == fresh)
        #expect(LineSheet.latest(opened, in: [elsewhere]) == opened, "you moved and the board is about another stop")
        #expect(LineSheet.latest(opened, in: nil) == opened)
    }

    @Test func aLinesPageIsNamedForItsLine() {
        #expect(LineSheet.title(Self.line(leaving: [1]), stopLetter: nil) == "Victoria line")
        var bus = Self.line("73", leaving: [1])
        bus.mode = .bus
        #expect(LineSheet.title(bus, stopLetter: nil) == "Bus 73")
        #expect(LineSheet.title(bus, stopLetter: "G") == "Stop G")
        var rail = Self.line("Thameslink", leaving: [1])
        rail.mode = .rail
        #expect(LineSheet.title(rail, stopLetter: nil) == "Thameslink")
    }

    // MARK: One request a minute

    @MainActor final class Wire {
        var asked = 0
        var now = NearbyBoardTests.now
        var fails: (any Error)?
        func store() -> DepartureStore {
            DepartureStore(clock: { self.now }, fetchNearby: { _ in
                self.asked += 1
                if let fails = self.fails { throw fails }
                return [NearbyBoardTests.line(leaving: [3])]
            })
        }
    }

    @Test func comingBackAsksOnceAMinuteAtMost() async {
        let wire = Wire(), store = wire.store()
        await store.loadNearby(Self.here)
        await store.loadNearby(Self.here)
        #expect(wire.asked == 1)
        #expect(!store.canLoadNearby(Self.here), "Refresh waits with it")
        wire.now += 61
        #expect(store.canLoadNearby(Self.here))
        await store.loadNearby(Self.here)
        #expect(wire.asked == 2)
    }

    @Test func aServerThatFailedIsLeftAMinuteToo() async {
        let wire = Wire(), store = wire.store()
        wire.fails = URLError(.timedOut)
        await store.loadNearby(Self.here)
        await store.loadNearby(Self.here)
        #expect(wire.asked == 1)
        guard case .failed? = store.nearby else { Issue.record("should have failed"); return }
        wire.now += 61
        wire.fails = nil
        await store.loadNearby(Self.here)
        #expect(store.nearby?.value?.count == 1)
    }

    /// With no signal the server was never asked: Try again works as soon as there is some.
    @Test func noSignalIsNotARequest() async {
        let wire = Wire(), store = wire.store()
        wire.fails = URLError(.notConnectedToInternet)
        await store.loadNearby(Self.here)
        guard case .failed(let why)? = store.nearby else { Issue.record("should have failed"); return }
        #expect(why == "You're offline")
        #expect(store.canLoadNearby(Self.here))
        wire.fails = nil
        await store.loadNearby(Self.here)
        #expect(store.nearby?.value?.count == 1)
    }

    @Test func aFailureKeepsTheBoardItHad() async {
        let wire = Wire(), store = wire.store()
        await store.loadNearby(Self.here)
        wire.now += 61
        wire.fails = URLError(.timedOut)
        await store.loadNearby(Self.here)
        #expect(store.nearby?.value?.count == 1)
    }

    @Test func somewhereElseIsAnotherBoard() async {
        let wire = Wire(), store = wire.store()
        await store.loadNearby(Self.here)
        await store.loadNearby(Coordinate(latitude: 51.5230, longitude: -0.1210))
        #expect(wire.asked == 2)
    }
}
