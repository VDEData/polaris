import Foundation
import Testing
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

    /// The count Settings shows matches what a search would ask: one source of truth.
    @Test func theCountAgreesWithWhatASearchAsks() {
        for key in [true, false] {
            for used in [0, 750, 900, 950] {
                let plan = SearchModel.googlePlan(enabled: true, hasKey: key, deep: true,
                                                  allowance: GoogleAllowance(month: Self.month, used: used), now: Self.now)
                let asked = if case .ask = plan { true } else { false }
                #expect((state(.google, key: key, used: used) == .on) == asked, "key \(key), used \(used)")
            }
        }
    }

    // MARK: Why alerts can't work

    private func blocker(loaded: Bool = true, server: Bool = true, reach: AlertStore.Reach? = nil,
                         notifications: UNAuthorizationStatus? = .authorized) -> AlertBlocker? {
        AlertBlocker.current(serverLoaded: loaded, hasServer: server, reach: reach, notifications: notifications)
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
        #expect(blocker(reach: .unreachable, notifications: .denied) == .unreachable)
    }

    @Test func everyReasonHasWordsAndAFix() {
        for b in [AlertBlocker.keychainUnreadable, .noServer, .refused, .unreachable, .notificationsOff] {
            #expect(!b.title.isEmpty && !b.detail.isEmpty && !b.fixTitle.isEmpty)
            #expect(!b.title.contains("\u{2014}") && !b.detail.contains("\u{2014}"))
        }
    }

    // MARK: The store: what the server did, and the one check with no lines

    /// A server that answers with `code`, or doesn't answer at all.
    final class Server: @unchecked Sendable {
        var code = 200
        var down = false
        var requests: [URLRequest] = []
        func send(_ request: URLRequest) throws -> (Data, URLResponse) {
            requests.append(request)
            if down { throw URLError(.cannotConnectToHost) }
            let body = code == 200 ? #"{"checkedAt":"2026-12-09T12:00:00Z","alerts":[]}"# : #"{"error":"Not allowed"}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func store(_ server: Server, alerts: [RouteAlert] = [], builtIn: Bool = true,
                       secrets: AlertStoreTests.Secrets = AlertStoreTests.Secrets()) -> AlertStore {
        let name = "SettingsForPeopleTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        if !alerts.isEmpty { defaults.set(try! JSONEncoder().encode(alerts), forKey: "alerts") }
        var deps = AlertStore.Dependencies()
        deps.secrets = secrets
        deps.defaults = defaults
        deps.builtInURL = builtIn ? "https://built.example.com" : nil
        deps.builtInToken = builtIn ? "built-token" : nil
        deps.transport = { try server.send($0) }
        deps.registerForPush = { nil }
        deps.syncDelay = .zero
        return AlertStore(deps)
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
