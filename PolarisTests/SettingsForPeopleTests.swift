import Foundation
import Testing
import UIKit
@preconcurrency import UserNotifications
@testable import Polaris

/// Settings for people: Route sources counts only sources a search would ask, and Alerts says
/// why "Add a line" is off (or why alerts can't reach you) with the fix, instead of a grey button.
@MainActor
struct SettingsForPeopleTests {
    static let now = Date(timeIntervalSince1970: 1_796_800_000)   // 9 Dec 2026
    static let month = GoogleAllowance.month(of: now)

    private func state(_ provider: ProviderID, enabled: Bool = true, key: Bool = true, used: Int = 0) -> SourceState {
        SourceState.of(provider, enabled: enabled, hasGoogleKey: key, deep: true,
                       allowance: GoogleAllowance(month: Self.month, used: used), now: Self.now)
    }

    private func onText(key: Bool = true, used: Int = 0, off: Set<ProviderID> = []) -> String {
        SourceState.onText(ProviderID.allCases.map { state($0, enabled: !off.contains($0), key: key, used: used) })
    }

    // MARK: Route sources

    @Test func everySourceOnWithAKeyCountsFour() {
        #expect(onText() == "4 on")
        #expect(state(.google) == .on)
    }

    /// The critics' build: Google on with no key was counted, though no search asks it.
    @Test func googleWithoutAKeyIsNotCountedAndSaysWhy() {
        #expect(onText(key: false) == "3 on")
        #expect(state(.google, key: false) == .cantRun(SourceState.needsKey))
    }

    @Test func googleTurnedOffIsOffWhateverTheKey() {
        #expect(state(.google, enabled: false, key: false) == .turnedOff)
        #expect(onText(key: false, off: [.google]) == "3 on")
    }

    /// Past 900 this month a search asks Google nothing (`SearchModel.googlePlan`), so it isn't on.
    @Test func googleWithItsAllowanceUsedIsNotCounted() {
        #expect(state(.google, used: 899) == .on)
        #expect(state(.google, used: 900) == .cantRun(SourceState.allowanceUsed))
        #expect(onText(used: 900) == "3 on")
        // Last month's count is not this month's.
        let lastMonth = SourceState.of(.google, enabled: true, hasGoogleKey: true, deep: true,
                                       allowance: GoogleAllowance(month: "2026-11", used: 990), now: Self.now)
        #expect(lastMonth == .on)
    }

    @Test func theOthersNeedOnlyBeOn() {
        for provider in [ProviderID.tfl, .transitous, .apple] {
            #expect(state(provider, key: false) == .on)
            #expect(state(provider, enabled: false) == .turnedOff)
        }
        #expect(onText(key: false, off: [.tfl, .transitous, .apple]) == "None on")
    }

    /// Settings itself, with its own keys: what Route sources shows comes from the same key, switch
    /// and Deep search a search reads (`SearchModel` line 45), not from a copy of them.
    private func settings(builtInGoogle: String? = nil) -> (AppSettings, AlertStoreTests.Secrets) {
        let name = "SettingsForPeopleTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let secrets = AlertStoreTests.Secrets()
        let settings = AppSettings(defaults: defaults, secrets: secrets,
                                   builtIn: { $0 == "GoogleRoutesAPIKey" ? builtInGoogle : nil })
        return (settings, secrets)
    }

    private func allowance(_ used: Int = 0) -> GoogleAllowance { GoogleAllowance(month: Self.month, used: used) }

    @Test func settingsWithNoGoogleKeyCountsThreeAndSaysWhy() {
        let (settings, _) = settings()
        #expect(settings.sourcesOnText(allowance: allowance(), now: Self.now) == "3 on")
        #expect(settings.sourceState(.google, allowance: allowance(), now: Self.now) == .cantRun(SourceState.needsKey))
    }

