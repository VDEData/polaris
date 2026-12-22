@preconcurrency import UserNotifications

/// One timed nudge during a trip.
struct TripAlert: Equatable, Sendable {
    var id: String
    var date: Date
    var title: String
    var body: String
    /// Get-off reminders break through Focus modes so riders don't miss their stop.
    var timeSensitive: Bool = false
}

/// Where a trip's alerts go: the system's notification centre, or a test's list.
@MainActor protocol TripAlertScheduling: AnyObject {
    /// Makes these the trip's pending alerts, in place of any before.
    func schedule(_ alerts: [TripAlert])
    /// Removes every pending trip alert.
    func cancel()
    /// Shows a faster way now, with Switch and Keep my route; nil takes it back.
    func offer(_ message: Replan.Message?)
    /// Fires a live proximity nudge immediately (e.g. "Get off at Bank next").
    func notifyNow(_ alert: TripAlert)
    /// Whether Settings let them show, as of now; nil where nobody has been asked yet.
    func allowed() async -> Bool?
}

extension TripAlertScheduling {
    func notifyNow(_ alert: TripAlert) {}
    func allowed() async -> Bool? { true }
}

/// Timed nudges while a trip is live: when to leave, and when to get off. Timed
/// from the trip's re-timed timeline rather than GPS, because there is no fix
/// underground, and worked out again whenever that timeline moves.
@MainActor
enum TripAlerts {
    static let prefix = "trip."

    /// The alerts still to come, from the leg you're on, for the trip as it's going.
    /// A new one needs a little notice (`lead`); one already pending (`pending`) stays
    /// until its time, since dropping it moments early would mean it never fires.
    static func plan(_ timeline: TripTimeline, from index: Int, log: TripLog, destination: String, now: Date,
                     pending: Set<String> = []) -> [TripAlert] {
        let due = { (id: String, date: Date, lead: TimeInterval) in date > now.addingTimeInterval(pending.contains(id) ? 0 : lead) }
        let journey = timeline.journey
        var alerts: [TripAlert] = []
        for (offset, leg) in journey.legs.enumerated().dropFirst(index) where leg.mode.isTransit && log.ended[offset] == nil {
            // A ride you aren't on, past what its departures cover: there's no saying when it gets in.
            if timeline.steps[safe: offset]?.isEstimate == true, log.boardings[offset] == nil { continue }
            let then = followUpText(for: journey, timeline: timeline, after: offset, destination: destination)
            let getOff = leg.arrival.addingTimeInterval(-getOffLead(leg))
            if due("getoff.\(offset)", getOff, 30), leg.duration >= 90 {
                alerts.append(TripAlert(id: "getoff.\(offset)", date: getOff, title: "Get off at \(StopName.short(leg.toName)) next",
                                        body: then, timeSensitive: true))
            }
        }
        // Started early: say when to set off for the first ride. Not for a guess at one, past what its
        // departures cover: there's nothing at that time to leave for.
        if index == 0, log.ended[0] == nil, let walk = journey.legs.first, walk.mode == .walk,
           let first = journey.legs.firstIndex(where: \.mode.isTransit), timeline.steps[safe: first]?.isEstimate != true, due("leave", journey.departure.addingTimeInterval(-60), 2 * 60) {
            let ride = journey.legs[first]
            alerts.append(TripAlert(id: "leave", date: journey.departure.addingTimeInterval(-60), title: "Time to leave",
                                    body: "Walk \(walk.duration.minutesText) to \(stop(of: ride, at: first, in: timeline)) for the \(ride.departure.clock) \(Replan.ride(first, of: timeline))."))
        }
        return alerts
    }

    /// Where to walk to: the ride's stop, or the one its departure leaves from, by letter where the
    /// two go by one name.
    private static func stop(of ride: Leg, at index: Int, in timeline: TripTimeline) -> String {
        guard let service = timeline.steps[safe: index]?.service, service.otherStop(from: ride) != nil else { return StopName.short(ride.fromName) }
        let name = StopName.short(service.stopName.isEmpty ? ride.fromName : service.stopName)
        return service.platform.map { "\(name), \(ride.standing(at: $0))" } ?? name
    }

    /// How long before a ride gets in its alert goes: long enough to get up and to the doors, scaled
    /// down for short 1–3 stop rides.
    nonisolated static func getOffLead(_ leg: Leg) -> TimeInterval { min(90, max(45, leg.duration * 0.4)) }

