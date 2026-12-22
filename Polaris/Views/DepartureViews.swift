import SwiftUI

/// The board in one line: the ones just before yours, yours, and the next few,
/// with what missing yours (or making an earlier one) does to your arrival.
struct DepartureStrip: View {
    var leg: Leg
    var state: Loadable<DepartureBoard>?
    /// When you can be at this stop at the soonest: after the ride before, for a change. With a
    /// lead-in, the time it can't be before (`Reach.notBefore`).
    var reachable: Date?
    /// Time on foot still to come before the stop, for a first ride: the walk there. Added to
    /// the later of now and `reachable` against the strip's own clock, so it moves with the minutes.
    var leadIn: TimeInterval = 0
    /// Ends with "All departures from …", for a strip that opens the board.
    var linksToBoard = true
    /// The page above already says the planned train isn't running.
    var notRunningShown = false

    var body: some View {
        switch state {
        case .loaded(let board) where !board.departures.isEmpty:
            TimelineView(.periodic(from: .now, by: 20)) { context in
                content(board, now: context.date)
            }
        case .loaded:
            Label("No departure times for this stop", systemImage: "clock.badge.questionmark")
                .font(.caption)
                .foregroundStyle(.tertiary)
        case .failed(let reason):
            Label(reason, systemImage: "antenna.radiowaves.left.and.right.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .loading, nil:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Checking departures")
            .frame(minHeight: 44, alignment: .leading)
        }
    }

    private func content(_ board: DepartureBoard, now: Date) -> some View {
        let board = board.asOf(now)
        return VStack(alignment: .leading, spacing: 6) {
            // The widest set of ticks that fits, each with its own hints, so a hint never names a
            // train the strip leaves out. At the largest text sizes two ticks are wider than the
            // column: yours alone.
            ViewThatFits(in: .horizontal) {
                window(board, now: now, Self.windows[0])
                window(board, now: now, Self.windows[1])
                window(board, now: now, Self.windows[2])
                window(board, now: now, Self.windows[3])
                window(board, now: now, Self.windows[4])
            }
            if linksToBoard {
                // The stop's name whole, on more lines at the largest sizes.
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("All departures from \(board.stopName)")
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.right").imageScale(.small)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.tint)
            }
        }
    }

    /// How many ticks before yours and after it, widest first.
    static let windows: [(before: Int, after: Int)] = [(2, 3), (1, 3), (1, 2), (0, 1), (0, 0)]

    /// The trains a window shows: around yours, or around when the ride leaves if the board hasn't it.
    func shown(_ board: DepartureBoard, before: Int, after: Int) -> [Departure] {
        let anchor = board.planned.flatMap { p in board.departures.firstIndex { $0.id == p.id } }
            ?? board.departures.firstIndex { $0.expected >= leg.departure.addingTimeInterval(-60) }
            ?? 0
        return Array(board.departures[max(0, anchor - before)..<min(board.departures.count, anchor + after + 1)])
    }

    /// The line a train is on, when it isn't the ride's: a board lists everything that reaches the
    /// stop off, so a Circle line train can sit among the Metropolitan's.
    static func lineLabel(_ departure: Departure, for leg: Leg) -> String? {
        guard let line = leg.line, Journey.normalise(departure.line) != Journey.normalise(line) else { return nil }
        return LinePill.shortName(departure.line)
    }

    /// "18:12", or "18:12 Metropolitan line" for a train on another line.
    private func train(_ departure: Departure) -> String {
        let clock = departure.expected.clock
        guard Self.lineLabel(departure, for: leg) != nil else { return clock }
        let line = departure.line
        switch departure.mode {
        case .bus, .coach: return "\(clock) \(line) bus"
        case .tube, .overground, .elizabeth, .dlr, .tram:
            return line.lowercased().hasSuffix(" line") ? "\(clock) \(line)" : "\(clock) \(line) line"
        default: return "\(clock) \(line)"
        }
    }

