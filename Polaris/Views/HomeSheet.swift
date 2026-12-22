import SwiftUI

/// Home: where to, your saved places, and what's leaving near you right now.
struct HomeSheet: View {
    @Environment(PlaceStore.self) private var places
    @Environment(LocationService.self) private var location
    @Environment(DepartureStore.self) private var departures
    @Environment(Router.self) private var router
    @Environment(MapScene.self) private var scene
    @Environment(AlertStore.self) private var alerts
    @Environment(\.scenePhase) private var scenePhase

    @State private var picking: Picking?
    @State private var showSettings = false
    /// The setup step, on a new install's first launch only (`FirstRun`).
    @State private var showSetup = false
    @State private var tookFirstRunTurn = false
    @State private var stranded: Place?
    /// Place currently resolving Current Location before opening Routes, so taps feel responsive.
    @State private var resolvingID: UUID?
    @State private var didDemo = false
    /// When and where "Leaving near you" last asked for its board (`NearbyRefresh`).
    @State private var nearbyAsked: NearbyRefresh.Asked?
    /// The last try at finding where you are, for "Leaving near you", came to nothing.
    @State private var isLost = false
    /// The Home and Work circles, as Maps draws its Places: they grow with the text size.
    @ScaledMetric(relativeTo: .body) private var shortcutSize: CGFloat = 58

    enum Picking: Identifiable {
        case destination, home, work
        case origin(for: Place)

        var id: String {
            switch self {
            case .destination: "destination"
            case .home: "home"
            case .work: "work"
            case .origin(let place): "origin-\(place.id)"
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Where to comes first, as in Maps. Where the system keeps its bars in a column at
                // the side (the Duo's cover), Settings goes in that column and the field is alone.
                if router.barIsBeside {
                    searchField
                } else {
                    HStack(spacing: 10) {
                        searchField
                        settingsButton
                    }
                }
                savedPlaces
                // What you set up and come back to (your lines' problems, recents) comes first;
                // "Leaving near you" is a nice extra, so it sits last and shows only a few rows.
                // (It once led, as the on-the-move answer; that took too much room above them.)
                yourLines
                recents
                nearby
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        // Put away, the bar is where to: the search field and Settings on one line, whatever the
        // list was scrolled to. On the cover Settings leaves the system's column for the bar,
        // where the column's own button sat 17 pt above the field's line; it keeps the column's
        // place, in the card's rounded end.
        .lowRestBar {
            HStack(spacing: 10) {
                searchField
                settingsButton
                    .padding(.leading, router.barIsBeside ? 8 : 0)
            }
            .padding(.leading, 16)
            .padding(.trailing, router.barIsBeside ? LowBar.endInset : 16)
        }
        .toolbar(router.barIsBeside ? .visible : .hidden, for: .navigationBar)
        .toolbar {
            // Put away, Settings is in the bar, on the field's line.
            if router.barIsBeside, router.detent != Router.low {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
            }
        }
        .onAppear {
            router.pageAppeared()
            // Under a page already (a trip picked up at launch): that page has the map.
            // A new install sees the setup step first, and is asked for location after it: until
            // then nothing on the map or the page asks (MapKit would, for a camera on the user).
            if !tookFirstRunTurn, firstRunTurn() {
                showSetup = true
                scene.mayUseLocation = false
            }
            tookFirstRunTurn = true
            if router.path.isEmpty { scene.showHome() }
            if !showSetup { location.requestPermission() }
            #if DEBUG
            if Demo.isOn, !didDemo {
                didDemo = true
                // After the sheet has finished presenting, or the push can be dropped.
                Task {
                    // Tried again while the path is still empty: a push during presentation is dropped,
                    // and a cold start (the map loading) can take most of this.
                    for _ in 0..<30 where router.path.isEmpty {
                        try? await Task.sleep(for: .milliseconds(1500))
                        if router.path.isEmpty, Demo.offline {
                            router.path.append(.journey(ReplanDemo.journey, ReplanDemo.query))
                        } else if router.path.isEmpty, BusDemo.scenario != nil {
                            router.path.append(.journey(BusDemo.journey, BusDemo.query))
                        } else if router.path.isEmpty {
                            router.path.append(.results(JourneyQuery(origin: Demo.origin, destination: Demo.destination, time: .leaveNow)))
                        }
                    }
                }
            }
            #endif
        }
        .task(id: location.isAuthorized) { await refreshNearby() }
        // Walked or ridden somewhere else: what's leaving near you is about here now. The service
        // moves `recent` only on a move worth showing; this asks again only past 150 m, once a minute.
        .onChange(of: location.recent) { _, here in
            guard let here, router.path.isEmpty, scenePhase == .active, location.isAuthorized,
                  NearbyRefresh.isDue(after: nearbyAsked, here: here, now: .now) else { return }
            Task { await refreshNearby(at: here) }
        }
        // Back in the app: what was leaving has left, and your lines may have changed since. Each
        // is asked once a minute at most.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, router.path.isEmpty else { return }
            Task { await refreshNearby() }
            Task { await alerts.refreshStatus() }
        }
        .paneSheet(item: $picking, id: "home-place") { picking in
            switch picking {
            case .destination:
                PlaceSearchView(title: "Where to?", allowsCurrentLocation: false, showsTravelTimes: true) { go(to: $0) }
            case .origin(let destination):
                PlaceSearchView(title: "Start from", allowsCurrentLocation: false) { go(to: destination, from: $0) }
            case .home:
                PlaceSearchView(title: "Set Home", allowsCurrentLocation: false) { places.home = $0 }
            case .work:
                PlaceSearchView(title: "Set Work", allowsCurrentLocation: false) { places.work = $0 }
            }
        }
        .paneSheet(isPresented: $showSettings, id: "settings") { SettingsView() }
        .paneSheet(isPresented: $showSetup, id: "setup") { SetupView() }
        .onChange(of: showSetup) { _, shown in
            guard !shown else { return }
            scene.mayUseLocation = true
            if router.path.isEmpty { scene.showHome() }
            location.requestPermission()
        }
        .paneSheet(isPresented: Bindable(alerts).showAlerts, id: "alerts") { AlertsView() }
        .task { await alerts.refreshStatus() }
        .alert("Can't find where you are", isPresented: .constant(stranded != nil), presenting: stranded) { destination in
            Button("Choose a start") {
                stranded = nil
                picking = .origin(for: destination)
            }
            Button("Cancel", role: .cancel) { stranded = nil }
        } message: { _ in
            Text(location.isDenied ? "Location is off for Polaris. Pick where you're starting from instead." : "Pick where you're starting from instead.")
        }
    }