    @Test func aPastedKeyOrABuiltInOneCountsGoogle() {
        let (pasted, secrets) = settings()
        pasted.googleKeyOverride = "a-key"
        #expect(secrets.items["google"] == "a-key", "kept in the store it was given")
        #expect(pasted.sourcesOnText(allowance: allowance(), now: Self.now) == "4 on")
        let (built, _) = settings(builtInGoogle: "built-key")
        #expect(built.sourcesOnText(allowance: allowance(), now: Self.now) == "4 on")
        #expect(built.sourceState(.google, allowance: allowance(), now: Self.now) == .on)
        // A key of spaces is no key.
        let (blank, _) = settings(builtInGoogle: "   ")
        #expect(blank.sourcesOnText(allowance: allowance(), now: Self.now) == "3 on")
    }

    @Test func settingsCountsWhatsSwitchedOffAndTheAllowance() {
        let (settings, _) = settings(builtInGoogle: "built-key")
        settings.setEnabled(.tfl, false)
        #expect(settings.sourcesOnText(allowance: allowance(), now: Self.now) == "3 on")
        #expect(settings.sourceState(.tfl, allowance: allowance(), now: Self.now) == .turnedOff)
        #expect(settings.sourcesOnText(allowance: allowance(900), now: Self.now) == "2 on")
        #expect(settings.sourceState(.google, allowance: allowance(900), now: Self.now) == .cantRun(SourceState.allowanceUsed))
    }

    /// For every key, switch, Deep search and allowance: Google counts exactly when a search,
    /// given what this AppSettings holds as SearchModel reads it, would ask it.
    @Test func settingsCountsGoogleExactlyWhenASearchWouldAskIt() {
        for key in [nil, "built-key"] as [String?] {
            for enabled in [true, false] {
                for deep in [true, false] {
                    for used in [0, 750, 880, 900, 950] {
                        let (settings, _) = settings(builtInGoogle: key)
                        settings.setEnabled(.google, enabled)
                        settings.deepSearch = deep
                        let plan = SearchModel.googlePlan(enabled: settings.isEnabled(.google), hasKey: settings.googleKey != nil,
                                                          deep: settings.deepSearch, allowance: allowance(used), now: Self.now)
                        let asked = if case .ask = plan { true } else { false }
                        let counted = settings.sourceState(.google, allowance: allowance(used), now: Self.now) == .on
                        #expect(counted == asked, "key \(key ?? "none"), on \(enabled), deep \(deep), used \(used)")
                    }
                }
            }
        }
    }

    // MARK: Why alerts can't work

    private func blocker(loaded: Bool = true, server: Bool = true, reach: AlertStore.Reach? = nil,
                         notifications: UNAuthorizationStatus? = .authorized, notOwner: Bool = false) -> AlertBlocker? {
        AlertBlocker.current(serverLoaded: loaded, hasServer: server, reach: reach, notifications: notifications, notOwner: notOwner)
    }

    @Test func aWorkingServerWithNotificationsOnHasNoBlocker() {
        #expect(blocker() == nil)
        #expect(blocker(reach: .answered) == nil)
        // Not asked yet is not off: the question comes with the first line saved.
        #expect(blocker(notifications: .notDetermined) == nil)
        #expect(blocker(notifications: nil) == nil)
    }

    @Test func noServerStopsAddingAndOffersToSetOneUp() throws {
        let b = try #require(blocker(server: false))
        #expect(b == .noServer)
        #expect(b.blocksAdding)
        #expect(b.fix == .openServer)
    }

    /// What the critics' unsigned build hit: the Keychain refused, and the server read "Not set".
    @Test func anUnreadableKeychainIsSaidAsThatNotAsNoServer() throws {
        let b = try #require(blocker(loaded: false, server: false))
        #expect(b == .keychainUnreadable)
        #expect(b.blocksAdding)
        #expect(b.fix == .retry)
    }

    @Test func aServerProblemExplainsButStillLetsALineBeAdded() throws {
        let refused = try #require(blocker(reach: .refused))
        #expect(refused == .refused && !refused.blocksAdding && refused.fix == .openServer)
        let away = try #require(blocker(reach: .unreachable))
        #expect(away == .unreachable && !away.blocksAdding && away.fix == .retry)
    }

    @Test func notificationsOffExplainsAndOpensSettings() throws {
        let b = try #require(blocker(notifications: .denied))
        #expect(b == .notificationsOff)
        #expect(!b.blocksAdding)
        #expect(b.fix == .openNotificationSettings)
    }

