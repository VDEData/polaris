import CoreLocation
import Observation
import UIKit

@MainActor @Observable
final class LocationService: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    /// Whoever is waiting for a one-off fix, each with the recent one it can make do with.
    private var waiting: [UUID: (continuation: CheckedContinuation<Coordinate, any Error>, fallback: CLLocation?)] = [:]
    /// Where you are, as views need it: moves of under 15 m don't change it, so the views that
    /// watch it aren't redrawn every second while you walk.
    private(set) var last: Coordinate?
    /// `last`, unless the latest fix was already old when it came: then it's only where you were.
    var recent: Coordinate? { isLastRecent ? last : nil }
    private var isLastRecent = false
    private(set) var authorization: CLAuthorizationStatus
    /// Precise Location is on for Polaris. Off, every fix is good to a few kilometres at best.
    private(set) var isPrecise = true

    /// Continuous fixes while a trip is live, with speed and accuracy.
    private(set) var live: CLLocation?
    /// iOS says the phone isn't moving. It sends no more fixes until it does, so the last one,
    /// however old, is still where you are.
    private(set) var isStill = false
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
    /// The latest fix heard, whole: `last` keeps still for small moves and has no time or accuracy.
    @ObservationIgnored private var fix: CLLocation?
    /// When the watch now running began; nil while nothing is watching.
    @ObservationIgnored private var watchingSince: Date?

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

    /// Where you are, from a fix already known to hold (`known`), else a new one. A search waits
    /// for this, so a new fix has a couple of seconds before a recent one stands in for it.
    func current() async throws -> Coordinate {
        let requested = manager.location
        if let known = Self.known(live: live, requested: requested, watched: fix, watchingSince: watchingSince, now: .now) {
            return Coordinate(known.coordinate)
        }
        requestPermission()
        let fallback = isAuthorized ? Self.fallback([fix, requested], now: .now) : nil
        return try await withCheckedThrowingContinuation { continuation in
            let id = UUID()
            waiting[id] = (continuation, fallback)
            manager.requestLocation()
            guard let fallback else { return }
            Task {
                try? await Task.sleep(for: .seconds(Self.longestWait))
                waiting.removeValue(forKey: id)?.continuation.resume(returning: Coordinate(fallback.coordinate))
            }
        }
    }

    /// How long a new fix has when a recent one could do.
    static let longestWait: TimeInterval = 2.5
    /// A fix less sure than this isn't used in place of a new one.
    nonisolated static let goodAccuracy: Double = 100

    /// A fix that needs no waiting: under 20 seconds old, or the latest the watch has heard. The
    /// watch follows any move while it runs and goes quiet while you're still, so its last word
    /// holds however old, but only since the app came to the front: before that you may have been
    /// anywhere.
    nonisolated static func known(live: CLLocation?, requested: CLLocation?, watched: CLLocation?, watchingSince: Date?, now: Date) -> CLLocation? {
        for fix in [live, requested] {
            if let fix, now.timeIntervalSince(fix.timestamp) < 20 { return fix }
        }
        guard let watched, let watchingSince, watched.timestamp >= watchingSince,
              (0..<goodAccuracy).contains(watched.horizontalAccuracy) else { return nil }
        return watched
    }

    /// The newest of `fixes` that is good and no more than two minutes old, for when a new one is
    /// slow to come or doesn't.
    nonisolated static func fallback(_ fixes: [CLLocation?], now: Date) -> CLLocation? {
        fixes.compactMap { $0 }
            .filter { (0..<goodAccuracy).contains($0.horizontalAccuracy) && isRecent($0, now: now) }
            .max { $0.timestamp < $1.timestamp }
    }

    nonisolated private static func isRecent(_ fix: CLLocation, now: Date) -> Bool { now.timeIntervalSince(fix.timestamp) < 120 }

    private func heard(_ location: CLLocation) {
        guard location.horizontalAccuracy >= 0 else { return }
        fix = location
        let isRecent = Self.isRecent(location, now: .now)
        if isLastRecent != isRecent { isLastRecent = isRecent }
        let coordinate = Coordinate(location.coordinate)
        if let last, last.distance(to: coordinate) < 15 { return }
        last = coordinate
    }

    // MARK: Watching, while the app is in front

    private func startWatching() {
        guard watchTask == nil, isAuthorized else { return }
        watchingSince = .now
        watchTask = Task { [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates() {
                    guard let self, !Task.isCancelled else { return }
                    if let location = update.location { self.heard(location) }
                }
            } catch {
                // Updates end with the task; the one-shot request covers the rest.
            }
            // Ended on its own: nothing follows you now, until the app next comes to the front.
            guard let self, !Task.isCancelled else { return }
            self.stopWatching()
        }
    }

    private func stopWatching() {
        watchTask?.cancel()
        watchTask = nil
        watchingSince = nil
    }

    // MARK: Go

    func startTracking() {
        guard liveTask == nil else { return }
        requestPermission()
        backgroundSession = CLBackgroundActivitySession()
        liveTask = Task { [weak self] in
            defer {
                self?.liveTask = nil
                self?.isStill = false
            }
            do {
                for try await update in CLLocationUpdate.liveUpdates(.otherNavigation) {
                    guard let self, !Task.isCancelled else { return }
                    let fix = update.location.flatMap { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy < 100 ? $0 : nil }
                    // Still where that fix has you. Still again somewhere it couldn't say (a bus at the
                    // lights, no signal) isn't still at the last place it could.
                    let isStill = update.stationary && (fix != nil || self.isStill)
                    if self.isStill != isStill { self.isStill = isStill }
                    if let fix {
                        self.live = fix
                        self.heard(fix)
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
        isStill = false
        backgroundSession?.invalidate()
        backgroundSession = nil
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        MainActor.assumeIsolated {
            heard(location)
            // A request that times out is answered with the last fix iOS has, however old: that
            // isn't where you are, so whoever waits is told there is none.
            let isRecent = Self.isRecent(location, now: .now)
            for (continuation, _) in waiting.values {
                if isRecent { continuation.resume(returning: Coordinate(location.coordinate)) } else { continuation.resume(throwing: CLError(.locationUnknown)) }
            }
            waiting = [:]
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
            for (continuation, fallback) in waiting.values {
                if let fallback { continuation.resume(returning: Coordinate(fallback.coordinate)) } else { continuation.resume(throwing: error) }
            }
            waiting = [:]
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