    private var settingsButton: some View {
        Button("Settings", systemImage: "gearshape") { showSettings = true }
            .labelStyle(.iconOnly)
            .font(.title3)
            .frame(width: 44, height: 44)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .tint(.primary)
            // A symbol in a fixed circle, as the system's bar buttons: past this size it outgrew the
            // circle and pushed the search field off the sheet.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    /// Whether this launch shows the setup step. Debug: `-setup` always, demos never.
    private func firstRunTurn() -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-setup") { return true }
        if Demo.isOn { return false }
        #endif
        return FirstRun.takeTurn()
    }

    private var searchField: some View {
        Button { picking = .destination } label: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").fontWeight(.semibold).foregroundStyle(.primary)
                Text("Where to?").foregroundStyle(.secondary)
                Spacer()
            }
            .font(.body)
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .background(.fill.tertiary, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Search for where to go")
    }

    /// Home and Work as round shortcuts, as Maps draws its Places: one tap plans from where you
    /// are, or picks the place when it isn't set yet ("Add" under it, in the tint).
    private var savedPlaces: some View {
        HStack(alignment: .top, spacing: 14) {
            shortcut("Home", icon: "house.fill", place: places.home, set: .home) { places.home = nil }
            shortcut("Work", icon: "briefcase.fill", place: places.work, set: .work) { places.work = nil }
        }
        .padding(.horizontal, 4)
    }

