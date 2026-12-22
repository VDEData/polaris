import CoreLocation
import Foundation
import Testing
@testable import Polaris

/// Which position a search starts from without waiting for a new one.
struct KnownFixTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func fix(_ secondsAgo: TimeInterval, accuracy: Double = 15) -> CLLocation {
        CLLocation(coordinate: .init(latitude: 51.5230, longitude: -0.1246), altitude: 0, horizontalAccuracy: accuracy,
                   verticalAccuracy: -1, timestamp: now.addingTimeInterval(-secondsAgo))
    }

    /// Sitting still, the watch goes quiet: its last word is still where you are.
    @Test func theWatchsLastWordIsUsedAtOnce() {
        let watched = Self.fix(300)
        #expect(LocationService.known(live: nil, requested: nil, watched: watched, watchingSince: Self.now.addingTimeInterval(-600), now: Self.now) == watched)
    }

    /// Reopened somewhere else: a fix from before the app came back is not where you are now.
    @Test func aFixFromBeforeTheAppCameBackIsNot() {
        #expect(LocationService.known(live: nil, requested: nil, watched: Self.fix(300), watchingSince: Self.now.addingTimeInterval(-5), now: Self.now) == nil)
        #expect(LocationService.known(live: nil, requested: nil, watched: Self.fix(300), watchingSince: nil, now: Self.now) == nil, "nothing is watching")
    }

    @Test func aRoughFixIsNotEnough() {
        let since = Self.now.addingTimeInterval(-600)
        #expect(LocationService.known(live: nil, requested: nil, watched: Self.fix(60, accuracy: 900), watchingSince: since, now: Self.now) == nil)
        #expect(LocationService.known(live: nil, requested: nil, watched: Self.fix(60, accuracy: -1), watchingSince: since, now: Self.now) == nil)
    }

    @Test func aFixUnderTwentySecondsOldStillCounts() {
        let live = Self.fix(5), requested = Self.fix(15)
        #expect(LocationService.known(live: live, requested: requested, watched: nil, watchingSince: nil, now: Self.now) == live)
        #expect(LocationService.known(live: Self.fix(30), requested: requested, watched: nil, watchingSince: nil, now: Self.now) == requested)
        #expect(LocationService.known(live: nil, requested: Self.fix(25), watched: nil, watchingSince: nil, now: Self.now) == nil)
    }

    /// When a new fix is slow, one from the last couple of minutes will do; an older one won't.
    @Test func whatASlowFixFallsBackOn() {
        let recent = Self.fix(90), old = Self.fix(400)
        #expect(LocationService.fallback([old, recent, nil], now: Self.now) == recent)
        #expect(LocationService.fallback([old, nil], now: Self.now) == nil)
        #expect(LocationService.fallback([Self.fix(30, accuracy: 2000)], now: Self.now) == nil)
    }

    /// Asked for a new fix it can't get, iOS answers with its last one, however old. That is where
    /// you were seen last, which a search can start from, and not where you are now.
    @MainActor @Test func anOldFixIsWhereYouWereNotWhereYouAre() {
        let service = LocationService(), manager = CLLocationManager()
        let place = CLLocationCoordinate2D(latitude: 51.5230, longitude: -0.1246)
        func hear(_ secondsAgo: TimeInterval) {
            service.locationManager(manager, didUpdateLocations: [CLLocation(
                coordinate: place, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1, timestamp: .now.addingTimeInterval(-secondsAgo))])
        }
        hear(256)
        #expect(service.last == Coordinate(place))
        #expect(service.recent == nil)
        // The first new fix counts, even from the very same spot.
        hear(1)
        #expect(service.recent == Coordinate(place))
    }
}
