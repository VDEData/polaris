import Foundation
@preconcurrency import UserNotifications

/// Why alerts can't work right now, in a person's words, and the one thing that fixes it: shown
/// beside "Add a line" rather than leaving it greyed out with no reason. Having no server to keep
/// a line on (none set, or a saved one the Keychain won't give) stops a line being added; with
/// the rest, lines are kept on the phone and sent when they can be.
enum AlertBlocker: Equatable, Sendable {
    /// The Keychain wouldn't give the saved server (locked since the phone started, or a build it refuses).
    case keychainUnreadable
    /// No server built into this app and none entered.
    case noServer
    /// The server turned Polaris away: a 401, or a 403 that isn't its own "another install"
    /// (one from a proxy or an access gate in front of it, say).
    case refused
    /// The server didn't answer.
    case unreachable
    /// The server keeps this phone for another install of Polaris, so it won't take this one's
    /// lines. Android starts afresh with a new push address; an iPhone's push token can't be swapped.
    case notOwner
    /// Notifications are off for Polaris in the phone's Settings.
    case notificationsOff

    enum Fix: Equatable, Sendable { case openServer, retry, openNotificationSettings }

    /// The first thing in the way, in the order fixing them goes.
    static func current(serverLoaded: Bool, hasServer: Bool, reach: AlertStore.Reach?,
                        notifications: UNAuthorizationStatus?, notOwner: Bool = false) -> AlertBlocker? {
        if !serverLoaded { return .keychainUnreadable }
        if !hasServer { return .noServer }
        if reach == .refused { return .refused }
        if reach == .unreachable { return .unreachable }
        if notOwner { return .notOwner }
        if notifications == .denied { return .notificationsOff }
        return nil
    }

    /// With no server there is nowhere to keep a line; anything else is kept and sent later.
    var blocksAdding: Bool { self == .keychainUnreadable || self == .noServer }

    var title: String {
        switch self {
        case .keychainUnreadable: "Can't read the saved server"
        case .noServer: "No alerts server"
        case .refused: "The alerts server refused Polaris"
        case .unreachable: "Can't reach the alerts server"
        case .notOwner: "Another copy of Polaris has this phone"
        case .notificationsOff: "Notifications are off for Polaris"
        }
    }

    var detail: String {
        switch self {
        case .keychainUnreadable: "This phone's Keychain didn't give Polaris its alerts server."
        case .noServer: "Alerts need a server that watches your lines while Polaris is closed."
        case .refused: "Check its address and token. Lines are kept on this phone and sent once it takes them."
        case .unreachable: "Lines are kept on this phone and sent when it answers."
        case .notOwner: "The alerts server keeps this phone for another copy of Polaris, so it won't take lines from this one. Whoever runs the server can remove it."
        case .notificationsOff: "Alerts can't reach you until they're on."
        }
    }

    var fix: Fix {
        switch self {
        case .keychainUnreadable, .unreachable, .notOwner: .retry
        case .noServer, .refused: .openServer
        case .notificationsOff: .openNotificationSettings
        }
    }

    var fixTitle: String {
        switch self {
        case .keychainUnreadable, .unreachable, .notOwner: "Try again"
        case .noServer: "Set up a server"
        case .refused: "Check the server"
        case .notificationsOff: "Turn on notifications"
        }
    }

    var symbol: String {
        switch self {
        case .keychainUnreadable: "lock"
        case .noServer: "antenna.radiowaves.left.and.right.slash"
        case .refused: "hand.raised"
        case .unreachable: "wifi.exclamationmark"
        case .notOwner: "iphone.slash"
        case .notificationsOff: "bell.slash"
        }
    }
}