    private func shortcut(_ title: String, icon: String, place: Place?, set: Picking, clear: @escaping () -> Void) -> some View {
        // The circle grows with the text up to a point; past it two would be wider than the sheet.
        let size = min(shortcutSize, 84)
        let isResolving = place != nil && resolvingID == place?.id
        return Button {
            if let place { go(to: place) } else { picking = set }
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Image(systemName: icon)
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(Theme.tint)
                        .opacity(isResolving ? 0 : 1)
                    if isResolving { ProgressView().tint(Theme.tint) }
                }
                .frame(width: size, height: size)
                .background(Theme.tint.opacity(0.16), in: .circle)
                VStack(spacing: 1) {
                    Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.primary)
                    Text(place?.name ?? "Add")
                        .font(.caption)
                        .foregroundStyle(place == nil ? AnyShapeStyle(Theme.tint) : AnyShapeStyle(.secondary))
                }
                .lineLimit(1)
            }
            .frame(minWidth: size + 26)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(place.map { "\(title), \($0.name)" } ?? title)
        .accessibilityHint(place == nil ? "Choose where \(title) is" : "Plans a route there")
        .contextMenu {
            if place != nil {
                Button("Change \(title)", systemImage: "pencil") { picking = set }
                Button("Remove \(title)", systemImage: "trash", role: .destructive, action: clear)
            }
        }
    }

    /// The lines you've asked to hear about, with what TfL says about them now.
    @ViewBuilder private var yourLines: some View {
        if !alerts.alerts.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("Your lines", opens: { alerts.showAlerts = true })
                VStack(spacing: 0) {
                    ForEach(Array(alerts.alerts.enumerated()), id: \.element.id) { index, alert in
                        if index > 0 { Divider().padding(.leading, 12) }
                        Button { alerts.showAlerts = true } label: {
                            HStack {
                                AlertRow(alert: alert, status: alerts.status[alert.id], problem: alerts.statusProblem, compact: true)
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .surface(outline: alerts.alerts.contains { alerts.status[$0.id]?.issues.contains { $0.level == .closed } == true } ? Theme.warning : nil)
            }
        }
    }

    @ViewBuilder private var recents: some View {
        if !places.recents.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("Recents")
                VStack(spacing: 0) {
                    ForEach(Array(places.recents.prefix(5).enumerated()), id: \.element.id) { index, place in
                        if index > 0 { Divider().padding(.leading, 52) }
                        Button { go(to: place) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(place.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                    // A station says which one by its lines: there are three Canary Wharfs.
                                    if let lines = place.lines, !lines.isEmpty {
                                        LineBadges(lines: lines).padding(.top, 2).accessibilityLabel(place.subtitle ?? "")
                                    } else if let subtitle = place.subtitle {
                                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 8)
                                if resolvingID == place.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 54)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Set as Home", systemImage: "house") { places.home = place }
                            Button("Set as Work", systemImage: "briefcase") { places.work = place }
                            Button("Remove", systemImage: "trash", role: .destructive) { places.forget(place) }
                        }
                    }
                }
                .surface()
            }
        }
    }

    private var nearby: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Leaving near you", trailing: {
                if departures.nearby?.value != nil {
                    // Greyed until the board is a minute old and asking again would change it.
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        Button { Task { await refreshNearby() } } label: {
                            Image(systemName: "arrow.clockwise").tapRoom(horizontal: 14, vertical: 14)
                        }
                        .accessibilityLabel("Refresh")
                        .disabled(departures.isLoadingNearby || !departures.canLoadNearby(location.last))
                    }
                }
            })
            NearbyList(state: departures.nearby, locationOff: location.isDenied, isLost: isLost, isAsking: departures.isLoadingNearby,
                       isReady: { departures.canLoadNearby(location.last) }) { Task { await refreshNearby() } }
        }
    }

    private func refreshNearby(at fix: Coordinate? = nil) async {
        guard location.isAuthorized else { return }
        var here = fix
        if here == nil {
            isLost = false
            here = try? await location.current()
        }
        guard let here else {
            isLost = true
            return
        }
        isLost = false
        nearbyAsked = .init(at: .now, around: here)
        await departures.loadNearby(here)
    }

    /// Plan from where you are (or a chosen start) to a place, straight away.
    private func go(to destination: Place, from origin: Place? = nil) {
        places.remember(destination)
        guard resolvingID == nil else { return }
        resolvingID = destination.id
        Task {
            defer { resolvingID = nil }
            var start = origin
            if start == nil {
                // No new fix: the last place you were seen is a better start than none, as in search.
                guard let here = (try? await location.current()) ?? (location.isAuthorized ? location.last : nil) else {
                    stranded = destination
                    return
                }
                start = .currentLocation(here)
            }
            guard let start else { return }
            router.path.append(.results(JourneyQuery(origin: start, destination: destination, time: .leaveNow)))
        }
    }
}

/// When "Leaving near you" asks again on its own: after a move of 150 m from where it last
/// asked, and no sooner than a minute after it. A move inside the minute waits for the next
/// move, or for Home to show again: no timer asks for it.
enum NearbyRefresh {
    struct Asked: Equatable {
        var at: Date
        var around: Coordinate
    }

    static let distance: Double = 150
    static let interval: TimeInterval = 60

    static func isDue(after asked: Asked?, here: Coordinate, now: Date) -> Bool {
        guard let asked else { return true }
        return asked.around.distance(to: here) >= distance && now.timeIntervalSince(asked.at) >= interval
    }
}

/// Lines leaving stops within a short walk, soonest first in each direction.
struct NearbyList: View {
    var state: Loadable<[NearbyLine]>?
    var locationOff: Bool
    /// Where you are couldn't be found, so nothing could be asked.
    var isLost = false
    var isAsking = false
    /// Whether asking again would do anything yet.
    var isReady: () -> Bool = { true }
    var askAgain: () -> Void = {}
    @Environment(\.openURL) private var openURL
    /// Rows shown before "Show more"; the rest of the one request's lines are behind it.
    var collapsedCount = 3
    @State private var showAll = false