    /// One reason at a time, the one to fix first.
    @Test func theFirstThingInTheWayIsShown() {
        #expect(blocker(loaded: false, server: false, reach: .unreachable, notifications: .denied) == .keychainUnreadable)
        #expect(blocker(server: false, reach: .unreachable, notifications: .denied) == .noServer)
        #expect(blocker(reach: .refused, notifications: .denied) == .refused)
        #expect(blocker(reach: .unreachable, notifications: .denied, notOwner: true) == .unreachable)
        #expect(blocker(reach: .answered, notifications: .denied, notOwner: true) == .notOwner)
    }

    @Test func anotherCopysPhoneExplainsAndOffersTryAgain() throws {
        let b = try #require(blocker(reach: .answered, notOwner: true))
        #expect(b == .notOwner)
        #expect(!b.blocksAdding, "the line is kept on this phone")
        #expect(b.fix == .retry)
    }

    @Test func everyReasonHasWordsAndAFix() {
        for b in [AlertBlocker.keychainUnreadable, .noServer, .refused, .unreachable, .notOwner, .notificationsOff] {
            #expect(!b.title.isEmpty && !b.detail.isEmpty && !b.fixTitle.isEmpty)
            #expect(!b.title.contains("\u{2014}") && !b.detail.contains("\u{2014}"))
            #expect(UIImage(systemName: b.symbol) != nil, "\(b.symbol) is a real symbol")
        }
    }

    // MARK: The store: what the server did, and the one check with no lines

