import SwiftUI
@preconcurrency import UserNotifications

/// The lines you use regularly. Polaris's server watches them while you travel and
/// sends a Time Sensitive notification when one closes or is delayed.
struct AlertsView: View {
    @Environment(AlertStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var editing: RouteAlert?
    @State private var testResult: String?
    @State private var testing = false
    /// The alerts server's page, pushed from a flag rather than a link in a row: applying a server
    /// there takes away the row that opened it, and the page must stay until its note is read.
    @State private var showingServer = false
    /// Inside Settings it's pushed; from the home page it's its own sheet.
    var isSheet = true

    var body: some View {
        if isSheet {
            NavigationStack { content.toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark", role: .confirm) { dismiss(or: paneClose) } } } }
        } else {
            content
        }
    }

    private var content: some View {
        // Inside Settings it is a page pushed in that sheet.
        contentForm.keepsSheetWhenUnfolded(!isSheet)
    }

    private var contentForm: some View {
        let blocker = store.blocker
        return Form {
            if store.alerts.isEmpty {
                Section {
                    ContentUnavailableView("No lines yet", systemImage: "bell.badge")
                        .listRowBackground(Color.clear)
                }
                Section {
                    addButton(blocker)
                    if let blocker { blockerRows(blocker) }
                }
            } else {
                Section {
                    ForEach(store.alerts) { alert in
                        NavigationLink {
                            AlertEditor(alert: alert, isNew: false)
                        } label: {
                            // Why is in the section's footer.
                            AlertRow(alert: alert, status: store.status[alert.id], problem: store.statusProblem == nil ? nil : "Not checked")
                        }
                    }
                    .onDelete { offsets in offsets.map { store.alerts[$0].id }.forEach(store.delete) }
                    addButton(blocker)
                    if let blocker { blockerRows(blocker) }
                } header: {
                    Text("Your lines")
                } footer: {
                    // A server that didn't answer is said beside Add a line already.
                    if let problem = store.statusProblem ?? store.syncProblem, blocker != .unreachable, blocker != .refused {
                        Text(problem).foregroundStyle(Theme.warning)
                    } else if let checked = store.checkedAt {
                        Text("TfL checked at \(checked.clock).")
                    }
                }
            }

            // Your own server, to change it here as well as in Settings. The built-in one needs
            // nothing from anyone, and a missing or refusing server is offered beside Add a line.
            if let server = store.server, !server.isBuiltIn, blocker?.fix != .openServer {
                Section {
                    Button { showingServer = true } label: {
                        HStack {
                            // Settings' own row, so at the largest sizes the address goes under
                            // the name rather than the name wrapping under the icon.
                            SettingsRow(SetupItem.alerts.title, symbol: "antenna.radiowaves.left.and.right", color: .gray,
                                        value: server.label)
                                .foregroundStyle(Color.primary)
                            // Grey like a navigation row's, not the button's tint.
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .tertiaryLabel))
                        }
                    }
                }
            }

            // Off altogether is said beside Add a line instead.
            if !store.alerts.isEmpty, store.isConfigured, blocker != .notificationsOff { notifications }
        }
        .navigationTitle("Alerts")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showingServer) { AlertServerPage() }
        // Each asks only in its own case: TfL's status for your lines, or the server with none.
        .refreshable {
            await store.refreshStatus(force: true)
            await store.checkServer(force: true)
        }
        .task {
            await store.refreshPermission()
            await store.refreshStatus()
            // With no lines, nothing else would say whether the server answers.
            await store.checkServer()
        }
        // Back from the phone's Settings, where notifications may have just been turned on: read
        // them again (asking nothing, sending nothing), since the task above doesn't run again.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await store.refreshPermission() } }
        }
        .paneSheet(item: $editing, id: "new-alert") { alert in
            NavigationStack { AlertEditor(alert: alert, isNew: true) }
        }
    }

    /// Off only while there's no server to keep a line on (none set, or the Keychain won't give
    /// the saved one); the reason is right under it.
    private func addButton(_ blocker: AlertBlocker?) -> some View {
        Button("Add a line", systemImage: "plus") { editing = RouteAlert() }
            .formButton()
            .disabled(blocker?.blocksAdding == true)
    }

    /// Why alerts can't work now, then the one thing that fixes it.
    @ViewBuilder private func blockerRows(_ blocker: AlertBlocker) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: blocker.symbol)
                .foregroundStyle(blocker == .noServer ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(blocker.title).font(.subheadline.weight(.semibold))
                Text(blocker.detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        Button {
            switch blocker.fix {
            case .openServer: showingServer = true
            case .retry: Task { await store.retry() }
            case .openNotificationSettings: openURL(URL(string: UIApplication.openNotificationSettingsURLString)!)
            }
        } label: {
            if blocker.fix == .openServer {
                HStack {
                    Text(blocker.fixTitle)
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }
            } else if blocker.fix == .retry, store.checking {
                // Waits for the check it started (up to the 20-second timeout), so taps don't stack.
                HStack {
                    Text(blocker.fixTitle)
                    Spacer()
                    ProgressView()
                }
            } else {
                Text(blocker.fixTitle)
            }
        }
        .formButton()
        .disabled(blocker.fix == .retry && store.checking)
    }

    @ViewBuilder private var notifications: some View {
        Section {
            switch store.permission?.authorizationStatus {
            case .denied:
                // Reached only while a server problem is said beside Add a line first.
                Button("Notifications are off for Polaris", systemImage: "bell.slash") {
                    openURL(URL(string: UIApplication.openNotificationSettingsURLString)!)
                }
                .foregroundStyle(Theme.warning)
            case .authorized, .provisional, .ephemeral:
                LabeledContent {
                    Text(store.permission?.timeSensitiveSetting == .disabled ? "Off" : "On")
                } label: {
                    Label("Time Sensitive", systemImage: "bell.badge")
                }
                if store.permission?.timeSensitiveSetting == .disabled {
                    Button("Turn on Time Sensitive notifications") {
                        openURL(URL(string: UIApplication.openNotificationSettingsURLString)!)
                    }
                    .formButton()
                }
                Button {
                    testing = true
                    Task {
                        testResult = await store.sendTest()
                        testing = false
                    }
                } label: {
                    HStack {
                        Label("Send a test notification", systemImage: "paperplane")
                        if testing { Spacer(); ProgressView() }
                    }
                }
                .formButton()
                .disabled(testing)
            default:
                Button("Allow notifications", systemImage: "bell") { Task { await store.enablePush() } }
                    .formButton()
            }
        } header: {
            Text("Notifications")
        } footer: {
            if let testResult { Text(testResult) }
        }
    }
}

