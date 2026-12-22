import Foundation
import Observation
import Security
import UIKit
@preconcurrency import UserNotifications

/// Your alerts, kept on the phone and mirrored to an alerts server (worker/) with this phone's
/// push token, so the server can tell you about trouble while the app is closed. With no server
/// (none built in, none entered in Settings) alerts are off: no requests, no push registration.
@MainActor @Observable
final class AlertStore {
    static let shared = AlertStore()

    private(set) var alerts: [RouteAlert] {
        didSet { save() }
    }

    /// What TfL says about each alert, by id, from the server.
    private(set) var status: [String: AlertStatus.Entry] = [:]
    private(set) var checkedAt: Date?
    private(set) var statusProblem: String?
    private(set) var syncProblem: String?
    private(set) var permission: Permission?
    /// Set when you tap one of these notifications.
    var showAlerts = false

    /// What the phone's Settings allow Polaris: notifications at all, and Time Sensitive ones.
    struct Permission: Equatable, Sendable {
        var authorizationStatus: UNAuthorizationStatus
        var timeSensitiveSetting: UNNotificationSetting = .notSupported

        init(authorizationStatus: UNAuthorizationStatus, timeSensitiveSetting: UNNotificationSetting = .notSupported) {
            self.authorizationStatus = authorizationStatus
            self.timeSensitiveSetting = timeSensitiveSetting
        }

        init(_ settings: UNNotificationSettings) {
            self.init(authorizationStatus: settings.authorizationStatus, timeSensitiveSetting: settings.timeSensitiveSetting)
        }
    }

    /// What the store reads and writes outside itself; tests give their own.
    struct Dependencies {
        var secrets: any SecretStore = SystemKeychain()
        var defaults: UserDefaults = .standard
        var builtInURL: String? = AlertStore.builtInURL
        var builtInToken: String? = Bundle.main.object(forInfoDictionaryKey: "PolarisAlertsToken") as? String
        var transport: @Sendable (URLRequest) async throws -> (Data, URLResponse) = AlertStore.boundedFetch
        /// How long sync waits for more edits before sending.
        var syncDelay: Duration = .milliseconds(400)
        /// Asks for notifications and a push token.
        var registerForPush: @MainActor () async -> Permission? = {
            let center = UNUserNotificationCenter.current()
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            UIApplication.shared.registerForRemoteNotifications()
            return Permission(await center.notificationSettings())
        }
        /// Reads what Settings allow now, asking nothing.
        var readPermission: @MainActor () async -> Permission? = {
            Permission(await UNUserNotificationCenter.current().notificationSettings())
        }
    }

    private let deps: Dependencies
    private var defaults: UserDefaults { deps.defaults }
    private var token: String? { didSet { defaults.set(token, forKey: "alerts.token") } }
    /// The token the server last heard, to forget it when the phone gets a new one.
    private var registered: String? { didSet { defaults.set(registered, forKey: "alerts.registered") } }
    /// The change being sent, or waiting to be; nil once it has gone out (or failed).
    private var syncing: Task<Void, Never>?
    private var syncCount = 0
    /// The server didn't take the last change: it is sent again when the server next answers.
    private var unsent = false
    private var statusTask: Task<Void, Never>?
    private var serverCheck: Task<Void, Never>?

    /// The server in use: one entered in Settings (Keychain), else the one built in. Nil until
    /// the Keychain could be read: a locked phone means wait, never another server.
    private(set) var server: AlertServer?
    /// False while the Keychain couldn't be read: alerts wait rather than guess a server.
    private(set) var serverLoaded = false
    var isConfigured: Bool { server != nil }
    /// What the server in use said to the last status check (with lines) or server check (with
    /// none); nil until one is sent. Uploads don't count, so the reason doesn't flip between them.
    private(set) var reach: Reach?
    private var serverCheckedAt: Date?
    /// The server keeps this phone for another install of Polaris (its own 403 `not_owner`).
    private(set) var notOwner = false
    /// "Try again" is under way: its button waits rather than stacking requests.
    private(set) var checking = false

    /// Whether a server answered: it did, it refused Polaris, or nothing came back.
    enum Reach: Equatable, Sendable { case answered, refused, unreachable }

