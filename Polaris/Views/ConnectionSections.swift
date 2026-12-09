import SwiftUI

/// The optional things a person can set: the same items, in the same words, in the first-run
/// setup step and in Settings. Each value lives in one place (the Keychain, through AppSettings
/// and AlertStore), so the two screens are two views of it.
enum SetupItem {
    case google, tfl, alerts, contact

    var title: String {
        switch self {
        case .google: "Google Routes API key"
        case .tfl: "TfL app key"
        case .alerts: "Alerts server"
        case .contact: "Contact for Transitous"
        }
    }

    /// What a person couldn't guess from the row: only where there is something. Google's says
    /// how to keep a key from running up a bill on someone else's use.
    var note: String? {
        switch self {
        case .google: "Restrict it to iOS apps and the Routes API, with a daily cap."
        case .tfl: "Optional. Lifts TfL's rate limit."
        case .alerts: nil
        case .contact: "Transitous asks who to contact about requests."
        }
    }

    /// Where to get it or how to set it up; the steps themselves are on that page.
    var link: (title: String, url: URL)? {
        switch self {
        case .google: ("Get a key", URL(string: "https://console.cloud.google.com/apis/library/routes.googleapis.com")!)
        case .tfl: ("Get a key", URL(string: "https://api-portal.tfl.gov.uk")!)
        case .alerts: ("Server setup guide", URL(string: Contact.project + "#run-your-own-alerts-server")!)
        case .contact: nil
        }
    }

    /// The link as a row of its own section, so it's a row like any other.
    @ViewBuilder var linkRow: some View {
        if let link { Link(link.title, destination: link.url) }
    }

    var footer: some View { Text(note ?? "") }
}

/// Google, TfL, the alerts server and the Transitous contact, as Form sections.
struct ConnectionSections: View {
    /// Their one name, in Settings (a page of its own) and in the setup step's words.
    static let title = "Your own keys and server"

    @Environment(AppSettings.self) private var settings
    var draft: AlertServerDraft
    var focus: FocusState<String?>.Binding

    var body: some View {
        @Bindable var settings = settings
        Section {
            KeyField(title: "Google key", text: $settings.googleKeyOverride, hasBuiltIn: settings.hasBuiltInGoogleKey, focus: focus)
            SetupItem.google.linkRow
        } footer: { SetupItem.google.footer }

        Section {
            KeyField(title: "TfL key", text: $settings.tflKeyOverride, hasBuiltIn: settings.hasBuiltInTfLKey, focus: focus)
            SetupItem.tfl.linkRow
        } footer: { SetupItem.tfl.footer }

        AlertServerSection(draft: draft, focus: focus)

        Section {
            VStack(alignment: .leading, spacing: 4) {
                TextField(SetupItem.contact.title, text: $settings.contactOverride, prompt: Text("you@example.com or a web address"))
                    .focused(focus, equals: "contact")
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                let typed = settings.contactOverride.trimmingCharacters(in: .whitespaces)
                if !typed.isEmpty, Contact.valid(typed) == nil {
                    Text("Not an email or web address, so the build's default is used.").font(.caption).foregroundStyle(Theme.warning)
                }
            }
        } header: {
            Text(SetupItem.contact.title)
        } footer: { SetupItem.contact.footer }
    }
}

/// Keys and an alerts server of your own, on a page of their own off Settings' list: someone
/// using what's built into the app never needs to open it. A server typed but not applied is
/// dropped on leaving, as on the alerts server's own page.
struct OwnServerPage: View {
    @State private var draft = AlertServerDraft()
    @FocusState private var focus: String?

    var body: some View {
        Form { ConnectionSections(draft: draft, focus: $focus) }
            .listSectionSpacing(.compact)
            .navigationTitle(ConnectionSections.title)
            .navigationBarTitleDisplayMode(.inline)
            // Typing, it stays a sheet across a fold, as Settings does.
            .keepsSheetWhenUnfolded(focus != nil)
    }
}

/// A key as a standard row: its name, and the field on the right whose placeholder says what's in
/// use ("Not set", or the one built into this app). Kept in the Keychain as it is typed.
struct KeyField: View {
    var title: String
    @Binding var text: String
    var hasBuiltIn: Bool
    var focus: FocusState<String?>.Binding

    var body: some View {
        LabeledContent(title) {
            SecureField(title, text: $text, prompt: Text(hasBuiltIn ? "Built in" : "Not set"))
                .focused(focus, equals: title)
                .textContentType(.oneTimeCode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .multilineTextAlignment(.trailing)
        }
    }
}

/// The alerts server's fields as typed: a draft until "Use this server" (or the setup step's
/// final button) applies it. Leaving the screen without applying keeps the server in use as it was.
@MainActor @Observable
final class AlertServerDraft {
    var url = ""
    var token = ""
    private var loaded = false
    var working = false
    var note: String?
    var problem: String?

