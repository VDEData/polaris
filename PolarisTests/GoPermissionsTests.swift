import CoreLocation
import Foundation
import Testing
import UserNotifications
@testable import Polaris

/// Go says when Settings stop it from telling you to get off or from seeing where you are, and
/// picks up when they're put right on the way.
@MainActor
struct GoPermissionsTests {
    typealias T = LiveTripTests

    /// Alerts that only come where Settings let them.
    @MainActor final class Alerts: TripAlertScheduling {
        var isAllowed: Bool?
        private(set) var pending: [TripAlert] = []
        private(set) var schedules = 0
        init(_ isAllowed: Bool?) { self.isAllowed = isAllowed }
        func schedule(_ alerts: [TripAlert]) { pending = alerts; schedules += 1 }
        func cancel() { pending = [] }
        func offer(_ message: Replan.Message?) {}
        func allowed() async -> Bool? { isAllowed }
    }

    @MainActor final class Drive {
        var clock = T.t0
        var fix: LiveTrip.Fix?
        let alerts: Alerts
        let location = LocationService()
        var trip: LiveTrip!

        init(allowed: Bool? = true, at place: Coordinate? = T.a) {
            alerts = Alerts(allowed)
            fix = place.map { LiveTrip.Fix(coordinate: $0, at: T.t0) }
            let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a), destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
            trip = LiveTrip(journey: T.busJourney(startingAt: T.t0), query: query, location: location, departures: DepartureStore(),
                            clock: { [unowned self] in clock }, fix: { [unowned self] in fix }, boards: { _ in nil }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: alerts, isOnline: { true })
        }

        func tick(_ seconds: TimeInterval, at place: Coordinate? = nil, speed: Double? = nil) {
            clock = T.t0.addingTimeInterval(seconds)
            if let place { fix = LiveTrip.Fix(coordinate: place, at: clock, speed: speed, accuracy: 10) }
            trip.refresh()
        }
    }

    // MARK: Notifications

    /// Riding with notifications off, the get-off alert would never come: the card says so, with
    /// the way to Settings, and End doesn't promise to stop what wasn't going to happen. Turned on
    /// on the way, the alerts still to come are handed over again.
    @Test func alertsTurnedOffAreSaidAndTurnedOnAreSent() async {
        let drive = Drive(allowed: false, at: T.b)
        let trip = drive.trip!
        drive.tick(300, at: T.b)
        trip.take(.boarded(trip.journey.legs[1]))
        drive.tick(400, at: T.alongRide(500))
        await trip.checkPermissions()
        #expect(trip.card?.title == "Get-off alerts are off")
        #expect(trip.card?.actions == [.openSettings])
        #expect(trip.endingStops == "Live tracking and the Lock Screen view will stop.")

        drive.alerts.isAllowed = true
        let sent = drive.alerts.schedules
        await trip.checkPermissions()
        #expect(trip.card == nil)
        #expect(drive.alerts.schedules == sent + 1)
        #expect(drive.alerts.pending.first { $0.id == "getoff.1" }?.date == T.t0.addingTimeInterval(810))
        #expect(trip.endingStops == "Live tracking, get-off alerts and the Lock Screen view will stop.")
        // Nothing has changed since: nothing is sent.
        await trip.checkPermissions()
        #expect(drive.alerts.schedules == sent + 1)
    }

    /// The question is asked as Go starts, and answered while it runs: Go hears the answer without
    /// the app leaving the screen.
    @Test func refusingTheQuestionIsNoticed() async {
        let drive = Drive(allowed: false)
        drive.tick(0, at: T.a)
        for _ in 0..<20 { await Task.yield() }
        #expect(drive.trip.alertsBlocked)
        // Not asked yet isn't off.
        let unasked = Drive(allowed: nil)
        unasked.tick(0, at: T.a)
        await unasked.trip.checkPermissions()
        #expect(!unasked.trip.alertsBlocked)
    }

    /// What needs an answer or a move now comes before a setting, and with no ride left to get off
    /// there's nothing to say.
    @Test func whatMattersNowComesFirst() async {
        let asking = Drive(allowed: false, at: nil)
        await asking.trip.checkPermissions()
        asking.tick(305)
        asking.trip.select(1)
        asking.tick(307)
        #expect(asking.trip.card?.title == "Get-off alerts are off")
        asking.tick(420)
        #expect(asking.trip.card?.title.hasPrefix("Did you get on the") == true)

        let nearly = Drive(allowed: false, at: T.b)
        await nearly.trip.checkPermissions()
        nearly.tick(300, at: T.b)
        nearly.trip.take(.boarded(nearly.trip.journey.legs[1]))
        nearly.tick(840, at: T.alongRide(1700), speed: 6)
        #expect(nearly.trip.card?.title.hasPrefix("Get off next at") == true)
        nearly.trip.take(.gotOff(nearly.trip.leg))
        #expect(nearly.trip.isLastLeg && nearly.trip.card == nil)
    }

    /// Settings are read each time, as they can change on the way; the system's question goes out
    /// only where nobody has answered it.
    @Test func settingsAreReadEachTimeAndAskedOnce() async {
        var status = UNAuthorizationStatus.notDetermined, asked = 0
        let alerts = SystemTripAlerts(status: { status }, ask: {
            asked += 1
            status = .denied
            return false
        })
        #expect(await alerts.allowed() == nil)
        #expect(asked == 0)
        #expect(await alerts.mayNotify() == false)
        #expect(await alerts.mayNotify() == false)
        #expect(asked == 1)
        #expect(await alerts.allowed() == false)
        status = .authorized
        #expect(await alerts.mayNotify())
        #expect(await alerts.allowed() == true)
        #expect(asked == 1)
    }

    // MARK: Location

    /// With Precise Location off every fix is too rough to use, so waiting for one would never end:
    /// Go says what to change, on foot, at the stop and riding.
    @Test func preciseLocationOffIsSaid() {
        let drive = Drive(at: nil)
        let trip = drive.trip!
        drive.location.changed(to: .authorizedWhenInUse, isPrecise: true)
        #expect(trip.card?.title == "Waiting for your location")
        drive.location.changed(to: .authorizedWhenInUse, isPrecise: false)
        #expect(trip.card?.title == "Precise Location is off")
        #expect(trip.card?.actions == [.openSettings])
        trip.select(1)
        #expect(trip.phase == .waiting && trip.card?.title == "Precise Location is off")
        trip.take(.boarded(trip.journey.legs[1]))
        #expect(trip.phase == .riding && trip.card?.title == "Precise Location is off")
        drive.location.changed(to: .authorizedWhenInUse, isPrecise: true)
        #expect(trip.card == nil)
        // Off altogether says so on a ride too; not asked yet isn't off.
        drive.location.changed(to: .denied, isPrecise: false)
        #expect(trip.card?.title == "Location is off")
        drive.location.changed(to: .notDetermined, isPrecise: false)
        #expect(trip.card == nil)
    }
}
