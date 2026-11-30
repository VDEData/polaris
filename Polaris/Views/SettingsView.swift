import SwiftUI

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlaceStore.self) private var places
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @State private var picking: SavedSlot?
    /// A key field being typed into.
    @FocusState private var editingKey: String?
    /// The alerts server as typed; closing Settings without "Use this server" drops it.
    @State private var serverDraft = AlertServerDraft()

    enum SavedSlot: String, Identifiable {
        case home = "Home", work = "Work"
        var id: Self { self }
    }

    var body: some View {
        NavigationStack {
            settingsForm.keepsSheetWhenUnfolded(editingKey != nil)
        }
    }

    private var settingsForm: some View {
        @Bindable var settings = settings
        return Group {
            Form {
                Section {
                    Picker("Appearance", selection: $settings.appearance) {
                        ForEach(Appearance.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } header: { Text("Appearance") }

                Section {
                    NavigationLink {
                        AlertsView(isSheet: false)
                    } label: {
                        Label { Text("Alerts for your lines") } icon: { SettingsIcon(symbol: "bell.fill", color: .orange) }
                    }
                    NavigationLink {
                        RouteSourcesView()
                    } label: {
                        LabeledContent {
                            Text("\(ProviderID.allCases.filter(settings.isEnabled).count) on")
                        } label: {
                            Label { Text("Route sources") } icon: { SettingsIcon(symbol: "arrow.triangle.branch", color: .teal) }
                        }
                    }
                }

                Section("Saved places") {
                    savedRow(.home, place: places.home)
                    savedRow(.work, place: places.work)
                }

                ConnectionSections(draft: serverDraft, focus: $editingKey)

                Section("Data") {
                    // The credits each source's terms ask for. Markdown, so the links can be tapped.
                    Text("Route data from Google, Transport for London and Transitous ([transitous.org/sources](https://transitous.org/sources/)) with [© OpenStreetMap contributors](https://www.openstreetmap.org/copyright). Apple Maps provides estimates and place search.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Powered by TfL Open Data. Contains OS data © Crown copyright and database rights 2016 and Geomni UK Map data © and database rights [2019].")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark", role: .confirm) { dismiss(or: paneClose) } }
            }
            .paneSheet(item: $picking, id: "settings-place") { slot in
                PlaceSearchView(title: "Set \(slot.rawValue)", allowsCurrentLocation: false) { place in
                    if slot == .home { places.home = place } else { places.work = place }
                }
            }
        }
    }

    private func savedRow(_ slot: SavedSlot, place: Place?) -> some View {
        Button { picking = slot } label: {
            HStack {
                Label {
                    Text(slot.rawValue).foregroundStyle(Color.primary)
                } icon: {
                    SettingsIcon(symbol: slot == .home ? "house.fill" : "briefcase.fill", color: slot == .home ? .blue : .brown)
                }
                Spacer()
                Text(place?.name ?? "Set").foregroundStyle(Color.secondary).lineLimit(1)
            }
        }
        .swipeActions {
            if place != nil {
                Button("Clear", role: .destructive) { if slot == .home { places.home = nil } else { places.work = nil } }
            }
        }
    }
}

/// Which sources a search asks, and how hard: Google, TfL, Transitous and Apple's estimate, and
/// Deep search. A page of its own, so Settings fits one screen.
struct RouteSourcesView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                ForEach(ProviderID.allCases, id: \.self) { provider in
                    Toggle(isOn: Binding(get: { settings.isEnabled(provider) }, set: { settings.setEnabled(provider, $0) })) {
                        Label {
                            Text(provider.name)
                            if let note = note(provider) {
                                Text(note).foregroundStyle(provider == .google ? Theme.warning : .secondary)
                            }
                        } icon: {
                            SettingsIcon(symbol: Self.symbol(provider), color: Theme.color(provider))
                        }
                    }
                }
            }
            Section {
                Toggle(isOn: $settings.deepSearch) {
                    Label {
                        Text("Deep search")
                        Text("More route options; uses more Google requests")
                    } icon: {
                        SettingsIcon(symbol: "magnifyingglass", color: .indigo)
                    }
                }
            } footer: {
                // What Google's free allowance has used this month, counted on this phone.
                Text("Google this month: \(GoogleUsage.shared.allowance.usedThisMonth(now: .now)) of \(GoogleAllowance.monthlyCap.formatted()) free requests.")
            }
        }
        .navigationTitle("Route sources")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Only what a person couldn't guess: Google needs a key until one is set; Apple gives a time,
    /// not a route.
    private func note(_ provider: ProviderID) -> String? {
        switch provider {
        case .google: settings.isEnabled(.google) && settings.googleKey == nil ? "No key set, so not asked" : nil
        case .apple: "Estimate only"
        case .tfl, .transitous: nil
        }
    }

    /// What each source gives, as a symbol: routes, the Underground, timetables, a time.
    static func symbol(_ provider: ProviderID) -> String {
        switch provider {
        case .google: "arrow.triangle.turn.up.right.diamond.fill"
        case .tfl: "tram.fill.tunnel"
        case .transitous: "calendar"
        case .apple: "stopwatch.fill"
        }
    }
}

/// A row's symbol, as Maps draws them in settings and search: white on a filled circle of its colour.
struct SettingsIcon: View {
    var symbol: String
    var color: Color
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 29

    init(symbol: String, color: Color, size: CGFloat = 29) {
        self.symbol = symbol
        self.color = color
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: .circle)
            .accessibilityHidden(true)
    }
}
