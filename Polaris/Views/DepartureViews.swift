import SwiftUI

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
        /// When you can be at the stop at the soonest, and how much sooner at a run.
        var ready: Date?
        var run: TimeInterval = 0
        /// What each would do to when you get there, and when that is with yours.
        var differences: [String: TimeInterval] = [:]
        /// Nil where the whole route's arrival isn't worked out: each says when it gets to the stop off.
        var arrival: Date?
    }

    private func shown(at now: Date) -> Shown {
        if let trip {
            let differences = trip.differences(for: leg)
            return Shown(board: trip.board(for: leg)?.asOf(now), ready: trip.ready(for: leg), run: trip.run(to: leg), differences: differences,
                         arrival: differences.isEmpty ? nil : trip.timeline.arrival)
        }
        let plan = planner.plan(journey, leaving: time, at: now, comparing: true)
        return Shown(board: plan.board(leg), ready: plan.ready[leg.id], run: plan.runs[leg.id] ?? 0, differences: plan.differences[leg.id] ?? [:],
                     arrival: plan.needsAnother || plan.differences[leg.id]?.isEmpty ?? true ? nil : plan.journey.arrival)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { context in
            let shown = shown(at: context.date)
            list(shown, now: context.date)
                // The stop's own name is the title, so the list starts at the top of the page.
                .navigationTitle(StopName.short(shown.board?.stopName ?? leg.fromName))
                .navigationSubtitle(shared(by: shown, now: context.date).heading ?? "Calling at \(StopName.short(leg.toName))")
                // A train's departures leave the buses you're waiting for on the map.
                .onChange(of: watching(shown, now: context.date), initial: true) { _, watching in
                    if trip == nil, leg.mode == .bus { scene.watch(watching.watch, yours: watching.yours, reach: watching.reach) }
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
        // During Go the map is following you.
        .onAppear { if trip == nil { scene.showBoarding(leg) } }
        // Opened out wide, this page is the panel beside its route. During Go it stays a page: the map
        // half has the way to go.
        .onChange(of: router.isPane) { _, isPane in
            guard isPane, trip == nil, paneClose == nil, case .board? = router.path.last else { return }
            router.boardForPanel = leg
            router.path.removeLast()
        }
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
        var reach: BusReach?
    }

    private func watching(_ shown: Shown, now: Date) -> Watching {
        Watching(watch: TripPlanner.isSoon(leg, at: now) ? planner.watch(leg) : nil,
                 yours: shown.board?.planned.flatMap { BusSnapshot.vehicle($0.id) },
                 reach: shown.ready.map { BusReach(ready: $0, run: shown.run, now: now) })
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
                        case .loaded: note("Nothing stops at \(StopName.short(leg.toName)) from here around \(leg.departure.clock).")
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
        .heldUnderBar()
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
                let isYours = departure.id == board.plannedID && departure.notRunning == nil && !departure.isCancelled
                if index > 0 { RowDivider() }
                Button { take(departure, isYours: isYours) } label: {
                    BoardRow(departure: departure, isPlanned: isYours, now: now,
                             // Of the whole route, as the arrival beside it is; at the stop off where that's all there is.
                             // With a ride after this one, that says nothing about when you get there.
                             difference: isYours ? nil : shown.differences[departure.id]
                                 ?? (shown.arrival == nil && journey.transitLegs.last?.id == leg.id ? board.shownDifference(departure) : nil),
                             isTooSoon: shown.ready.map { departure.isTooSoon(for: leg, ready: $0, run: shown.run) } ?? false,
                             needsRun: shown.ready.map { departure.needsRun(for: leg, ready: $0, now: now) } ?? false,
                             destination: StopName.short(leg.toName), shared: common, arrival: arrival(on: departure, isYours: isYours, shown),
                             platform: common.isOnePlatform ? nil : departure.platform.map { leg.standing(at: $0) })
                }
                .buttonStyle(SteadyButtonStyle())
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
        if isYours { return .there(arrival) }
        // Too soon to take, or past what the rides after it cover.
        return .there(shown.differences[departure.id].map(arrival.addingTimeInterval))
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
                // Another ride's departures, straight from this one's: its own stop, buses and refreshes.
                .id(leg.id)
                .environment(\.boardIsNarrow, true)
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
    /// It leaves before you can be at the stop, even at a run.
    var isTooSoon = false
    /// Walking, you'd be there after it.
    var needsRun = false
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

    private var isGone: Bool { departure.hasGone(at: now) }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize { stacked } else { row }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: shared.heading == nil ? 60 : 52)
        .background {
            if isPlanned { RoundedRectangle(cornerRadius: 12).fill(Theme.tint.opacity(0.12)).padding(3) }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// Gone, or you can't be there for it: further back than the ones you can take.
    private var isOut: Bool { (isGone || isTooSoon) && !isPlanned }

    /// At the largest sizes a row is wider than the screen side by side: one thing under another,
    /// each wrapping to the width, with when it leaves and how long until then first.
    private var stacked: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    clock.fixedSize()
                    Spacer(minLength: 8)
                    wait(alignment: .trailing).fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    clock
                    wait(alignment: .leading)
                }
            }
            if !(shared.heading != nil && shared.isOneLine) { pill }
            if shared.heading == nil { headsign.fixedSize(horizontal: false, vertical: true) }
            let detail = detail(naming: false)
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Theme.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    private var clock: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(departure.expected.clock)
                .font(.body.weight(isOut ? .regular : .semibold))
                .monospacedDigit()
                .strikethrough(departure.isCancelled)
                .foregroundStyle(departure.isCancelled || departure.isLate && !isOut ? Theme.warning : isOut ? Theme.quiet : Theme.ink)
            if departure.isLate {
                Text(departure.scheduled.clock).font(.caption).monospacedDigit().strikethrough().foregroundStyle(Theme.quiet)
                    .accessibilityLabel("was \(departure.scheduled.clock)")
            }
        }
    }

    /// How long until it goes, and "Yours" or what it does to your arrival.
    private func wait(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            HStack(spacing: 3) {
                if departure.isRealtime, !isOut { LiveDot() }
                Text(status)
                    .font(.subheadline.weight(isPlanned ? .bold : isOut ? .regular : .medium))
                    .monospacedDigit()
                    .foregroundStyle(departure.isCancelled ? Theme.warning : isOut ? Theme.quiet : Theme.ink)
            }
            if isPlanned {
                Text("Yours").font(.caption.weight(.semibold)).foregroundStyle(Theme.ink)
            } else if isTooSoon, !isGone, departure.notRunning == nil, !departure.isCancelled {
                Text("Too soon").font(.caption).foregroundStyle(Theme.quiet)
            } else if departure.isCancelled {
                EmptyView()
            } else if needsRun, !isGone {
                RunLabel(text: difference.map(DepartureChoices.change) ?? "run")
                    .font(.caption)
                    .accessibilityLabel([difference.map { DepartureChoices.spokenChange(DepartureChoices.change($0)) }, "if you run"].compactMap { $0 }.joined(separator: ", "))
            } else if let difference {
                Text(DepartureChoices.change(difference)).font(.caption).foregroundStyle(Theme.quiet)
                    .accessibilityLabel(DepartureChoices.spokenChange(DepartureChoices.change(difference)))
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
                        Text(detail(naming: false)).font(.subheadline).monospacedDigit().foregroundStyle(Theme.quiet)
                            .fixedSize(horizontal: false, vertical: true)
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
                    .foregroundStyle(Theme.quiet)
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
        case .there(let date?): parts.append("Arrive \(date.clock)")
        // Nothing says when you'd be at the end of it: when it gets to its own stop, by name.
        case .there(nil): if let there = departure.arrivalThere, !isOut { parts.append("\(destination) \(there.clock)") }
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