    /// Why alerts can't work now, if they can't: shown beside "Add a line" with its fix.
    var blocker: AlertBlocker? {
        AlertBlocker.current(serverLoaded: serverLoaded, hasServer: server != nil, reach: reach,
                             notifications: permission?.authorizationStatus, notOwner: notOwner)
    }
    /// An address entered in Settings, even one that doesn't pass (then alerts are off).
    private(set) var enteredURL = ""

    nonisolated static let builtInURL = Bundle.main.object(forInfoDictionaryKey: "PolarisAlertsURL") as? String
    static var hasBuiltInServer: Bool {
        AlertServer.resolve(enteredURL: "", enteredToken: "", builtInURL: builtInURL,
                            builtInToken: Bundle.main.object(forInfoDictionaryKey: "PolarisAlertsToken") as? String) != nil
    }
    static let urlAccount = "alerts.server.url", tokenAccount = "alerts.server.token"

    #if DEBUG
    private static let environment = "sandbox"
    #else
    private static let environment = "production"
    #endif

    init(_ deps: Dependencies = Dependencies()) {
        self.deps = deps
        alerts = deps.defaults.data(forKey: "alerts").flatMap { try? JSONDecoder().decode([RouteAlert].self, from: $0) } ?? []
        token = deps.defaults.string(forKey: "alerts.token")
        registered = deps.defaults.string(forKey: "alerts.registered")
        loadServer()
    }

    /// Reads the entered server; if the Keychain can't be read now, leaves alerts idle to try again.
    private func loadServer() {
        let url = deps.secrets.read(Self.urlAccount), token = deps.secrets.read(Self.tokenAccount)
        guard url != .unreadable, token != .unreadable else { return }
        enteredURL = url.value ?? ""
        server = AlertServer.resolve(enteredURL: enteredURL, enteredToken: token.value ?? "",
                                     builtInURL: deps.builtInURL, builtInToken: deps.builtInToken)
        serverLoaded = true
    }

    /// For tests: until the pending sync has gone out.
    func waitForSync() async { await syncing?.value }

    /// The server, once the Keychain has been read.
    private func currentServer() -> AlertServer? {
        if !serverLoaded { loadServer() }
        return serverLoaded ? server : nil
    }

    private var builtInAddress: URL? { deps.builtInURL.flatMap { try? AlertServer.address($0) } }

