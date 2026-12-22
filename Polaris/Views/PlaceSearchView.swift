import MapKit
import SwiftUI

struct PlaceSearchView: View {
    var title: String
    var allowsCurrentLocation: Bool
    /// Choosing where to go: each venue shows how long it takes to get there.
    var showsTravelTimes = false
    var onPick: (Place) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(PlaceStore.self) private var places
    @Environment(LocationService.self) private var location
    @Environment(MapScene.self) private var scene: MapScene?
    @Environment(Router.self) private var router: Router?
    @Environment(AppSettings.self) private var settings: AppSettings?
    @State private var search = PlaceSearch()
    /// TfL's stations for what was typed, once typing paused, and the query they answer.
    @State private var stations: [StationSearch.Station] = []
    @State private var stationsQuery: String?
    @State private var resolving = false
    @State private var locationFailed = false
    @State private var searchError: String?
    /// Every match for a chain or kind of place, to choose between.
    @State private var venues: VenueList?
    /// Apple Maps' card for a venue: hours, photos, reviews, phone, website.
    @State private var details: MKMapItem?
    @FocusState private var focused: Bool
    /// Whether the field is this view's own (see `SearchField`). Decided as it opens, so a
    /// fold doesn't swap the field under the keyboard.
    @State private var ownsField: Bool?

    struct Venue: Identifiable {
        let id = UUID()
        let item: MKMapItem
        var distance: Double?
        var travelTime: TimeInterval?
    }

    struct VenueList {
        var query: String
        var venues: [Venue]
        var timing = false
    }