    /// What comes right after transit leg `offset`, accurately reflecting whether a walk follows or
    /// the ride itself ends at the destination.
    static func followUpText(for journey: Journey, timeline: TripTimeline, after offset: Int, destination: String) -> String {
        if let next = journey.legs.indices.dropFirst(offset + 1).first(where: { journey.legs[$0].mode.isTransit }) {
            let ride = journey.legs[next]
            let when = timeline.steps[safe: next]?.isEstimate == true ? "" : " at \(ride.departure.clock)"
            return "Then the \(Replan.ride(next, of: timeline))\(when) from \(StopName.short(ride.fromName))."
        }
        if let walk = journey.legs[safe: offset + 1], !walk.mode.isTransit {
            if walk.duration >= 5 * 60 {
                return "Then a \(walk.duration.minutesText) walk to \(destination)."
            }
            return "Then it's a short walk to \(destination)."
        }
        return "You'll be at \(destination)."
    }

    /// Worth sending again: a different set, or one moved by a minute or more.
    static func differ(_ a: [TripAlert], _ b: [TripAlert]) -> Bool {
        guard a.count == b.count else { return true }
        return zip(a, b).contains { x, y in
            x.id != y.id || x.title != y.title || x.body != y.body || x.timeSensitive != y.timeSensitive
                || abs(x.date.timeIntervalSince(y.date)) >= 60
        }
    }

    /// What to hand the notification centre: alerts still more than a second away.
    /// One due by the time it's handed over has been shown, or is about to be: adding it
    /// again would show it twice.
    nonisolated static func toAdd(_ alerts: [TripAlert], now: Date) -> [TripAlert] {
        alerts.filter { $0.date.timeIntervalSince(now) > 1 }
    }

    static var allIDs: [String] { (["leave"] + (0..<40).map { "getoff.\($0)" }).map { prefix + $0 } }
    /// Immediate proximity and overshoot nudges use their own IDs so scheduled alert updates never
    /// cancel a nudge that was just delivered; `cancel()` and `removeLeftovers()` still clear them.
    static var immediateIDs: [String] { ((0..<40).map { "getoff.now.\($0)" } + (0..<40).map { "overshot.\($0)" }).map { prefix + $0 } }

    /// A launch with no trip to pick up: the last trip's alerts, still to come or already
    /// shown, and its faster way, go. Only Go's own: your lines' alerts stay in Notification Centre.
    static func removeLeftovers() {
        let center = UNUserNotificationCenter.current()
        let ids = allIDs + immediateIDs + [offerID]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
}

extension TripAlerts {
    nonisolated static let offerID = "trip.replan"
    nonisolated static let offerCategory = "replan"
    nonisolated static let switchAction = "replan.switch"
    nonisolated static let keepAction = "replan.keep"

    /// The offer's buttons, registered once at launch.
    nonisolated static var offerActions: UNNotificationCategory {
        UNNotificationCategory(identifier: offerCategory, actions: [
            UNNotificationAction(identifier: switchAction, title: "Switch", options: [.foreground]),
            UNNotificationAction(identifier: keepAction, title: "Keep my route", options: []),
        ], intentIdentifiers: [])
    }
}

/// Trip alerts as local notifications. Changes go one after another, so an End
/// straight after a re-time can't leave alerts behind it; permission is asked once, and what
/// Settings say is read each time, as it can change on the way.
@MainActor
final class SystemTripAlerts: TripAlertScheduling {
    private let status: @MainActor () async -> UNAuthorizationStatus
    private let ask: @MainActor () async -> Bool
    private var queue: Task<Void, Never>?

