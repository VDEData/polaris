import SwiftUI

/// The route as one line down the page: each place a stop on it, and between them the walks and
/// the rides, each ride with the departures around yours. Before Go it follows the plan as it
/// stands (`PlannedTrip`); during Go, the trip.
struct RouteSteps: View {
    let query: JourneyQuery
    /// Its legs, as planned or, during Go after a switch, the new way.
    let journey: Journey
    var plan: PlannedTrip?
    var trip: LiveTrip?
    var now: Date
    /// Wide open on a Duo: the ride whose departures are on the map half.
    @Binding var boardLeg: Leg?
    /// The header above says why a ride isn't running.
    var notRunningShown = false

    @Environment(MapScene.self) private var scene
    @Environment(Router.self) private var router
    @Environment(TripPlanner.self) private var planner
    @State private var confirmJump: (index: Int, leg: Leg)?

    private var timed: Journey { trip?.timeline.journey ?? plan?.journey ?? journey }
    private var inTrip: Bool { trip.map { !$0.arrived && !$0.abandoned } ?? false }

    var body: some View {
        let timed = timed
        let shown = journey.steps
        VStack(alignment: .leading, spacing: 0) {
            ForEach(shown.map { (index: $0, leg: journey.legs[$0]) }, id: \.leg.id) { index, leg in
                RouteStep(step: step(index, leg, timed: timed), now: now, inTrip: inTrip, notRunningShown: notRunningShown,
                          onSelect: { select(index, leg) },
                          onShow: { scene.focus(leg) },
                          onPick: { pick($0, for: leg) },
                          onAll: { showAll(leg) })
            }
            RouteEnd(name: query.destination.name, arrival: timed.arrival, previous: shown.last.map { journey.legs[$0] }, arrived: trip?.arrived == true)
        }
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

    // MARK: What each step says

    private func step(_ index: Int, _ leg: Leg, timed: Journey) -> RouteStep.Step {
        let previous = journey.steps.last { $0 < index }.map { journey.legs[$0] }
        var step = RouteStep.Step(leg: leg, previous: previous, place: Self.place(index, of: journey, origin: query.origin.name),
                                  departure: timed.legs[index].departure, arrival: timed.legs[index].arrival,
                                  state: state(index), notices: journey.notices.filter { $0.leg == leg.id })
        step.freeAt = index > 0 ? timed.legs[index - 1].arrival : timed.legs[index].departure
        step.isChange = Self.isInside(leg) && previous != nil && index + 1 < journey.legs.count
        // Going for an earlier bus than the plan's, the walk to it sets off earlier too.
        if !leg.mode.isTransit, step.state != .done, let ride = timed.legs[safe: index + 1], ride.mode.isTransit,
           ride.departure < step.arrival {
            step.departure = min(step.departure, ride.departure.addingTimeInterval(-leg.duration))
        }
        // Part of the way there already: the times are for what's left of it.
        if trip == nil, let ride = journey.legs.firstIndex(where: \.mode.isTransit), index < ride {
            step.walkLeft = step.arrival.timeIntervalSince(step.departure)
            step.walkTo = journey.legs[ride].mode
        }
        guard leg.mode.isTransit else { return step }
        if let trip {
            step.board = trip.board(for: leg)
            step.platform = trip.platform(for: leg) ?? leg.platform
            step.reach = trip.reach(for: leg)
            step.standBy = trip.standBy(for: leg) ?? now
            step.differences = trip.differences(for: leg)
            step.hasTimesAbove = trip.departuresAhead?.ride.id == leg.id
            step.isAboard = trip.legIndex == index && !trip.isWaiting && !trip.missedRide
        } else if let plan {
            step.board = plan.board(leg)
            step.reach = plan.reach(for: leg, at: now)
            step.standBy = plan.standBy(for: leg) ?? now
            step.differences = plan.differences[leg.id]
            step.lost = planner.lost[leg.id]
        }
        step.service = step.board?.planned
        step.isNearer = step.service?.stop.map { journey.walkOn(to: $0, for: index) < 0 } ?? false
        if trip == nil { step.platform = step.service?.platform ?? leg.platform }
        step.bus = planner.bus(step.service, for: leg, at: now)
        step.liveState = trip == nil ? planner.liveState(leg, at: now) : nil
        return step
    }

    /// The name over a step, each place once: a change inside one station has it over the walk
    /// between platforms, not again over the train.
    static func place(_ index: Int, of journey: Journey, origin: String) -> String? {
        let leg = journey.legs[index]
        let before = journey.steps.last { $0 < index }.map { journey.legs[$0] }
        if index == 0, !leg.mode.isTransit { return origin }
        if let before, leg.mode.isTransit, isInside(before),
           NetworkStatus.stationKey(before.fromName) == NetworkStatus.stationKey(leg.fromName) { return nil }
        return leg.fromName.isEmpty ? "Start" : StopName.short(leg.fromName)
    }

    /// A walk that ends at the station it starts from: a change of platforms.
    static func isInside(_ leg: Leg) -> Bool {
        !leg.mode.isTransit && !leg.fromName.isEmpty && NetworkStatus.stationKey(leg.fromName) == NetworkStatus.stationKey(leg.toName)
    }

    /// What a walk says it takes: before you go, only what's left of it, like the times either side.
    static func walkText(_ leg: Leg, isChange: Bool = false, left: TimeInterval? = nil, to ride: LegMode? = nil) -> String {
        var (duration, metres) = (leg.duration, leg.distanceMeters)
        if let left, left < leg.duration - 45 {
            guard left >= 30 else { return [.bus, .coach, .tram].contains(ride) ? "You're at the stop" : "You're at the station" }
            metres = metres.map { $0 * left / leg.duration }
            duration = left
        }
        // TfL counts the way down to the platform in the minutes and not in the metres: "7 min, 80 m".
        if let far = metres, far < duration * 0.5 { metres = nil }
        return [isChange ? "Change, \(duration.minutesText)" : "Walk \(duration.minutesText)",
                metres.flatMap { $0 > 0 ? LiveTrip.distanceText($0) : nil }].compactMap { $0 }.joined(separator: " · ")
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

    // MARK: Taps

    private func select(_ index: Int, _ leg: Leg) {
        if let trip {
            if index == trip.legIndex {
                scene.focus(leg)
            } else if !trip.arrived, !trip.abandoned {
                confirmJump = (index, leg)
            }
        } else {
            scene.focus(leg)
            router.settle(.medium)
        }
    }

    private func pick(_ departure: Departure, for leg: Leg) {
        if let trip {
            trip.pick(departure, for: leg)
        } else {
            planner.take(departure, for: leg, of: journey, leaving: query.time)
        }
    }

    /// Every departure: a page on a phone, a panel on the map half wide open. During Go that half has
    /// the way to go, so it's a page there too.
    private func showAll(_ leg: Leg) {
        if router.isPane, trip == nil { boardLeg = leg } else { router.path.append(.board(leg, of: journey, leaving: query.time)) }
    }
}

/// Where a step stands during Go: still to come, the one you're on ("Now"), or done.
enum StepState { case planned, current, done }

/// One leg: the place it starts from, then the walk or the ride.
private struct RouteStep: View {
    struct Step {
        var leg: Leg
        var previous: Leg?
        /// The name of the place it starts from; nil where the step before has said it.
        var place: String?
        var departure: Date
        var arrival: Date
        var state: StepState
        /// A walk from one ride to the next inside a station.
        var isChange = false
        /// Before you go, what's left of the walk to the first ride from where you are now.
        var walkLeft: TimeInterval?
        var walkTo: LegMode?
        var notices: [ServiceNotice]
        /// When you're at its start, so waiting counts against a bus.
        var freeAt = Date.distantPast
        var board: DepartureBoard?
        /// The departure it's going for.
        var service: Departure?
        /// Which of them you could be there for.
        var reach: BusReach?
        /// When you can be at the soonest at the stop yours leaves from.
        var standBy = Date.distantPast
        /// What each other departure would do to when you get there.
        var differences: [String: TimeInterval]?
        var platform: String?
        /// During Go, on this ride now: its departures would only say your own has gone.
        var isAboard = false
        /// The stop its departure leaves from comes before the ride's own on the walk there.
        var isNearer = false
        /// During Go, its departures are at the top of the page already.
        var hasTimesAbove = false
        var lost: PlannedTrip.Lost?
        var bus: BusSnapshot.Approach?
        var liveState: RideTimes.State?
    }

    var step: Step
    var now: Date
    var inTrip: Bool
    var notRunningShown: Bool
    var onSelect: () -> Void
    /// On the map, the page left where it is.
    var onShow: () -> Void
    var onPick: (Departure) -> Void
    var onAll: () -> Void

    @Environment(DepartureStore.self) private var departures
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The height of a stop's first line.
    @ScaledMetric(relativeTo: .subheadline) private var stopLine = 20
    @State private var showDirections = false
    @State private var showStops = false
    @State private var directions: Loadable<WalkRoute>?
    /// Walking the same stretch as a bus, for buses that crawl.
    @State private var walkInstead: TimeInterval?

    private var leg: Leg { step.leg }

    var body: some View {
        HStack(alignment: .top, spacing: RouteRail.gap) {
            RouteRail(above: step.previous, below: leg, isOrigin: step.previous == nil, isCurrent: step.state == .current,
                      hasStop: step.place != nil || leg.mode.isTransit)
            VStack(alignment: .leading, spacing: leg.mode.isTransit ? 8 : 3) {
                if leg.mode.isTransit { ride } else { walk }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The walk's own row has room under its words already.
            .padding(.bottom, leg.mode.isTransit ? 18 : 11)
        }
        .opacity(step.state == .done ? 0.6 : 1)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: The place

    @ViewBuilder private func heading(_ name: String) -> some View {
        let time = Text(step.departure.clock)
            .font(.headline)
            .monospacedDigit()
            .foregroundStyle(isLate ? Theme.warning : Theme.ink)
            .contentTransition(.numericText())
            .fixedSize()
        let title = Text(name).font(.headline).fixedSize(horizontal: false, vertical: true)
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) { title; time }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                title
                Spacer(minLength: 0)
                now(shown: step.state == .current)
                time
            }
        }
    }

    @ViewBuilder private func now(shown: Bool) -> some View {
        if shown { Text("Now").font(.subheadline.weight(.bold)).foregroundStyle(Theme.tint).fixedSize() }
    }

    private var isLate: Bool { step.service.map { $0.isLate && !$0.isTracked } ?? false }

    // MARK: Walks

    private var canGuide: Bool { leg.start != nil && leg.end != nil && leg.duration >= 60 }

    @ViewBuilder private var walk: some View {
        if let place = step.place {
            Button(action: onSelect) { heading(place).tapRoom(above: 9, below: 2) }
                .buttonStyle(.plain)
                .accessibilityHint(inTrip ? "Moves Go to this step" : "Shows this walk on the map")
        }
        let text = RouteSteps.walkText(leg, isChange: step.isChange, left: step.walkLeft, to: step.walkTo)
        if canGuide {
            Button {
                withAnimation(.snappy) { showDirections.toggle() }
                if showDirections { onShow() }
            } label: {
                disclosure(Label(text, systemImage: "figure.walk"), open: showDirections)
            }
            .buttonStyle(.plain)
            .accessibilityHint(showDirections ? "Hides the directions" : "Shows the directions")
            .task(id: showDirections) { await loadDirections() }
            if showDirections { WalkSteps(state: directions) }
        } else {
            Label(text, systemImage: "figure.walk").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func loadDirections() async {
        guard showDirections, directions?.value == nil, let start = leg.start, let end = leg.end else { return }
        directions = .loading
        do { directions = .loaded(try await WalkRouter.route(from: start, to: end)) } catch {
            directions = .failed("No walking directions here")
        }
    }

    /// A row that opens in place: what it says, and a chevron that turns.
    private func disclosure(_ content: some View, open: Bool) -> some View {
        HStack(spacing: 6) {
            content
            Image(systemName: "chevron.down")
                .font(.caption.weight(.semibold))
                .rotationEffect(.degrees(open ? 180 : 0))
                .accessibilityHidden(true)
            Spacer(minLength: 0)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(minHeight: 28)
        .tapRoom(above: 1, below: 11)
    }

    // MARK: Rides

    @ViewBuilder private var ride: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 1) {
                if let place = step.place {
                    heading(place)
                    service
                } else {
                    // The change before it has named the station: its line stands at the stop itself.
                    let time = Text(step.departure.clock).font(.headline).monospacedDigit().foregroundStyle(isLate ? Theme.warning : Theme.ink).fixedSize()
                    if typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 2) { service; time }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            service
                            Spacer(minLength: 0)
                            now(shown: step.state == .current)
                            time
                        }
                    }
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(inTrip ? "Moves Go to this step" : "Shows this ride on the map")

        LegNotices(notices: step.notices)
        if step.state != .done, !step.isAboard { times }
        stops
        walkAlternative
    }

    /// The lines you can take, the one you're going for first.
    private var lines: [(name: String, color: RGB?)] {
        var seen = Set<String>()
        let extra = step.board?.alternativeBusLines(for: leg) ?? []
        let all = [step.service.map { ($0.line, $0.lineColor ?? leg.lineColor) }, leg.line.map { ($0, leg.lineColor) }].compactMap { $0 }
            + ((leg.alternativeLines ?? []) + extra).map { ($0.line, $0.lineColor ?? leg.lineColor) }
        return all.filter { !$0.0.isEmpty && seen.insert(Journey.normalise($0.0)).inserted }.prefix(4).map { (name: $0.0, color: $0.1) }
    }

    private var direction: String? {
        let headsign = step.service.flatMap { $0.headsign.isEmpty ? nil : $0.headsign } ?? leg.headsign
        return headsign.map { $0.lowercased().hasPrefix("via") ? $0 : "to \(StopName.short($0))" }
    }

    /// Where to stand: the platform, or the stop's letter, and how far that is from the ride's own when it's another.
    private var standing: String? {
        guard step.state != .done else { return nil }
        let flag = step.platform.map { leg.standing(at: $0) }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        guard let service = step.service, let metres = service.otherStop(from: leg) else { return flag }
        let name = StopName.short(service.stopName)
        let other = flag ?? (NetworkStatus.stationKey(name) == NetworkStatus.stationKey(leg.fromName) ? "Another stop" : name)
        return "\(other), \(LiveTrip.distanceText(metres)) \(step.isNearer ? "nearer" : "further on")"
    }

    private var service: some View {
        // Where to stand is part of where you go, so it's read first, straight after the stop's name.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) { stand.fixedSize(); pills(wrap: false); Text(direction ?? "").lineLimit(1).fixedSize() }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) { stand.fixedSize(); pills(wrap: false) }
                if let direction { Text(direction).fixedSize(horizontal: false, vertical: true) }
            }
            VStack(alignment: .leading, spacing: 5) {
                stand.fixedSize(horizontal: false, vertical: true)
                pills(wrap: true)
                if let direction { Text(direction).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var stand: some View {
        if let standing { Text(standing).fontWeight(.medium).foregroundStyle(Theme.ink) }
    }

    /// - Parameter wrap: onto more lines, where they don't fit on one.
    private func pills(wrap: Bool) -> some View {
        let lines = lines
        let layout = wrap ? AnyLayout(FlowLayout()) : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            if let first = lines.first {
                LinePill(mode: leg.mode, line: first.name, color: first.color).fixedSize()
                ForEach(lines.dropFirst(), id: \.name) { line in
                    AltLinePill(line: line.name, color: line.color, outlined: true).fixedSize()
                }
            } else {
                LinePill(leg: leg).fixedSize()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(lines.isEmpty ? leg.mode.label : lines.map(\.name).formatted(.list(type: .or)))
    }

    /// Earlier and later ones, and a line about yours.
    @ViewBuilder private var times: some View {
        if step.hasTimesAbove {
            EmptyView()
        } else if let board = step.board, !board.departures.isEmpty {
            DeparturePicker(board: board, ride: leg, reach: step.reach ?? BusReach(ready: now, now: now, at: leg.stop), now: now, differences: step.differences,
                            isShared: lines.count > 1, onPick: onPick, onAll: onAll)
        } else {
            switch departures.board(leg) {
            case .loading, nil:
                DeparturePickerWaiting()
            case .failed(let reason): quiet(reason)
            case .loaded: quiet("No departure times for this stop")
            }
        }
        if !step.hasTimesAbove, let status = RideStatus.make(step.service, bus: step.bus, lost: step.lost, state: step.liveState, ready: step.standBy, now: now,
                                        notRunningShown: notRunningShown) {
            line(status)
        }
        if let alert = step.board?.alert(besides: step.notices, line: step.service?.line ?? leg.line) { AlertLine(alert: alert) }
    }

    private func quiet(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func line(_ status: RideStatus) -> some View {
        Group {
            switch status {
            case .live(let text):
                HStack(alignment: .firstTextBaseline, spacing: 5) { LiveDot(); Text(text) }
            case .onTime:
                HStack(alignment: .firstTextBaseline, spacing: 5) { LiveDot(); Text("On time").fontWeight(.medium).foregroundStyle(Theme.live) }
            case .late(let text), .warning(let text):
                Text(text).fontWeight(.medium).foregroundStyle(Theme.warning)
            case .quiet(let text):
                Text(text).foregroundStyle(.secondary)
            case .looking:
                Text("Finding live buses").foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        .contentTransition(.opacity)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var stops: some View {
        let time = step.arrival.timeIntervalSince(step.departure).minutesText
        let text = [leg.stopCount.map { "\($0) stop\($0 == 1 ? "" : "s")" }, time].compactMap { $0 }.joined(separator: " · ")
        if leg.intermediateStops.isEmpty {
            Text(text).font(.subheadline).foregroundStyle(.secondary)
                .task(id: leg.id) { await loadWalkInstead() }
        } else {
            Button {
                withAnimation(.snappy) { showStops.toggle() }
            } label: {
                disclosure(Text(text), open: showStops)
            }
            .buttonStyle(.plain)
            .accessibilityHint(showStops ? "Hides the stops" : "Shows the stops")
            .task(id: leg.id) { await loadWalkInstead() }
            if showStops {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(leg.intermediateStops.enumerated()), id: \.offset) { _, stop in
                        Text(StopName.short(stop)).font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            // Each a stop on the line beside it.
                            .overlay(alignment: .topLeading) {
                                Circle().fill(Theme.stopFill).strokeBorder(Theme.line(leg.lineColor), lineWidth: 2).frame(width: 9, height: 9)
                                    .frame(height: stopLine)
                                    .offset(x: -RouteRail.toWords - 4.5)
                                    .accessibilityHidden(true)
                            }
                    }
                }
            }
        }
    }

    /// A bus can take about as long as walking, once you've waited for it. Apple's walking time,
    /// along streets, between the stops; said only when it's close enough to choose it.
    @ViewBuilder private var walkAlternative: some View {
        if let walk = walkInstead, step.state != .done, !step.isAboard {
            let bus = step.arrival.timeIntervalSince(min(step.freeAt, step.departure))
            if walk <= bus + 5 * 60, walk <= 25 * 60 {
                Label(walk < bus - 60 ? "Quicker on foot: \(walk.minutesText)" : "Or \(walk.minutesText) on foot", systemImage: "figure.walk")
                    .font(.subheadline.weight(walk < bus - 60 ? .semibold : .regular))
                    .foregroundStyle(walk < bus - 60 ? AnyShapeStyle(Theme.ink) : AnyShapeStyle(.secondary))
            }
        }
    }

    private func loadWalkInstead() async {
        guard [.bus, .coach].contains(leg.mode), walkInstead == nil, let start = leg.start, let end = leg.end,
              start.distance(to: end) < 3_000 else { return }
        walkInstead = try? await WalkRouter.walkingTime(from: start, to: end)
    }
}

/// Where the line ends: the destination and when you're there.
private struct RouteEnd: View {
    var name: String
    var arrival: Date
    var previous: Leg?
    var arrived: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        HStack(alignment: .top, spacing: RouteRail.gap) {
            RouteRail(above: previous, below: nil, isOrigin: false, isCurrent: false, hasStop: true)
            layout {
                Text(name).font(.headline).fixedSize(horizontal: false, vertical: true)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Text(arrival.clock).font(.headline).monospacedDigit().contentTransition(.numericText()).fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(arrived ? "Arrived at \(name)" : "\(name), arrive \(arrival.clock)")
    }
}

/// A step's length of the line: the stop it starts at, the end of the step before running into it,
/// and its own colour running down to the next. A walk is dotted, a ride solid in its line's colour.
private struct RouteRail: View {
    var above: Leg?
    /// Nil at the destination, which is a star.
    var below: Leg?
    var isOrigin: Bool
    var isCurrent: Bool
    var hasStop: Bool
    /// The middle of the first line of text beside it.
    @ScaledMetric(relativeTo: .headline) private var middle = 11

    private static let width: CGFloat = 22
    static let gap: CGFloat = 14
    /// From the middle of the line to the words beside it.
    static let toWords: CGFloat = width / 2 + gap

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                piece(above).frame(height: middle)
                piece(below).frame(maxHeight: .infinity)
            }
            stop
                .frame(width: Self.width, height: Self.width)
                .offset(y: middle - Self.width / 2)
        }
        .frame(width: Self.width)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func piece(_ leg: Leg?) -> some View {
        if let leg, leg.mode.isTransit {
            Rectangle().fill(Theme.line(leg.lineColor)).frame(width: 5)
        } else if leg != nil {
            DottedLine().stroke(Theme.ink.opacity(0.4), style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [0.5, 6.5])).frame(width: 5)
        } else {
            Color.clear.frame(width: 5)
        }
    }

    /// The colour of the ride that starts or ends here.
    private var color: Color {
        [below, above].compactMap { $0 }.first(where: \.mode.isTransit).map { Theme.line($0.lineColor) } ?? .gray
    }

    @ViewBuilder private var stop: some View {
        if below == nil {
            FractalStar(size: 24).background(Circle().fill(Theme.stopFill).frame(width: 18, height: 18))
        } else if isOrigin, below?.mode.isTransit == false {
            Circle().fill(Theme.here).strokeBorder(.white, lineWidth: 3).frame(width: 17, height: 17)
                .shadow(color: .black.opacity(0.25), radius: 1.5)
        } else if hasStop {
            Circle().fill(Theme.stopFill).strokeBorder(color, lineWidth: 4).frame(width: 17, height: 17)
                .overlay { if isCurrent { Circle().strokeBorder(Theme.tint, lineWidth: 2.5).padding(-5) } }
        }
    }
}

private struct DottedLine: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY + 2))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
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