    /// Without the lines whose last departure the board knew of has gone: a row with no time on
    /// it says nothing.
    static func leaving(_ lines: [NearbyLine], now: Date) -> [NearbyLine] {
        lines.filter { !LineSheet.stillToCome($0.departures, now: now).isEmpty }
    }

    var body: some View {
        Group {
            if locationOff {
                RowButton("Turn on location", symbol: "location") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } else if isLost, state?.value == nil {
                AskAgain(why: "Can't find where you are", button: "Try again", isAsking: false, isReady: { true }, action: askAgain)
            } else {
                switch state {
                case .loaded(let lines) where lines.isEmpty:
                    note("Nothing leaving within 400 m")
                case .loaded(let lines):
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        let all = Array(Self.leaving(lines, now: context.date).prefix(10))
                        let shown = showAll ? all : Array(all.prefix(collapsedCount))
                        VStack(spacing: 0) {
                            // Everything the board knew of has gone, and no newer one could be had.
                            if all.isEmpty {
                                AskAgain(why: "No more departures listed", button: "Refresh", isAsking: isAsking, isReady: isReady, action: askAgain)
                            }
                            ForEach(Array(shown.enumerated()), id: \.element.id) { index, line in
                                if index > 0 { Divider().padding(.leading, 12) }
                                NavigationLink(value: Page.line(line)) {
                                    NearbyRow(line: line, now: context.date)
                                }
                                .buttonStyle(.plain)
                            }
                            if all.count > collapsedCount {
                                Divider().padding(.leading, 12)
                                RowButton(showAll ? "Show fewer" : "Show \(all.count - collapsedCount) more") {
                                    withAnimation(.snappy) { showAll.toggle() }
                                }
                            }
                        }
                    }
                case .failed(let reason):
                    AskAgain(why: reason, button: "Try again", isAsking: isAsking, isReady: isReady, action: askAgain)
                case .loading, nil:
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .accessibilityLabel("Finding departures near you")
                }
            }
        }
        .surface()
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
    }
}

struct NearbyRow: View {
    var line: NearbyLine
    var now: Date
    @Environment(Router.self) private var router
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize { stacked } else { oneLine }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 56)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint(line.mode == .bus ? "Shows where the buses are" : "Shows the next departures")
    }

    private var towards: String { line.headsign.isEmpty ? line.line : "to \(StopName.short(line.headsign))" }
    private var stop: String { "\(StopName.short(line.stopName)) · \(Int((line.distance / 10).rounded()) * 10) m" }

    /// The largest text sizes: the line and its times share a row where they fit, and the names
    /// get the whole width under them, wrapping rather than cut.
    private var stacked: some View {
        VStack(alignment: .leading, spacing: 6) {
            let pill = LinePill(mode: line.mode, line: line.line, color: line.lineColor, compact: true)
            let leaving = HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(times).font(.subheadline.weight(.semibold)).monospacedDigit()
                if line.departures.contains(where: \.isRealtime) { LiveDot() }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    pill.fixedSize()
                    Spacer(minLength: 8)
                    leaving.fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    pill
                    leaving
                }
            }
            Text(towards).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            Text(stop).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
    }

    private var oneLine: some View {
        HStack(alignment: .center, spacing: 12) {
            LinePill(mode: line.mode, line: line.line, color: line.lineColor, compact: true)
                .fixedSize(horizontal: router.isNarrow, vertical: false)
                .frame(minWidth: 44, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(towards)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(stop)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(times)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    // The times stay whole and the names give way.
                    .fixedSize(horizontal: true, vertical: false)
                if line.departures.contains(where: \.isRealtime) { LiveDot() }
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var times: String {
        Self.timesText(line.departures.map { $0.expected.timeIntervalSince(now) }, limit: router.isNarrow ? 2 : 3)
    }

    /// "Now, 4 min", "2, 8, 15 min", as Maps lists departures: each minute once, the soonest
    /// few, "min" once at the end. Departures that left more than 30 s ago are dropped rather
    /// than staying stuck on "Now".
    static func timesText(_ secondsAway: [TimeInterval], limit: Int) -> String {
        var minutes: [Int] = []
        for seconds in secondsAway where seconds >= -30 {
            let minute = max(0, Int(seconds / 60))
            if !minutes.contains(minute) { minutes.append(minute) }
            if minutes.count == limit { break }
        }
        guard !minutes.isEmpty else { return "" }
        let parts = minutes.map { $0 == 0 ? "Now" : "\($0)" }
        return parts.joined(separator: ", ") + (minutes.last == 0 ? "" : " min")
    }
}
