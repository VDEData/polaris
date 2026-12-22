import SwiftUI

/// A route: when to leave and Go at the top, then the route as one line down the page, each ride
/// with its departures. During Go the guide takes the header's place.
struct JourneySheet: View {
    let journey: Journey
    let query: JourneyQuery

    @Environment(Router.self) private var router
    @Environment(MapScene.self) private var scene
    @Environment(DepartureStore.self) private var departures
    @Environment(TripPlanner.self) private var planner
    @Environment(LocationService.self) private var location
    @Environment(LiveBusStore.self) private var buses
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var alertDraft: RouteAlert?
    @State private var makingAlert = false
    /// Settings opened mid-trip, over Go, which carries on underneath.
    @State private var showSettings = false
    /// Wide open on a Duo: the leg whose departures are on the map half.
    @State private var boardLeg: Leg?
    #if DEBUG
    @State private var didDemo = false
    #endif

    private var trip: LiveTrip? { router.trip?.journey.id == journey.id ? router.trip : nil }

    private struct Following: Equatable {
        var journey: UUID
        var active: Bool
    }

    var body: some View {
        // The minutes move, and with them which buses you can still make.
        TimelineView(.periodic(from: .now, by: 5)) { context in
            page(now: context.date)
        }
        // Every ride's times, live buses and the walk that's left, kept right while this is in front.
        .task(id: Following(journey: journey.id, active: scenePhase == .active && trip == nil)) {
            guard scenePhase == .active, trip == nil else { return }
            await planner.follow(journey, leaving: query.time) { [settings] in settings.tflKey }
        }
    }

