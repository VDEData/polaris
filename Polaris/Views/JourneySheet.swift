import SwiftUI

/// One journey: the whole route on the map, an itinerary with live departure
/// boards at every boarding stop, and Go.
struct JourneySheet: View {
    let journey: Journey
    let query: JourneyQuery

    @Environment(Router.self) private var router
    @Environment(MapScene.self) private var scene
    @Environment(DepartureStore.self) private var departures
    @Environment(LocationService.self) private var location
    @Environment(LiveBusStore.self) private var buses
    @Environment(AppSettings.self) private var settings
    @State private var alertDraft: RouteAlert?
    @State private var framedBusFor: UUID?
    @State private var makingAlert = false
    /// Settings opened mid-trip, over Go, which carries on underneath.
    @State private var showSettings = false
    /// Wide open on a Duo: the leg whose departures are on the map half.
    @State private var boardLeg: Leg?
    #if DEBUG
    @State private var didDemo = false
    #endif

    private var trip: LiveTrip? { router.trip?.journey.id == journey.id ? router.trip : nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let trip {
                    LiveGuide(trip: trip, onSettings: { showSettings = true }, onEnd: end)
                } else {
                    header
                }
                Itinerary(journey: journey, query: query, trip: trip, boardLeg: $boardLeg,
                          notRunningShown: trip == nil && Self.notRunning(journey, boards: boards) != nil)
                if trip == nil {
                    foundBy
                    OpenInRow(query: query)
                }
            }
            .padding(.horizontal, 16)
            // Go has no navigation bar: its own top row sits under the grabber.
            .padding(.top, trip != nil ? 14 : 6)
            .padding(.bottom, 30)
            .animation(.snappy, value: usesColumn)
        }
        .scrollIndicators(.hidden)
        // On the Duo's cover during Go the column beside the sheet holds nothing (Go has no bar),
        // so below the clock the sheet's content runs the whole width.
        .ignoresSafeArea(.container, edges: usesColumn ? .trailing : [])
        .navigationTitle(query.destination.name)
        .lowRestBar {
            // Wide open, put away: Go's own top row is the bar, as the navigation bar is otherwise.
            if let trip {
                LiveGuideHeader(trip: trip, onSettings: { showSettings = true }, onEnd: end)
                    .padding(.horizontal, 16)
            }
        }
        .navigationSubtitle("From \(query.origin.name)")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(trip != nil)
        // During Go the header row carries the destination, Settings and End, as Maps' does;
        // a navigation bar above it cost a row the 210 pt rest doesn't have.
        .toolbar(trip != nil ? .hidden : .automatic, for: .navigationBar)
        .toolbar {
            // Share and the bell as glass buttons in the bar, as Maps puts a page's share; Go has
            // the page's one wide button to itself. Neither where the Duo's column holds only Back.
            if trip == nil, !router.columnHoldsOneButton {
                ToolbarItem(placement: .topBarTrailing) {
                    // Worked out again each minute (and as boards load), so a page left open
                    // shares the times as they are, not as they were when it opened.
                    TimelineView(.everyMinute) { context in
                        ShareLink(item: shareText(now: context.date)) { Label("Share", systemImage: "square.and.arrow.up") }
                    }
                }
                if AlertStore.shared.isConfigured, hasTfLLines {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Alert me about these lines", systemImage: makingAlert ? "ellipsis" : "bell.badge") { makeAlert() }
                            .disabled(makingAlert)
                    }
                }
            }
        }
        .onAppear {
            if let trip { scene.follow(trip: trip) } else { scene.showJourney(journey, to: query.destination) }
            #if DEBUG
            if Demo.startsTrip || Demo.offline, !didDemo, router.trip == nil {
                didDemo = true
                start()
            }
            #endif
        }
        .sensoryFeedback(.start, trigger: trip != nil) { _, live in live }
        // A bus ride picked out: once its buses are in, bring the next approaching buses into view.
        .onChange(of: buses.approaching.first?.id) { _, id in
            guard trip == nil, id != nil, let focused = scene.focusedLeg, framedBusFor != focused,
                  let leg = journey.legs.first(where: { $0.id == focused }),
                  let legWatch = BusWatch(leg: leg), buses.watch?.samePrimary(as: legWatch) == true,
                  let first = buses.approaching.first else { return }
            framedBusFor = focused
            let nearby = buses.approaching.prefix(2).filter {
                guard let start = leg.start else { return true }
                return $0.bus.coordinate.distance(to: start) <= 2_500
            }
            let targets = nearby.isEmpty ? [first.bus.coordinate] : nearby.map(\.bus.coordinate)
            scene.frame(leg.path + targets)
        }
        // A pushed page on a phone; wide open, the picked leg's departures sit under its
        // map, beside the legs.
        .mapPanel(item: $boardLeg, id: "board", height: 340, sheetWhenFolded: false) { BoardPanel(leg: $0) }
        // Folded or turned tall the board is a page, as on a phone: keep it in view as one.
        .onChange(of: router.foldX == nil) { _, notWide in
            guard notWide, let leg = boardLeg else { return }
            boardLeg = nil
            router.path.append(.board(leg))
        }
        // Its own id: Home, still alive under the stack, has its own Settings sheet.
        .paneSheet(isPresented: $showSettings, id: "go-settings") { SettingsView() }
        .paneSheet(item: $alertDraft, id: "journey-alert") { draft in
            NavigationStack { AlertEditor(alert: draft, isNew: true) }
        }
    }

    /// During Go on the Duo's cover, below full height: the column beside the sheet is free.
    /// At full height the sheet's top reaches the camera and the clock, so it stays clear.
    private var usesColumn: Bool { trip != nil && router.barIsBeside && router.detent != .large }

    private var hasTfLLines: Bool {
        journey.transitLegs.contains { [.tube, .dlr, .elizabeth, .overground, .tram, .rail].contains($0.mode.refined(line: $0.line, agency: nil)) }
    }

    /// The journey's TfL lines, each from where you get on to where you get off, around when you'd travel.
    private func makeAlert() {
        makingAlert = true
        Task {
            alertDraft = try? await TfLLines.draft(for: journey)
            makingAlert = false
        }
    }

    /// The route as a card, as Maps' Directions shows the one you picked, with Go under it. It
    /// reads the boards as they stand each time it ticks, so TfL's old word never stays certain.
    private var header: some View {
        TimelineView(.periodic(from: .now, by: 20)) { context in
            header(now: context.date)
        }
    }

    private func header(now: Date) -> some View {
        let notRunning = Self.notRunning(journey, boards: boards, now: now)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: router.foldY != nil ? .center : .firstTextBaseline, spacing: 10) {
                    Text(journey.duration.minutesText)
                        .font(.largeTitle.weight(.bold))
                        .monospacedDigit()
                    if let fare = journey.fare { FareTag(fare: fare) }
                    // Turned tall on a Duo the sheet rests at 210 pt under a tall map: the whole
                    // trip at a glance beside its time, in room the phone doesn't have, with Go
                    // still in view below.
                    if router.foldY != nil { LegStrip(legs: journey.legs) }
                    Spacer(minLength: 0)
                }
                JourneyMetrics(journey: journey)
                if router.foldY == nil { LegStrip(legs: journey.legs) }
                if let reason = notRunning {
                    // TfL says a ride on it has no service: why, in TfL's words, and no time to leave.
                    Label {
                        Text("\(Text("Not running").fontWeight(.semibold)): \(reason)")
                    } icon: {
                        Image(systemName: "nosign")
                    }
                    .font(.subheadline)
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    Label(Self.leaveText(journey, now: now), systemImage: "clock")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(leaveIsUrgent(now) ? Theme.warning : Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .surface()
            .accessibilityElement(children: .combine)

            // The page's one prominent button, the full width, as Maps' place card has its own. None
            // for a route that isn't running: there's nothing to follow.
            if notRunning == nil {
                VStack(alignment: .leading, spacing: 6) {
                    Button(action: start) {
                        Label("Go", systemImage: "location.north.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Theme.tint)
                    .accessibilityHint("Follows you along the journey with live walking directions")
                    if StaleResults.isGone(journey, now: now) {
                        Text("Departure has passed. Go will pick up the next service or catch up if you're already aboard.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                    }
                }
            }
        }
    }

    /// Each ride's board, as loaded.
    private var boards: [DepartureBoard?] { journey.transitLegs.map { departures.board($0)?.value } }

    /// TfL's reason a ride on the route has no service: from the route's own check, or from a ride's
    /// board as it reads at `now`, whose trips come with their stops when the route's source gave
    /// none. The header, Go and the board then all say the same.
    nonisolated static func notRunning(_ journey: Journey, boards: [DepartureBoard?], now: Date = .now) -> String? {
        if let closed = journey.notRunning { return closed.reason(firstSentence: true) }
        return boards.lazy.compactMap { $0?.asOf(now).planned?.notRunning }.first
    }

    /// When to set off. A walk all the way has no train to catch, so it never runs late: until its
    /// time it says when, as the times beside it do, and after that whenever you're ready.
    static func leaveText(_ journey: Journey, now: Date, calendar: Calendar = .current) -> String {
        let minutes = Int((journey.departure.timeIntervalSince(now) / 60).rounded(.down))
        // An hour or more off: the time, with its day when it isn't today ("Leave tomorrow at 09:45").
        let at = RouteOptions.day(journey.departure, now: now, calendar: calendar).map { "Leave \($0) at " } ?? "Leave at "
        if journey.isWalkOnly {
            if minutes >= 60 { return at + RouteOptions.clock(journey.departure, calendar: calendar) }
            return minutes >= 1 ? "Leave in \(minutes) min" : "Leave when you're ready"
        }
        if minutes >= 60 { return at + RouteOptions.clock(journey.departure, calendar: calendar) }
        if minutes >= 1 { return "Leave in \(minutes) min" }
        if minutes >= -1 { return "Leave now" }
        return "Was due to leave at \(RouteOptions.clock(journey.departure, calendar: calendar))"
    }

    private func leaveIsUrgent(_ now: Date) -> Bool {
        guard !journey.isWalkOnly else { return false }
        let seconds = journey.departure.timeIntervalSince(now)
        return seconds < 120 && seconds > -600
    }

    /// What Share sends at `now`: during Go the trip as it's going, otherwise the journey re-timed
    /// from its rides' boards as loaded (nothing is fetched for it).
    private func shareText(now: Date) -> String {
        let live = trip?.timeline ?? Self.liveTimes(journey, now: now) { departures.board($0)?.value?.asOf(now) }
        return Self.shareText(journey, live: live, destination: query.destination.name, now: now)
    }

    /// The journey re-timed from the boards loaded for it, as Go would time it if it started now:
    /// the planned trains with their live times while they can still be caught, the next ones you
    /// could catch once they can't, and each later ride from when you'd reach it.
    static func liveTimes(_ journey: Journey, now: Date, board: (Leg) -> DepartureBoard?) -> TripTimeline {
        var live = TripTimeline.make(journey, log: TripLog(began: now), current: 0, now: now, board: board)
        // The walk to the first ride starts now, but Go keeps that ride's planned train until it
        // has gone (you may hurry). A train the walk gets there after is one the strip has dimmed
        // (`Reach`), so an arrival off it is a guess, and isn't sent.
        if journey.legs.count > 1, !journey.legs[0].mode.isTransit, journey.legs[1].mode.isTransit,
           live.steps[0].arrival > live.steps[1].departure {
            live.steps[1].isEstimate = true
        }
        return live
    }

    /// "On my way to Canary Wharf, taking the Jubilee. Arriving about 14:38." with the live arrival,
    /// or for a trip that isn't soon, when it leaves and on which day. Where the arrival would be a
    /// guess (the planned train has gone and no board says what follows), it isn't sent.
    static func shareText(_ journey: Journey, live: TripTimeline?, destination: String, now: Date, calendar: Calendar = .current) -> String {
        let timed = live?.journey ?? journey
        let lines = journey.transitLegs.compactMap { $0.line.map(LinePill.shortName) }
        let how = lines.isEmpty ? "walking" : "taking the \(lines.formatted(.list(type: .and)))"
        let leaves = timed.departure
        let soon = leaves.timeIntervalSince(now) < 60 * 60
        var text: String
        if soon {
            text = "On my way to \(destination), \(how)."
        } else {
            let day = RouteOptions.day(leaves, now: now, calendar: calendar).map { "\($0) at " } ?? "at "
            text = "Going to \(destination), leaving \(day)\(RouteOptions.clock(leaves, calendar: calendar)), \(how)."
        }
        let guessed = live?.steps.contains(where: \.isEstimate) ?? false
        if !guessed {
            // Its day where it isn't the day already said (an arrival after midnight).
            let said = soon ? now : leaves
            let day = calendar.isDate(timed.arrival, inSameDayAs: said) ? nil : RouteOptions.day(timed.arrival, now: now, calendar: calendar)
            text += " Arriving about \(RouteOptions.clock(timed.arrival, calendar: calendar))\(day.map { " \($0)" } ?? "")."
        }
        return text
    }

    /// Which sources found this journey: one row, opened for how each found it.
    private var foundBy: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(journey.providers, id: \.self) { provider in
                    HStack(spacing: 8) {
                        Circle().fill(Theme.color(provider)).frame(width: 7, height: 7)
                        Text(provider.name).font(.subheadline.weight(.medium))
                        Text(journey.sources.filter { $0.provider == provider }.map(\.variant).joined(separator: ", "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        } label: {
            FlowLayout(spacing: 6) {
                Text("Found by").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                ForEach(journey.providers, id: \.self) { SourceBadge(provider: $0) }
            }
        }
        .tint(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .surface()
    }

    private func start() {
        #if DEBUG
        // `-demoReplan`: canned boards and a canned planner answer, nothing fetched, early onto the Bakerloo.
        let trip = Demo.offline
            ? LiveTrip(journey: journey, query: query, location: location, departures: departures, buses: buses,
                       boards: { ReplanDemo.boards[$0.id] }, loadBoard: { _ in },
                       search: ReplanDemo.search, isOnline: { true }, store: .shared)
            : LiveTrip(journey: journey, query: query, location: location, departures: departures, buses: buses,
                       busAppKey: { [settings] in settings.tflKey },
                       search: ReplanSearch.live(settings: settings), store: .shared)
        #else
        let trip = LiveTrip(journey: journey, query: query, location: location, departures: departures, buses: buses,
                            busAppKey: { [settings] in settings.tflKey },
                            search: ReplanSearch.live(settings: settings), store: .shared)
        #endif
        trip.lineStatus = ReplanSearch.lineStatus(settings: settings)
        router.trip = trip
        trip.start()
        #if DEBUG
        if let leg = Demo.startLeg { trip.select(leg) }
        if Demo.offline { trip.take(.boarded(journey.legs[1])) }
        #endif
        // Go follows you on the map half; a board left open from planning would sit over it.
        boardLeg = nil
        router.settle(router.goRest)
        // After the sheet has shrunk and the banner is in: MapKit drops a follow
        // that starts while the map's insets are still moving.
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            scene.follow(trip: trip)
        }
    }

    private func end() {
        let finished = router.trip?.arrived == true || router.trip?.abandoned == true
        router.endTrip()
        if finished {
            router.path.removeAll()
            scene.showHome()
        } else {
            scene.showJourney(journey, to: query.destination)
        }
    }
}

/// The journey leg by leg, on a timeline: walks with turn-by-turn on demand,
/// rides with their stops, platform and a live board of what else is leaving.
struct Itinerary: View {
    let journey: Journey
    let query: JourneyQuery
    var trip: LiveTrip?
    @Binding var boardLeg: Leg?
    /// The header above says a ride isn't running.
    var notRunningShown = false

    @Environment(MapScene.self) private var scene
    @Environment(Router.self) private var router
    @State private var confirmJump: (index: Int, leg: Leg)?

    /// During Go, the journey's times as the trip is really going.
    private var timed: Journey { trip?.timeline.journey ?? journey }
    /// During Go, the trip's legs: after a switch, the new way.
    private var legs: Journey { trip?.journey ?? journey }

    var body: some View {
        let journey = legs
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(journey.legs.enumerated()), id: \.element.id) { index, leg in
                LegRow(leg: leg, index: index, isLast: index == journey.legs.count - 1,
                       destination: query.destination.name, origin: query.origin.name,
                       departure: timed.legs[index].departure, arrival: timed.legs[index].arrival,
                       tripBoard: trip.flatMap { leg.mode.isTransit ? $0.board(for: leg) : nil },
                       platform: trip?.platform(for: leg) ?? leg.platform,
                       state: state(index), reach: Reach.forRide(index, of: timed, leaving: query.time, underWay: trip != nil),
                       isAboard: trip.map { $0.legIndex == index && leg.mode.isTransit && !$0.isWaiting && !$0.missedRide } ?? false,
                       atStop: index > 0 ? timed.legs[index - 1].arrival : timed.legs[index].departure,
                       notices: journey.notices.filter { $0.leg == leg.id },
                       onBoard: { boardLeg = leg }, inTrip: trip.map { !$0.arrived && !$0.abandoned } ?? false, notRunningShown: notRunningShown) {
                    if let trip {
                        if index == trip.legIndex {
                            scene.focus(leg)
                        } else if !trip.arrived, !trip.abandoned {
                            confirmJump = (index, leg)
                        }
                    } else {
                        scene.focus(leg)
                        router.settle(.medium)
                        if router.isPane { boardLeg = leg.mode.isTransit ? leg : nil }
                    }
                }
            }
        }
        .padding(16)
        .surface()
        .confirmationDialog(
            confirmJump.map { item in
                item.leg.mode.isTransit ? "Jump to \(GoWords.service(item.leg))?" : "Jump to walk to \(item.leg.toName)?"
            } ?? "",
            isPresented: Binding(get: { confirmJump != nil }, set: { if !$0 { confirmJump = nil } }),
            titleVisibility: .visible,
            presenting: confirmJump
        ) { item in
            if let trip {
                Button("I'm at this step") { trip.select(item.index) }
                Button("Show on map") {
                    scene.focus(item.leg)
                    router.settle(.medium)
                }
                Button("Cancel", role: .cancel) {}
            }
        } message: { item in
            if let trip, item.index < trip.legIndex {
                Text("Moving back forgets boarding times recorded after this step. You can undo straight after.")
            } else {
                Text("Go will continue guiding you from this step.")
            }
        }
    }

    private func state(_ index: Int) -> StepState {
        guard let trip else { return .planned }
        return Self.state(index, legIndex: trip.legIndex, upcoming: trip.isUpcoming, arrived: trip.arrived)
    }

    /// A step's place on the timeline during Go. Set for later (tomorrow's trip) nothing is under
    /// way yet, and once you've arrived every step is done: neither has a "Now".
    static func state(_ index: Int, legIndex: Int, upcoming: Bool, arrived: Bool) -> StepState {
        if upcoming { return .planned }
        if arrived { return .done }
        return index < legIndex ? .done : index == legIndex ? .current : .planned
    }
}

/// Where a step stands during Go: still to come, the one you're on ("Now"), or done.
enum StepState { case planned, current, done }

private struct LegRow: View {
    typealias State = StepState

    var leg: Leg
    var index: Int
    var isLast: Bool
    var destination: String
    var origin: String
    /// When it leaves and gets in: the plan's, or during Go the trip's as it's going.
    var departure: Date
    var arrival: Date
    /// During Go, the ride's board with the departure you're on (or will now catch) as yours.
    var tripBoard: DepartureBoard?
    /// Where it leaves from: during Go, the platform of the train you'll catch.
    var platform: String?
    var state: State
    /// When you can be at its stop at the soonest (`Reach.forRide`).
    var reach = Reach()
    /// During Go, on this ride now: its board would only say your own train has gone.
    var isAboard = false
    /// When you get to the stop, so waiting counts against the ride.
    var atStop: Date
    var notices: [ServiceNotice]
    /// Wide open on a Duo: show this ride's departures on the map half.
    var onBoard: () -> Void
    /// During Go: a tap moves Go to this step.
    var inTrip = false
    /// The page's header says a ride isn't running.
    var notRunningShown = false
    var onSelect: () -> Void

    @Environment(DepartureStore.self) private var departures
    @Environment(LiveBusStore.self) private var buses
    @Environment(MapScene.self) private var scene
    @Environment(Router.self) private var router
    @Environment(\.dynamicTypeSize) private var typeSize
    @SwiftUI.State private var showDirections = false
    @SwiftUI.State private var showStops = false
    @SwiftUI.State private var directions: Loadable<WalkRoute>?
    /// Walking the same stretch as a bus, for buses that crawl.
    @SwiftUI.State private var walkInstead: TimeInterval?

    private var color: Color {
        guard leg.mode.isTransit else { return Theme.ink.opacity(0.25) }
        return Theme.line(leg.lineColor)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if !typeSize.isAccessibilitySize {
                Text(departure.clock)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .frame(width: 46, alignment: .leading)
                    .padding(.top, 4)
            }
            rail
            VStack(alignment: .leading, spacing: 8) {
                Button(action: onSelect) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(typeSize.isAccessibilitySize ? "\(departure.clock) \(fromName)" : fromName)
                                .font(.subheadline.weight(.semibold))
                            if state == .current {
                                Text("Now").font(.caption.weight(.bold)).foregroundStyle(Theme.tint)
                            } else if inTrip {
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                        }
                        if leg.mode.isTransit { transitTitle } else { walkTitle }
                    }
                    .padding(.top, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint(inTrip ? "Moves Go to this step" : state == .planned ? "Shows this part on the map" : "")

                if leg.mode.isTransit { transitDetail } else { walkDetail }

                if isLast {
                    HStack {
                        Text(destination).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(arrival.clock).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .padding(.top, 8)
                }
            }
            .padding(.bottom, isLast ? 0 : 20)
            Spacer(minLength: 0)
        }
        .opacity(state == .done ? 0.45 : 1)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Readable on the circle as drawn: near-black lines are drawn grey at night (Theme.line),
    /// so the symbol follows the appearance there; pale lines take black, the rest white.
    private var symbolColour: Color {
        guard leg.mode.isTransit, let line = leg.lineColor else { return .white }
        if line.luminance < 0.2 { return Color(uiColor: .systemBackground) }
        return line.luminance >= 0.6 ? .black : .white
    }

    private var fromName: String {
        if index == 0, !leg.mode.isTransit { return origin }
        return leg.fromName.isEmpty ? "Start" : leg.fromName
    }

    /// Each step's mark, as Maps' steps have it: the mode's symbol on its line's colour (grey for
    /// a walk), ringed in the tint while it's the step you're on; the line's colour runs down to
    /// the next.
    private var rail: some View {
        VStack(spacing: 0) {
            Image(systemName: leg.mode.isTransit ? leg.mode.symbol : "figure.walk")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(symbolColour)
                .frame(width: 26, height: 26)
                .background(leg.mode.isTransit ? color : Color(uiColor: .systemGray2), in: .circle)
                .overlay { if state == .current { Circle().strokeBorder(Theme.tint, lineWidth: 2.5).padding(-4) } }
                .accessibilityHidden(true)
            if leg.mode.isTransit {
                Rectangle().fill(color).frame(width: 5).frame(maxHeight: .infinity)
            } else {
                DottedLine().stroke(Theme.ink.opacity(0.35), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [0.5, 6]))
                    .frame(width: 3)
                    .frame(maxHeight: .infinity)
            }
            if isLast { FractalStar(size: 18) }
        }
        .frame(width: 26)
    }

    // MARK: Walks

    private var walkTitle: some View {
        HStack(spacing: 8) {
            Label("Walk \(leg.duration.minutesText)", systemImage: "figure.walk")
            if let metres = leg.distanceMeters, metres > 0 { Text(LiveTrip.distanceText(metres)) }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var walkDetail: some View {
        if leg.start != nil, leg.end != nil, leg.duration >= 60 {
            Button {
                withAnimation(.snappy) { showDirections.toggle() }
            } label: {
                Label(showDirections ? "Hide directions" : "Directions", systemImage: "arrow.turn.up.right")
                    .font(.footnote.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .task(id: showDirections) {
                guard showDirections, directions?.value == nil, let start = leg.start, let end = leg.end else { return }
                directions = .loading
                do { directions = .loaded(try await WalkRouter.route(from: start, to: end)) } catch {
                    directions = .failed("No walking directions here")
                }
            }
            if showDirections { WalkSteps(state: directions) }
        }
    }

    // MARK: Rides

    /// Alternative acceptable bus lines from both the planned journey and the live departure board.
    private var extraBoardBusLines: [Leg.AlternativeLine] {
        (tripBoard ?? departures.board(leg)?.value)?.alternativeBusLines(for: leg) ?? []
    }

    private var allAlternativeLines: [Leg.AlternativeLine] {
        var seen = Set(leg.line.map { [Journey.normalise($0)] } ?? [])
        var list: [Leg.AlternativeLine] = []
        for alt in (leg.alternativeLines ?? []) + extraBoardBusLines {
            guard !alt.line.isEmpty, seen.insert(Journey.normalise(alt.line)).inserted else { continue }
            list.append(alt)
            if list.count >= 4 { break }
        }
        return list
    }

    private var legBusWatch: BusWatch? {
        BusWatch(leg: leg, extraLines: extraBoardBusLines)
    }

    @ViewBuilder private var transitPills: some View {
        let alts = allAlternativeLines
        if alts.isEmpty {
            LinePill(leg: leg, compact: true).fixedSize()
        } else {
            let spokenLines = ([leg.line].compactMap { $0 } + alts.map(\.line)).formatted(.list(type: .or))
            FlowLayout(spacing: 4) {
                LinePill(leg: leg, compact: true).fixedSize()
                ForEach(alts, id: \.self) { alt in
                    Text("/")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    AltLinePill(line: alt.line, color: alt.lineColor ?? leg.lineColor, compact: true).fixedSize()
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(spokenLines)
        }
    }

    private var differentStopNote: String? {
        let notes = allAlternativeLines.compactMap { alt -> String? in
            guard let name = alt.fromName, !name.isEmpty else { return nil }
            let far = alt.start.flatMap { s in leg.start.map { s.distance(to: $0) > 40 } } ?? false
            let differentName = NetworkStatus.stationKey(name) != NetworkStatus.stationKey(leg.fromName)
            guard far || differentName else { return nil }
            return "\(alt.line) from \(name)"
        }
        return notes.isEmpty ? nil : notes.joined(separator: " · ")
    }

    @ViewBuilder private var transitTitle: some View {
        let direction = leg.headsign.map { $0.lowercased().hasPrefix("via") ? $0 : "towards \($0)" }
        let alts = allAlternativeLines
        VStack(alignment: .leading, spacing: 3) {
            if router.isNarrow || !alts.isEmpty {
                // Keep line pills whole, and put the direction cleanly underneath when multi-bus or narrow.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        transitPills
                        if let direction { Text(direction).lineLimit(1).fixedSize() }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        transitPills
                        if let direction { Text(direction).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    LinePill(leg: leg, compact: true)
                    if let direction { Text(direction).lineLimit(1) }
                }
            }
            if let stopNote = differentStopNote {
                Text(stopNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    /// A bus can take longer than walking, once you've waited for it. Walking time
    /// is Apple's, along streets, between the stops.
    @ViewBuilder private var walkAlternative: some View {
        if let walk = walkInstead {
            let bus = leg.arrival.timeIntervalSince(min(atStop, leg.departure))
            if walk <= bus + 120 {
                Label(walk < bus - 120 ? "Walking is quicker: \(walk.minutesText)" : "Walking is about as quick: \(walk.minutesText)",
                      systemImage: "figure.walk")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.tint)
            } else {
                Label("Or walk it in \(walk.minutesText)", systemImage: "figure.walk")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func loadWalkInstead() async {
        guard [.bus, .coach].contains(leg.mode), walkInstead == nil, let start = leg.start, let end = leg.end,
              start.distance(to: end) < 8_000 else { return }
        walkInstead = try? await WalkRouter.walkingTime(from: start, to: end)
    }

    @ViewBuilder private var transitDetail: some View {
        // The header gives the reason a stretch has no service; here it marks the ride, and TfL's
        // whole message opens on a tap.
        LegNotices(notices: notices)
        let info = [leg.stopCount.map { "\($0) stop\($0 == 1 ? "" : "s")" }, leg.duration.minutesText].compactMap { $0 }
        Button {
            if !leg.intermediateStops.isEmpty { withAnimation(.snappy) { showStops.toggle() } }
        } label: {
            HStack(spacing: 6) {
                // The platform up front, in ink: it decides where you stand.
                if let platform, state != .done { PlatformTag(text: leg.standing(at: platform)) }
                Text(info.joined(separator: " · "))
                if !leg.intermediateStops.isEmpty {
                    Image(systemName: "chevron.down").imageScale(.small).rotationEffect(.degrees(showStops ? 180 : 0))
                }
                if leg.isRealtime { LiveDot() }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .disabled(leg.intermediateStops.isEmpty)
        .task(id: leg.id) { await loadWalkInstead() }
        walkAlternative
        // During Go the guide above says this, for the ride that matters.
        if state != .done, router.trip == nil, let watch = legBusWatch {
            if buses.watch?.samePrimary(as: watch) == true {
                LiveBusSummary(watch: watch) {
                    if let first = buses.approaching.first, let start = leg.start {
                        let nearby = buses.approaching.prefix(2).filter { $0.bus.coordinate.distance(to: start) <= 2_500 }
                        let targets = nearby.isEmpty ? [first.bus.coordinate] : nearby.map(\.bus.coordinate)
                        scene.frame([start] + targets, margin: 350)
                        router.settle(.medium)
                    }
                }
            } else {
                Button {
                    scene.focus(leg, extraBusLines: extraBoardBusLines)
                    router.settle(.medium)
                } label: {
                    Label("Where are the buses?", systemImage: "bus")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .accessibilityHint("Shows the buses on this route live on the map")
            }
        }
        if showStops {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(leg.intermediateStops.enumerated()), id: \.offset) { _, stop in
                    Text(stop).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 2)
        }
        if state != .done, !isAboard {
            Group {
                if router.isPane {
                    Button(action: onBoard) {
                        DepartureStrip(leg: leg, state: tripBoard.map { .loaded($0) } ?? departures.board(leg), reach: reach,
                                       notRunningShown: notRunningShown)
                    }
                } else {
                    NavigationLink(value: Page.board(leg)) {
                        DepartureStrip(leg: leg, state: tripBoard.map { .loaded($0) } ?? departures.board(leg), reach: reach,
                                       notRunningShown: notRunningShown)
                    }
                }
            }
            .buttonStyle(.plain)
            .task { await departures.load(leg) }
            // The line's status, unless TfL's notice above already says it.
            if notices.isEmpty, let alert = departures.board(leg)?.value?.alerts.first {
                AlertLine(alert: alert)
            }
        }
    }
}

/// "Platform 2" or "Stop G", set apart from the grey detail beside it.
struct PlatformTag: View {
    var text: String

    var body: some View {
        Text(text.prefix(1).uppercased() + text.dropFirst())
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Theme.ink.opacity(0.08), in: .capsule)
            .fixedSize()
    }
}

private struct DottedLine: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY + 4))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - 2))
        return p
    }
}

/// MapKit's turn-by-turn for a walk.
struct WalkSteps: View {
    var state: Loadable<WalkRoute>?

    var body: some View {
        switch state {
        case .loaded(let route):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(route.steps.enumerated()).filter { !$0.element.instruction.isEmpty }, id: \.offset) { _, step in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: Maneuver.symbol(step.instruction))
                            .frame(width: 18)
                            .foregroundStyle(Theme.tint)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(step.instruction).font(.footnote)
                            if step.distance > 0 {
                                Text(LiveTrip.distanceText(step.distance)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        case .failed(let reason):
            Text(reason).font(.caption).foregroundStyle(.secondary)
        case .loading, nil:
            ProgressView().controlSize(.small)
        }
    }
}

/// Maps an instruction to an arrow.
enum Maneuver {
    static func symbol(_ instruction: String?) -> String {
        let text = instruction?.lowercased() ?? ""
        if text.contains("destination") || text.contains("arrive") { return "mappin.and.ellipse" }
        if text.contains("u-turn") || text.contains("turn around") { return "arrow.uturn.down" }
        if text.contains("roundabout") { return "arrow.triangle.turn.up.right.circle" }
        if text.contains("slight left") || text.contains("bear left") || text.contains("keep left") { return "arrow.up.left" }
        if text.contains("slight right") || text.contains("bear right") || text.contains("keep right") { return "arrow.up.right" }
        if text.contains("left") { return "arrow.turn.up.left" }
        if text.contains("right") { return "arrow.turn.up.right" }
        if text.contains("stairs") || text.contains("steps") { return "figure.stairs" }
        return "arrow.up"
    }
}