    /// This install's own secret for a server: it lets only the install that registered a phone
    /// change, test or remove it. Random, kept in the Keychain, never shown; one per address.
    /// The built-in server's from earlier builds is carried over, so those phones stay theirs.
    /// A Keychain that can't be read now means no request, never a new secret.
    func deviceSecret(for server: AlertServer) throws -> String {
        let account = server.secretAccount
        switch deps.secrets.read(account) {
        case .value(let saved) where saved.count >= 32: return saved
        case .unreadable: throw AlertError.keychainLocked
        default: break
        }
        if server.url == builtInAddress {
            switch deps.secrets.read(AlertServer.legacySecretAccount) {
            case .value(let legacy) where legacy.count >= 32:
                // Kept under its new name if that works; the old one stays either way.
                deps.secrets.write(legacy, for: account)
                return legacy
            case .unreadable: throw AlertError.keychainLocked
            default: break
            }
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let secret = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        // A secret that couldn't be kept would lock this phone out of its own registration later.
        guard deps.secrets.write(secret, for: account) else { throw AlertError.keychainLocked }
        return secret
    }

    // MARK: Choosing the server

    /// Switches to a server entered in Settings, or with an empty address back to the built-in
    /// one (or none). This phone is first removed from the server it leaves, with that server's
    /// own token and secret, so it stops pushing; nothing of the old server's goes to the new
    /// one. Alerts stay on the phone and are registered with the new server. Returns a note
    /// when the old server couldn't be told.
    @discardableResult
    func useServer(url: String, token appToken: String) async throws(AlertServer.Problem) -> String? {
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines), appToken = appToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let next: AlertServer?
        if url.isEmpty {
            next = AlertServer.resolve(enteredURL: "", enteredToken: "", builtInURL: deps.builtInURL, builtInToken: deps.builtInToken)
        } else {
            let address = try AlertServer.address(url)
            guard !appToken.isEmpty else { throw .noToken }
            next = AlertServer(url: address, token: appToken, isBuiltIn: false)
        }
        guard serverLoaded || { loadServer(); return serverLoaded }() else { throw .keychainLocked }
        syncing?.cancel()
        statusTask?.cancel()
        var note: String?
        // The same address (however it was typed) is the same server: no removal, just the new token.
        if let old = server, old.url != next?.url, let pushToken = registered {
            do { try await send("DELETE", path: "devices/\(pushToken)", to: old) } catch {
                note = "Couldn't remove this phone from \(old.label), so it may keep sending alerts until it's taken down."
            }
        }
        deps.secrets.write(url.isEmpty ? "" : url, for: Self.urlAccount)
        deps.secrets.write(url.isEmpty ? "" : appToken, for: Self.tokenAccount)
        enteredURL = url
        server = next
        registered = nil
        reach = nil
        serverCheckedAt = nil
        notOwner = false
        unsent = false
        status = [:]
        checkedAt = nil
        statusProblem = nil
        syncProblem = nil
        if next != nil, !alerts.isEmpty {
            await enablePush()
            sync()
            await refreshStatus(force: true)
        }
        return note
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(alerts), forKey: "alerts")
    }

    // MARK: Editing

    func save(_ alert: RouteAlert) {
        if let index = alerts.firstIndex(where: { $0.id == alert.id }) { alerts[index] = alert } else { alerts.append(alert) }
        status[alert.id] = nil
        Task {
            await enablePush()
            await refreshStatus(force: true)
        }
        sync()
    }

    func delete(_ id: RouteAlert.ID) {
        alerts.removeAll { $0.id == id }
        status[id] = nil
        sync()
    }

    // MARK: Push

    /// Asks once, then registers for a token on every launch (it can change).
    func enablePush() async {
        guard !alerts.isEmpty, currentServer() != nil else { return }
        permission = await deps.registerForPush()
    }

    /// Reads what the phone's Settings allow now, asking nothing: on opening Alerts, and on
    /// coming back to it from Settings, where notifications may have just been turned on.
    func refreshPermission() async {
        permission = await deps.readPermission()
    }

    func didRegister(_ deviceToken: Data) {
        token = deviceToken.map { String(format: "%02x", $0) }.joined()
        sync()
    }

    func didFailToRegister(_ error: any Error) {
        syncProblem = "This phone couldn't get a push token: \(error.localizedDescription)"
    }

    /// The server's copy follows the phone's; the last change wins. One the server didn't take
    /// is sent again when a status or server check next finds it answering: no timer.
    private func sync() {
        syncing?.cancel()
        syncCount += 1
        let count = syncCount
        syncing = Task {
            defer { if count == syncCount { syncing = nil } }
            try? await Task.sleep(for: deps.syncDelay)
            guard !Task.isCancelled, let token, let server = currentServer() else { return }
            do {
                if let old = registered, old != token {
                    do {
                        try await send("DELETE", path: "devices/\(old)", to: server)
                    } catch let error as AlertError where error.isNotOwner {
                        // Another install's as the server sees it: not this one's to remove.
                    }
                    registered = nil
                }
                if alerts.isEmpty {
                    try await send("DELETE", path: "devices/\(token)", to: server)
                    registered = nil
                } else {
                    let body = RouteAlert.Registration(environment: Self.environment, timeZone: TimeZone.current.identifier,
                                                       alerts: alerts.map(RouteAlert.Wire.init))
                    try await send("PUT", path: "devices/\(token)", body: JSONEncoder().encode(body), to: server)
                    registered = token
                }
                syncProblem = nil
                unsent = false
                notOwner = false
            } catch {
                // Replaced by a newer change, or by another server: that one says how it went.
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                unsent = true
                switch error {
                case let error as AlertError where error.isNotOwner:
                    // Said beside Add a line, with Try again; not sent again by itself.
                    notOwner = true
                case let AlertError.server(said, status: _, code: _):
                    syncProblem = "The alerts server didn't take your lines: \(said)"
                default:
                    syncProblem = "Couldn't reach the alerts server, so notifications may be out of date. Your lines are sent when it answers again."
                }
            }
        }
    }

    /// What the server should have and doesn't: a change it didn't take, or this phone not yet
    /// registered (with no lines, not yet removed). Nothing while a change is on its way, and
    /// nothing for a phone the server keeps for another install until Try again asks.
    private var owesServer: Bool {
        guard let token, syncing == nil, !notOwner else { return false }
        if unsent { return true }
        return alerts.isEmpty ? registered != nil : registered != token
    }

    /// After a check found the server answering: what it missed, sent once.
    private func sendWhatsOwed() {
        if owesServer { sync() }
    }

    /// On launch: pick up a new token, and resend in case the last change didn't reach the server.
    func resume() {
        guard !alerts.isEmpty, currentServer() != nil else { return }
        Task { await refreshPermission() }
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// A real notification, sent the way trouble will be.
    func sendTest() async -> String {
        guard let server = currentServer() else { return "No alerts server is set." }
        guard let token, registered == token else { return "This phone isn't registered with the alerts server yet. Allow notifications, then try again." }
        do {
            try await send("POST", path: "devices/\(token)/test", to: server)
            return "Sent. It should arrive in a few seconds."
        } catch let AlertError.server(message, status: _, code: _) {
            return message
        } catch {
            return "Couldn't reach the alerts server."
        }
    }

    // MARK: Status

    /// How long an answer is worth showing while a newer one is on its way, or can't be had.
    static let statusHoldsFor: TimeInterval = 30 * 60

    /// What TfL says now, at most once a minute unless `force`. It also says whether the server
    /// answers, and when it does, what it missed goes to it.
    func refreshStatus(force: Bool = false) async {
        guard !alerts.isEmpty, let server = currentServer() else { return }
        if !force, let checkedAt, Date.now.timeIntervalSince(checkedAt) < 60, Set(status.keys) == Set(alerts.map(\.id)) { return }
        // Too old to stand for now: better "Checking TfL…", or that it couldn't be, than last
        // night's "Good service".
        if let checkedAt, Date.now.timeIntervalSince(checkedAt) > Self.statusHoldsFor { status = [:] }
        statusTask?.cancel()
        let task = Task {
            do {
                struct Body: Encodable { var alerts: [RouteAlert.Wire]; var timeZone: String }
                let body = try JSONEncoder().encode(Body(alerts: alerts.map(RouteAlert.Wire.init), timeZone: TimeZone.current.identifier))
                let result = try AlertStatus.decode(try await send("POST", path: "status", body: body, to: server, notesReach: true))
                guard !Task.isCancelled else { return }
                status = Dictionary(result.alerts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                checkedAt = result.checkedAt
                statusProblem = nil
                if server == self.server { sendWhatsOwed() }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { statusProblem = "Couldn't check TfL just now." }
            }
        }
        statusTask = task
        await task.value
    }

    /// With no lines yet nothing else is sent, so Alerts asks once whether the server answers and
    /// takes the token: one status request for no alerts, which the server answers without asking
    /// TfL. At most once a minute on opening Alerts, and once per pull or tap (`force`); one at a
    /// time; never with lines (their status check tells).
    func checkServer(force: Bool = false) async {
        guard alerts.isEmpty, let server = currentServer() else { return }
        if let serverCheck {
            await serverCheck.value
            return
        }
        if !force, let serverCheckedAt, Date.now.timeIntervalSince(serverCheckedAt) < 60 { return }
        serverCheckedAt = .now
        struct Body: Encodable { var alerts: [RouteAlert.Wire]; var timeZone: String }
        guard let body = try? JSONEncoder().encode(Body(alerts: [], timeZone: TimeZone.current.identifier)) else { return }
        let task = Task {
            defer { serverCheck = nil }
            guard (try? await send("POST", path: "status", body: body, to: server, notesReach: true)) != nil else { return }
            if server == self.server { sendWhatsOwed() }
        }
        serverCheck = task
        await task.value
    }

    /// "Try again" beside a problem: reads the Keychain again, then asks the server once (your
    /// lines' status, or with none the server check); what it missed follows only if it answers.
    /// One at a time: a tap while one runs does nothing, and the button says it's waiting.
    func retry() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        if !serverLoaded { loadServer() }
        guard currentServer() != nil else { return }
        let askAgain = notOwner
        if alerts.isEmpty {
            await checkServer(force: true)
        } else {
            await refreshStatus(force: true)
        }
        // A phone the server keeps for another install is sent again only when you ask.
        if askAgain, reach == .answered, syncing == nil {
            sync()
            await syncing?.value
        }
    }

    // MARK: Server

    enum AlertError: Error {
        /// The server's own words (kept short), its HTTP status, and its code when it gives one.
        case server(String, status: Int = 0, code: String? = nil)
        case keychainLocked, tooLarge

        /// The Worker's "this phone is registered by another install of Polaris": its 403 with the
        /// code `not_owner`, or, from a Worker before the code, those words. As Android tells it.
        var isNotOwner: Bool {
            guard case let .server(said, status: status, code: code) = self, status == 403 else { return false }
            return code == AlertStore.notOwnerCode || (code == nil && said == AlertStore.notOwnerWords)
        }

        /// Polaris itself turned away: a 401, or a 403 that isn't the Worker's own "another
        /// install", such as one from a proxy or an access gate in front of the server.
        var refusesPolaris: Bool {
            guard case let .server(_, status: status, code: _) = self else { return false }
            return status == 401 || (status == 403 && !isNotOwner)
        }
    }
    /// The Worker's code, and its words before it had one, for a phone another install registered
    /// (`worker/src/index.ts`).
    nonisolated static let notOwnerCode = "not_owner"
    nonisolated static let notOwnerWords = "This phone is registered by another install of Polaris"
    /// The most a reply may be: a status for 30 alerts is a few KB.
    nonisolated static let maxResponse = 512 * 1024

    /// One request to `server`, with its token and, for a phone's own routes, this install's
    /// secret for it. Redirects are refused: the token and secret go to that address only.
    /// `notesReach` for the status and server checks: what they found is what Alerts says.
    @discardableResult
    func send(_ method: String, path: String, body: Data? = nil, to server: AlertServer,
              notesReach: Bool = false) async throws -> Data {
        var request = URLRequest(url: server.url.appending(path: "v1/\(path)"))
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 20
        request.setValue("Bearer \(server.token)", forHTTPHeaderField: "Authorization")
        if path.hasPrefix("devices/") { request.setValue(try deviceSecret(for: server), forHTTPHeaderField: "X-Device-Secret") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(HTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await deps.transport(request)
        } catch {
            if notesReach, !(error is CancellationError), (error as? URLError)?.code != .cancelled { noteReach(.unreachable, from: server) }
            throw error
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard data.count <= Self.maxResponse else {   // for any transport
            if notesReach { noteReach(.answered, from: server) }
            throw AlertError.tooLarge
        }
        guard (200..<300).contains(code) else {
            struct Problem: Decodable { var error: String?; var reason: String?; var code: String? }
            let problem = try? JSONDecoder().decode(Problem.self, from: data)
            // The server's own words, kept short: it is whatever address was entered.
            let said = problem?.error ?? problem?.reason.map { "Apple refused it: \($0)" } ?? "The alerts server said \(code)."
            let error = AlertError.server(String(said.prefix(200)), status: code, code: problem?.code)
            if notesReach { noteReach(error.refusesPolaris ? .refused : .answered, from: server) }
            throw error
        }
        if notesReach { noteReach(.answered, from: server) }
        return data
    }

    /// Only the server in use counts: leaving an old one says nothing about the new.
    private func noteReach(_ reach: Reach, from server: AlertServer) {
        if server == self.server { self.reach = reach }
    }
}

extension AlertStore {
    /// Fetches without following redirects, refusing a reply larger than `maxResponse` from its
    /// Content-Length, or as it arrives, before it is all in memory.
    nonisolated static func boundedFetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: NoRedirects.shared)
        if response.expectedContentLength > Int64(maxResponse) { bytes.task.cancel(); throw AlertError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxResponse { bytes.task.cancel(); throw AlertError.tooLarge }
        }
        return (data, response)
    }
}

/// Alert requests go to the address given, never on to wherever it points.
final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirects()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

/// Hands push tokens to the alerts.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AlertStore.shared.didRegister(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        AlertStore.shared.didFailToRegister(error)
    }
}