    /// `status`: what Settings say. `ask`: the system's own question. Tests give their own.
    init(status: @escaping @MainActor () async -> UNAuthorizationStatus = {
             await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
         },
         ask: @escaping @MainActor () async -> Bool = {
             (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
         }) {
        self.status = status
        self.ask = ask
    }

    /// After anything already on its way, so the answer to a question on screen is waited for.
    func allowed() async -> Bool? {
        await queue?.value
        return switch await status() {
        case .notDetermined: nil
        case .denied: false
        default: true
        }
    }

    /// Whether a notification may go out now, asking where nobody has said yet.
    func mayNotify() async -> Bool {
        switch await status() {
        case .notDetermined: await ask()
        case .denied: false
        default: true
        }
    }

    /// Monotonic token so a cancelled/withdrawn offer can never publish out of order after `offer(nil)`.
    private var offerToken = 0

    func schedule(_ alerts: [TripAlert]) {
        let previous = queue
        queue = Task { [weak self] in
            await previous?.value
            await self?.apply(alerts)
        }
    }

    func cancel() {
        offerToken += 1
        let previous = queue
        let ids = TripAlerts.allIDs + TripAlerts.immediateIDs
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        queue = Task {
            await previous?.value
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    func offer(_ message: Replan.Message?) {
        offerToken += 1
        let token = offerToken
        // Taken back straight away, and also serialised behind any queued `show` so a stale offer
        // can never surface after withdrawal.
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [TripAlerts.offerID])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [TripAlerts.offerID])
        let previous = queue
        queue = Task { [weak self] in
            await previous?.value
            guard let self, self.offerToken == token else { return }
            await self.show(message, token: token)
        }
    }

    func notifyNow(_ alert: TripAlert) {
        let previous = queue
        queue = Task { [weak self] in
            await previous?.value
            await self?.deliverNow(alert)
        }
    }

    /// Ordinary, not Time Sensitive: a suggestion, not a warning.
    private func show(_ message: Replan.Message?, token: Int) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [TripAlerts.offerID])
        center.removeDeliveredNotifications(withIdentifiers: [TripAlerts.offerID])
        guard let message, token == offerToken else { return }
        guard await mayNotify(), token == offerToken else { return }
        let content = UNMutableNotificationContent()
        content.title = message.title
        content.body = message.detail
        content.sound = .default
        content.interruptionLevel = .active
        content.categoryIdentifier = TripAlerts.offerCategory
        try? await center.add(UNNotificationRequest(identifier: TripAlerts.offerID, content: content, trigger: nil))
    }

    private func deliverNow(_ alert: TripAlert) async {
        let center = UNUserNotificationCenter.current()
        guard await mayNotify() else { return }
        let id = TripAlerts.prefix + alert.id
        // If this is an immediate proximity get-off nudge ("getoff.now.N"), remove any pending
        // timed copy ("getoff.N") without touching this immediate request ID during later `apply()`.
        if alert.id.hasPrefix("getoff.now.") {
            let suffix = alert.id.dropFirst("getoff.now.".count)
            center.removePendingNotificationRequests(withIdentifiers: [TripAlerts.prefix + "getoff.\(suffix)"])
        }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default
        content.interruptionLevel = alert.timeSensitive ? .timeSensitive : .active
        try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    private func apply(_ alerts: [TripAlert]) async {
        let center = UNUserNotificationCenter.current()
        guard await mayNotify() else { return }
        center.removePendingNotificationRequests(withIdentifiers: TripAlerts.allIDs)
        for alert in TripAlerts.toAdd(alerts, now: .now) {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.body
            content.sound = .default
            content.interruptionLevel = alert.timeSensitive ? .timeSensitive : .active
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, alert.date.timeIntervalSinceNow), repeats: false)
            try? await center.add(UNNotificationRequest(identifier: TripAlerts.prefix + alert.id, content: content, trigger: trigger))
        }
    }
}

/// Shows trip alerts as banners even with Polaris open, since the phone is
/// often in a pocket with the app still in front.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = NotificationPresenter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        // With Polaris open, a faster way is already the card in Go's sheet: no banner over it.
        if notification.request.content.categoryIdentifier == TripAlerts.offerCategory { return [] }
        // Kept in Notification Centre too: a closure seen as a banner is still there later.
        return [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if response.notification.request.content.categoryIdentifier == TripAlerts.offerCategory {
            let action = response.actionIdentifier
            await MainActor.run {
                // Opened cold by the tap: the trip isn't back yet, so the tap waits for it (`TripResume`).
                let tapped: TripResume.OfferAction? = action == TripAlerts.switchAction ? .switch : action == TripAlerts.keepAction ? .keep : nil
                guard let tapped else { return }
                if let trip = LiveTrip.current {
                    tapped == .keep ? trip.keepRoute() : trip.acceptOffer()
                } else {
                    TripResume.hold(tapped)
                }
            }
            return
        }
        guard response.notification.request.content.userInfo["alert"] is String else { return }
        await MainActor.run { AlertStore.shared.showAlerts = true }
    }
}
