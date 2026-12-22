import CoreLocation
import Observation
import UIKit

@MainActor @Observable
final class LocationService: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var waiting: [CheckedContinuation<Coordinate, any Error>] = []
    /// Where you are, as views need it: moves of under 15 m don't change it, so the views that
    /// watch it aren't redrawn every second while you walk.
    private(set) var last: Coordinate?
    private(set) var authorization: CLAuthorizationStatus
    /// Precise Location is on for Polaris. Off, every fix is good to a few kilometres at best.
    private(set) var isPrecise = true

    /// Continuous fixes while a trip is live, with speed and accuracy.
    private(set) var live: CLLocation?
    /// Which way the phone points, while the app is open.
    private(set) var heading: Heading?

    struct Heading: Equatable {
        /// From true north where known, else magnetic.
        var degrees: Double
        /// Give or take, in degrees.
        var accuracy: Double
    }
    private var liveTask: Task<Void, Never>?
    /// Keeps fixes coming with the screen locked (the blue pill in the status bar).
    private var backgroundSession: CLBackgroundActivitySession?

    /// While the app is in front: updates as you move, so `last` follows you (and "Leaving near
    /// you" with it) without waiting for a one-off request.
    @ObservationIgnored private var watchTask: Task<Void, Never>?

    var isDenied: Bool { authorization == .denied || authorization == .restricted }
    var isAuthorized: Bool { authorization == .authorizedWhenInUse || authorization == .authorizedAlways }
    /// Allowed, but only roughly: Go can't follow you by that.
    var isApproximate: Bool { isAuthorized && !isPrecise }
    var isTracking: Bool { liveTask != nil }

    override init() {
        authorization = manager.authorizationStatus
        isPrecise = manager.accuracyAuthorization == .fullAccuracy
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.headingFilter = 3
        #if DEBUG
        // The simulator has no compass.
        if let degrees = Demo.heading { heading = Heading(degrees: degrees, accuracy: 20) }
        #endif
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.startWatching() }
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopWatching() }
        }
    }

    /// The compass, for the beam on your dot; only while the app is in front.
    func startHeading() {
        guard CLLocationManager.headingAvailable() else { return }
        manager.startUpdatingHeading()
    }

    func stopHeading() {
        manager.stopUpdatingHeading()
    }

    func requestPermission() {
        if authorization == .notDetermined { manager.requestWhenInUseAuthorization() }
    }

    /// A fresh fix, or the last one if it's under 20 seconds old.
    func current() async throws -> Coordinate {
        if let live, live.timestamp.timeIntervalSinceNow > -20 { return Coordinate(live.coordinate) }
        if let location = manager.location, location.timestamp.timeIntervalSinceNow > -20 {
            return Coordinate(location.coordinate)
        }
        requestPermission()
        return try await withCheckedThrowingContinuation { continuation in
            waiting.append(continuation)
            manager.requestLocation()
        }
    }

    private func heard(_ location: CLLocation) {
        guard location.horizontalAccuracy >= 0 else { return }
        let coordinate = Coordinate(location.coordinate)
        if let last, last.distance(to: coordinate) < 15 { return }
        last = coordinate
    }

    // MARK: Watching, while the app is in front

    private func startWatching() {
        guard watchTask == nil, isAuthorized else { return }
        watchTask = Task { [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates() {
                    guard let self, !Task.isCancelled else { return }
                    if let location = update.location { self.heard(location) }
                }
            } catch {
                // Updates end with the task; the one-shot request covers the rest.
            }
        }
    }

    private func stopWatching() {
        watchTask?.cancel()
        watchTask = nil
    }

    // MARK: Go

    func startTracking() {
        guard liveTask == nil else { return }
        requestPermission()
        backgroundSession = CLBackgroundActivitySession()
        liveTask = Task { [weak self] in
            defer { self?.liveTask = nil }
            do {
                for try await update in CLLocationUpdate.liveUpdates(.otherNavigation) {
                    guard let self, !Task.isCancelled else { return }
                    if let location = update.location, location.horizontalAccuracy >= 0, location.horizontalAccuracy < 100 {
                        self.live = location
                        self.heard(location)
                    }
                }
            } catch {
                // Updates end with the task; `liveTask` resets so tracking can restart cleanly.
            }
        }
    }

    func stopTracking() {
        liveTask?.cancel()
        liveTask = nil
        live = nil
        backgroundSession?.invalidate()
        backgroundSession = nil
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        MainActor.assumeIsolated {
            heard(location)
            let coordinate = Coordinate(location.coordinate)
            waiting.forEach { $0.resume(returning: coordinate) }
            waiting = []
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        // Negative accuracy means the compass can't tell (it needs calibrating, or there's interference).
        let reading = newHeading.headingAccuracy < 0 ? nil
            : Heading(degrees: newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading,
                      accuracy: newHeading.headingAccuracy)
        MainActor.assumeIsolated { heading = reading }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        MainActor.assumeIsolated {
            waiting.forEach { $0.resume(throwing: error) }
            waiting = []
        }
    }

    /// What Settings allow, as last heard.
    func changed(to status: CLAuthorizationStatus, isPrecise: Bool) {
        authorization = status
        self.isPrecise = isPrecise
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus, isPrecise = manager.accuracyAuthorization == .fullAccuracy
        MainActor.assumeIsolated {
            changed(to: status, isPrecise: isPrecise)
            if isAuthorized {
                self.manager.requestLocation()
                if UIApplication.shared.applicationState == .active { startWatching() }
            } else {
                stopWatching()
            }
        }
    }
}
