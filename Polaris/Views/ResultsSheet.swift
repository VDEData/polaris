import SwiftUI

/// Every source's journeys, merged and ranked, filling in as each one answers.
/// The trip itself (from, to, when) is edited in place at the top.
struct ResultsSheet: View {
    @State private var query: JourneyQuery

    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(MapScene.self) private var scene
    @Environment(LocationService.self) private var location
    @Environment(DepartureStore.self) private var departures
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var model = SearchModel()
    /// Which trip the routes are for, and whether a newer one is waiting to be searched.
    @State private var run = RouteSearchRun()
    /// The page as it was opened, to find it in the stack.
    private let opened: JourneyQuery
    @State private var showMore = false
    /// Options' state: here, so a fold that rebuilds the sheet as a panel keeps it.
    @State private var options: RouteOptionsModel?
    @State private var showSources = false
    @State private var editing: Edit?
    /// Pages under the top one stay alive; only the top one drives the map.
    @State private var isOnTop = false
    #if DEBUG
    @State private var didDemo = false
    #endif

    enum Edit: Identifiable {
        case origin, destination
        var id: Self { self }
    }

    /// A shallow sheet (the Duo's cover, wide open, or turned tall with the map above the fold):
    /// the trip takes one row, so the best route is in view.
    private var isTight: Bool { router.sheetIsShallow && !typeSize.isAccessibilitySize }

    private var ranked: JourneyRanker.Ranked {
        var journeys = model.journeys
        #if DEBUG
        if Demo.addsFares { journeys = journeys.map { var journey = $0; journey.fare = journey.fare ?? "£3.10"; return journey } }
        #endif
        // The route that led this trip's last search a few minutes ago keeps the lead while it's
        // still about as good, so the top pick doesn't swap on a small change.
        return JourneyRanker.rank(journeys, arriveBy: query.time.isArriveBy, sort: settings.sortOrder, filter: settings.routeFilter,
                                  keeping: SearchModel.lastLead(for: query, sort: settings.sortOrder))
    }

    init(query: JourneyQuery) {
        _query = State(initialValue: query)
        opened = query
    }