/// One alert: its lines, when, and what TfL says now.
struct AlertRow: View {
    var alert: RouteAlert
    var status: AlertStatus.Entry?
    /// Why there is no status, once a check has failed.
    var problem: String?
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                ForEach(alert.segments) { segment in
                    LinePill(mode: segment.legMode, line: segment.line.name, color: segment.color, compact: true)
                }
            }
            Text(alert.displayName).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink).lineLimit(2)
            if !compact {
                Text(alert.whenText).font(.caption).foregroundStyle(.secondary)
            }
            AlertSummary(status: status, problem: problem)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// "Good service", the worst of what's wrong, or what's planned on your days.
struct AlertSummary: View {
    var status: AlertStatus.Entry?
    var problem: String?

    /// What to say with no status: that it's being asked only while it is.
    static func unknown(configured: Bool, problem: String?) -> String {
        configured ? problem ?? "Checking TfL…" : "Not checked: no alerts server"
    }

    var body: some View {
        if let status {
            if let worst = status.issues.max(by: { $0.level < $1.level }) {
                Label {
                    Text(status.issues.count > 1 ? "\(worst.title), and \(status.issues.count - 1) more" : worst.title)
                } icon: {
                    Image(systemName: worst.level == .minor ? "info.circle" : "exclamationmark.triangle.fill")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(worst.level == .minor ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
            } else {
                Label("Good service", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.live)
            }
            if let next = status.upcoming.first {
                Label {
                    Text("Planned\(next.from.map { " \($0.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))" } ?? ""): \(next.title)")
                } icon: {
                    Image(systemName: "calendar")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        } else {
            Text(Self.unknown(configured: AlertStore.shared.isConfigured, problem: problem)).font(.caption).foregroundStyle(.tertiary)
        }
    }
}

/// A whole TfL notice: what, how bad, and its own words.
struct AlertIssueRow: View {
    var issue: AlertStatus.Issue
    var planned = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: planned ? "calendar" : issue.level == .minor ? "info.circle" : "exclamationmark.triangle.fill")
                .foregroundStyle(planned || issue.level == .minor ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
            VStack(alignment: .leading, spacing: 3) {
                Text(issue.title).font(.subheadline.weight(.semibold))
                if planned, let from = issue.from {
                    Text(from.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute()))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                if !issue.detail.isEmpty {
                    Text(issue.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// The alerts server on a page of its own, reached from Alerts when none is set or yours is in
/// use: the same fields as in Settings' "Your own keys and server".
struct AlertServerPage: View {
    @State private var draft = AlertServerDraft()
    @FocusState private var focus: String?

    var body: some View {
        Form { AlertServerSection(draft: draft, focus: $focus, showsHeader: false) }
            .listSectionSpacing(.compact)
            .navigationTitle(SetupItem.alerts.title)
            .navigationBarTitleDisplayMode(.inline)
            // Typing, it stays a sheet across a fold, as Settings does.
            .keepsSheetWhenUnfolded(focus != nil)
    }
}
