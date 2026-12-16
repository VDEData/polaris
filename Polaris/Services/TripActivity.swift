import ActivityKit
import Foundation
import os
import UIKit

/// Where a trip's Live Activity goes: ActivityKit, or a test's record.
@MainActor protocol TripActivityDriving: AnyObject {
    /// Shows the trip. `adopt`: a trip picked up after Polaris was closed, whose Live Activity
    /// is still on the Lock Screen; carry on with that one rather than start a second.
    func start(destination: String, state: TripActivityAttributes.ContentState, adopt: Bool)
    func update(_ state: TripActivityAttributes.ContentState)
    /// The trip is over (arrived): show `state` and let it go from the Lock Screen a little later.
    func finish(_ state: TripActivityAttributes.ContentState)
    func end()
}

extension TripActivityDriving {
    func finish(_ state: TripActivityAttributes.ContentState) {
        update(state)
        end()
    }
}

/// Drives the trip's Live Activity. Countdowns run on the Lock Screen by
/// themselves; the app only updates it when the step changes.
@MainActor
final class TripActivity: TripActivityDriving {
    private var activity: Activity<TripActivityAttributes>?
    private var shown: TripActivityAttributes.ContentState?
    /// The trip's while it wants a Live Activity (from `start` to `finish` or `end`): for asking
    /// again when a request was refused or the system ended the last one.
    private var destination: String?
    private var lastAsked: Date?
    /// Serialises ActivityKit updates and ends so a late update never races with `finish` or `end`.
    private var queue: Task<Void, Never>?
    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Polaris", category: "trip")

    private static func staleDate(for state: TripActivityAttributes.ContentState) -> Date {
        let cap = state.arrival.addingTimeInterval(30 * 60)
        guard !state.isArrived else { return cap }
        let milestone = max(state.countdownTo.addingTimeInterval(15 * 60), Date.now.addingTimeInterval(15 * 60))
        return min(cap, milestone)
    }

    private func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = queue
        queue = Task {
            await previous?.value
            await work()
        }
    }

    func start(destination: String, state: TripActivityAttributes.ContentState, adopt: Bool = false) {
        self.destination = destination
        // One the system has ended is no reason not to show the trip again.
        if activity?.activityState == .ended { activity = nil }
        guard ActivityAuthorizationInfo().areActivitiesEnabled, activity == nil else { return }
        var leftovers = Activity<TripActivityAttributes>.activities
        if adopt, let index = leftovers.firstIndex(where: { [.active, .stale].contains($0.activityState) }) {
            // The one already showing: keep it, and push the trip as it is now (`shown` is nil).
            activity = leftovers.remove(at: index)
            Self.log.notice("Adopted Live Activity \(self.activity?.id ?? "", privacy: .public)")
        }
        // Any other is a trip left over from a crash or a force quit.
        for old in leftovers {
            nonisolated(unsafe) let old = old
            enqueue { await old.end(nil, dismissalPolicy: .immediate) }
        }
        if activity != nil {
            update(state)
            return
        }
        lastAsked = .now
        do {
            activity = try Activity.request(
                attributes: TripActivityAttributes(destination: destination),
                content: ActivityContent(state: state, staleDate: Self.staleDate(for: state)))
            shown = state
        } catch {
            Self.log.error("Live Activity refused: \(String(describing: error), privacy: .public)")
        }
        Self.log.notice("Started Live Activity \(self.activity?.id ?? "none", privacy: .public)")
    }

    func update(_ state: TripActivityAttributes.ContentState) {
        guard let activity else {
            // None showing though the trip wants one: the request was refused (ActivityKit starts
            // one only while Polaris is in front) or the system ended the last one. Ask again
            // once Polaris is in front, at most once a minute.
            if let destination, UIApplication.shared.applicationState == .active,
               lastAsked.map({ Date.now.timeIntervalSince($0) >= 60 }) ?? true {
                start(destination: destination, state: state)
            }
            return
        }
        switch activity.activityState {
        case .ended:
            // The system ended it (it does after eight hours): a fresh one now if Polaris is in
            // front, else when it next is (above).
            self.activity = nil
            shown = nil
            lastAsked = nil
            Self.log.notice("Live Activity ended by the system; starting a fresh one")
            update(state)
            return
        case .dismissed:
            // Swiped away from the Lock Screen: left gone.
            return
        default:
            break
        }
        guard state != shown else { return }
        shown = state
        let stale = Self.staleDate(for: state)
        // ActivityKit isn't marked Sendable, but its updates are safe from any thread.
        nonisolated(unsafe) let live = activity
        enqueue { await live.update(ActivityContent(state: state, staleDate: stale)) }
    }

    func finish(_ state: TripActivityAttributes.ContentState) {
        destination = nil
        guard let activity else { return }
        self.activity = nil
        shown = nil
        nonisolated(unsafe) let live = activity
        // "Arrived" stays on the Lock Screen for a few minutes, then goes by itself.
        let content = ActivityContent(state: state, staleDate: nil)
        enqueue { await live.end(content, dismissalPolicy: .after(.now.addingTimeInterval(5 * 60))) }
    }

    func end() {
        destination = nil
        guard let activity else { return }
        self.activity = nil
        shown = nil
        nonisolated(unsafe) let live = activity
        enqueue { await live.end(nil, dismissalPolicy: .immediate) }
    }

    /// A launch with no trip to pick up: whatever Go left on the Lock Screen goes now, not
    /// when the next trip starts.
    static func endLeftovers() {
        for old in Activity<TripActivityAttributes>.activities {
            log.notice("Ended leftover Live Activity \(old.id, privacy: .public)")
            nonisolated(unsafe) let old = old
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