    private func page(now: Date) -> some View {
        let plan = trip == nil ? planner.plan(journey, leaving: query.time, at: now, comparing: true) : nil
        let notRunning = trip == nil ? Self.notRunning(journey, boards: boards, now: now) : nil
        return VStack(spacing: 0) {
            // The bar, when to leave and Go stay put over the route, not on top of it: the sheet is
            // glass, and the lines' colours smeared through as they passed under. At the largest
            // sizes when to leave and Go would take the whole sheet, so they scroll with it. Go has no
            // navigation bar: when you'll arrive and End sit under the grabber, and stay there.
            if let trip {
                if typeSize.isAccessibilitySize {
                    Color.clear.frame(height: 14)
                } else {
                    LiveGuideHeader(trip: trip, onSettings: { showSettings = true }, onEnd: end)
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                        .padding(.bottom, 10)
                    Divider()
                }
            } else if let plan, !typeSize.isAccessibilitySize {
                RouteHeader(plan: plan, notRunning: notRunning, now: now, onGo: start)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 7)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let trip {
                        LiveGuide(trip: trip, onSettings: { showSettings = true }, onEnd: end)
                    } else if let plan, typeSize.isAccessibilitySize {
                        RouteHeader(plan: plan, notRunning: notRunning, now: now, onGo: start)
                    }
                    RouteSteps(query: query, journey: trip?.journey ?? journey, plan: plan, trip: trip, now: now, boardLeg: $boardLeg,
                               notRunningShown: notRunning != nil)
                    if trip == nil { RouteFoot(journey: journey, query: query) }
                }
                .padding(.horizontal, 16)
                .padding(.top, trip != nil ? 12 : 6)
                .padding(.bottom, 30)
                .animation(.snappy, value: usesColumn)
            }
            .heldUnderBar(typeSize.isAccessibilitySize)
        }
        .refreshable { await planner.refresh(journey, appKey: settings.tflKey) }
        .onChange(of: plan?.picks, initial: true) { if let plan { planner.settle(plan) } }
        .onChange(of: plan?.lost, initial: true) { if let plan { planner.settle(plan) } }
        // The map follows the bus this route is going for.
        .onChange(of: plan.map { watching($0, at: now) }, initial: true) { _, watching in
            if let watching { scene.watch(watching.watch, yours: watching.yours, reach: watching.reach) }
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
                    ShareLink(item: shareText(plan, now: now)) { Label("Share", systemImage: "square.and.arrow.up") }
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
            showRoute()
            if let leg = router.boardForPanel, router.isPane { boardLeg = leg }
            router.boardForPanel = nil
            #if DEBUG
            if Demo.startsTrip || Demo.offline, !didDemo, router.trip == nil {
                didDemo = true
                start()
            }
            #endif
        }
        .sensoryFeedback(.start, trigger: trip != nil) { _, live in live }
        // A pushed page on a phone; wide open, the picked leg's departures sit under its
        // map, beside the legs, until Go needs that half.
        .mapPanel(item: $boardLeg, id: "board", height: 340, sheetWhenFolded: false) { BoardPanel(leg: $0, journey: journey, time: query.time) }
        // Folded or turned tall the board is a page, as on a phone: keep it in view as one.
        .onChange(of: router.foldX == nil) { _, notWide in
            guard notWide, let leg = boardLeg else { return }
            boardLeg = nil
            router.path.append(.board(leg, of: journey, leaving: query.time))
        }
        // The panel closed: the map goes back from that stop to the route.
        .onChange(of: boardLeg == nil) { _, closed in if closed, trip == nil { showRoute() } }
        // Its own id: Home, still alive under the stack, has its own Settings sheet.
        .paneSheet(isPresented: $showSettings, id: "go-settings") { SettingsView() }
        .paneSheet(item: $alertDraft, id: "journey-alert") { draft in
            NavigationStack { AlertEditor(alert: draft, isNew: true) }
        }
    }

    private func showRoute() {
        if let trip { return scene.follow(trip: trip) }
        scene.showJourney(journey, to: query.destination)
        // Back from a ride's departures, which put their own stop's buses on the map.
        let watching = watching(planner.plan(journey, leaving: query.time, at: .now), at: .now)
        scene.watch(watching.watch, yours: watching.yours, reach: watching.reach)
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

    private struct Watching: Equatable {
        var watch: BusWatch?
        var yours: String?
        var reach: BusReach?
    }

    /// The bus ride the map follows: the one picked out on the page, or the next one leaving soon.
    private func watching(_ plan: PlannedTrip, at now: Date) -> Watching {
        let rides = journey.transitLegs.filter { $0.mode == .bus && TripPlanner.isSoon($0, at: now) }
        guard let ride = rides.first(where: { $0.id == scene.focusedLeg }) ?? rides.first else { return Watching() }
        return Watching(watch: planner.watch(ride), yours: plan.service(ride).flatMap { BusSnapshot.vehicle($0.id) },
                        reach: plan.ready[ride.id].map { BusReach(ready: $0, run: plan.runs[ride.id] ?? 0, now: now) })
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

    /// What Share sends at `now`: the trip as it's going, or the route as the page has it.
    private func shareText(_ plan: PlannedTrip?, now: Date) -> String {
        Self.shareText(journey, live: trip?.timeline ?? plan?.shared, destination: query.destination.name, now: now)
    }

    /// "On my way to Canary Wharf, taking the Jubilee. Arriving about 14:38." with the live arrival,
    /// or for a trip that isn't soon, when it leaves and on which day. Where the arrival would be a
    /// guess (the planned train has gone and no board says what follows), it isn't sent.
    static func shareText(_ journey: Journey, live: TripTimeline?, destination: String, now: Date, calendar: Calendar = .current) -> String {
        let timed = live?.journey ?? journey
        // The line you're taking, which may not be the one the plan had.
        let lines = journey.legs.enumerated().filter(\.element.mode.isTransit).compactMap { index, leg in
            (live?.steps[safe: index]?.service?.line).flatMap { $0.isEmpty ? nil : $0 } ?? leg.line
        }.map(LinePill.shortName)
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

    private func start() {
        // The same bus the page is going for, or the one you tapped.
        let plan = planner.plan(journey, leaving: query.time, at: .now)
        #if DEBUG
        // `-demoReplan`: canned boards and a canned planner answer, nothing fetched, early onto the Bakerloo.
        let trip = Demo.offline
            ? LiveTrip(journey: journey, query: query, location: location, departures: departures, buses: buses,
                       boards: { ReplanDemo.boards[$0.id] }, loadBoard: { _ in },
                       search: ReplanDemo.search, isOnline: { true }, store: .shared)
            : LiveTrip(journey: journey, query: query, location: location, departures: departures, buses: buses,
                       busAppKey: { [settings] in settings.tflKey },
                       search: ReplanSearch.live(settings: settings), store: .shared, picks: plan.picks, startingFrom: plan.journey)
        #else
        let trip = LiveTrip(journey: journey, query: query, location: location, departures: departures, buses: buses,
                            busAppKey: { [settings] in settings.tflKey },
                            search: ReplanSearch.live(settings: settings), store: .shared, picks: plan.picks, startingFrom: plan.journey)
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
        // At the largest text sizes Go's own rest holds no more than when you'll arrive.
        router.settle(typeSize.isAccessibilitySize ? .medium : router.goRest)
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