    /// A server that answers with `code`, or doesn't answer at all; its `devices/` routes can
    /// answer otherwise, as the Worker's do for a phone another install registered.
    final class Server: @unchecked Sendable {
        var code = 200
        var body: String?
        var deviceCode: Int?
        var deviceBody: String?
        var down = false
        /// How long each reply takes, as a slow server's would.
        var delay: Duration = .zero
        /// One request's own reply, when it isn't the route's.
        var replyTo: (@Sendable (URLRequest) -> (Int, String)?)?
        private let lock = NSLock()
        private var sent: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { sent } }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            lock.withLock { sent.append(request) }
            if delay > .zero { try await Task.sleep(for: delay) }
            if down { throw URLError(.cannotConnectToHost) }
            if let own = replyTo?(request) {
                return (Data(own.1.utf8), HTTPURLResponse(url: request.url!, statusCode: own.0, httpVersion: nil, headerFields: nil)!)
            }
            let device = request.url?.path().contains("/v1/devices/") == true
            let code = device ? deviceCode ?? self.code : self.code
            let reply = (device ? deviceBody : nil) ?? body
                ?? (code == 200 ? #"{"checkedAt":"2026-12-09T12:00:00Z","alerts":[]}"# : #"{"error":"Not allowed"}"#)
            return (Data(reply.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }

        func sent(_ method: String, _ route: String) -> [URLRequest] {
            requests.filter { $0.httpMethod == method && $0.url?.path().hasPrefix("/v1/\(route)") == true }
        }
    }

    /// What the phone's Settings allow Polaris, as a test sets it.
    final class Allowed: @unchecked Sendable {
        var status: UNAuthorizationStatus?
        var reads = 0
        init(_ status: UNAuthorizationStatus? = nil) { self.status = status }
    }

    static let pushToken = AlertStoreTests.pushToken
    static let notOwner = #"{"error":"This phone is registered by another install of Polaris","code":"not_owner"}"#

    /// A phone with a push token, as one that allowed notifications has; `registered` is the
    /// token the server last took, if any.
    private func store(_ server: Server, alerts: [RouteAlert] = [], builtIn: Bool = true,
                       registered: String? = nil, syncDelay: Duration = .zero, allowed: Allowed = Allowed(),
                       secrets: AlertStoreTests.Secrets = AlertStoreTests.Secrets()) -> AlertStore {
        let name = "SettingsForPeopleTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        if !alerts.isEmpty { defaults.set(try! JSONEncoder().encode(alerts), forKey: "alerts") }
        defaults.set(Self.pushToken, forKey: "alerts.token")
        if let registered { defaults.set(registered, forKey: "alerts.registered") }
        var deps = AlertStore.Dependencies()
        deps.secrets = secrets
        deps.defaults = defaults
        deps.builtInURL = builtIn ? "https://built.example.com" : nil
        deps.builtInToken = builtIn ? "built-token" : nil
        deps.transport = { try await server.send($0) }
        deps.registerForPush = { nil }
        deps.readPermission = {
            allowed.reads += 1
            return allowed.status.map { AlertStore.Permission(authorizationStatus: $0) }
        }
        deps.syncDelay = syncDelay
        return AlertStore(deps)
    }

    private func alertsSent(_ request: URLRequest?) throws -> Int {
        let body = try #require(request?.httpBody)
        let sent = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        return try #require(sent?["alerts"] as? [Any]).count
    }

    @Test func withNoLinesOneCheckAsksTheServerForNoAlerts() async throws {
        let server = Server()
        let store = store(server)
        #expect(store.reach == nil)
        await store.checkServer()
        #expect(server.requests.count == 1)
        let request = try #require(server.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path() == "/v1/status")
        // No alerts, so the server answers without asking TfL.
        let body = try #require(request.httpBody)
        let sent = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        #expect((sent?["alerts"] as? [Any])?.isEmpty == true)
        #expect(store.reach == .answered)
        #expect(store.blocker == nil)
    }

    @Test func theCheckIsAtMostOnceAMinuteUnlessAskedAgain() async {
        let server = Server()
        let store = store(server)
        await store.checkServer()
        await store.checkServer()
        #expect(server.requests.count == 1)
        await store.checkServer(force: true)
        #expect(server.requests.count == 2)
    }

    /// Home calls `refreshStatus` every time it appears: with no lines it must still send nothing.
    @Test func withNoLinesHomesStatusRefreshSendsNothing() async {
        let server = Server()
        let store = store(server)
        await store.refreshStatus(force: true)
        #expect(server.requests.isEmpty)
    }

    @Test func withLinesTheCheckSendsNothingExtra() async {
        let server = Server()
        let store = store(server, alerts: [RouteAlert()])
        await store.checkServer(force: true)
        #expect(server.requests.isEmpty)
    }

    @Test func noServerMeansNoCheckAndNoAdding() async {
        let server = Server()
        let store = store(server, builtIn: false)
        await store.checkServer(force: true)
        #expect(server.requests.isEmpty)
        #expect(store.blocker == .noServer)
        #expect(store.blocker?.blocksAdding == true)
    }

    @Test func aServerThatDoesntAnswerIsUnreachable() async {
        let server = Server()
        server.down = true
        let store = store(server)
        await store.checkServer()
        #expect(store.reach == .unreachable)
        #expect(store.blocker == .unreachable)
        // Try again, once it's back.
        server.down = false
        await store.retry()
        #expect(store.reach == .answered)
        #expect(store.blocker == nil)
    }

    @Test func aRefusedTokenIsRefusedNotUnreachable() async {
        let server = Server()
        server.code = 401
        let store = store(server)
        await store.checkServer()
        #expect(store.reach == .refused)
        #expect(store.blocker == .refused)
    }

    /// A server error (TfL down behind it) still means the server is there.
    @Test func aServerErrorStillCountsAsAnswered() async {
        let server = Server()
        server.code = 500
        let store = store(server, alerts: [RouteAlert()])
        await store.refreshStatus(force: true)
        #expect(store.reach == .answered)
        #expect(store.statusProblem != nil)
    }

    @Test func aLockedKeychainBlocksUntilItCanBeRead() async {
        let server = Server()
        let secrets = AlertStoreTests.Secrets()
        secrets.locked = [AlertStore.urlAccount]
        let store = store(server, secrets: secrets)
        #expect(store.blocker == .keychainUnreadable)
        secrets.locked = []
        await store.retry()
        #expect(store.serverLoaded)
        #expect(store.blocker == nil)
        #expect(server.requests.count == 1, "the retry checks the server it can now read")
    }

    // MARK: When the server comes back, it's told what it missed

    /// "Lines are kept on this phone and sent when it answers": the change that failed goes out
    /// once a status check finds the server answering again, without the app being relaunched.
    @Test func aChangeTheServerMissedIsSentWhenItAnswersAgain() async throws {
        let server = Server()
        server.down = true
        let keep = RouteAlert(), drop = RouteAlert()
        let store = store(server, alerts: [keep, drop], registered: Self.pushToken)
        store.delete(drop.id)
        await store.waitForSync()
        #expect(server.sent("PUT", "devices/").count == 1, "tried once, and it didn't arrive")
        server.down = false
        await store.refreshStatus(force: true)
        await store.waitForSync()
        let puts = server.sent("PUT", "devices/")
        #expect(puts.count == 2, "sent again once the server answered")
        #expect(try alertsSent(puts.last) == 1, "with the line that's left")
    }

    /// With no lines, the server is told to forget the phone once it answers the server check.
    @Test func theLastLineDeletedIsToldWhenTheServerAnswersAgain() async {
        let server = Server()
        server.down = true
        let only = RouteAlert()
        let store = store(server, alerts: [only], registered: Self.pushToken)
        store.delete(only.id)
        await store.waitForSync()
        server.down = false
        await store.checkServer(force: true)
        await store.waitForSync()
        #expect(server.sent("DELETE", "devices/").count == 2, "the removal sent again")
    }

    /// A token fixed on the server side: the next status check that passes sends the lines.
    @Test func aTokenTheServerTakesAgainSendsTheLines() async {
        let server = Server()
        server.code = 401
        let keep = RouteAlert(), drop = RouteAlert()
        let store = store(server, alerts: [keep, drop], registered: Self.pushToken)
        store.delete(drop.id)
        await store.waitForSync()
        await store.refreshStatus(force: true)
        await store.waitForSync()
        #expect(server.sent("PUT", "devices/").count == 1, "nothing more while it still refuses")
        server.code = 200
        await store.refreshStatus(force: true)
        await store.waitForSync()
        #expect(server.sent("PUT", "devices/").count == 2)
    }

    /// Nothing owed, nothing more: a status check with everything sent is one request.
    @Test func withNothingOwedAStatusCheckIsOneRequest() async {
        let server = Server()
        let store = store(server, alerts: [RouteAlert()], registered: Self.pushToken)
        await store.refreshStatus(force: true)
        await store.waitForSync()
        #expect(server.requests.map { $0.url?.path() } == ["/v1/status"])
    }

    /// No lines and never registered: the server check is the only request, never a removal.
    @Test func withNoLinesAndATokenTheCheckSendsNoRemoval() async {
        let server = Server()
        let store = store(server)
        await store.checkServer(force: true)
        await store.waitForSync()
        #expect(server.requests.map { $0.url?.path() } == ["/v1/status"])
    }

    /// A change still waiting to go isn't sent twice because a status check passed meanwhile.
    @Test func aChangeOnItsWayIsNotSentTwice() async {
        let server = Server()
        let keep = RouteAlert(), drop = RouteAlert()
        // Never registered, so the server is owed this phone: the pending sync is what pays it.
        let store = store(server, alerts: [keep, drop], syncDelay: .milliseconds(100))
        store.delete(drop.id)
        await store.refreshStatus(force: true)
        await store.waitForSync()
        await store.waitForSync()
        #expect(server.sent("PUT", "devices/").count == 1)
    }

    // MARK: A 403 is the token refused only when it isn't the server's own "another install"

    /// The Worker's 403 `not_owner` on an upload is not a refused token, and the reason doesn't
    /// flip with whichever request answered last.
    @Test func anotherInstallsPhoneIsNotARefusedToken() async {
        let server = Server()
        server.deviceCode = 403
        server.deviceBody = Self.notOwner
        let keep = RouteAlert(), drop = RouteAlert()
        let store = store(server, alerts: [keep, drop], registered: Self.pushToken)
        await store.refreshStatus(force: true)
        store.delete(drop.id)
        await store.waitForSync()
        #expect(store.reach == .answered, "the server answered and took the token")
        #expect(store.blocker != .refused)
        #expect(store.blocker == .notOwner)
        await store.refreshStatus(force: true)
        await store.waitForSync()
        #expect(store.blocker == .notOwner, "still that, after a status check that passed")
        #expect(server.sent("PUT", "devices/").count == 1, "not sent again by itself into the same refusal")
        await store.retry()
        #expect(server.sent("PUT", "devices/").count == 2, "Try again asks once more")
        // Once the server's owner has removed the other copy's registration, it takes the lines.
        server.deviceCode = nil
        server.deviceBody = nil
        await store.retry()
        #expect(server.sent("PUT", "devices/").count == 3)
        #expect(store.blocker == nil)
    }

    /// A Worker from before the code says it in words; Android reads those too.
    @Test func aServerFromBeforeTheCodeIsStillAnotherCopy() async {
        let server = Server()
        server.deviceCode = 403
        server.deviceBody = #"{"error":"This phone is registered by another install of Polaris"}"#
        let keep = RouteAlert(), drop = RouteAlert()
        let store = store(server, alerts: [keep, drop], registered: Self.pushToken)
        store.delete(drop.id)
        await store.waitForSync()
        #expect(store.blocker == .notOwner)
    }

    /// The old token's removal refused as another copy's is passed over, as Android does: the
    /// new token is still registered, rather than the whole upload failing every time.
    @Test func theOldTokenAnotherCopyHoldsIsPassedOver() async {
        let server = Server()
        let old = String(repeating: "cd", count: 32)
        let notOwner = Self.notOwner
        server.replyTo = { request in
            request.httpMethod == "DELETE" && request.url?.path().hasSuffix(old) == true ? (403, notOwner) : nil
        }
        let store = store(server, alerts: [RouteAlert()], registered: old)
        await store.refreshStatus(force: true)
        await store.waitForSync()
        #expect(server.sent("DELETE", "devices/").count == 1)
        #expect(server.sent("PUT", "devices/").count == 1, "the new token registered after it")
        #expect(store.blocker == nil)
    }

    // MARK: Notifications turned on in the phone's Settings

    /// Coming back from Settings re-reads what it allows (the view calls this when the app is
    /// active again), so "Notifications are off" goes without leaving Alerts. Nothing is sent.
    @Test func turningNotificationsOnInSettingsClearsTheReason() async {
        let server = Server()
        let allowed = Allowed(.denied)
        let store = store(server, alerts: [RouteAlert()], registered: Self.pushToken, allowed: allowed)
        await store.refreshPermission()
        #expect(store.blocker == .notificationsOff)
        allowed.status = .authorized
        await store.refreshPermission()
        #expect(store.blocker == nil)
        #expect(allowed.reads == 2)
        #expect(server.requests.isEmpty, "reading the permission asks nothing of the server")
    }

    /// A proxy's or an access gate's 403 in front of the server is Polaris refused.
    @Test func aForbiddenFromInFrontOfTheServerIsRefused() async {
        let server = Server()
        server.code = 403
        server.body = "<html>Forbidden</html>"
        let store = store(server)
        await store.checkServer(force: true)
        #expect(store.reach == .refused)
        #expect(store.blocker == .refused)
    }

    // MARK: Try again waits for the check it started

    @Test func tryAgainDoesntStackChecks() async {
        let server = Server()
        server.delay = .milliseconds(300)
        let store = store(server)
        async let first: Void = store.retry()
        async let second: Void = store.retry()
        _ = await (first, second)
        #expect(server.requests.count == 1, "the second tap waits for the first")
        await store.retry()
        #expect(server.requests.count == 2, "once per tap")
    }

    /// With lines and nothing owed, Try again is one status request, not an upload as well.
    @Test func tryAgainWithLinesAsksForStatusOnly() async {
        let server = Server()
        let store = store(server, alerts: [RouteAlert()], registered: Self.pushToken)
        await store.retry()
        await store.waitForSync()
        #expect(server.requests.map { $0.url?.path() } == ["/v1/status"])
    }

    /// Changing server forgets what the old one did.
    @Test func switchingServerForgetsTheOldOnesAnswer() async throws {
        let server = Server()
        server.down = true
        let store = store(server)
        await store.checkServer()
        #expect(store.reach == .unreachable)
        try await store.useServer(url: "https://mine.example.org", token: "mine")
        #expect(store.reach == nil)
        #expect(store.blocker == nil)
    }
}
