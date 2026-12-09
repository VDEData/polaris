import Foundation
import Testing
@testable import Polaris

/// When "Leaving near you" asks for its board again on its own.
struct NearbyRefreshTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let russellSquare = Coordinate(latitude: 51.5230, longitude: -0.1246)
    static let asked = NearbyRefresh.Asked(at: now, around: russellSquare)
    /// About 200 m east of Russell Square.
    static let moved = Coordinate(latitude: 51.5230, longitude: -0.1217)

    @Test func theFirstTimeAsks() {
        #expect(NearbyRefresh.isDue(after: nil, here: Self.russellSquare, now: Self.now))
    }

    @Test func aMoveOf150mAfterAMinuteAsks() {
        #expect(Self.moved.distance(to: Self.russellSquare) > 150)
        #expect(NearbyRefresh.isDue(after: Self.asked, here: Self.moved, now: Self.now.addingTimeInterval(61)))
    }

    @Test func notWithinTheMinute() {
        #expect(!NearbyRefresh.isDue(after: Self.asked, here: Self.moved, now: Self.now.addingTimeInterval(30)))
    }

    @Test func notForASmallMove() {
        let nextDoor = Coordinate(latitude: 51.5235, longitude: -0.1246)
        #expect(!NearbyRefresh.isDue(after: Self.asked, here: nextDoor, now: Self.now.addingTimeInterval(600)))
    }
}