    private func window(_ board: DepartureBoard, now: Date, _ window: (before: Int, after: Int)) -> some View {
        let shown = shown(board, before: window.before, after: window.after)
        // Beside another line's train every tick keeps a line's room, so the times stay level.
        let mixed = shown.contains { Self.lineLabel($0, for: leg) != nil }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 4) {
                ForEach(shown) { departure in
                    // A planned train TfL says isn't running isn't yours to catch: no highlight.
                    Tick(departure: departure, caption: caption(departure, board: board, now: now),
                         isPlanned: departure.id == board.plannedID && departure.notRunning == nil,
                         isGone: !canReach(departure, at: now),
                         line: mixed ? Self.lineLabel(departure, for: leg) ?? "" : nil)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            if let line = verdict(board, now: now, shown: Set(shown.map(\.id))) {
                Text(line.text)
                    .font(.caption)
                    .foregroundStyle(line.warn ? Theme.warning : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    // The ticks decide which window fits; the hints wrap to whatever width that leaves.
                    .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func caption(_ departure: Departure, board: DepartureBoard, now: Date) -> String {
        if departure.notRunning != nil { return "not running" }
        if departure.isCancelled { return "cancelled" }
        if departure.reportedClosed != nil { return "may not run" }
        if departure.id == board.plannedID { return departure.expected < now ? "gone" : "yours" }
        if departure.expected < now { return "gone" }
        let difference = board.arrivalDifference(departure)
            ?? departure.expected.timeIntervalSince(leg.departure)
        return abs(difference) < 30 ? "same" : difference.signedMinutesText
    }

    /// A train you can be at the stop for: one leaving after you get there, not the second you do.
    /// One you can't is dimmed, though yours keeps its highlight and says "yours" until it has left.
    func canReach(_ departure: Departure, at now: Date) -> Bool {
        departure.expected > soonest(now)
    }

    /// Another train against yours at the stop off: "7 min later", "2 min sooner", or within half
    /// a minute "at the same time". Never "0 min" and never a minus sign.
    static func compared(_ seconds: TimeInterval) -> String {
        guard abs(seconds) >= 30 else { return "at the same time" }
        let minutes = Int((abs(seconds) / 60).rounded())
        return seconds > 0 ? "\(minutes) min later" : "\(minutes) min sooner"
    }

    /// When you can be at the stop at the soonest, as of `now`.
    private func soonest(_ now: Date) -> Date {
        Reach(notBefore: reachable, leadIn: leadIn).earliest(at: now)
    }

    /// The cost of missing it, or the reward for running.
    /// - Parameter shown: the trains the strip shows (nil: all of them). A hint names only these;
    ///   about one it leaves out it says what it costs without a time, or nothing.
    func verdict(_ board: DepartureBoard, now: Date, shown: Set<String>? = nil) -> (text: String, warn: Bool)? {
        let board = board.asOf(now)
        guard let planned = board.planned else { return nil }
        let there = leg.toName.isEmpty ? "there" : leg.toName
        let isShown = { (departure: Departure) in shown?.contains(departure.id) ?? true }
        // Struck through and captioned "not running"; the reason is said once, above when the page
        // shows it, otherwise here.
        if let reason = planned.notRunning {
            return notRunningShown ? nil : ("Your \(planned.scheduled.clock) isn't running. \(reason)", true)
        }
        // TfL said so a while ago: worth checking, not certain.
        if let checked = planned.reportedClosed {
            return ("TfL said at \(checked.clock) that your \(planned.scheduled.clock) wasn't running. Check before you go.", true)
        }
        if planned.isCancelled {
            if let next = board.nextAfterPlanned, isShown(next) {
                return ("Your \(planned.scheduled.clock) is cancelled. The next is the \(train(next)).", true)
            }
            return ("Your \(planned.scheduled.clock) is cancelled.", true)
        }
        // Yours has left, or leaves before you can be at the stop: say so first, then the next
        // you can catch. Missing it is no longer a choice, so nothing about missing it.
        let earliest = soonest(now)
        if !canReach(planned, at: now) {
            let lead = planned.expected < now ? "Your \(planned.expected.clock) has gone."
                : "You can't get to your \(planned.expected.clock) in time."
            guard let next = board.nextAfterPlanned(from: earliest), let cost = board.arrivalDifference(next) else {
                return (lead, true)
            }
            let which = isShown(next) ? "The \(train(next))" : "The next you can catch"
            return ("\(lead) \(which) gets you there \(Self.compared(cost)).", true)
        }
        var parts: [String] = []
        // The route says one time and the board shows yours at another (sources round, or the live
        // time moved): say they're the same train, unless being late already says why.
        let routeTime = leg.departure.clock
        if planned.expected.clock != routeTime, !(planned.isLate && planned.scheduled.clock == routeTime) {
            parts.append("Your \(routeTime) shows here as \(planned.expected.clock).")
        }
        if planned.isLate { parts.append("Running \(Int(planned.delay / 60)) min late.") }
        if let earlier = board.earlierThanPlanned(after: soonest(now)), isShown(earlier),
           let gain = board.arrivalDifference(earlier), gain < -30 {
            parts.append("Make the \(train(earlier)) and you reach \(there) \(Int((-gain / 60).rounded())) min sooner.")
        }
        if let next = board.nextAfterPlanned, let cost = board.arrivalDifference(next) {
            if abs(cost) < 30 {
                parts.append(isShown(next) ? "Miss it and the \(train(next)) gets you there at the same time."
                    : "Miss it and you still reach \(there) at the same time.")
            } else if cost < 0 {
                // Leaving after yours, it goes a quicker way: missing yours costs nothing.
                parts.append(isShown(next) ? "The \(train(next)) leaves later but gets you there \(Self.compared(cost))."
                    : "A later train gets you there \(Self.compared(cost)).")
            } else {
                parts.append(isShown(next) ? "Miss it and the \(train(next)) gets you there \(Self.compared(cost))."
                    : "Miss it and you reach \(there) \(Self.compared(cost)).")
            }
        }
        return parts.isEmpty ? nil : (parts.joined(separator: " "), planned.isLate)
    }
}

extension DepartureStrip {
    /// A strip that knows when you can be at the stop (`Reach.forRide`).
    init(leg: Leg, state: Loadable<DepartureBoard>?, reach: Reach, linksToBoard: Bool = true, notRunningShown: Bool = false) {
        self.init(leg: leg, state: state, reachable: reach.notBefore, leadIn: reach.leadIn,
                  linksToBoard: linksToBoard, notRunningShown: notRunningShown)
    }
}

/// One departure in the strip: its time and what it means against yours. Plain text, as Maps
/// lists departures; yours sits in a wash of the tint.
private struct Tick: View {
    var departure: Departure
    var caption: String
    var isPlanned: Bool
    var isGone: Bool
    /// Another line's name above the time; empty to keep the row beside one; nil when every tick
    /// shown is on the ride's line.
    var line: String? = nil
    @ScaledMetric(relativeTo: .footnote) private var width = 44
    @ScaledMetric(relativeTo: .footnote) private var height = 40
    @ScaledMetric(relativeTo: .caption2) private var dot = 6

    var body: some View {
        VStack(spacing: 1) {
            if let line {
                HStack(spacing: 3) {
                    Circle().fill(departure.lineColor.map(Color.init) ?? .gray).frame(width: dot, height: dot)
                    Text(line).lineLimit(1)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                // The empty row only keeps the times level.
                .opacity(line.isEmpty ? 0 : 1)
                .accessibilityHidden(line.isEmpty)
            }
            Text(departure.expected.clock)
                .font(.footnote.weight(isPlanned ? .bold : .medium))
                .monospacedDigit()
                .strikethrough(departure.isCancelled)
                .foregroundStyle(departure.isLate || departure.isCancelled ? Theme.warning : isPlanned ? Theme.tint : Theme.ink)
            Text(caption)
                .font(.caption2.weight(isPlanned ? .semibold : .regular))
                .foregroundStyle(isPlanned ? AnyShapeStyle(Theme.tint) : AnyShapeStyle(.secondary))
        }
        .padding(.horizontal, line?.isEmpty == false ? 4 : 0)
        .frame(minWidth: width, minHeight: height)
        .background {
            if isPlanned { RoundedRectangle(cornerRadius: 9).fill(Theme.tint.opacity(0.14)) }
        }
        .opacity(isGone && !isPlanned ? 0.7 : 1)
        .accessibilityElement(children: .combine)
    }
}

/// Every departure for one ride: everything that also stops where the journey gets off, yours
/// marked. A tap takes another, and the route goes with it.
struct BoardSheet: View {
    let leg: Leg
    let journey: Journey
    let time: TimeMode

    @Environment(DepartureStore.self) private var departures
    @Environment(TripPlanner.self) private var planner
    @Environment(MapScene.self) private var scene
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose

    private var trip: LiveTrip? { router.trip?.journey.legs.contains { $0.id == leg.id } == true ? router.trip : nil }

    private struct Shown {
        var board: DepartureBoard?
        /// When you can be at the stop at the soonest.
        var ready: Date?
        /// What each would do to when you get there, and when that is with yours.
        var differences: [String: TimeInterval] = [:]
        var arrival: Date?
    }

    private func shown(at now: Date) -> Shown {
        if let trip { return Shown(board: trip.board(for: leg)?.asOf(now)) }
        let plan = planner.plan(journey, leaving: time, at: now, comparing: true)
        return Shown(board: plan.board(leg), ready: plan.ready[leg.id], differences: plan.differences[leg.id] ?? [:],
                     arrival: plan.hasPassed || plan.differences[leg.id]?.isEmpty ?? true ? nil : plan.journey.arrival)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { context in
            let shown = shown(at: context.date)
            list(shown, now: context.date)
                // The stop's own name is the title, so the list starts at the top of the page.
                .navigationTitle(StopName.short(shown.board?.stopName ?? leg.fromName))
                .navigationSubtitle(shared(by: shown, now: context.date).heading ?? "Calling at \(StopName.short(leg.toName))")
                .onChange(of: watching(shown.board), initial: true) { _, watching in
                    if trip == nil { scene.watch(watching.watch, yours: watching.yours) }
                }
        }
        .lowRestBar()
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase == .active && trip == nil) {
            guard scenePhase == .active else { return }
            guard trip == nil else { return await departures.load(leg) }
            await planner.follow(journey, leaving: time, showing: leg) { [settings] in settings.tflKey }
        }
        .refreshable {
            if trip == nil { await planner.refresh(journey, appKey: settings.tflKey) } else { await departures.load(leg, force: true) }
        }
        .onAppear { scene.showBoarding(leg) }
    }

    /// What every departure listed has in common is said once, over the list, and left off its rows.
    struct Shared: Equatable {
        /// "73 or 476 to Stoke Newington", where they all go to the same place.
        var heading: String?
        /// Every line listed, one of each.
        var lines: [Departure]
        var isOneLine: Bool { lines.count == 1 }
        var isOnePlatform: Bool

        init(_ departures: [Departure]) {
            let lines = departures.map(\.line).uniqued()
            let ends = Set(departures.map(\.headsign))
            self.lines = lines.compactMap { line in departures.first { $0.line == line } }
            isOnePlatform = Set(departures.map(\.platform)).count == 1
            // Named only when each says when it gets there: a row with nothing but a time is no use.
            if departures.count > 1, ends.count == 1, let end = ends.first, !end.isEmpty, lines.count <= 3, departures.allSatisfy({ $0.arrivalThere != nil }) {
                heading = "\(lines.formatted(.list(type: .or))) to \(StopName.short(end))"
            }
        }
    }

    private func shared(by shown: Shown, now: Date) -> Shared {
        Shared(shown.board.map { Self.listed($0, now: now) } ?? [])
    }

    private struct Watching: Equatable {
        var watch: BusWatch?
        var yours: String?
    }

    private func watching(_ board: DepartureBoard?) -> Watching {
        Watching(watch: TripPlanner.isSoon(leg, at: .now) ? planner.watch(leg) : nil,
                 yours: board?.planned.flatMap { BusSnapshot.vehicle($0.id) })
    }

    private func list(_ shown: Shown, now: Date) -> some View {
        let board = shown.board
        let open = board.map { Self.listed($0, now: now) } ?? []
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let board, !open.isEmpty {
                        ForEach(board.alerts) { AlertLine(alert: $0).padding(.horizontal, 4) }
                        rows(open, of: board, shown: shown, now: now)
                    } else {
                        switch departures.board(leg) {
                        case .loading, nil: ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                        case .failed(let reason): note(reason)
                        case .loaded: note("Nothing stops at \(leg.toName) from here around \(leg.departure.clock).")
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 30)
            }
            .onChange(of: open.isEmpty, initial: true) { _, isEmpty in
                if !isEmpty, let id = board?.plannedID { reader.scrollTo(id, anchor: .center) }
            }
        }
        .scrollIndicators(.hidden)
    }

    /// The last couple that have gone, to see what you missed, then everything to come.
    static func listed(_ board: DepartureBoard, now: Date) -> [Departure] {
        let gone = board.departures.prefix { $0.hasGone(at: now) }.count
        return Array(board.departures.dropFirst(max(0, gone - 2)))
    }

    private func rows(_ open: [Departure], of board: DepartureBoard, shown: Shown, now: Date) -> some View {
        let common = Shared(open)
        return VStack(spacing: 0) {
            ForEach(Array(open.enumerated()), id: \.element.id) { index, departure in
                let isYours = departure.id == board.plannedID && departure.notRunning == nil
                if index > 0 { RowDivider() }
                Button { take(departure, isYours: isYours) } label: {
                    BoardRow(departure: departure, isPlanned: isYours, now: now,
                             // Of the whole route, as the arrival beside it is; at the stop off where that's all there is.
                             difference: isYours ? nil : shown.differences[departure.id] ?? (shown.arrival == nil ? board.shownDifference(departure) : nil),
                             isTooSoon: shown.ready.map { departure.isTooSoon(for: leg, ready: $0) } ?? false,
                             destination: StopName.short(leg.toName), shared: common, arrival: arrival(on: departure, isYours: isYours, shown),
                             platform: common.isOnePlatform ? nil : departure.platform.map { leg.standing(at: $0) })
                }
                .buttonStyle(.plain)
                .disabled(departure.isCancelled || departure.notRunning != nil || departure.hasGone(at: now))
                .accessibilityAddTraits(isYours ? .isSelected : [])
                .accessibilityHint(isYours || departure.hasGone(at: now) ? "" : "Takes this one")
                .id(departure.id)
            }
        }
        .surface()
    }

    /// When you'd be at the end of the whole route on it, where that's worked out: what the page's
    /// own arrival would become. Otherwise each says when it reaches the stop off.
    private func arrival(on departure: Departure, isYours: Bool, _ shown: Shown) -> BoardRow.Arrival {
        guard let arrival = shown.arrival else { return .stopOff }
        return .there(isYours ? arrival : shown.differences[departure.id].map(arrival.addingTimeInterval))
    }

    /// Takes it, then back to the route, where the times have moved to suit. In a panel beside the
    /// route both are on show, so it stays.
    private func take(_ departure: Departure, isYours: Bool) {
        if !isYours {
            if let trip { trip.pick(departure, for: leg) } else { planner.take(departure, for: leg, of: journey, leaving: time) }
        }
        if paneClose == nil { dismiss() }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .surface()
    }
}

/// Lines up with a row's words, past its time.
private struct RowDivider: View {
    @ScaledMetric(relativeTo: .body) private var time = 50
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View { Divider().padding(.leading, typeSize.isAccessibilitySize ? 12 : time + 24) }
}

/// The board as a panel on the map half, wide open on a Duo.
struct BoardPanel: View {
    let leg: Leg
    let journey: Journey
    let time: TimeMode
    @Environment(\.paneClose) private var paneClose

    var body: some View {
        NavigationStack {
            BoardSheet(leg: leg, journey: journey, time: time)
                .environment(\.boardIsNarrow, true)
                // In a panel this small rows showed through a soft-edged title bar: make it solid.
                .toolbarBackground(Theme.paper, for: .navigationBar)
                .toolbarBackgroundVisibility(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Close", systemImage: "xmark", role: .close) { paneClose?.run() }
                    }
                }
        }
    }
}

extension EnvironmentValues {
    /// Set where a board sits in less width than its window gives (a panel on the map half).
    @Entry var boardIsNarrow = false
}

private struct BoardRow: View {
    var departure: Departure
    var isPlanned: Bool
    var now: Date
    var difference: TimeInterval?
    /// It leaves before you can be at the stop.
    var isTooSoon = false
    var destination: String
    var shared: BoardSheet.Shared
    enum Arrival {
        /// At the end of the route; nil where that isn't known, or you can't take this one.
        case there(Date?)
        /// At the stop this ride gets off at.
        case stopOff
    }
    var arrival = Arrival.stopOff
    /// Where to stand, when that differs between them.
    var platform: String?
    @Environment(Router.self) private var router
    @Environment(\.boardIsNarrow) private var boardIsNarrow
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var timeWidth = 50

    /// Under 400 pt for its row: the window is narrow, or the board is in a panel.
    private var isNarrow: Bool { router.isNarrow || boardIsNarrow }

    private var isGone: Bool { departure.expected < now }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize { stacked } else { row }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: shared.heading == nil ? 60 : 52)
        .background {
            if isPlanned { RoundedRectangle(cornerRadius: 12).fill(Theme.tint.opacity(0.12)).padding(3) }
        }
        .opacity((isGone || isTooSoon) && !isPlanned ? 0.5 : 1)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// At the largest sizes a row is wider than the screen side by side: one thing under another,
    /// each wrapping to the width, with when it leaves and how long until then first.
    private var stacked: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    clock
                    Spacer(minLength: 8)
                    wait(alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 2) {
                    clock
                    wait(alignment: .leading)
                }
            }
            if !(shared.heading != nil && shared.isOneLine) { pill }
            if shared.heading == nil { headsign.fixedSize(horizontal: false, vertical: true) }
            Text(detail(naming: false))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    private var clock: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(departure.expected.clock)
                .font(.body.weight(.semibold))
                .monospacedDigit()
                .strikethrough(departure.isCancelled)
                .foregroundStyle(departure.isLate || departure.isCancelled ? Theme.warning : Theme.ink)
            if departure.isLate {
                Text(departure.scheduled.clock).font(.caption).monospacedDigit().strikethrough().foregroundStyle(.secondary)
            }
        }
    }

    /// How long until it goes, and "Yours" or what it does to your arrival.
    private func wait(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            HStack(spacing: 3) {
                if departure.isRealtime { LiveDot() }
                Text(status)
                    .font(.subheadline.weight(isPlanned ? .bold : .medium))
                    .monospacedDigit()
                    .foregroundStyle(departure.isCancelled ? Theme.warning : Theme.ink)
            }
            if isPlanned {
                Text("Yours").font(.caption.weight(.semibold)).foregroundStyle(Theme.tint)
            } else if isTooSoon, !isGone, departure.notRunning == nil, !departure.isCancelled {
                Text("Too soon").font(.caption).foregroundStyle(.secondary)
            } else if let difference, !departure.isCancelled {
                Text(DepartureChoices.change(difference)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var row: some View {
        HStack(alignment: .center, spacing: isNarrow ? 8 : 12) {
            clock
                .frame(width: timeWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                if shared.heading != nil {
                    HStack(spacing: 8) {
                        if !shared.isOneLine {
                            // As wide as the widest, so the times after them line up.
                            ZStack(alignment: .leading) {
                                ForEach(shared.lines) { Self.pill($0).fixedSize().hidden() }
                                pill.fixedSize()
                            }
                        }
                        Text(detail(naming: false)).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.85)
                    }
                } else if isNarrow {
                    // Narrow, the line's name and the headsign stay whole: side by side when they
                    // fit, the headsign under the line when they don't.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            pill.fixedSize()
                            headsign.lineLimit(1).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            pill.fixedSize()
                            headsign.lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        pill
                        headsign.lineLimit(1)
                    }
                }
                // The stop off by name where it fits on the line, otherwise just when it gets there,
                // on a second line if need be: the page's heading names the stop, and a cut-off
                // platform helps nobody.
                if shared.heading == nil {
                    ViewThatFits(in: .horizontal) {
                        if !isNarrow { Text(detail(naming: true)).lineLimit(1) }
                        Text(detail(naming: false)).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 6)
            wait(alignment: .trailing)
        }
        // A row that runs to three lines in a narrow panel keeps clear of the rule above it and of
        // the highlight on yours; a two-line row is still the 60 pt minimum.
        .padding(.vertical, 6)
    }

    private var pill: LinePill { Self.pill(departure) }

    private static func pill(_ departure: Departure) -> LinePill {
        LinePill(mode: departure.mode, line: departure.line, color: departure.lineColor, compact: true)
    }

    private var headsign: some View {
        Text(departure.headsign.isEmpty ? departure.line : StopName.short(departure.headsign))
            .font(.subheadline.weight(.medium))
    }

    private func detail(naming: Bool) -> String {
        var parts: [String] = []
        switch arrival {
        case .there(let date): if let date { parts.append("Arrive \(date.clock)") }
        case .stopOff: if let there = departure.arrivalThere { parts.append(naming ? "\(destination) \(there.clock)" : "Arrives \(there.clock)") }
        }
        if let platform { parts.append(platform) }
        return parts.joined(separator: " · ")
    }

    private var status: String {
        if departure.notRunning != nil { return "Not running" }
        if departure.isCancelled { return "Cancelled" }
        if departure.reportedClosed != nil { return "May not run" }
        let minutes = Int(departure.expected.timeIntervalSince(now) / 60)
        if isGone { return "Gone" }
        if minutes < 1 { return "Now" }
        return minutes < 60 ? "\(minutes) min" : departure.expected.clock
    }
}
