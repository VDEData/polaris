import SwiftUI

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlaceStore.self) private var places
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @State private var picking: SavedSlot?

    enum SavedSlot: String, Identifiable {
        case home = "Home", work = "Work"
        var id: Self { self }
    }

    var body: some View {
        NavigationStack {
            settingsForm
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
                        // Only sources a search would ask: Google without a key isn't on.
                        SettingsRow("Route sources", symbol: "arrow.triangle.branch", color: .teal,
                                    value: settings.sourcesOnText(allowance: GoogleUsage.shared.allowance, now: .now))
                    }
                }

                Section("Saved places") {
                    savedRow(.home, place: places.home)
                    savedRow(.work, place: places.work)
                }

                // Keys and an alerts server for people who build Polaris themselves, off the
                // main list: what's built into the app needs none of it.
                Section {
                    NavigationLink {
                        OwnServerPage()
                    } label: {
                        SettingsRow(ConnectionSections.title, symbol: "key.fill", color: .gray)
                    }
                }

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
    /// "Add" is the row's value, so at accessibility sizes it goes under the name, not beside it.
    private func savedRow(_ slot: SavedSlot, place: Place?) -> some View {
        Button { picking = slot } label: {
            HStack {
                SettingsRow(slot.rawValue, symbol: slot == .home ? "house.fill" : "briefcase.fill", color: slot == .home ? .blue : .brown,
                            value: place?.name ?? "Add", valueColor: place == nil ? Theme.tint : .secondary)
                    .foregroundStyle(Color.primary)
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
    var valueColor: Color

    init(_ title: String, symbol: String, color: Color, value: String? = nil, valueColor: Color = .secondary) {
        self.title = title
        self.symbol = symbol
        self.color = color
        self.value = value
        self.valueColor = valueColor
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsIcon(symbol: symbol, color: color)
            if typeSize.isAccessibilitySize {
                // The value under the title, so neither is squeezed into breaking mid-word.
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let value { Text(value).foregroundStyle(valueColor) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(title).frame(maxWidth: .infinity, alignment: .leading)
                // Cut in the middle, so a long address keeps its host and its end.
                if let value { Text(value).foregroundStyle(valueColor).lineLimit(1).truncationMode(.middle) }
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
                    let state = settings.sourceState(provider, allowance: GoogleUsage.shared.allowance, now: .now)
                    // Without a key Google can't be asked, so its switch shows off and can't be
                    // moved; it comes back as it was once a key is set.
                    let needsKey = state == .cantRun(SourceState.needsKey)
                    Toggle(isOn: Binding(get: { settings.isEnabled(provider) && !needsKey }, set: { settings.setEnabled(provider, $0) })) {
                        Label {
                            Text(provider.name)
                            if let note = note(provider, state) {
                                Text(note).foregroundStyle(state == .on ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
                            }
                        } icon: {
                            SettingsIcon(symbol: Self.symbol(provider), color: Theme.color(provider))
                        }
                    }
                    .disabled(needsKey)
                    if needsKey {
                        NavigationLink("Add a Google key") { OwnServerPage() }
                            .foregroundStyle(Theme.tint)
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

    /// Only what a person couldn't guess: why a source that's on won't be asked (Google with no
    /// key, or none of its free allowance left); Apple gives a time, not a route.
    private func note(_ provider: ProviderID, _ state: SourceState) -> String? {
        if case .cantRun(let why) = state { return why }
        return provider == .apple ? "Estimate only" : nil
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
    var size: CGFloat = 29

    init(symbol: String, color: Color, size: CGFloat = 29) {
        self.symbol = symbol
        self.color = color
        self.size = size
    }

    var body: some View {
        // It grows with the text only up to the first accessibility size: past that, at about
        // 90 points on the cover, it took the room the title needed and broke words in two.
        Disc(symbol: symbol, color: color, size: size)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityHidden(true)
    }

    private struct Disc: View {
        var symbol: String
        var color: Color
        @ScaledMetric(relativeTo: .body) private var size: CGFloat = 29

        init(symbol: String, color: Color, size: CGFloat) {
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
        }
    }
}