    var body: some View {
        let ranked = ranked
        let reference = reference(ranked)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    if isTight { compactTripEditor } else { tripEditor }
                    optionsRow
                    // While routes fill in, or when a source failed, say so up here.
                    if statusLeads && !model.alreadyThere { statusLine(ranked) }
                }
                if model.alreadyThere { alreadyThereState }
                // The best route first, then what's reported on these lines folded into one row
                // (it opens on a tap), then the rest: the best way is always in the first screenful.
                if let lead = ranked.top.first { routeCard(lead, isLead: true) }
                let notices = notices(ranked)
                if !notices.isEmpty { NoticeList(notices: notices) }
                ForEach(ranked.top.dropFirst()) { routeCard($0, isLead: false) }
                appleHintIfQuicker(reference)
                if !ranked.more.isEmpty { moreSection(ranked.more) }
                if ranked.hidden > 0 { hiddenNote(ranked.hidden, all: ranked.top.isEmpty && ranked.more.isEmpty) }
                if ranked.top.isEmpty && ranked.hidden == 0 && !isAsking && !model.alreadyThere { emptyState(noneRunning: !ranked.more.isEmpty) }
                // Settled: how many and from whom, at the foot, with the sources behind it.
                if !statusLeads && !model.alreadyThere { statusLine(ranked) }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
            .animation(.snappy, value: ranked)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Routes")
        .lowRestBar()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Put away on the cover the column has room for Back alone.
            if !router.columnHoldsOneButton {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Section("Open this trip in") {
                            ForEach(OpenIn.allCases) { app in
                                Button(app.name, systemImage: app.symbol) { app.open(query) }
                            }
                        }
                    } label: {
                        Label("Open in another app", systemImage: "arrow.up.forward.app")
                    }
                }
            }
        }
        // A sheet on a phone. Wide open on a Duo, Options docks on the map half, beside the list
        // it changes, and search is a page over the pane.
        .mapPanel(isPresented: optionsShown, id: "options", height: 520, reservesMap: false) {
            if let options { RouteOptionsSheet(model: options).presentationDetents([.medium, .large]) }
        }
        .paneSheet(item: $editing, id: "results-place") { field in
            PlaceSearchView(title: field == .origin ? "From" : "To", allowsCurrentLocation: true, showsTravelTimes: field == .destination) { place in
                if field == .origin { query.origin = place } else { query.destination = place }
            }
        }
        .refreshable { await search(again: true) }
        .task(id: query) { await search() }
        // A route opened with Options up (the panel stays beside the list on the open Duo): the
        // time chosen applies, as closing Options would.
        .onChange(of: router.path.count) { old, new in
            if new > old, isOnStack { options?.dismissed(pageStays: true, applyingTo: &query) }
        }
        .onAppear {
            isOnTop = true
            scene.showResults(ranked.top.map(\.journey))
            router.settle(.medium)
        }
        .onDisappear { isOnTop = false }
        // Wide open the pane has room for the slower routes too, so they show without a tap.
        .onChange(of: router.foldX != nil, initial: true) { _, wide in if wide { showMore = true } }
        .onChange(of: ranked.top.map(\.id)) { if isOnTop { scene.showResults(self.ranked.top.map(\.journey)) } }
        // Every source has answered and TfL's status is in: what leads now is what the next search
        // of this trip keeps.
        .onChange(of: model.isSearching) {
            guard !model.isSearching, let lead = self.ranked.top.first else { return }
            SearchModel.remember(lead: lead.journey.routeSignature, for: query, sort: settings.sortOrder)
        }
        #if DEBUG
        .onChange(of: model.isSearching) {
            if Demo.opensDetail, !model.isSearching, !didDemo, let first = self.ranked.top.first?.journey {
                didDemo = true
                router.path.append(.journey(first, query))
            }
        }
        #endif
    }

    /// Searches from where you are now when the trip starts (or ends) at Current
    /// Location: the fix saved with the trip may be from before you moved.
    private func search(again: Bool = false) async {
        await run.run(query, again: again) { trip in
            var resolved = trip
            if trip.origin.isCurrentLocation || trip.destination.isCurrentLocation, let here = try? await location.current() {
                if resolved.origin.isCurrentLocation { resolved.origin.coordinate = here }
                if resolved.destination.isCurrentLocation { resolved.destination.coordinate = here }
            }
            return resolved
        } start: { resolved in
            model.search(resolved, settings: settings)
        }
    }

    /// Asking: the trip changed and its search hasn't started, or sources are still answering.
    private var isAsking: Bool { run.isWaiting || model.isSearching }

    /// This page is still in the stack (not popped with Back).
    private var isOnStack: Bool { router.path.contains(.results(opened)) }

    /// Still asking, or a source didn't answer: worth seeing before the routes.
    private var statusLeads: Bool {
        isAsking || ProviderID.allCases.contains { provider in
            if case .failed = model.statuses[provider] { true } else { false }
        }
    }

    private func openOptions() {
        let model = options ?? RouteOptionsModel(settings: settings)
        model.show(current: query.time)
        options = model
    }

    /// Up while the model says so; closed by Done, a swipe or the panel closing, which applies the time.
    private var optionsShown: Binding<Bool> {
        Binding { options?.isShowing ?? false } set: { shown in
            guard !shown else { return }
            options?.dismissed(pageStays: isOnStack, applyingTo: &query)
        }
    }

    // MARK: Trip

    private var tripEditor: some View {
        Group {
            if typeSize.isAccessibilitySize {
                // At the largest sizes the names wrap and the swap button gets its own line,
                // rather than sitting over them.
                VStack(alignment: .leading, spacing: 0) {
                    placeRow(label: "From", place: query.origin, isStart: true) { editing = .origin }
                    Divider().padding(.leading, 44)
                    placeRow(label: "To", place: query.destination, isStart: false) { editing = .destination }
                    Divider().padding(.leading, 44)
                    swapButton.padding(12)
                }
            } else {
                ZStack(alignment: .trailing) {
                    VStack(spacing: 0) {
                        placeRow(label: "From", place: query.origin, isStart: true) { editing = .origin }
                        // Stops short of the swap button rather than running under it.
                        Divider().padding(.leading, 44).padding(.trailing, 64)
                        placeRow(label: "To", place: query.destination, isStart: false) { editing = .destination }
                    }
                    swapButton.padding(.trailing, 12)
                }
            }
        }
        .surface()
        .padding(.top, 4)
    }

    private var swapButton: some View {
        Button {
            withAnimation(.snappy) { (query.origin, query.destination) = (query.destination, query.origin) }
        } label: {
            Image(systemName: "arrow.up.arrow.down").font(.subheadline.weight(.semibold))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .tint(Theme.tint)
        .disabled(query.destination.isCurrentLocation && query.origin.isCurrentLocation)
        .accessibilityLabel("Swap start and destination")
    }

    /// From and to on one row, each still a button. Where both names don't fit whole,
    /// Current Location is "Here" and the rest give way.
    private var compactTripEditor: some View {
        ViewThatFits(in: .horizontal) {
            compactTripRow(whole: true)
            compactTripRow(whole: false)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(minHeight: 48)
        .surface()
        .padding(.top, 4)
    }

    private func compactTripRow(whole: Bool) -> some View {
        HStack(spacing: 8) {
            compactPlace(label: "From", place: query.origin, isStart: true, whole: whole) { editing = .origin }
            Image(systemName: "arrow.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            compactPlace(label: "To", place: query.destination, isStart: false, whole: whole) { editing = .destination }
                .layoutPriority(1)
            Spacer(minLength: 0)
            swapButton
        }
    }

    private func compactPlace(label: String, place: Place, isStart: Bool, whole: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isStart {
                    Circle().fill(Theme.here).stroke(.white, lineWidth: 2).frame(width: 12, height: 12)
                } else {
                    FractalStar(size: 18)
                }
                Text(!whole && place.isCurrentLocation ? "Here" : place.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: whole, vertical: false)
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label): \(place.name)")
        .accessibilityHint("Change")
    }

    private func placeRow(label: String, place: Place, isStart: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Group {
                    if isStart {
                        Circle().fill(Theme.here).stroke(.white, lineWidth: 2).frame(width: 12, height: 12)
                    } else {
                        FractalStar(size: 18)
                    }
                }
                .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                    Text(place.name).font(.body.weight(.medium)).lineLimit(typeSize.isAccessibilitySize ? 4 : 1)
                }
                Spacer(minLength: typeSize.isAccessibilitySize ? 0 : 56)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 56)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label): \(place.name)")
        .accessibilityHint("Change")
    }

    /// The choices that shape the list, in a line, and the one button that changes them, as Maps
    /// keeps them behind Options. Side by side while they fit; the line above the button where
    /// they don't (large text).
    private var optionsRow: some View {
        let summary = RouteOptions.summary(time: query.time, sort: settings.sortOrder, filters: settings.routeFilter.activeCount)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                optionsSummary(summary).lineLimit(1)
                Spacer(minLength: 8)
                optionsButton
            }
            VStack(alignment: .leading, spacing: 6) {
                optionsSummary(summary)
                optionsButton
            }
        }
        .padding(.horizontal, 4)
    }

    private func optionsSummary(_ summary: String) -> some View {
        Button { openOptions() } label: {
            Label(summary, systemImage: query.time == .leaveNow ? "clock" : "clock.badge")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens Options")
    }

    private var optionsButton: some View {
        Button { openOptions() } label: {
            Label("Options", systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 30)
                .contentShape(.capsule)
        }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(Theme.tint)
    }

    // MARK: Status

    private func statusLine(_ ranked: JourneyRanker.Ranked) -> some View {
        Button { showSources = true } label: {
            HStack(spacing: 10) {
                // While sources are still answering, the star fills in branch by branch.
                if isAsking {
                    FractalStar(size: 22, lit: [ProviderID.google, .tfl, .transitous, .apple].map { provider in
                        if case .done = model.statuses[provider] { true } else { false }
                    })
                }
                Text(summary(ranked))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "info.circle").font(.footnote).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showSources) {
            SourcesPanel(statuses: model.statuses, estimate: model.appleEstimate)
                .presentationCompactAdaptation(.popover)
        }
    }

    private func summary(_ ranked: JourneyRanker.Ranked) -> String {
        // Found, filtered or not: the note under the list says how many the filters hid.
        let routes = ranked.top.count + ranked.more.count + ranked.hidden
        let found = "\(routes) route\(routes == 1 ? "" : "s")"
        // The trip changed and is waiting for where you are: the routes below are the old trip's.
        if run.isWaiting { return "Finding where you are…" }
        let asking = ProviderID.allCases.filter { model.statuses[$0] == .loading }.map(\.name)
        if !asking.isEmpty {
            return (routes > 0 ? "\(found) so far · " : "") + "asking \(asking.formatted(.list(type: .and)))"
        }
        let answered = ProviderID.allCases.filter { provider in
            if provider != .apple, case .done = model.statuses[provider] { true } else { false }
        }
        let failed = ProviderID.allCases.filter { provider in
            if case .failed = model.statuses[provider] { true } else { false }
        }
        var text = answered.isEmpty ? "No source answered" : "\(found) from \(answered.map(\.name).formatted(.list(type: .and)))"
        if !failed.isEmpty { text += " · \(failed.map(\.name).formatted(.list(type: .and))) didn't answer" }
        return text
    }

    /// Everything reported about the lines and stations these routes use, worst first.
    private func notices(_ ranked: JourneyRanker.Ranked) -> [ServiceNotice] {
        var seen = Set<String>()
        var all = (ranked.top + ranked.more).flatMap(\.journey.notices)
        #if DEBUG
        if Demo.addsNotices, !ranked.top.isEmpty { all += Demo.notices }
        #endif
        return all
            .filter { seen.insert($0.title + $0.detail).inserted }
            .sorted { $0.severity != $1.severity ? $0.severity > $1.severity : $0.title < $1.title }
    }

    /// Turned tall on a Duo with the sheet at full height there is room for the best route's
    /// first ride to show what else is leaving, which on a phone takes a tap into the journey.
    /// The best route only: one board as it is shown, kept a minute (`DepartureStore`).
    private var showsLeadBoard: Bool { router.foldY != nil && !router.inTablePose && router.detent == .large }

    private func leadBoard(_ ride: Leg, notRunningShown: Bool) -> some View {
        DepartureStrip(leg: ride, state: departures.board(ride), linksToBoard: false, notRunningShown: notRunningShown)
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
            .task { await departures.load(ride) }
    }

    /// The quickest on the list, which Apple's estimate has to beat to be worth a line.
    private func reference(_ ranked: JourneyRanker.Ranked) -> Date? {
        query.time.isArriveBy ? ranked.top.map(\.journey.departure).max() : ranked.top.map(\.journey.arrival).min()
    }

    // MARK: Routes

    /// One route in its own card, as Maps lists them; the whole card opens the journey.
    private func routeCard(_ option: RouteOption, isLead: Bool) -> some View {
        NavigationLink(value: Page.journey(option.journey, query)) {
            VStack(alignment: .leading, spacing: 0) {
                RouteRow(option: option, isLead: isLead)
                if isLead, showsLeadBoard, let ride = option.journey.transitLegs.first {
                    leadBoard(ride, notRunningShown: option.journey.notRunning != nil)
                }
            }
            .surface()
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func appleHintIfQuicker(_ reference: Date?) -> some View {
        if let estimate = model.appleEstimate, let reference, !query.time.isArriveBy,
           estimate.arrival < reference.addingTimeInterval(-120) {
            appleHint(estimate)
        }
    }

    /// Only worth a line when Apple's estimate beats every route here.
    private func appleHint(_ estimate: AppleEstimate) -> some View {
        Button { OpenIn.appleMaps.open(query) } label: {
            HStack(spacing: 12) {
                Image(systemName: "apple.logo").font(.title3).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Apple Maps estimates \(estimate.travelTime.minutesText)")
                        .font(.subheadline.weight(.semibold))
                    Text("There by \(estimate.arrival.clock), sooner than these")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.tint)
            }
            .padding(14)
            .surface()
        }
        .buttonStyle(.plain)
    }

    private func moreSection(_ more: [RouteOption]) -> some View {
        VStack(spacing: 12) {
            Button {
                withAnimation(.snappy) { showMore.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text(showMore ? "Show fewer" : Self.moreLabel(more))
                    Image(systemName: "chevron.down").rotationEffect(.degrees(showMore ? 180 : 0))
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .tint(Theme.tint)
            if showMore {
                ForEach(more) { routeCard($0, isLead: false) }
            }
        }
    }

    static func moreLabel(_ more: [RouteOption]) -> String {
        let blocked = more.filter(\.journey.isBlocked).count
        if blocked == 0 { return "\(more.count) slower or longer route\(more.count == 1 ? "" : "s")" }
        if blocked == more.count { return "\(blocked) route\(blocked == 1 ? "" : "s") not running" }
        return "\(more.count) more routes, \(blocked) not running"
    }

    private func hiddenNote(_ count: Int, all: Bool) -> some View {
        HStack {
            Text(all ? "All \(count) route\(count == 1 ? " is" : "s are") hidden by your filters" : "\(count) route\(count == 1 ? "" : "s") hidden by your filters")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Clear filters") { withAnimation(.snappy) { settings.routeFilter = RouteFilter() } }
                .font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 44)
    }

    /// Nothing found, or (`noneRunning`) only routes through a part of the network that's shut.
    private func emptyState(noneRunning: Bool) -> some View {
        ContentUnavailableView {
            Label(noneRunning ? "No route is running" : "No routes found", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
        } description: {
            Text(noneRunning ? "Every route found goes through a stretch TfL says has no service." : "Try another app or check Settings.")
        }
        .padding(.top, 8)
    }

    /// From and to are the same place: nothing to plan.
    private var alreadyThereState: some View {
        ContentUnavailableView {
            Label("You're already there", systemImage: "mappin.and.ellipse")
        } description: {
            Text("The start and the destination are the same place. Change one to plan a trip.")
        }
        .padding(.top, 8)
    }
}

/// One route on the list: how long, which lines, when the first one leaves.
struct RouteRow: View {
    var option: RouteOption
    var isLead: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private var journey: Journey { option.journey }
    /// TfL says a ride on this route has no service: no delta, no boarding time, the reason instead.
    private var notRunning: ServiceNotice? { journey.notRunning }
    /// "+6 min, Central delays": how much later than the quickest, and why it's where it is.
    private var delta: String? { notRunning == nil ? option.note : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if typeSize.isAccessibilitySize {
                // The largest sizes: duration, fare, delta and times each on a line of their own.
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        durationGroup(withDelta: false, withFare: false)
                        Spacer(minLength: 8)
                        chevron
                    }
                    if let fare = journey.fare { FareTag(fare: fare) }
                    if let delta { Text(delta).font(.subheadline).foregroundStyle(.secondary) }
                    timesGroup
                }
            } else {
                // One line where it fits; narrower, the delta goes with the times under the
                // duration; narrower still, the delta and the times get a line each. Values never
                // break mid-value.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        durationGroup(withDelta: true)
                        Spacer(minLength: 8)
                        timesGroup
                        chevron
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            durationGroup(withDelta: false)
                            Spacer(minLength: 8)
                            chevron
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if let delta { Text(delta).font(.subheadline).foregroundStyle(.secondary).fixedSize() }
                            timesGroup
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            durationGroup(withDelta: false)
                            Spacer(minLength: 8)
                            chevron
                        }
                        if let delta {
                            Text(delta).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        timesGroup
                    }
                }
            }

            LegStrip(legs: journey.legs)

            if let notRunning {
                Label {
                    Text("\(Text("Not running").fontWeight(.semibold)): \(notRunning.reason(firstSentence: true))")
                } icon: {
                    Image(systemName: "nosign")
                }
                .font(.footnote)
                .foregroundStyle(Theme.warning)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
            } else if let notice = journey.worstNotice {
                Label(notice.title, systemImage: notice.severity == .minor ? "info.circle" : "exclamationmark.triangle.fill")
                    .font(.footnote.weight(notice.severity == .closed ? .semibold : .regular))
                    .foregroundStyle(notice.severity == .minor ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
                    .lineLimit(2)
            }

            if notRunning == nil, let boarding {
                Label(boarding, systemImage: "figure.walk.departure")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            // The facts and the sources on one line; at the largest sizes the sources get their own.
            let factsLayout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
            factsLayout {
                HStack(spacing: 6) {
                    JourneyMetrics(journey: journey, showsTimes: false)
                        .font(.footnote)
                    if journey.hasDisruption && journey.notices.isEmpty {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Theme.warning)
                            .accessibilityLabel("Disruption")
                    }
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                // Wrapping where they have a line of their own (the largest sizes); in a row beside
                // the facts they keep their own width.
                if typeSize.isAccessibilitySize {
                    FlowLayout(spacing: 6) { ForEach(option.providers, id: \.self) { SourceBadge(provider: $0) } }
                } else {
                    HStack(spacing: 6) { ForEach(option.providers, id: \.self) { SourceBadge(provider: $0) } }.fixedSize()
                }
            }

            if !option.otherDepartures.isEmpty {
                Text("Or leave at \(option.otherDepartures.prefix(3).map(\.clock).formatted(.list(type: .or)))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken)
    }

    private func durationGroup(withDelta: Bool, withFare: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if isLead {
                FractalStar(size: 18)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
            }
            Text(journey.duration.minutesText)
                .font(.title2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(notRunning == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            if withFare, let fare = journey.fare { FareTag(fare: fare) }
            if withDelta, let delta { Text(delta).font(.subheadline).foregroundStyle(.secondary) }
        }
        .fixedSize()
    }

    /// "10:31 → 11:05". At the largest sizes it may break between the two times, never inside one.
    @ViewBuilder private var timesGroup: some View {
        let departure = HStack(alignment: .firstTextBaseline, spacing: 3) {
            if journey.isRealtime { LiveDot().padding(.trailing, 2) }
            Text(journey.departure.clock)
        }.fixedSize()
        let arrival = HStack(alignment: .firstTextBaseline, spacing: 3) {
            Image(systemName: "arrow.right").imageScale(.small)
            Text(journey.arrival.clock)
        }.fixedSize()
        Group {
            if typeSize.isAccessibilitySize {
                FlowLayout(spacing: 4) { departure; arrival }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 3) { departure; arrival }.fixedSize()
            }
        }
        .font(.subheadline)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
    }

    /// When and where the first ride leaves.
    private var boarding: String? {
        guard let ride = journey.transitLegs.first else { return nil }
        // The platform before the station's name, which is what gives way when the row is narrow.
        return [ride.departure.clock, ride.platform.map { ride.standing(at: $0) }, ride.fromName].compactMap { $0 }.joined(separator: " · ")
    }

    private var details: String {
        var parts = [journey.changes == 0 ? "Direct" : journey.changes == 1 ? "1 change" : "\(journey.changes) changes"]
        let walk = Int((journey.walkingTime / 60).rounded())
        if walk > 0 { parts.append("\(walk) min walk") }
        if let fare = journey.fare { parts.append(fare) }
        return parts.joined(separator: " · ")
    }

    private var spoken: String {
        let lines = journey.transitLegs.compactMap(\.line).formatted(.list(type: .and))
        if let notRunning {
            return ["Not running", notRunning.reason(firstSentence: true), journey.duration.minutesText, lines, details].joined(separator: ", ")
        }
        return [isLead ? "Best route" : nil, journey.worstNotice?.title, journey.duration.minutesText, option.spokenNote,
                "leave \(journey.departure.clock), arrive \(journey.arrival.clock)", lines, boarding, details, journey.isRealtime ? "live times" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

/// What TfL reports wrong on the lines and stations these routes use: one row, the worst
/// notice's headline (in the warning colour for a closure or delays) and how many more, until it
/// is tapped; then each notice, whose operator's words open on a tap. A closure says where the
/// routes through it went.
struct NoticeList: View {
    var notices: [ServiceNotice]
    @State private var open: Set<String> = []
    @State private var showAll = false

    var body: some View {
        if !showAll, let worst = notices.first {
            summary(worst)
        } else {
            list
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(notices.enumerated()), id: \.element.title) { index, notice in
                if index > 0 { Divider().padding(.leading, 40) }
                row(notice)
            }
            Divider().padding(.leading, 40)
            Button("Show fewer") { withAnimation(.snappy) { showAll = false } }
                .font(.footnote.weight(.semibold))
                .padding(.leading, 40)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .padding(.vertical, 4)
        .surface()
    }

    private func summary(_ worst: ServiceNotice) -> some View {
        Button { withAnimation(.snappy) { showAll = true } } label: {
            HStack(spacing: 12) {
                icon(worst)
                Text(worst.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(worst.severity == .minor ? AnyShapeStyle(.primary) : AnyShapeStyle(Theme.warning))
                    .lineLimit(2)
                Spacer(minLength: 8)
                if notices.count > 1 {
                    Text("+\(notices.count - 1)")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Theme.ink.opacity(0.07), in: .capsule)
                } else {
                    SourceBadge(provider: worst.source)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .surface()
        .accessibilityLabel(notices.count > 1 ? "\(worst.title), and \(notices.count - 1) more reported" : worst.title)
        .accessibilityHint("Shows the notices")
    }

    private func icon(_ notice: ServiceNotice) -> some View {
        Image(systemName: notice.severity == .minor ? "info.circle" : "exclamationmark.triangle.fill")
            .foregroundStyle(notice.severity == .minor ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
            .frame(width: 16)
    }

    private func row(_ notice: ServiceNotice) -> some View {
        let key = notice.title + notice.detail
        let expanded = open.contains(key)
        return Button {
            withAnimation(.snappy) { if expanded { open.remove(key) } else { open.insert(key) } }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                icon(notice)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(notice.title).font(.subheadline.weight(.semibold))
                        Spacer(minLength: 8)
                        SourceBadge(provider: notice.source)
                    }
                    if notice.severity == .closed {
                        Text("Routes through it are listed last").font(.footnote).foregroundStyle(Theme.warning)
                    }
                    if !notice.detail.isEmpty, expanded {
                        Text(notice.detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(expanded ? nil : 2)
                            .multilineTextAlignment(.leading)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(expanded ? "Shows less" : "Shows TfL's full notice")
    }
}

/// Who answered, who didn't, and Apple's estimate.
struct SourcesPanel: View {
    var statuses: [ProviderID: ProviderStatus]
    var estimate: AppleEstimate?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sources").font(.headline)
            ForEach(ProviderID.allCases, id: \.self) { provider in
                if let status = statuses[provider] {
                    HStack(spacing: 10) {
                        Circle().fill(Theme.color(provider)).frame(width: 8, height: 8)
                        Text(provider.name).font(.subheadline.weight(.medium))
                        Spacer(minLength: 16)
                        Text(describe(provider, status))
                            .font(.subheadline)
                            .foregroundStyle(style(status))
                    }
                }
            }
            Text("A route several sources found shows once, with each one's badge.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 300)
    }

    private func describe(_ provider: ProviderID, _ status: ProviderStatus) -> String {
        switch status {
        case .loading: "Searching…"
        case .done(let count): provider == .apple ? estimate.map { "Estimates \($0.travelTime.minutesText)" } ?? "Done" : "\(count) found"
        case .failed(let reason), .off(let reason): reason
        }
    }

    private func style(_ status: ProviderStatus) -> AnyShapeStyle {
        switch status {
        case .failed: AnyShapeStyle(Theme.warning)
        case .off: AnyShapeStyle(.tertiary)
        default: AnyShapeStyle(.secondary)
        }
    }
}
