import Foundation
import Observation
import Security
import UIKit

@MainActor @Observable
final class AppSettings {
    private let defaults: UserDefaults

    var disabledProviders: Set<ProviderID> {
        didSet { defaults.set(disabledProviders.map(\.rawValue), forKey: "disabledProviders") }
    }

    /// Query each source several ways (fewer changes, less walking, mode filters).
    var deepSearch: Bool {
        didSet { defaults.set(deepSearch, forKey: "deepSearch") }
    }

    /// Results order and filters stick between searches.
    var sortOrder: SortOrder {
        didSet { defaults.set(sortOrder.rawValue, forKey: "sortOrder") }
    }

    var routeFilter: RouteFilter {
        didSet { defaults.set(try? JSONEncoder().encode(routeFilter), forKey: "routeFilter") }
    }

    /// Light, dark, or whatever the phone is set to.
    var appearance: Appearance {
        didSet { defaults.set(appearance.rawValue, forKey: "appearance") }
    }

    /// The map's look: Apple's standard map, or satellite imagery with roads and labels on it.
    var mapStyle: MapLook {
        didSet { defaults.set(mapStyle.rawValue, forKey: "mapStyle") }
    }

    /// Show bus stops on the map (zoom-adaptive, Citymapper-style). On by default.
    var showBusStops: Bool {
        didSet { defaults.set(showBusStops, forKey: "showBusStops") }
    }

    /// Keys pasted in Settings live in the Keychain and beat the build-time ones.
    /// Written only when changed here, never while being read in (`loading`).
    var googleKeyOverride: String { didSet { if !loading { secrets.write(googleKeyOverride, for: "google") } } }
    var tflKeyOverride: String { didSet { if !loading { secrets.write(tflKeyOverride, for: "tfl") } } }
    /// Who Transitous can reach about this install's requests (User-Agent); blank is the build's.
    var contactOverride: String { didSet { if !loading { secrets.write(contactOverride, for: "contact") } } }

    /// Where pasted keys live (the Keychain; a test's own store), and the keys built into the app.
    private let secrets: any SecretStore
    private let builtIn: @Sendable (String) -> String?

    init(defaults: UserDefaults = .standard, secrets: any SecretStore = SystemKeychain(),
         builtIn: @escaping @Sendable (String) -> String? = { Bundle.main.object(forInfoDictionaryKey: $0) as? String }) {
        self.defaults = defaults
        self.secrets = secrets
        self.builtIn = builtIn
        disabledProviders = Set((defaults.stringArray(forKey: "disabledProviders") ?? []).compactMap(ProviderID.init))
        deepSearch = defaults.object(forKey: "deepSearch") as? Bool ?? true
        sortOrder = defaults.string(forKey: "sortOrder").flatMap(SortOrder.init) ?? .best
        routeFilter = defaults.data(forKey: "routeFilter").flatMap { try? JSONDecoder().decode(RouteFilter.self, from: $0) } ?? RouteFilter()
        appearance = defaults.string(forKey: "appearance").flatMap(Appearance.init) ?? .system
        mapStyle = defaults.string(forKey: "mapStyle").flatMap(MapLook.init) ?? .standard
        showBusStops = defaults.object(forKey: "showBusStops") as? Bool ?? true
        googleKeyOverride = ""
        tflKeyOverride = ""
        contactOverride = ""
        loadKeys()
        // A launch in the background before the first unlock can't read them yet: again once it can.
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadKeys() }
        }
    }

    /// Keys the Keychain couldn't give yet (locked since the phone started): read again before use.
    private(set) var keysPending = false
    private var loading = false

    /// Reads the entered keys. An unreadable one leaves its value as it was and is tried again;
    /// nothing is written back while loading.
    private func loadKeys() {
        loading = true
        defer { loading = false }
        var pending = false
        for (account, apply) in [("google", { (v: String) in self.googleKeyOverride = v }),
                                 ("tfl", { (v: String) in self.tflKeyOverride = v }),
                                 ("contact", { (v: String) in self.contactOverride = v })] {
            switch secrets.read(account) {
            case .value(let v): apply(v)
            case .notFound: apply("")
            case .unreadable: pending = true
            }
        }
        keysPending = pending
    }

    var googleKey: String? {
        if keysPending { loadKeys() }
        return Self.firstNonEmpty(googleKeyOverride, builtIn("GoogleRoutesAPIKey"))
    }
    var tflKey: String? {
        if keysPending { loadKeys() }
        return Self.firstNonEmpty(tflKeyOverride, builtIn("TfLAppKey"))
    }
    var hasBuiltInGoogleKey: Bool { Self.firstNonEmpty(builtIn("GoogleRoutesAPIKey")) != nil }
    var hasBuiltInTfLKey: Bool { Self.firstNonEmpty(builtIn("TfLAppKey")) != nil }

    func isEnabled(_ provider: ProviderID) -> Bool { !disabledProviders.contains(provider) }

    func setEnabled(_ provider: ProviderID, _ enabled: Bool) {
        if enabled { disabledProviders.remove(provider) } else { disabledProviders.insert(provider) }
    }

    /// Whether a search would ask this source now, and if not, why.
    func sourceState(_ provider: ProviderID, allowance: GoogleAllowance, now: Date) -> SourceState {
        SourceState.of(provider, enabled: isEnabled(provider), hasGoogleKey: googleKey != nil, deep: deepSearch,
                       allowance: allowance, now: now)
    }

    /// "3 on": the sources a search would ask now, so Google without a key isn't counted.
    func sourcesOnText(allowance: GoogleAllowance, now: Date) -> String {
        SourceState.onText(ProviderID.allCases.map { sourceState($0, allowance: allowance, now: now) })
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        values.lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }
}