    func load(from store: AlertStore) {
        guard !loaded else { return }
        loaded = true
        reset(to: store)
    }

    func reset(to store: AlertStore) {
        url = store.enteredURL
        token = store.server.map { $0.isBuiltIn ? "" : $0.token } ?? ""
    }

    /// What's typed differs from what's in use.
    func changed(from store: AlertStore) -> Bool {
        let typed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed != store.enteredURL { return true }
        guard !typed.isEmpty else { return false }
        return token.trimmingCharacters(in: .whitespacesAndNewlines) != (store.server?.token ?? "")
    }

    /// An address that passes and a token, differing from what's in use.
    func isCompleteChange(from store: AlertStore) -> Bool {
        let typed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        return changed(from: store) && !typed.isEmpty && (try? AlertServer.address(typed)) != nil
            && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Applies the draft (an empty address goes back to the built-in server or none). True
    /// when it was applied; a problem or a note about the old server stays to be shown.
    @discardableResult
    func apply(to store: AlertStore, url: String? = nil, token: String? = nil) async -> Bool {
        working = true
        problem = nil
        note = nil
        defer { working = false }
        do {
            note = try await store.useServer(url: url ?? self.url, token: token ?? self.token)
            reset(to: store)
            return true
        } catch {
            problem = error.message
            return false
        }
    }
}

/// Where alerts are kept and checked: the server built into this app, or your own (worker/),
/// entered here and kept in the Keychain. Nothing changes until "Use this server".
struct AlertServerSection: View {
    @Environment(AlertStore.self) private var store
    @Bindable var draft: AlertServerDraft
    var focus: FocusState<String?>.Binding
    /// Off on the server's own page, whose title already says it.
    var showsHeader = true

    private static let urlField = "alerts-url", tokenField = "alerts-token"

    var body: some View {
        Group { sections }
        .onChange(of: draft.url) { draft.problem = nil }
        .onChange(of: draft.token) { draft.problem = nil }
        .onAppear { draft.load(from: store) }
        // Applied from another screen (Alerts' server page, Settings): this copy follows, rather
        // than holding the old values and offering to put them back.
        .onChange(of: [store.enteredURL, store.server?.label ?? "", store.server?.token ?? ""]) {
            if !draft.working { draft.reset(to: store) }
        }
    }

    @ViewBuilder private var sections: some View {
        Section {
            TextField("Server address", text: $draft.url, prompt: Text("https://alerts.example.com"))
                .focused(focus, equals: Self.urlField)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.next)
                .onSubmit { focus.wrappedValue = Self.tokenField }
        } header: {
            if showsHeader { Text(SetupItem.alerts.title) }
        } footer: {
            SetupItem.alerts.footer
        }
        // The token in a section of its own: a SecureField in the same group as an address is
        // taken for a login, and iOS offers to save the pair as a password.
        Section {
            // Its own name in the field: a "Token" header over it made iOS take address and token
            // for a login and offer to save them as a password.
            SecureField("Token", text: $draft.token, prompt: Text("Token from your server"))
                .focused(focus, equals: Self.tokenField)
                .textContentType(.oneTimeCode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if draft.changed(from: store) {
                Button {
                    focus.wrappedValue = nil
                    Task { await draft.apply(to: store) }
                } label: {
                    HStack {
                        Text(draft.url.trimmingCharacters(in: .whitespaces).isEmpty ? (AlertStore.hasBuiltInServer ? "Use the built-in server" : "Remove this server") : "Use this server")
                        if draft.working { Spacer(); ProgressView() }
                    }
                }
                .formButton()
                .disabled(draft.working)
            } else if !store.enteredURL.isEmpty {
                Button(AlertStore.hasBuiltInServer ? "Use the built-in server" : "Remove this server", role: .destructive) {
                    Task { await draft.apply(to: store, url: "", token: "") }
                }
                .formButton(destructive: true)
                .disabled(draft.working)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let problem = draft.problem { Text(problem).foregroundStyle(Theme.warning) }
                if let note = draft.note { Text(note).foregroundStyle(Theme.warning) }
                if let summary { Text(summary) }
            }
        }
        Section { SetupItem.alerts.linkRow }
    }

    /// Which server is in use; nothing while none is (the section's note says it's needed).
    private var summary: String? {
        switch store.server {
        case let server? where server.isBuiltIn: "Using the server built into this app"
        case let server?: "Using \(server.label)"
        case nil: nil
        }
    }
}
