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
                    .modifier(SegmentedUnlessLarge())
                    .labelsHidden()
                    // The map's look, also on the map's own button.
                    MapLookRow(selection: $settings.mapStyle)
                } header: { Text("Appearance") }

                Section {
                    NavigationLink {
                        AlertsView(isSheet: false)
                    } label: {
                        SettingsRow("Alerts for your lines", symbol: "bell.fill", color: .orange)
                    }
                    NavigationLink {
                        RouteSourcesView()
                    } label: {
                        SettingsRow("Route sources", symbol: "arrow.triangle.branch", color: .teal,
                                    value: "\(ProviderID.allCases.filter(settings.isEnabled).count) on")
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
            .listSectionSpacing(.compact)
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

    /// A saved place: its name, or "Add" in the tint while it isn't set; either way a tap picks it.
    private func savedRow(_ slot: SavedSlot, place: Place?) -> some View {
        Button { picking = slot } label: {
            HStack {
                SettingsRow(slot.rawValue, symbol: slot == .home ? "house.fill" : "briefcase.fill", color: slot == .home ? .blue : .brown,
                            value: place?.name)
                    .foregroundStyle(Color.primary)
                if place == nil { Text("Add").foregroundStyle(Theme.tint) }
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .swipeActions {
            if place != nil {
                Button("Clear", role: .destructive) { if slot == .home { places.home = nil } else { places.work = nil } }
            }
        }
    }
}

/// A settings row as Maps draws them: the symbol on a filled circle, the title beside it (wrapping
/// beside it, not under it, at large sizes), and a value on the right.
struct SettingsRow: View {
    var title: String
    var symbol: String
    var color: Color
    var value: String?

    init(_ title: String, symbol: String, color: Color, value: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.color = color
        self.value = value
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsIcon(symbol: symbol, color: color)
            if typeSize.isAccessibilitySize {
                // The value under the title, so neither is squeezed into breaking mid-word.
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let value { Text(value).foregroundStyle(Color.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(title).frame(maxWidth: .infinity, alignment: .leading)
                if let value { Text(value).foregroundStyle(Color.secondary).lineLimit(1) }
            }
        }
    }
}

/// Standard or satellite, named "Map": "Standard" alone doesn't say what it's the standard of.
/// Segmented beside the name; a menu at accessibility sizes, where two segments won't fit beside it.
private struct MapLookRow: View {
    @Binding var selection: MapLook
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            picker.pickerStyle(.menu)
        } else {
            LabeledContent("Map") {
                picker.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        }
    }

    private var picker: some View {
        Picker("Map", selection: $selection) {
            ForEach(MapLook.allCases) { Text($0.label).tag($0) }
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