    var body: some View {
        NavigationStack {
            List {
                if let venues {
                    venueSection(venues)
                } else if search.text.isEmpty {
                    if allowsCurrentLocation {
                        row(icon: "location.fill", tint: .blue, title: "Current Location", subtitle: nil) {
                            // A fresh fix: never silently invent (0, 0) if location cannot be obtained.
                            Task {
                                resolving = true
                                let here = (try? await location.current()) ?? location.last
                                resolving = false
                                if let here {
                                    pick(.currentLocation(here))
                                } else {
                                    locationFailed = true
                                }
                            }
                        }
                    }
                    if let home = places.home { row(icon: "house.fill", tint: .blue, title: "Home", subtitle: home.name) { pick(home) } }
                    if let work = places.work { row(icon: "briefcase.fill", tint: .brown, title: "Work", subtitle: work.name) { pick(work) } }
                    if !places.recents.isEmpty {
                        Section("Recents") {
                            ForEach(places.recents) { place in
                                row(icon: "clock.fill", tint: .gray, title: place.name, subtitle: place.subtitle, lines: place.lines) { pick(place) }
                            }
                        }
                    }
                } else {
                    if let searchError {
                        Label(searchError, systemImage: "exclamationmark.triangle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if suggestions.isEmpty, !resolving, !search.searching, search.text.trimmingCharacters(in: .whitespaces).count >= 2 {
                        if search.failed {
                            Label("Couldn't search right now. Check your connection.", systemImage: "wifi.slash")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else if searchError == nil {
                            Label("No places found for \"\(search.text.trimmingCharacters(in: .whitespaces))\"", systemImage: "magnifyingglass")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(suggestions) { suggestion in
                        switch suggestion {
                        case .station(let station):
                            stationRow(station)
                        case .place(let item, let indices):
                            let isQuery = item.subtitle.isEmpty || item.subtitle == "Search Nearby"
                            row(icon: isQuery ? "magnifyingglass" : "mappin", tint: isQuery ? .gray : .red, title: item.title,
                                subtitle: item.subtitle.isEmpty ? nil : item.subtitle) {
                                Task { await open(indices.compactMap { search.results.indices.contains($0) ? search.results[$0] : nil }) }
                            }
                        }
                    }
                }
            }
            .modifier(SearchField(own: ownsField ?? (router?.barIsBeside ?? false), text: $search.text, focused: $focused) {
                Task { await showVenues(matching: search.text) }
            })
            .onChange(of: search.text) {
                venues = nil
                searchError = nil
            }
            // Stations once typing pauses: one request per settled query, none for one already asked.
            .task(id: search.text) { await findStations(for: search.text) }
            // Wide open on a Duo this is a page beside the map, so the places listed are pinned on
            // it: the venues found, or the stations suggested (three Canary Wharfs, three places).
            .onChange(of: pinKey) {
                guard router?.foldX != nil else { return }
                scene?.showPins(pinned)
            }
            .onDisappear { scene?.clearPins() }
            .keepsSheetWhenUnfolded(!search.text.isEmpty || venues != nil || details != nil)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss(or: paneClose) } }
            }
            .overlay { if resolving { ProgressView().controlSize(.large) } }
            .alert("Can't find where you are", isPresented: $locationFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(location.isDenied ? "Location is off for Polaris. Type a starting place or enable Location in Settings." : "Couldn't get a location fix. Type a starting place instead.")
            }
            .mapItemDetailSheet(item: $details, displaysMap: true)
        }
        .onAppear {
            if ownsField == nil { ownsField = router?.barIsBeside ?? false }
            search.bias(to: location.last)
            focused = true
        }
    }

    // MARK: Venues

    private func venueSection(_ list: VenueList) -> some View {
        Section {
            ForEach(list.venues) { venue in
                HStack(spacing: 12) {
                    Button { pick(PlaceSearch.place(venue.item)) } label: {
                        HStack(spacing: 12) {
                            SettingsIcon(symbol: Self.symbol(venue.item.pointOfInterestCategory),
                                         color: Self.color(venue.item.pointOfInterestCategory), size: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(venue.item.name ?? "Unnamed place").foregroundStyle(Color.primary).lineLimit(1)
                                // Distance first: long addresses get cut off.
                                let address = [venue.distance.map(LiveTrip.distanceText),
                                               venue.item.address?.shortAddress ?? venue.item.addressRepresentations?.cityWithContext].compactMap { $0 }
                                if !address.isEmpty {
                                    Text(address.joined(separator: " · ")).font(.caption).foregroundStyle(Color.secondary).lineLimit(1)
                                }
                                if let time = venue.travelTime {
                                    Text("\(Image(systemName: "tram.fill")) \(time.minutesText)")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(Color.primary)
                                        .accessibilityLabel("\(time.minutesText) by public transport")
                                } else if list.timing {
                                    ProgressView().controlSize(.mini).accessibilityLabel("Working out how long")
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.borderless)
                    Button { details = venue.item } label: {
                        Image(systemName: "info.circle").font(.title3).tapRoom(horizontal: 10, vertical: 10)
                    }
                    .buttonStyle(.borderless)
                    .tint(Theme.tint)
                    .accessibilityLabel("Opening hours and details for \(venue.item.name ?? "this place")")
                }
            }
        }
    }

    /// A suggestion that stands for several places (a chain, or Apple's identical rows merged
    /// into one) opens them as a list.
    private func open(_ completions: [MKLocalSearchCompletion]) async {
        guard let first = completions.first else { return }
        let querySnapshot = search.text
        resolving = true
        searchError = nil
        defer { resolving = false }
        var items: [MKMapItem] = []
        for completion in completions {
            for item in (try? await search.items(for: completion)) ?? []
            where !items.contains(where: { $0.location.distance(from: item.location) < 2 }) {
                items.append(item)
            }
        }
        guard search.text == querySnapshot else { return }
        guard !items.isEmpty else {
            searchError = "Couldn't find details for \(first.title). Try another result."
            return
        }
        if items.count == 1 {
            pick(PlaceSearch.place(items[0], title: first.title, subtitle: first.subtitle))
        } else {
            await list(items, for: first.title)
        }
    }

    // MARK: Stations

    /// What's listed as you type: stations and Apple's suggestions in one order (`PlaceSuggestions`).
    private var suggestions: [PlaceSuggestions.Row] {
        // Stations for an earlier query stay while the next is asked, as long as they still match.
        let current = stationsQuery == StationSearch.query(from: search.text)
        let shown = current ? stations : stations.filter { PlaceSuggestions.match($0.name, search.text) != .elsewhere }
        return PlaceSuggestions.rows(query: search.text, stations: shown,
                                     items: search.results.map { .init(title: $0.title, subtitle: $0.subtitle) },
                                     near: location.last)
    }

    private var pinned: [Place] {
        if let venues { return venues.venues.map { PlaceSearch.place($0.item) } }
        guard !search.text.isEmpty else { return [] }
        return suggestions.compactMap { if case .station(let station) = $0 { station.place } else { nil } }
    }

    /// What's pinned, by ids that last (a `Place` gets a new one each time it's made).
    private var pinKey: [String] {
        if let venues { return venues.venues.map(\.id.uuidString) }
        guard !search.text.isEmpty else { return [] }
        return suggestions.compactMap { if case .station(let station) = $0 { station.id } else { nil } }
    }

    private func findStations(for text: String) async {
        guard settings?.isEnabled(.tfl) != false, let query = StationSearch.query(from: text) else {
            stations = []
            stationsQuery = nil
            return
        }
        guard let found = await StationSearch.settled(text, appKey: settings?.tflKey) else { return }
        stations = found
        stationsQuery = query
    }

    private func stationRow(_ station: StationSearch.Station) -> some View {
        let distance = location.last.map { LiveTrip.distanceText(station.coordinate.distance(to: $0)) }
        return Button { pick(station.place) } label: {
            HStack(spacing: 12) {
                SettingsIcon(symbol: station.lines.first?.mode.symbol ?? "tram.fill", color: .blue, size: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text(station.name).foregroundStyle(Color.primary).lineLimit(titleLines)
                    LineBadges(lines: station.lines, trailing: distance)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([station.name, station.place.subtitle, distance].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
    }

    private func showVenues(matching text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let querySnapshot = search.text
        resolving = true
        searchError = nil
        defer { resolving = false }
        guard let items = try? await search.items(matching: trimmed), search.text == querySnapshot else {
            if search.text == querySnapshot { searchError = "Couldn't search right now. Try again." }
            return
        }
        guard !items.isEmpty else {
            searchError = "No places found for \"\(trimmed)\""
            return
        }
        await list(items, for: trimmed)
    }

    private func list(_ items: [MKMapItem], for query: String) async {
        let here = location.last.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        let found = items.prefix(12).map { item in Venue(item: item, distance: here.map { item.location.distance(from: $0) }) }
            .sorted { ($0.distance ?? .infinity) < ($1.distance ?? .infinity) }
        focused = false
        venues = VenueList(query: query, venues: found, timing: showsTravelTimes && location.isAuthorized)
        guard showsTravelTimes, location.isAuthorized else { return }
        // One estimate per venue from Apple (free); the full search across every source runs once you pick.
        let estimates = found.map { venue in Task { try? await AppleEstimator.travelTime(to: venue.item) } }
        for (venue, estimate) in zip(found, estimates) {
            let time = await estimate.value
            guard venues?.query == query, let index = venues?.venues.firstIndex(where: { $0.id == venue.id }) else { return }
            venues?.venues[index].travelTime = time
        }
        withAnimation(.snappy) {
            venues?.timing = false
            venues?.venues.sort { ($0.travelTime ?? .infinity, $0.distance ?? .infinity) < ($1.travelTime ?? .infinity, $1.distance ?? .infinity) }
        }
    }

    static func symbol(_ category: MKPointOfInterestCategory?) -> String {
        switch category {
        case .store: "bag.fill"
        case .restaurant: "fork.knife"
        case .cafe, .bakery: "cup.and.saucer.fill"
        case .nightlife, .brewery, .winery: "wineglass.fill"
        case .pharmacy: "cross.case.fill"
        case .hospital: "cross.fill"
        case .museum: "building.columns.fill"
        case .theater, .movieTheater: "theatermasks.fill"
        case .park, .nationalPark: "tree.fill"
        case .hotel: "bed.double.fill"
        case .fitnessCenter: "figure.run"
        case .library: "books.vertical.fill"
        case .publicTransport: "tram.fill"
        default: "mappin"
        }
    }

    /// Each kind of place in its colour, as Maps colours its pins.
    static func color(_ category: MKPointOfInterestCategory?) -> Color {
        switch category {
        case .store: .yellow
        case .restaurant, .cafe, .bakery: .orange
        case .nightlife, .brewery, .winery, .hotel: .purple
        case .pharmacy, .hospital: .red
        case .museum, .theater, .movieTheater: .pink
        case .park, .nationalPark: .green
        case .fitnessCenter: .teal
        case .library: .brown
        case .publicTransport: .blue
        default: .red
        }
    }

    // MARK: Rows

    /// A place's row; a saved station shows its lines in place of its subtitle.
    private func row(icon: String, tint: Color, title: String, subtitle: String?, lines: [Place.Line]? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                SettingsIcon(symbol: icon, color: tint, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Color.primary).lineLimit(titleLines)
                    if let lines, !lines.isEmpty {
                        LineBadges(lines: lines).accessibilityLabel(subtitle ?? "")
                    } else if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(Color.secondary).lineLimit(1)
                    }
                }
            }
        }
    }

    /// One line for a name, and up to three at the accessibility sizes, so "Stratford (London)"
    /// still says which Stratford instead of stopping at "Stratfor...".
    private var titleLines: Int { typeSize.isAccessibilitySize ? 3 : 1 }

    private func pick(_ place: Place) {
        Self.pick(place, into: places, onPick: onPick)
        dismiss(or: paneClose)
    }

    /// Every place picked here, for From and To as much as Where to, goes to Recents. The pick
    /// is handed on first, so a place just set as Home or Work isn't also a recent.
    static func pick(_ place: Place, into places: PlaceStore, onPick: (Place) -> Void) {
        onPick(place)
        places.remember(place)
    }
}

/// A station's lines in one row, as many as fit and then "+2", with anything after them
/// (a distance) on the same line, or below it when the text is too large for both.
struct LineBadges: View {
    var lines: [Place.Line]
    var trailing: String?

    /// One way to lay the row out: how many badges, and whether the distance goes underneath.
    private struct Layout: Hashable {
        var shown: Int
        var stacked: Bool
    }

    /// Widest first. Every badge with the distance beside them, then fewer badges and "+N";
    /// then, when text is large, the same again with the distance underneath. One list, so each
    /// choice has its own identity in `ViewThatFits`.
    private var layouts: [Layout] {
        let counts = Array(stride(from: lines.count, through: 1, by: -1))
        let beside = counts.map { Layout(shown: $0, stacked: false) }
        return trailing == nil ? beside : beside + counts.map { Layout(shown: $0, stacked: true) }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(layouts, id: \.self) { layout in
                arranged(layout).fixedSize()
            }
            // Nothing fits whole (the largest text on the narrowest screen): the first line, cut short.
            arranged(Layout(shown: min(1, lines.count), stacked: trailing != nil))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(lines.map(\.name).joined(separator: ", "))
    }

    @ViewBuilder private func arranged(_ layout: Layout) -> some View {
        if layout.stacked {
            // Large text: the distance goes under the badges rather than squeezing a line's name.
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) { badges(layout.shown); more(layout.shown) }
                after(lines.count)
            }
        } else {
            HStack(spacing: 4) { badges(layout.shown); after(layout.shown) }
        }
    }

    private func badges(_ shown: Int) -> some View {
        ForEach(lines.prefix(shown), id: \.self) { line in
            LinePill(mode: line.mode, line: line.name, color: line.color, compact: true)
        }
    }

    @ViewBuilder private func more(_ shown: Int) -> some View {
        if shown < lines.count {
            Text("+\(lines.count - shown)").font(.caption.weight(.semibold)).foregroundStyle(Color.secondary)
        }
    }

    /// The count of lines not shown, then the distance. After "+1" a dot keeps the two apart:
    /// "+1 · 4.3 km", not "+14.3 km".
    @ViewBuilder private func after(_ shown: Int) -> some View {
        more(shown)
        if let trailing {
            Text(shown < lines.count ? "· \(trailing)" : trailing)
                .font(.caption).foregroundStyle(Color.secondary).lineLimit(1).padding(.leading, 2)
        }
    }
}

/// The system's search field. Where the bars are in a column at the side (the Duo's cover)
/// the system's field brings a second close button beside the column's own, so there the
/// field is a plain one: it clears, and the column's button closes.
private struct SearchField: ViewModifier {
    var own: Bool
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    var onSubmit: () -> Void

    private static let prompt = "Search places"

    func body(content: Content) -> some View {
        if own {
            // A bar, not an inset: rows scrolled up go under it softly instead of showing through.
            content.safeAreaBar(edge: .top, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(Self.prompt, text: $text)
                        .focused(focused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .onSubmit(onSubmit)
                    if !text.isEmpty {
                        Button { text = "" } label: {
                            Image(systemName: "xmark.circle.fill").tapRoom(horizontal: 12, vertical: 12)
                        }
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear text")
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(.fill.tertiary, in: .capsule)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        } else {
            content
                .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(Self.prompt))
                .searchFocused(focused)
                .onSubmit(of: .search, onSubmit)
        }
    }
}
