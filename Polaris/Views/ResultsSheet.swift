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
    @Environment(TripPlanner.self) private var planner
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var model = SearchModel()
    /// Which trip the routes are for, and whether a newer one is waiting to be searched.
    @State private var run = RouteSearchRun()
    /// The page as it was opened, to find it in the stack.
    private let opened: JourneyQuery
    @State private var showMore = false
    /// Options' state: here, so a fold that rebuilds the sheet as a panel keeps it.
    @State private var options: RouteOptionsModel?
    @State private var editing: Edit?
    /// Pages under the top one stay alive; only the top one drives the map.
    @State private var isOnTop = false
    /// Where you were (your last fix) when this list's search started: moving well away from a
    /// start at your location since then puts the "times have moved on" bar up.
    @State private var searchedFrom: Coordinate?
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

    /// The routes the list is ranked from, and a card's later departures are found among.
    private var journeys: [Journey] {
        var journeys = model.journeys
        #if DEBUG
        if Demo.addsFares { journeys = journeys.map { var journey = $0; journey.fare = journey.fare ?? "£3.10"; return journey } }
        #endif
        return journeys
    }

    private var ranked: JourneyRanker.Ranked {
        // The route that led this trip's last search a few minutes ago keeps the lead while it's
        // still about as good, so the top pick doesn't swap on a small change.
        return JourneyRanker.rank(journeys, arriveBy: query.time.isArriveBy, sort: settings.sortOrder, filter: settings.routeFilter,
                                  keeping: SearchModel.lastLead(for: query, sort: settings.sortOrder), asOf: startsFrom)
    }

    /// The soonest you could set off on this list's routes: when it was found, or the later time asked for.
    private var startsFrom: Date? {
        guard let found = model.searchedAt else { return nil }
        if case .departAt(let asked) = run.listed(query).time { return max(found, asked) }
        return found
    }

    init(query: JourneyQuery) {
        var trip = query
        #if DEBUG
        if TimesDemo.tomorrow, trip.time == .leaveNow { trip.time = .departAt(TimesDemo.tomorrowMorning) }
        #endif
        _query = State(initialValue: trip)
        opened = query
    }

    var body: some View {
        let ranked = ranked
        let reference = reference(ranked)
        ScrollView {
            // The clock ticks the list (routes gone grey, the bar), never a search.
            TimelineView(.periodic(from: .now, by: 15)) { context in
                list(ranked, reference: reference, now: context.date)
                    // The day, when the trip isn't today's ("Tomorrow, Fri 11 Dec"), on the same
                    // clock as the options row, so the two move on together at midnight.
                    .navigationSubtitle(query.time == .leaveNow ? "" : RouteOptions.dayHeading(query.time.date, now: context.date) ?? "")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
            .animation(.snappy, value: ranked)
        }
        .scrollIndicators(.hidden)
        .heldUnderBar()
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
        // Pulled: the same trip again, or for a time that has passed, the trip from now (its
        // change is searched by the task below, once).
        .refreshable {
            if RouteOptions.hasPassed(query.time, now: .now) { query.time = .leaveNow } else { await search(again: true) }
        }
        .task(id: query) { await search() }
        // The first buses of the routes at the top, once they've settled, while the list is in front.
        .task(id: LiveCards(routes: ranked.top.map(\.journey.id), isShown: isOnTop && scenePhase == .active && !isAsking)) {
            guard isOnTop, scenePhase == .active, !isAsking else { return }
            await planner.followFirstBuses(ranked.top.map(\.journey)) { [settings] in settings.tflKey }
        }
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
        // Canned routes come in at once, so "searching" never visibly changes: once, a moment
        // after the list has come up, open the journey or Options for checking on screen.
        .task(id: model.searchedAt) {
            guard model.searchedAt != nil, Demo.opensDetail || TimesDemo.options, !didDemo else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !didDemo, !model.isSearching else { return }
            didDemo = true
            if Demo.opensDetail, let first = self.ranked.top.first?.journey {
                router.path.append(.journey(first, query))
            } else if TimesDemo.options {
                openOptions()
                if TimesDemo.typedNine {
                    options?.pick(.depart)
                    options?.setDate(TimesDemo.nineToday)
                }
            }
        }
        #endif
    }

    private struct LiveCards: Equatable {
        var routes: [UUID]
        var isShown: Bool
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
            searchedFrom = location.last
            model.search(resolved, settings: settings)
        }
    }

    private func list(_ ranked: JourneyRanker.Ranked, reference: Date?, now: Date) -> some View {
        let all = cards(ranked.top + ranked.more, now: now)
        let cards = Array(all.prefix(ranked.top.count)), more = Array(all.dropFirst(ranked.top.count))
        let gone = isOnTop && scenePhase == .active && !isAsking && !query.time.isArriveBy
            ? cards.filter { StaleResults.isGone($0.option.journey, now: now) && !$0.planned.isBlocked }.map(\.planned) : []
        let stale = staleness(lead: cards.first?.option.journey, now: now)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                if isTight { compactTripEditor } else { tripEditor }
                optionsRow(now: now)
                // Out of date: first under the options, above the best route.
                if let stale { staleBar(stale, now: now) }
            }
            if model.alreadyThere { alreadyThereState }
            // The best route first, then what's reported on these lines folded into one row
            // (it opens on a tap), then the rest: the best way is always in the first screenful.
            if let lead = cards.first { routeCard(lead, isLead: true, now: now) }
            let notices = Notices.shown(for: ranked)
            if !notices.isEmpty { NoticeList(notices: notices) }
            ForEach(Array(zip(cards, ranked.top).dropFirst()), id: \.1.id) { routeCard($0.0, isLead: false, now: now) }
            appleHintIfQuicker(reference)
            if !more.isEmpty { moreSection(ranked.more, cards: more, now: now) }
            if ranked.hidden > 0 { hiddenNote(ranked.hidden, all: ranked.top.isEmpty && ranked.more.isEmpty) }
            let isEmpty = ranked.top.isEmpty && ranked.hidden == 0 && !isAsking && !model.alreadyThere
            let nothing: SearchWords.Nothing? = isEmpty ? (ranked.more.isEmpty ? SearchWords.nothing(model.statuses) : .noneRunning) : nil
            if let nothing { emptyState(nothing) }
            // How many and from whom, with the sources behind it: always at the foot, so nothing
            // above moves as it changes. No signal and no answer have said all there is.
            if !model.alreadyThere, nothing?.speaksForSources != true { statusLine(ranked) }
        }
        // A route whose time has gone moves on to its next departures, asked for once: "Gone" beside a
        // line with a train every two minutes is no use to anybody.
        .task(id: gone.map(\.id)) {
            for route in gone.prefix(3) { await planner.loadDepartures(route) }
        }
    }

    /// Why the list is out of date, once its search is in: never while asking.
    /// - Parameter lead: the best card's route as it stands now.
    private func staleness(lead: Journey?, now: Date) -> StaleResults.Reason? {
        guard !isAsking, !model.alreadyThere else { return nil }
        return StaleResults.reason(time: query.time, lead: lead, searchedAt: model.searchedAt,
                                   startsHere: query.origin.isCurrentLocation, searchedFrom: searchedFrom,
                                   here: location.last, now: now)
    }

    /// A tap: one search, of the same trip or (its time passed) of the trip from now.
    private func refresh(_ reason: StaleResults.Reason) {
        let tapped = StaleResults.refreshed(query, for: reason)
        if tapped.query != query {
            query = tapped.query
        } else if tapped.searchesAgain {
            Task { await search(again: true) }
        }
    }

    /// "Times have moved on", why, and the one button that searches again (the whole row takes
    /// the tap too). Shaped as the options row is: words, then a bordered capsule. At the largest
    /// text sizes the button goes under the words, which would otherwise be squeezed beside it.
    private func staleBar(_ reason: StaleResults.Reason, now: Date) -> some View {
        let detail = StaleResults.detail(reason, time: query.time, now: now)
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            HStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.title3)
                    .foregroundStyle(Theme.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Times have moved on").font(.subheadline.weight(.semibold))
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            if !stacked { Spacer(minLength: 8) }
            Button { refresh(reason) } label: {
                Text(reason == .timePassed ? "Leave now" : "Refresh")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.tintInk)
                    .frame(minHeight: 30)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(Theme.tint)
            .fixedSize()
            .accessibilityHint(reason == .timePassed ? "Searches from now" : "Searches again")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .contentShape(.rect)
        .onTapGesture { refresh(reason) }
        .surface()
    }

    /// Asking: the trip changed and its search hasn't started, or sources are still answering.
    private var isAsking: Bool { run.isWaiting || model.isSearching }

    /// This page is still in the stack (not popped with Back).
    private var isOnStack: Bool { router.path.contains(.results(opened)) }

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
        let isSame = query.destination.isCurrentLocation && query.origin.isCurrentLocation
        return Button {
            withAnimation(.snappy) { (query.origin, query.destination) = (query.destination, query.origin) }
        } label: {
            Image(systemName: "arrow.up.arrow.down").font(.subheadline.weight(.semibold))
                .foregroundStyle(isSame ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Theme.tintInk))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .tint(Theme.tint)
        .disabled(isSame)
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
            // Where both can't be whole they share the row evenly, and a short name leaves its
            // spare room to the other: a stack of their own, ahead of the spacer.
            HStack(spacing: 8) {
                compactPlace(label: "From", place: query.origin, isStart: true, whole: whole) { editing = .origin }
                Image(systemName: "arrow.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                compactPlace(label: "To", place: query.destination, isStart: false, whole: whole) { editing = .destination }
            }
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
    private func optionsRow(now: Date) -> some View {
        let summary = RouteOptions.summary(time: query.time, sort: settings.sortOrder, filters: settings.routeFilter.activeCount, now: now)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                optionsSummary(summary).lineLimit(1)
                Spacer(minLength: 8)
                searchMark
                optionsButton
            }
            VStack(alignment: .leading, spacing: 6) {
                optionsSummary(summary)
                HStack(spacing: 8) {
                    optionsButton
                    searchMark
                }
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

    /// How the search is going, in a place of its own above the routes, kept while it's empty so
    /// nothing beside or below it moves: the star while sources are asked, filling in branch by
    /// branch as they answer, then a mark if a planner didn't, opening who and why.
    private var searchMark: some View {
        ZStack {
            let missed = SearchWords.missed(model.statuses)
            if isAsking {
                FractalStar(size: 22, lit: [ProviderID.google, .tfl, .transitous, .apple].map { provider in
                    if case .done = model.statuses[provider] { true } else { false }
                })
                .accessibilityElement()
                .accessibilityLabel("Looking for routes")
            } else if !missed.isEmpty, !model.alreadyThere, !(journeys.isEmpty && SearchWords.nothing(model.statuses) == .offline) {
                SourcesButton(statuses: model.statuses, estimate: model.appleEstimate) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.body.weight(.medium))
                        .foregroundStyle(Theme.warning)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel("\(missed.formatted(.list(type: .and))) didn't answer")
                .accessibilityHint("Shows the sources")
            }
        }
        // As wide to the finger as any button, and drawn no wider than its icon.
        .frame(width: 44, height: 44)
        .padding(.horizontal, -8)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var optionsButton: some View {
        Button { openOptions() } label: {
            Label("Options", systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.tintInk)
                .frame(minHeight: 30)
                .contentShape(.capsule)
        }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(Theme.tint)
    }

    // MARK: Status

    private func statusLine(_ ranked: JourneyRanker.Ranked) -> some View {
        SourcesButton(statuses: model.statuses, estimate: model.appleEstimate) {
            HStack(spacing: 10) {
                // Found, filtered or not: the note above says how many the filters hid.
                Text(SearchWords.summary(routes: ranked.top.count + ranked.more.count + ranked.hidden, statuses: model.statuses,
                                         checkingNetwork: model.checkingNetwork, waiting: run.isWaiting))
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
    }

    /// Turned tall on a Duo with the sheet at full height there is room for the best route's
    /// first ride to show what else is leaving, which on a phone takes a tap into the journey.
    /// The best route only: one board as it is shown, kept a minute (`DepartureStore`).
    private var showsLeadBoard: Bool { router.foldY != nil && !router.inTablePose && router.detent == .large }

    /// The control its own page has: a tap takes another, and the card goes with it.
    @ViewBuilder private func leadBoard(_ card: Card, of listed: JourneyQuery, now: Date) -> some View {
        if let ride = card.planned.transitLegs.first, !card.planned.isBlocked {
            let plan = planner.plan(card.planned, leaving: listed.time, at: now, comparing: true)
            VStack(spacing: 0) {
                if let board = plan.board(ride), !board.departures.isEmpty {
                    DeparturePicker(board: board, ride: ride, ready: plan.ready[ride.id] ?? now, now: now,
                                    differences: plan.differences[ride.id],
                                    isShared: !(ride.alternativeLines ?? []).isEmpty) { departure in
                        planner.take(departure, for: ride, of: card.planned, leaving: listed.time)
                    } onAll: {
                        router.path += [.journey(card.planned, listed), .board(ride, of: card.planned, leaving: listed.time)]
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                } else if departures.board(ride)?.isLoading ?? true {
                    DeparturePickerWaiting().padding(.horizontal, 16).padding(.bottom, 14)
                }
            }
            // The rides after it too: what another departure does to when you get there is up to them.
            .task(id: card.planned.id) { await planner.loadDepartures(card.planned) }
        }
    }

    /// The quickest on the list, which Apple's estimate has to beat to be worth a line.
    private func reference(_ ranked: JourneyRanker.Ranked) -> Date? {
        query.time.isArriveBy ? ranked.top.map(\.journey.departure).max() : ranked.top.map(\.journey.arrival).min()
    }

    // MARK: Routes

    /// One route in its own card, as Maps lists them; the whole card opens the journey.
    /// What a card shows: by its live bus while TfL is following one, or else its own departure, then
    /// the next it folds in that can still be caught. And the route as planned, for its page to work
    /// from the same way.
    private func card(_ option: RouteOption, now: Date) -> Card {
        let time = run.listed(query).time
        if let live = planner.live(option.journey, leaving: time, at: now) {
            return Card(option: option.moved(to: live), planned: option.journey)
        }
        let leading = StaleResults.leading(option, in: journeys, now: now)
        guard leading.journey.id != option.journey.id, let live = planner.live(leading.journey, leaving: time, at: now) else {
            return Card(option: leading, planned: leading.journey)
        }
        return Card(option: leading.moved(to: live), planned: leading.journey)
    }

    private struct Card {
        var option: RouteOption
        var planned: Journey
    }

    /// The cards as they stand. The "+N min" on each was worked out between the times the search found:
    /// as live times move them, and the quickest goes, it's worked out again. The order stays.
    private func cards(_ options: [RouteOption], now: Date) -> [Card] {
        let cards = options.map { card($0, now: now) }
        guard !query.time.isArriveBy else { return cards }
        let moved = RouteOption.compared(cards.map(\.option), now: now)
        return zip(cards, moved).map { card, option in
            var card = card
            card.option = option
            return card
        }
    }

    private func routeCard(_ card: Card, isLead: Bool, now: Date) -> some View {
        // The trip these routes were searched for, which the trip above can run ahead of while a
        // new search waits to start (`RouteSearchRun.listed`).
        let listed = run.listed(query)
        return VStack(alignment: .leading, spacing: 0) {
            NavigationLink(value: Page.journey(card.planned, listed)) {
                RouteRow(option: card.option, isLead: isLead, now: now, hasDepartures: isLead && showsLeadBoard)
            }
            .buttonStyle(.plain)
            if isLead, showsLeadBoard { leadBoard(card, of: listed, now: now) }
        }
        .surface()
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

    private func moreSection(_ more: [RouteOption], cards: [Card], now: Date) -> some View {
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
                ForEach(Array(zip(cards, more)), id: \.1.id) { routeCard($0.0, isLead: false, now: now) }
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
            Button { withAnimation(.snappy) { settings.routeFilter = RouteFilter() } } label: {
                Text("Clear filters")
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
        }
        .padding(.horizontal, 4)
    }

    /// Nothing to show, and why: no signal, no planner answering, a trip nobody serves, or only
    /// routes through a part of the network that's shut. Short enough that its buttons show with
    /// the sheet at half height.
    private func emptyState(_ nothing: SearchWords.Nothing) -> some View {
        VStack(spacing: 14) {
            VStack(spacing: 4) {
                Label(nothing.title, systemImage: nothing.symbol).font(.headline)
                Text(nothing.advice).font(.subheadline).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            // Side by side while they fit; one above the other in large text.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { emptyActions(nothing) }
                VStack(spacing: 10) { emptyActions(nothing) }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.top, 12)
    }

    @ViewBuilder private func emptyActions(_ nothing: SearchWords.Nothing) -> some View {
        Button { Task { await search(again: true) } } label: {
            Label("Try again", systemImage: "arrow.clockwise").frame(minHeight: 30)
        }
        .buttonStyle(.borderedProminent)
        .tint(Theme.tint)
        // Another app has no more signal than this one.
        if nothing != .offline {
            Menu {
                ForEach(OpenIn.allCases) { app in
                    Button(app.name, systemImage: app.symbol) { app.open(query) }
                }
            } label: {
                Label("Other app", systemImage: "arrow.up.forward.app").frame(minHeight: 30)
            }
            .buttonStyle(.bordered)
        }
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

/// What the routes page says about its search.
enum SearchWords {
    /// The sources that plan routes. Apple only gives an estimate.
    static let planners: [ProviderID] = [.google, .tfl, .transitous]

    /// Why there is no route to show.
    enum Nothing: Equatable {
        case noRoutes, noneRunning, offline
        /// None of these planners answered.
        case unreachable([String])

        var title: String {
            switch self {
            case .noRoutes: "No routes found"
            case .noneRunning: "No route is running"
            case .offline: "You're offline"
            case .unreachable: "Couldn't reach the planners"
            }
        }

        var advice: String {
            switch self {
            case .noRoutes: "Try searching again, check Settings, or open this trip in another app."
            case .noneRunning: "Every route found goes through a stretch TfL says has no service."
            case .offline: "Finding routes needs a connection. Try again when you have one."
            case .unreachable(let names): "\(names.formatted(.list(type: .and))) didn't answer. Try again, or open this trip in another app."
            }
        }

        var symbol: String {
            switch self {
            case .noRoutes, .noneRunning: "point.topleft.down.to.point.bottomright.curvepath"
            case .offline: "wifi.slash"
            case .unreachable: "exclamationmark.icloud"
            }
        }

        /// It has said what became of the sources, so the status line would only say it again.
        var speaksForSources: Bool {
            switch self {
            case .noRoutes, .noneRunning: false
            case .offline, .unreachable: true
            }
        }
    }

    /// Decided from the planners alone. One that answered with no routes answered.
    static func nothing(_ statuses: [ProviderID: ProviderStatus]) -> Nothing {
        let asked = planners.filter { if case .off? = statuses[$0] { false } else { statuses[$0] != nil } }
        let missed = missed(statuses)
        guard !asked.isEmpty, missed.count == asked.count else { return .noRoutes }
        return asked.allSatisfy { statuses[$0] == .failed(.offline) } ? .offline : .unreachable(missed)
    }

    /// The planners that should have answered and didn't.
    static func missed(_ statuses: [ProviderID: ProviderStatus]) -> [String] { didntAnswer(statuses, among: planners) }

    private static func didntAnswer(_ statuses: [ProviderID: ProviderStatus], among sources: [ProviderID]) -> [String] {
        sources.filter { if case .failed(let why)? = statuses[$0] { why != .noRoutes } else { false } }.map(\.name)
    }

    /// The line under the routes: who is still being asked, then how many came from whom.
    static func summary(routes: Int, statuses: [ProviderID: ProviderStatus], checkingNetwork: Bool, waiting: Bool) -> String {
        let found = "\(routes) route\(routes == 1 ? "" : "s")"
        // The trip changed and is waiting for where you are: the routes above are the old trip's.
        if waiting { return "Finding where you are…" }
        let list = { (names: [String]) in names.formatted(.list(type: .and)) }
        let asking = ProviderID.allCases.filter { statuses[$0] == .loading }.map(\.name)
        if !asking.isEmpty { return routes > 0 ? "\(found) so far · asking \(list(asking))" : "Asking \(list(asking))" }
        // The planners have all answered, but delays can still change the order.
        if checkingNetwork { return routes > 0 ? "\(found) so far · checking line status" : "Checking line status" }
        let answered = planners.filter { if case .done? = statuses[$0] { true } else { false } }.map(\.name)
        let none = planners.filter { statuses[$0] == .failed(.noRoutes) }.map(\.name)
        var parts: [String] = []
        if !answered.isEmpty { parts.append("\(found) from \(list(answered))") }
        else if !none.isEmpty { parts.append("\(list(none)) \(none.count == 1 ? "has" : "have") no routes for this trip") }
        let missed = didntAnswer(statuses, among: ProviderID.allCases)
        if !missed.isEmpty { parts.append("\(list(missed)) didn't answer") }
        return parts.isEmpty ? "No source answered" : parts.joined(separator: " · ")
    }
}

/// Opens who answered, who didn't and why.
private struct SourcesButton<Content: View>: View {
    var statuses: [ProviderID: ProviderStatus]
    var estimate: AppleEstimate?
    @ViewBuilder var label: Content
    @State private var isShown = false

    var body: some View {
        Button { isShown = true } label: { label }
            .buttonStyle(.plain)
            .popover(isPresented: $isShown) {
                SourcesPanel(statuses: statuses, estimate: estimate)
                    .presentationCompactAdaptation(.popover)
            }
    }
}

/// One route on the list: how long, which lines, when the first one leaves.
struct RouteRow: View {
    var option: RouteOption
    var isLead: Bool
    /// The clock the card is read against: what's gone and what "leave" says.
    var now: Date = .now
    /// Its departures are under it, to take one of: no need to list them too.
    var hasDepartures = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var journey: Journey { option.journey }
    /// TfL says a ride on this route has no service: no delta, no boarding time, the reason instead.
    private var notRunning: ServiceNotice? { journey.notRunning }
    /// Too late to set off on it: greyed, and it says when it was due instead of where to board.
    private var isGone: Bool { notRunning == nil && StaleResults.isGone(journey, now: now) }
    /// Later departures of the same route that haven't gone.
    private var laterDepartures: [Date] { StaleResults.stillToCome(option.otherDepartures, now: now) }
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
                NoticeLabel(notice: notice)
            }

            if isGone {
                Label(JourneySheet.leaveText(journey, now: now), systemImage: "clock.badge.xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            } else if notRunning == nil, let boarding = Self.boarding(journey) {
                Label(boarding, systemImage: "figure.walk.departure")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            }

            // The facts and the sources on one line; at the largest sizes the sources get their own.
            let factsLayout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
            factsLayout {
                JourneyMetrics(journey: journey, showsTimes: false)
                    .font(.footnote)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                // Wrapping where they have a line of their own (the largest sizes); in a row beside
                // the facts they keep their own width.
                if typeSize.isAccessibilitySize {
                    FlowLayout(spacing: 6) { ForEach(option.providers, id: \.self) { SourceBadge(provider: $0) } }
                } else {
                    HStack(spacing: 6) { ForEach(option.providers, id: \.self) { SourceBadge(provider: $0) } }.fixedSize()
                }
            }

            if !laterDepartures.isEmpty, !hasDepartures {
                Text("Or leave at \(laterDepartures.prefix(3).map(\.clock).formatted(.list(type: .or)))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        // Gone: greyed as Go greys a step done, still there to open.
        .opacity(isGone ? 0.6 : 1)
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
    static func boarding(_ journey: Journey) -> String? {
        guard let ride = journey.transitLegs.first else { return nil }
        // The platform before the station's name, which is what gives way when the row is narrow.
        return [ride.departure.clock, ride.platform.map { ride.standing(at: $0) }, StopName.short(ride.fromName)].compactMap { $0 }.joined(separator: " · ")
    }

    private var details: String {
        var parts = [journey.changes == 0 ? "Direct" : journey.changes == 1 ? "1 change" : "\(journey.changes) changes"]
        let walk = Int((journey.walkingTime / 60).rounded())
        if walk > 0 { parts.append("\(walk) min walk") }
        if let fare = journey.fare { parts.append(fare) }
        return parts.joined(separator: " · ")
    }

    private var spoken: String {
        let lines = journey.transitLegs.map { leg -> String in
            let all = leg.allLines
            return all.count > 1 ? all.formatted(.list(type: .or)) : (all.first ?? leg.mode.label)
        }.formatted(.list(type: .and))
        if let notRunning {
            return ["Not running", notRunning.reason(firstSentence: true), journey.duration.minutesText, lines, details].joined(separator: ", ")
        }
        // When to set off, from the clock: "Leave in 3 min", "Was due to leave at 13:04".
        let leave = JourneySheet.leaveText(journey, now: now)
        return [isGone ? "Gone" : nil, isLead ? "Best route" : nil, journey.worstNotice?.title, journey.duration.minutesText, option.spokenNote,
                "\(leave), arrive \(journey.arrival.clock)", lines, isGone ? nil : Self.boarding(journey), details,
                journey.isRealtime ? "live times" : nil]
            .compactMap { $0 }.joined(separator: ", ")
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
        case .failed(let failure): failure.words
        case .off(let reason): reason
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