/// Whether a source would be asked on the next search: what Route sources shows and counts.
/// Google needs a key and some of its free allowance left, as a search decides it
/// (`SearchModel.googlePlan`); the others only need to be on.
enum SourceState: Equatable, Sendable {
    case on
    /// Switched off in Route sources.
    case turnedOff
    /// On, but a search won't ask it, for this reason.
    case cantRun(String)

    static let needsKey = "Needs a key", allowanceUsed = "Free allowance used this month"

    static func of(_ provider: ProviderID, enabled: Bool, hasGoogleKey: Bool, deep: Bool,
                   allowance: GoogleAllowance, now: Date) -> SourceState {
        guard enabled else { return .turnedOff }
        guard provider == .google else { return .on }
        switch SearchModel.googlePlan(enabled: true, hasKey: hasGoogleKey, deep: deep, allowance: allowance, now: now) {
        case .ask: return .on
        case .off: return .cantRun(hasGoogleKey ? allowanceUsed : needsKey)
        }
    }

    static func onText(_ states: [SourceState]) -> String {
        let on = states.filter { $0 == .on }.count
        return on == 0 ? "None on" : "\(on) on"
    }
}

/// A contact for the User-Agent: an email address or a web address, short and on one line.
enum Contact {
    /// Sent when neither Settings nor the build gives a valid contact. A build you distribute
    /// should set POLARIS_CONTACT to your own: its requests are yours to answer for.
    static let project = "https://github.com/VDEData/polaris"

    static func valid(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 200, !text.contains(where: { $0.isNewline || $0 == "(" || $0 == ")" }) else { return nil }
        if text.wholeMatch(of: /[^@\s]+@[^@\s]+\.[^@\s]+/) != nil { return text }
        if let parts = URLComponents(string: text), ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
           let host = parts.host, host.contains(".") { return text }
        return nil
    }
}

/// The map's look, as Maps offers it: the standard map, or satellite (MapKit's hybrid, so roads,
/// names and stations stay on the imagery). iOS only: Android's map is vector tiles.
enum MapLook: String, CaseIterable, Identifiable {
    case standard, satellite

    var id: Self { self }

    var label: String {
        switch self {
        case .standard: "Standard"
        case .satellite: "Satellite"
        }
    }

    var symbol: String {
        switch self {
        case .standard: "map"
        case .satellite: "globe.europe.africa"
        }
    }
}

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: Self { self }

    var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var style: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

/// What a Keychain read found. "Unreadable" (the phone locked since it started, say) is not
/// "not there": callers wait rather than fall back to something else or make a new value.
enum KeychainRead: Equatable, Sendable {
    case value(String), notFound, unreadable

    var value: String? { if case .value(let v) = self { v } else { nil } }
}

/// Where values live: the Keychain, or a test's own store.
protocol SecretStore: Sendable {
    func read(_ account: String) -> KeychainRead
    /// False when it couldn't be kept: a value that wasn't saved mustn't be used.
    @discardableResult func write(_ value: String, for account: String) -> Bool
}

struct SystemKeychain: SecretStore {
    func read(_ account: String) -> KeychainRead { Keychain.read(account) }
    @discardableResult func write(_ value: String, for account: String) -> Bool { Keychain.set(value, for: account) }
}

enum Keychain {
    /// The bundle ID and ".keys": what every earlier build used, so keys already saved stay.
    static let service = "\(Bundle.main.bundleIdentifier ?? "polaris").keys"
    /// Readable after the first unlock since the phone started, so a launch in the background
    /// (Go's location updates) can read the alerts server while the phone is locked.
    private static var accessible: CFString { kSecAttrAccessibleAfterFirstUnlock }

    static func get(_ account: String) -> String? { read(account).value }

    static func read(_ account: String) -> KeychainRead {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecReturnData as String: true,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return mapped(status, result as? Data)
    }

    /// What a read's status means. Anything but found or not found (the phone locked since it
    /// started is errSecInteractionNotAllowed) is "unreadable": wait, don't assume it's absent.
    static func mapped(_ status: OSStatus, _ data: Data?) -> KeychainRead {
        switch status {
        case errSecSuccess:
            guard let data, let text = String(data: data, encoding: .utf8) else { return .unreadable }
            return .value(text)
        case errSecItemNotFound: return .notFound
        default: return .unreadable
        }
    }

    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let deleted = SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return deleted == errSecSuccess || deleted == errSecItemNotFound }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = accessible
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    /// Items saved by earlier builds had the default (readable only while unlocked): moved to
    /// after-first-unlock in place, values untouched. Once it has worked it isn't tried again.
    static func migrateAccessibility(defaults: UserDefaults = .standard, service: String = Keychain.service) {
        let done = "keychain.afterFirstUnlock"
        guard !defaults.bool(forKey: done) else { return }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        let status = SecItemUpdate(query as CFDictionary, [kSecAttrAccessible as String: accessible] as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { defaults.set(true, forKey: done) }
    }
}
