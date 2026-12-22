import MapKit
import SwiftUI

/// A live moving bus on the map: route pill in its line's colour, directional nose pointing along
/// the road it's travelling on, subtle live halo, and ETA at your stop underneath.
struct BusMarker: View {
    var bus: BusRenderState.Bus
    var label: String?
    var isYours: Bool
    var isSelected: Bool
    /// How much it says: when it's due, its line, or a dot in the line's colour.
    var mark = BusRenderState.Mark.due(isAbove: false)
    /// Walking, you'd be at the stop after it.
    var needsRun = false
    /// Limits continuous pulse animations to stop browsing (or the rider's/selected bus) so Go
    /// mode and long bus lines don't animate 20–40 markers simultaneously.
    var allowAmbientPulse: Bool = false
    /// Passed in: map annotations don't inherit the environment.
    var scene: MapScene
    var onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shouldPulse: Bool {
        !bus.waiting && !reduceMotion && (isYours || isSelected || allowAmbientPulse)
    }

    // Scales cleanly with line number length ("9", "380", "SL11").
    private var badgeWidth: CGFloat { BusTag.width(bus.lineName) }
    private let badgeHeight = BusTag.height

    /// Its minutes, and whether they go over it: the stop, and you, are where they'd hang.
    private var minutes: (text: String, isAbove: Bool)? {
        guard let label, case .due(let isAbove) = mark else { return nil }
        return (label, isAbove)
    }

    var body: some View {
        // The bus glides along its road; what it says changes there and then, so a tag never slides
        // away from its line.
        marker.animation(nil, value: mark)
    }

    @ViewBuilder private var marker: some View {
        let fill = Theme.line(bus.color)
        let onFill: Color = (bus.color?.luminance ?? 0) < 0.6 ? .white : .black
        let highlighted = isYours || isSelected
        let rx = badgeWidth / 2 + 6
        let ry = badgeHeight / 2 + 6

        if case .aside(let offset, let start, let hasDot) = mark, let label {
            aside(label, by: offset, from: start, hasDot: hasDot, fill: fill, onFill: onFill)
        } else if mark == .dot {
            Button(action: onTap) {
                dot(fill)
                    .padding(8)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint("Focuses this bus on the map")
        } else {
            Button(action: onTap) {
                VStack(spacing: 2) {
                    ZStack {
                        if shouldPulse { BusPulse(fill: fill, width: badgeWidth, height: badgeHeight) }
                        if let heading = bus.heading {
                            let relative = heading - scene.cameraHeading
                            let rad = relative * .pi / 180
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(fill)
                                .shadow(color: .white, radius: 0.75)
                                .rotationEffect(.degrees(relative))
                                .offset(x: sin(rad) * rx, y: -cos(rad) * ry)
                        }
                        name
                        .foregroundStyle(onFill)
                        .frame(width: badgeWidth, height: badgeHeight)
                        .background(fill, in: .capsule)
                        .overlay(Capsule().strokeBorder(highlighted ? Theme.tint : .white, lineWidth: highlighted ? 2.5 : 1.5))
                        .shadow(color: .black.opacity(0.28), radius: 2.5, y: 1)
                    }
                    .frame(width: badgeWidth + 18, height: badgeHeight + 18)

                    // Constant height slot underneath the badge so ETA appearing/disappearing never shifts
                    // the vehicle marker relative to the road polyline.
                    ZStack {
                        Text("Due")
                            .font(.caption2.weight(.bold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .hidden()
                        if let minutes {
                            Text(minutes.text)
                                .font(.caption2.weight(.bold))
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize()
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                                .foregroundStyle(needsRun ? Theme.warning : Theme.ink)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Theme.surface, in: .capsule)
                                .overlay(Capsule().strokeBorder(highlighted ? Theme.tint : Theme.hairline, lineWidth: highlighted ? 1 : 0.5))
                                .shadow(color: .black.opacity(0.12), radius: 1.5, y: 0.5)
                        }
                    }
                    // Moved, not laid out again, so the bus itself stays put on the road.
                    .offset(y: minutes?.isAbove == true ? -(badgeHeight + 36) : -5)
                }
                .fixedSize()
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint("Focuses this bus on the map")
        }
    }

    private var name: some View {
        HStack(spacing: 3) {
            // The bus you'd run for, in the one place the eye already is.
            Image(systemName: needsRun ? "figure.run" : "bus.fill")
                .font(.system(size: 10, weight: .bold))
            if !bus.lineName.isEmpty {
                Text(bus.lineName)
                    .font(.system(size: 11, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
    }

    private func dot(_ fill: Color) -> some View {
        Circle()
            .fill(fill)
            .strokeBorder(.white, lineWidth: 1.5)
            .frame(width: 13, height: 13)
            .shadow(color: .black.opacity(0.28), radius: 1.5, y: 0.5)
    }

    /// Its line and minutes beside the road, on a line from where it is.
    private func aside(_ label: String, by offset: CGSize, from start: CGSize, hasDot: Bool, fill: Color, onFill: Color) -> some View {
        let size = CGSize(width: BusTag.asideWidth(bus.lineName), height: BusTag.asideHeight)
        // About the bus, so the bus stays at its middle, and all of it inside, so a tap on the tag lands.
        let whole = CGSize(width: 2 * abs(offset.width) + size.width + 8, height: 2 * abs(offset.height) + size.height + 8)
        let lead = Path { path in
            path.move(to: CGPoint(x: whole.width / 2 + start.width, y: whole.height / 2 + start.height))
            path.addLine(to: CGPoint(x: whole.width / 2 + offset.width, y: whole.height / 2 + offset.height))
        }
        return ZStack {
            lead.stroke(Theme.surface, style: StrokeStyle(lineWidth: 3.5, lineCap: .round)).allowsHitTesting(false)
            lead.stroke(fill, style: StrokeStyle(lineWidth: 1.5, lineCap: .round)).allowsHitTesting(false)
            if hasDot { dot(fill).allowsHitTesting(false) }
            Button(action: onTap) {
                HStack(spacing: 0) {
                    name
                        .foregroundStyle(onFill)
                        .frame(width: badgeWidth, height: size.height - 4)
                        .background(fill, in: .capsule)
                        .padding(.leading, 2)
                    Text(label)
                        .font(.system(size: 11, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(needsRun ? Theme.warning : Theme.ink)
                        .frame(maxWidth: .infinity)
                }
                .frame(width: size.width, height: size.height)
                .background(Theme.surface, in: .capsule)
                .overlay(Capsule().strokeBorder(isSelected ? Theme.tint : Theme.hairline, lineWidth: isSelected ? 2 : 0.5))
                .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .offset(offset)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint("Focuses this bus on the map")
        }
        .frame(width: whole.width, height: whole.height)
    }

    private var accessibilityText: String {
        var parts = [isYours ? "Your \(bus.lineName) bus" : "Bus \(bus.lineName)"]
        if !bus.destination.isEmpty { parts.append("to \(bus.destination)") }
        if let label { parts.append(label == "Due" ? "due now" : "in \(label)") }
        if needsRun { parts.append("if you run") }
        return parts.joined(separator: ", ")
    }
}

/// The slow halo about a bus that's live. A view of its own, so it starts again each time it comes back.
private struct BusPulse: View {
    var fill: Color
    var width: CGFloat
    var height: CGFloat
    @State private var isOut = false

    var body: some View {
        Capsule()
            .fill(fill.opacity(isOut ? 0 : 0.28))
            .frame(width: width + (isOut ? 14 : 4), height: height + (isOut ? 14 : 4))
            .onAppear {
                withAnimation(.easeOut(duration: 2.2).repeatForever(autoreverses: false)) { isOut = true }
            }
    }
}

/// Static bus route corridors on the map. Split from moving markers so sub-second motion ticks
/// never rebuild polyline coordinate arrays.
struct LiveBusRoutesLayer: MapContent {
    var render: BusRenderState

    var body: some MapContent {
        ForEach(render.polylines) { overlay in
            if overlay.coordinates.count > 1 {
                if overlay.dashed {
                    MapPolyline(coordinates: overlay.coordinates.map(\.clLocation))
                        .stroke(Theme.line(overlay.color).opacity(0.45),
                                style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round, dash: [6, 6]))
                } else {
                    MapPolyline(coordinates: overlay.coordinates.map(\.clLocation))
                        .stroke(Theme.line(overlay.color).opacity(0.4),
                                style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }
}

/// Moving live bus annotations on the map. Reads only `BusRenderState.buses` and `labelNow` so
/// motion updates stay isolated from static route corridors and sheets.
struct LiveBusMarkersLayer: MapContent {
    var render: BusRenderState
    var yours: String?
    var selected: String?
    /// A route's map: the buses you could catch for it, each saying what there's room for
    /// (`BusRenderState.marks`). A stop's own map has every bus, saying when it's due.
    var isRoute = false
    /// Which of them you could catch, on the way to one.
    var reach: BusReach?
    /// On one already.
    var isAboard = false
    var allowAmbientPulse: Bool = false
    /// Where on the screen a place is.
    var place: (Coordinate) -> CGPoint? = { _ in nil }
    /// The part of the map that shows, and what sits over it.
    var view: CGRect?
    var covered: [CGRect] = []
    /// The stop you're waiting for them at.
    var stop: Coordinate?
    /// Where you are.
    var you: Coordinate?
    var scene: MapScene
    var onSelectBus: (BusRenderState.Bus) -> Void

    private var shown: [(bus: BusRenderState.Bus, mark: BusRenderState.Mark)] {
        guard isRoute else { return render.buses.map { ($0, .due(isAbove: false)) } }
        let buses = isAboard ? BusRenderState.aboard(render.buses, yours: yours, selected: selected)
            : render.isStale ? BusRenderState.lastSeen(render.buses, yours: yours, selected: selected, drawn: scene.lastShown)
            : BusRenderState.catchable(render.buses, yours: yours, selected: selected, reach: reach)
        let points = buses.reduce(into: [String: CGPoint]()) { $0[$1.id] = place($1.coordinate) }
        let marks = BusRenderState.marks(buses, at: points, yours: yours, selected: selected, in: view, covered: covered,
                                         keepingOff: isAboard ? [] : [stop, you].compactMap { $0.flatMap(place) },
                                         before: scene.busMarks, saysDue: !isAboard)
        scene.busMarks = marks
        if !render.isStale { scene.lastShown = Set(marks.keys) }
        return buses.compactMap { bus in marks[bus.id].map { (bus, $0) } }
    }

    var body: some MapContent {
        let shown = shown
        let pulses = allowAmbientPulse && !render.isStale && shown.count <= 6
        ForEach(shown, id: \.bus.id) { bus, mark in
            Annotation("", coordinate: bus.coordinate.clLocation, anchor: .center) {
                BusMarker(
                    bus: bus,
                    label: isAboard ? nil : bus.dueAtStop.map { Self.label(due: $0, now: render.labelNow) },
                    isYours: bus.id == yours,
                    isSelected: bus.id == selected,
                    mark: mark,
                    needsRun: !isAboard && bus.dueAtStop.map { reach?.needsRun(due: $0, at: bus.stop) ?? false } ?? false,
                    allowAmbientPulse: pulses,
                    scene: scene,
                    onTap: { onSelectBus(bus) }
                )
                .opacity(render.isStale ? 0.5 : 1)
            }
            .annotationTitles(.hidden)
        }
    }

    static func label(_ approach: LiveBusStore.Approach, now: Date) -> String {
        label(due: approach.due, now: now)
    }

    static func label(due: Date, now: Date) -> String {
        let minutes = Int(due.timeIntervalSince(now) / 60)
        return minutes < 1 ? "Due" : "\(minutes) min"
    }
}

/// The next buses to your stop, in a line: "3 min, 2 stops away · then 9, 15 min", or when
/// multiple acceptable bus lines serve this leg, names each bus ("380 in 3 min · then 244 in 6 min").
struct LiveBusSummary: View {
    var watch: BusWatch
    /// Which of them you could still catch, as on the map: one that will have gone before you could
    /// run there isn't the next bus, and one you'd run for says so.
    var reach: BusReach? = nil
    /// The walk still to do, for those.
    var walkMinutes: Int? = nil
    var onTap: (() -> Void)? = nil

    @Environment(LiveBusStore.self) private var store

    var body: some View {
        if let current = store.watch, current.samePrimary(as: watch) {
            let approaching = store.approaching.filter { reach?.canCatch(due: $0.due, at: $0.stop) ?? true }
            let multi = current.isMultiLine || Set(approaching.map(\.lineID).filter { !$0.isEmpty }).count > 1
            Group {
                if let onTap, !approaching.isEmpty {
                    Button(action: onTap) { card(approaching, current: current, isMulti: multi) }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows the next buses on the map")
                } else {
                    card(approaching, current: current, isMulti: multi)
                }
            }
            // The buses glide on the map; words just change.
            .transaction { $0.animation = nil }
        }
    }

    @ViewBuilder private func card(_ approaching: [LiveBusStore.Approach], current: BusWatch, isMulti: Bool) -> some View {
        Group {
            if let first = approaching.first, store.isFresh(at: store.now) || store.problem == nil {
                HStack(spacing: 8) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            let needsRun = reach?.needsRun(due: first.due, at: first.stop) ?? false
                            if isMulti, !first.lineName.isEmpty {
                                FlowLayout(spacing: 6) {
                                    AltLinePill(line: first.lineName,
                                                color: current.allLines.first { $0.lineID == first.lineID }?.color
                                                    ?? LineColors.color(line: first.lineName, mode: .bus),
                                                compact: true)
                                    Text(Self.when(first, now: store.now).prefix(1).uppercased() + Self.when(first, now: store.now).dropFirst())
                                        .font(.subheadline.weight(.semibold))
                                    if needsRun { run }
                                }
                            } else {
                                FlowLayout(spacing: 6) {
                                    Text("Next bus \(Self.when(first, now: store.now))").font(.subheadline.weight(.semibold))
                                    if needsRun { run }
                                }
                            }
                            Text(detail(first, later: approaching.dropFirst().prefix(3).map { $0 }, current: current, isMulti: isMulti))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        LiveDot()
                    }
                    Spacer(minLength: 0)
                    if onTap != nil {
                        Image(systemName: "scope")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.tint)
                    }
                }
            } else if let problem = store.problem {
                Label(problem, systemImage: "antenna.radiowaves.left.and.right.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if store.updatedAt != nil {
                Label(store.approaching.isEmpty ? "No buses on the way to this stop right now" : "The buses coming now go before you'd be there", systemImage: "bus")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(current.isMultiLine ? "Finding \(current.allLines.map(\.lineName).joined(separator: ", ")) buses" : "Finding the buses")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .surface()
    }

    private var run: some View {
        RunLabel(text: walkMinutes.map { "Run, \($0) min walk" } ?? "Run").font(.caption.weight(.semibold))
    }

    static func when(_ approach: LiveBusStore.Approach, now: Date) -> String {
        let minutes = Int(approach.due.timeIntervalSince(now) / 60)
        return minutes < 1 ? "due now" : "in \(minutes) min"
    }

    private func stopHint(for approach: LiveBusStore.Approach, in current: BusWatch) -> String? {
        guard current.isMultiLine, approach.lineID != current.lineID else { return nil }
        let far = approach.stopCoordinate.map { $0.distance(to: current.from) > 40 } ?? false
        guard far else { return nil }
        if let letter = approach.stopLetter, !letter.isEmpty { return "Stop \(letter)" }
        if !approach.stopName.isEmpty { return approach.stopName }
        return nil
    }

    private func detail(_ first: LiveBusStore.Approach, later: [LiveBusStore.Approach], current: BusWatch, isMulti: Bool) -> String {
        var leadParts: [String] = []
        if let stop = stopHint(for: first, in: current) { leadParts.append("from \(stop)") }
        leadParts.append(Self.stopsAway(first))
        let away = leadParts.joined(separator: " · ")
        guard !later.isEmpty else { return away }
        if isMulti {
            let items = later.prefix(2).map { approach -> String in
                let mins = max(0, Int(approach.due.timeIntervalSince(store.now) / 60))
                let base: String = if approach.lineName.isEmpty {
                    mins < 1 ? "due" : "\(mins) min"
                } else {
                    mins < 1 ? "\(approach.lineName) due" : "\(approach.lineName) in \(mins) min"
                }
                if let stop = stopHint(for: approach, in: current) {
                    return "\(base) (\(stop))"
                }
                return base
            }
            return "\(away) · then \(items.joined(separator: ", "))"
        }
        let minutes = later.prefix(2).map { max(0, Int($0.due.timeIntervalSince(store.now) / 60)) }
        return "\(away) · then \(minutes.map(String.init).joined(separator: ", ")) min"
    }

    static func stopsAway(_ approach: LiveBusStore.Approach) -> String {
        stopsAway(stopsAway: approach.stopsAway, near: approach.near, waiting: approach.bus.waiting)
    }

    static func stopsAway(stopsAway: Int, near: String?, waiting: Bool) -> String {
        let place = near ?? ""
        if waiting { return stopsAway == 0 || place.isEmpty ? "Starts here" : "Starts from \(place)" }
        switch stopsAway {
        case 0: return "Your stop is next"
        case 1: return place.isEmpty ? "1 stop away" : "1 stop away, at \(place)"
        default: return place.isEmpty ? "\(stopsAway) stops away" : "\(stopsAway) stops away, at \(place)"
        }
    }
}

/// A bus stop pressed on the map: every live bus coming to this stop across all its routes, with
/// live moving buses on the map above and one-tap route filtering (like Citymapper).
struct StopSheet: View {
    let stop: BusStop
    var initialLine: String? = nil

    @Environment(MapScene.self) private var scene
    @Environment(Router.self) private var router
    @Environment(LiveBusStore.self) private var store
    @Environment(BusStopStore.self) private var busStops
    @Environment(DepartureStore.self) private var departures
    @Environment(LocationService.self) private var location
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var selectedLineID: String?
    @State private var framedBusesForKey: String?

    init(stop: BusStop, initialLine: String? = nil) {
        self.stop = stop
        self.initialLine = initialLine
        _selectedLineID = State(initialValue: initialLine)
    }

    private var busRed: RGB? { LineColors.color(line: nil, mode: .bus) }

    /// Lines to offer in the filter strip: TfL's stop lines merged with any currently arriving lines.
    private var filterLines: [(id: String, name: String)] {
        var seen = Set<String>()
        var items: [(id: String, name: String)] = []
        for name in stop.lines {
            guard let id = TfLBuses.lineID(name), seen.insert(id).inserted else { continue }
            items.append((id, name))
        }
        for arrival in store.stopArrivals {
            if seen.insert(arrival.lineID).inserted {
                items.append((arrival.lineID, arrival.lineName))
            }
        }
        return items.sorted { TfLBusStops.naturalLineSort($0.name, $1.name) }
    }

    private var frameKey: String { "\(stop.id)|\(selectedLineID ?? "all")" }
    private var isCompactLayout: Bool { router.sheetIsShallow && !typeSize.isAccessibilitySize }
    private var alternatives: BusStopStore.StopAlternatives { busStops.nearbyAlternatives(for: stop) }

    /// Native subtitle shown only at the 88 pt low rest so the rider still sees the stop name and
    /// next bus while watching buses move across the full map.
    private var lowRestSubtitle: String {
        if let selected = store.selectedBus, let due = selected.dueAtStop {
            return "\(selected.lineName) · \(LiveBusMarkersLayer.label(due: due, now: store.now))"
        }
        if store.stopWatch?.stop.id == stop.id, let next = store.stopApproaches.first {
            return "\(next.arrival.lineName) · \(LiveBusMarkersLayer.label(due: next.arrival.expected, now: store.now))"
        }
        return stop.subtitleDirectionText ?? ""
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: isCompactLayout ? 8 : 14) {
                header
                if stop.isTfL, filterLines.count > 1 {
                    routeFilterBar
                }
                if let selectedBus = store.selectedBus {
                    selectedBusBanner(selectedBus)
                }
                if stop.isTfL {
                    liveArrivals
                } else {
                    nearbyFallbackList
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .heldUnderBar()
        .navigationTitle(router.detent == Router.low ? stop.name : stop.barTitle)
        .navigationSubtitle(router.detent == Router.low ? lowRestSubtitle : "")
        .lowRestBar()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !router.columnHoldsOneButton, router.detent != Router.low, !alternatives.nearby.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    if let opposite = alternatives.opposite {
                        Button {
                            switchToStop(opposite)
                        } label: {
                            Label("Opposite stop", systemImage: "arrow.triangle.swap")
                        }
                        .accessibilityLabel(oppositeAccessibilityLabel(opposite))
                        .accessibilityHint("Switches to the bus stop across the road")
                    } else {
                        Menu {
                            ForEach(alternatives.nearby) { candidate in
                                Button {
                                    switchToStop(candidate)
                                } label: {
                                    Text(alternativeMenuTitle(candidate))
                                    if let detail = alternativeMenuDetail(candidate) {
                                        Text(detail)
                                    }
                                }
                            }
                        } label: {
                            Label("Nearby stops", systemImage: "arrow.triangle.swap")
                        }
                        .accessibilityHint("Switches to another stand at this stop")
                    }
                }
            }
        }
        .onAppear {
            openStop()
        }
        .onChange(of: stop.id) { _, _ in
            selectedLineID = initialLine
            framedBusesForKey = nil
            openStop()
        }
        // Frame once live buses arrive for this (stop, filter) key, reading only `stopFraming`
        // so motion ticks on `store.render` never redraw this sheet.
        .onChange(of: store.stopFraming, initial: true) { _, framing in
            guard let framing, framing.key == frameKey, framedBusesForKey != frameKey else { return }
            framedBusesForKey = frameKey
            scene.frame(framing.targets, margin: 1_500)
        }
    }

    private func openStop() {
        let alreadyAtBusStop: Bool = if case .busStop = scene.content { true } else { false }
        scene.showBusStop(stop, selectedLine: selectedLineID)
        // Settle to half height on phone/cover/tall and full pane wide open (`wide: nil`), while
        // preserving the rider's current rest when switching directly to the opposite stop.
        if !alreadyAtBusStop {
            router.settle(.medium)
        }
    }

    private func switchToStop(_ target: BusStop) {
        busStops.register(target)
        let preservedLine: String? = selectedLineID.flatMap { id in
            target.lines.contains { TfLBuses.lineID($0) == id } ? id : nil
        }
        store.selectedVehicleID = nil
        if case .busStop = router.path.last {
            router.path[router.path.count - 1] = .busStop(target, initialLine: preservedLine)
        } else {
            router.path.append(.busStop(target, initialLine: preservedLine))
        }
    }

    private func oppositeAccessibilityLabel(_ target: BusStop) -> String {
        var parts = ["Opposite stop"]
        if let letter = target.letter { parts.append("Stop \(letter)") }
        if let dir = target.subtitleDirectionText { parts.append(dir) }
        return parts.joined(separator: ", ")
    }

    private func alternativeMenuTitle(_ candidate: BusStop) -> String {
        let distance = Int((candidate.coordinate.distance(to: stop.coordinate) / 5).rounded()) * 5
        let distText = distance > 0 ? "\(distance)\u{00A0}m" : "nearby"
        if let letter = candidate.letter {
            return "Stop \(letter) · \(distText)"
        }
        if let dir = candidate.subtitleDirectionText {
            return "\(dir) · \(distText)"
        }
        return "\(candidate.name) · \(distText)"
    }

    private func alternativeMenuDetail(_ candidate: BusStop) -> String? {
        guard candidate.letter != nil else { return nil }
        return candidate.subtitleDirectionText
    }

    private func selectLine(_ lineID: String?) {
        let next = (selectedLineID == lineID) ? nil : lineID
        selectedLineID = next
        store.selectedVehicleID = nil
        framedBusesForKey = nil
        scene.selectBusStopLine(next)
    }

    // MARK: Subviews

    @ViewBuilder private var header: some View {
        if isCompactLayout, let subtitle = subtitleText {
            // On shallow sheets (Duo cover and open tall), place name and direction on one line
            // whenever they fit so more live departures appear above the fold.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(stop.name)
                        .font(.title3.weight(.bold))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(stop.name)
                        .font(.title3.weight(.bold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(stop.name)
                    .font(.title3.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle = subtitleText {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 4)
        }
    }

    private var subtitleText: String? {
        var parts: [String] = []
        if let direction = stop.subtitleDirectionText {
            parts.append(direction)
        } else if let towards = store.stopArrivals.first?.towards, !towards.isEmpty {
            parts.append("Towards \(towards)")
        }
        if let here = location.last {
            let metres = stop.coordinate.distance(to: here)
            if metres < 10_000 {
                parts.append(metres < 1_000
                    ? "\(Int((metres / 10).rounded()) * 10)\u{00A0}m away"
                    : String(format: "%.1f\u{00A0}km away", metres / 1_000))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var routeFilterBar: some View {
        let activeLineIDs = Set(store.stopArrivals.map(\.lineID))
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip(title: "All", isSelected: selectedLineID == nil, hasLive: !activeLineIDs.isEmpty) {
                        selectLine(nil)
                    }
                    .id("all")
                    ForEach(filterLines, id: \.id) { item in
                        filterChip(title: item.name, isSelected: selectedLineID == item.id, hasLive: activeLineIDs.contains(item.id), isBus: true) {
                            selectLine(item.id)
                        }
                        .id(item.id)
                    }
                }
                .padding(.horizontal, 2)
            }
            .onAppear {
                if let selectedLineID {
                    proxy.scrollTo(selectedLineID, anchor: .center)
                }
            }
            .onChange(of: selectedLineID) { _, next in
                withAnimation(.snappy(duration: 0.2)) {
                    proxy.scrollTo(next ?? "all", anchor: .center)
                }
            }
        }
    }

    private func filterChip(title: String, isSelected: Bool, hasLive: Bool, isBus: Bool = false, action: @escaping () -> Void) -> some View {
        let fill = isSelected ? (isBus ? Theme.line(busRed) : Theme.tint) : Color.clear
        return Button(action: action) {
            HStack(spacing: 4) {
                if isSelected {
                    Image(systemName: "checkmark").imageScale(.small)
                } else if isBus {
                    Image(systemName: "bus.fill").imageScale(.small)
                }
                Text(title).lineLimit(1)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(isSelected ? Color.white : (hasLive ? Theme.ink : .secondary))
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .background(isSelected ? AnyShapeStyle(fill) : AnyShapeStyle(.fill.tertiary), in: .capsule)
            .overlay {
                if !isSelected {
                    Capsule().strokeBorder(Theme.hairline.opacity(0.6), lineWidth: 0.5)
                }
            }
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(isBus ? (hasLive ? "Live buses approaching" : "No buses due right now") : "")
    }

    @ViewBuilder private func selectedBusBanner(_ bus: BusRenderState.Bus) -> some View {
        let clearButton = Button("Clear selection", systemImage: "xmark.circle.fill") {
            store.selectedVehicleID = nil
        }
        .labelStyle(.iconOnly)
        .foregroundStyle(.secondary)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(.rect)
        .buttonStyle(.plain)

        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        LinePill(mode: .bus, line: bus.lineName, color: bus.color ?? busRed, compact: true)
                        Spacer(minLength: 4)
                        if let due = bus.dueAtStop {
                            Text(LiveBusMarkersLayer.label(due: due, now: store.now))
                                .font(.body.weight(.bold))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .foregroundStyle(Theme.tint)
                        }
                        clearButton
                    }
                    Text(bus.destination.isEmpty ? "Bus \(bus.lineName)" : "to \(bus.destination)")
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let away = bus.stopsAway {
                        Text(LiveBusSummary.stopsAway(stopsAway: away, near: bus.nearStop, waiting: bus.waiting))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    LinePill(mode: .bus, line: bus.lineName, color: bus.color ?? busRed, compact: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(bus.destination.isEmpty ? "Bus \(bus.lineName)" : "to \(bus.destination)")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if let away = bus.stopsAway {
                            Text(LiveBusSummary.stopsAway(stopsAway: away, near: bus.nearStop, waiting: bus.waiting))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 4)
                    if let due = bus.dueAtStop {
                        Text(LiveBusMarkersLayer.label(due: due, now: store.now))
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(Theme.tint)
                    }
                    clearButton
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .surface(outline: Theme.tint)
        .transaction { $0.animation = nil }
    }

    @ViewBuilder private var liveArrivals: some View {
        let isMatchingStop = store.stopWatch?.stop.id == stop.id
        let approaches = isMatchingStop ? store.stopApproaches : []
        if !approaches.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(approaches.prefix(12).enumerated()), id: \.element.id) { index, approach in
                    if index > 0 { Divider().padding(.leading, 12) }
                    Button {
                        tapApproach(approach)
                    } label: {
                        approachRow(approach)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(store.selectedVehicleID == approach.arrival.vehicleID ? .isSelected : [])
                    .accessibilityHint("Shows this bus moving on the map")
                }
            }
            .surface()
            .transaction { $0.animation = nil }

            Text("Positions estimated from TfL arrivals")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        } else if isMatchingStop, let problem = store.problem {
            Label(problem, systemImage: "antenna.radiowaves.left.and.right.slash")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .surface()
        } else if isMatchingStop, store.updatedAt != nil {
            Label(selectedLineID == nil
                  ? "No buses on the way to this stop right now"
                  : "No live buses on route \(filterLines.first { $0.id == selectedLineID }?.name ?? selectedLineID!.uppercased()) right now",
                  systemImage: "bus")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .surface()
        } else {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Finding live buses…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .surface()
        }
    }

    private func tapApproach(_ approach: LiveBusStore.StopApproach) {
        if let busCoord = approach.coordinate {
            store.selectedVehicleID = approach.arrival.vehicleID
            scene.frame([stop.coordinate, busCoord], margin: 1_500)
        } else if selectedLineID != approach.arrival.lineID {
            // Bus wasn't in the top-10 All-lines batch: carry the tapped vehicle ID across the
            // route filter switch so it stays highlighted and frames once the line loads.
            store.focusVehicleOnRouteSwitch(approach.arrival.vehicleID, stopID: stop.id, lineID: approach.arrival.lineID)
            selectedLineID = approach.arrival.lineID
            framedBusesForKey = nil
            scene.selectBusStopLine(approach.arrival.lineID)
        } else {
            store.selectedVehicleID = approach.arrival.vehicleID
        }
    }

    @ViewBuilder private func approachRow(_ approach: LiveBusStore.StopApproach) -> some View {
        let isSelected = store.selectedVehicleID == approach.arrival.vehicleID
        let eta = LiveBusMarkersLayer.label(due: approach.arrival.expected, now: store.now)
        let detail: String = if let away = approach.stopsAway {
            LiveBusSummary.stopsAway(stopsAway: away, near: approach.nearStop, waiting: approach.waiting)
        } else {
            "Due at \(approach.arrival.expected.clock)"
        }

        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        LinePill(mode: .bus, line: approach.arrival.lineName, color: busRed, compact: true)
                        Spacer(minLength: 6)
                        HStack(spacing: 4) {
                            Text(eta)
                                .font(.body.weight(.bold))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            LiveDot()
                        }
                    }
                    Text(approach.arrival.destination.isEmpty ? "Bus \(approach.arrival.lineName)" : approach.arrival.destination)
                        .font(.subheadline.weight(.medium))
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 12) {
                    LinePill(mode: .bus, line: approach.arrival.lineName, color: busRed, compact: true)
                        .frame(minWidth: 46, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(approach.arrival.destination.isEmpty ? "Bus \(approach.arrival.lineName)" : approach.arrival.destination)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        Text(eta)
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                            .fixedSize(horizontal: true, vertical: false)
                        LiveDot()
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 56)
        .background {
            if isSelected { RoundedRectangle(cornerRadius: 12).fill(Theme.tint.opacity(0.12)).padding(3) }
        }
        .contentShape(.rect)
    }

    /// Fallback for stops outside London (from Transitous's nearby departures), matching the
    /// exact same stop identity used by `BusStop.fromNearby` so opposite sides never mix.
    private var nearbyFallbackList: some View {
        let matching = (departures.nearby?.value ?? []).filter {
            ($0.mode == .bus || $0.mode == .coach)
                && BusStop.nearbyStopID(name: $0.stopName, coordinate: $0.stopCoordinate) == stop.id
        }
        return Group {
            if matching.isEmpty {
                Text("No upcoming departures for this stop right now.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .surface()
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(spacing: 0) {
                        ForEach(Array(matching.enumerated()), id: \.element.id) { index, line in
                            if index > 0 { Divider().padding(.leading, 12) }
                            NavigationLink(value: Page.line(line)) {
                                NearbyRow(line: line, now: context.date)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .surface()
                }
            }
        }
    }
}

/// A line leaving a stop near you: the next ones, and for London buses, where each
/// bus is now on the map.
struct LineSheet: View {
    let line: NearbyLine

    @Environment(MapScene.self) private var scene
    @Environment(Router.self) private var router
    @Environment(LiveBusStore.self) private var store
    @Environment(DepartureStore.self) private var departures
    @Environment(LocationService.self) private var location
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The map has been moved to show the next bus coming.
    @State private var framedBus = false
    /// The column of times beside the buses, as wide as "12 min" is at the text size.
    @ScaledMetric(relativeTo: .body) private var timeWidth: CGFloat = 58

    private var watch: BusWatch? { BusWatch(nearby: line) }

    /// Departures still to come: one that left more than 30 s ago is off the list, not "Now" for good.
    nonisolated static func stillToCome(_ departures: [Departure], now: Date) -> [Departure] {
        departures.filter { $0.expected.timeIntervalSince(now) >= -30 }
    }

    /// The line as the board has it now. Only the same line at the same stop: the board follows
    /// you, and gives each line from whichever stop is nearest.
    nonisolated static func latest(_ line: NearbyLine, in board: [NearbyLine]?) -> NearbyLine {
        board?.first { $0.id == line.id && $0.stopName == line.stopName } ?? line
    }

    /// The stop's letter where there is one, else the line. The stop's name is in the header,
    /// where a long one has room.
    nonisolated static func title(_ line: NearbyLine, stopLetter: String?) -> String {
        if let stopLetter { return "Stop \(stopLetter)" }
        switch line.mode {
        case .bus, .coach: return "\(line.mode.label) \(line.line)"
        case .tube: return line.line.lowercased().hasSuffix("line") ? line.line : "\(line.line) line"
        default: return line.line
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if let watch {
                    live(watch)
                } else {
                    timetable
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .heldUnderBar()
        // The system's own title, as on every other page, so it sits where theirs do: on the
        // leading side on the Duo's cover, centred elsewhere.
        .navigationTitle(Self.title(line, stopLetter: stopLetter))
        .lowRestBar()
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            scene.showStop(line)
            // Opened from a full-height sheet there'd be no map to show the stop or its buses
            // on. Half height shows both; drag the sheet up by its top for more of the list.
            // Wide open a line holds a few rows, so its pane rests at half height, not full.
            router.settle(.medium, wide: .medium)
        }
        // Once the route's in, show the stretch the buses come along, then the next one coming.
        .onChange(of: store.route) { _, route in
            guard !framedBus, let route, let stop = store.stopIndex, store.watch == watch else { return }
            let before = route.stops[max(0, stop - 6)...stop].map(\.coordinate)
            scene.frame(before + [line.stopCoordinate])
        }
        .onChange(of: store.approaching.first?.id) { _, id in
            guard !framedBus, id != nil, store.watch == watch, let next = store.approaching.first else { return }
            framedBus = true
            scene.frame([line.stopCoordinate, next.bus.coordinate], margin: 400)
        }
    }

    private var header: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return VStack(alignment: .leading, spacing: 6) {
            layout {
                LinePill(mode: line.mode, line: line.line, color: line.lineColor, compact: false)
                Text(line.headsign.isEmpty ? line.line : "to \(StopName.short(line.headsign))")
                    .font(.headline)
                    .lineLimit(stacked ? nil : 2)
                    .fixedSize(horizontal: false, vertical: stacked)
            }
            Text(stopText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }

    private var stopLetter: String? {
        guard store.watch == watch, let route = store.route, let stop = store.stopIndex else { return nil }
        return route.stops[stop].letter
    }

    private var stopText: String {
        var parts = [StopName.short(line.stopName)]
        if store.watch == watch, let route = store.route, let stop = store.stopIndex, let letter = route.stops[stop].letter {
            parts[0] += ", stop \(letter)"
        }
        parts.append("\(Int((line.distance / 10).rounded()) * 10) m away")
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func live(_ watch: BusWatch) -> some View {
        let approaching = store.watch == watch ? store.approaching : []
        if approaching.isEmpty {
            LiveBusSummary(watch: watch)
            timetable
        } else {
            VStack(spacing: 0) {
                ForEach(Array(approaching.prefix(6).enumerated()), id: \.element.id) { index, approach in
                    if index > 0 { Divider().padding(.leading, typeSize.isAccessibilitySize ? 12 : timeWidth + 16) }
                    // A button rather than a tap gesture, so VoiceOver reads the row as one.
                    Button {
                        store.selectedVehicleID = approach.bus.id
                        scene.frame([approach.bus.coordinate, line.stopCoordinate], margin: 400)
                    } label: {
                        approachRow(approach)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows this bus on the map")
                }
            }
            .surface()
            .transaction { $0.animation = nil }
        }
        Text("Positions estimated from TfL arrivals")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }

    /// A bus on its way: how long, how many stops off, and when it's here. At the largest text
    /// sizes the words go under the time, where they have the whole width.
    private func approachRow(_ approach: LiveBusStore.Approach) -> some View {
        let time = Text(LiveBusMarkersLayer.label(approach, now: store.now)).font(.body.weight(.semibold)).monospacedDigit()
        let words = VStack(alignment: .leading, spacing: 2) {
            Text(LiveBusSummary.stopsAway(approach)).font(.subheadline.weight(.medium))
            Text("Here at \(approach.due.clock)").font(.caption).foregroundStyle(.secondary)
        }
        return Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        time
                        Spacer(minLength: 8)
                        LiveDot()
                    }
                    words
                }
                .multilineTextAlignment(.leading)
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 12) {
                    time.frame(width: timeWidth, alignment: .leading)
                    words
                    Spacer(minLength: 0)
                    LiveDot()
                }
                .padding(.vertical, 8)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 56)
        .contentShape(.rect)
    }

    private var timetable: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let left = Self.stillToCome(Self.latest(line, in: departures.nearby?.value).departures, now: context.date)
            Group {
                if left.isEmpty {
                    AskAgain(why: "No more departures listed", button: "Refresh", isAsking: departures.isLoadingNearby,
                             isReady: { departures.canLoadNearby(location.last) }) { Task { await refresh() } }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Leaving").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(left) { timetableRow($0, now: context.date) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                }
            }
            .surface()
        }
    }

    /// The clock time and the wait side by side, or one under the other where they don't fit.
    private func timetableRow(_ departure: Departure, now: Date) -> some View {
        let minutes = Int(departure.expected.timeIntervalSince(now) / 60)
        let clock = HStack {
            Text(departure.expected.clock).font(.subheadline.weight(.semibold)).monospacedDigit()
            if departure.isRealtime { LiveDot() }
        }
        let wait = Text(minutes < 1 ? "Now" : "\(minutes) min").font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
        return ViewThatFits(in: .horizontal) {
            HStack {
                clock
                Spacer()
                wait
            }
            VStack(alignment: .leading, spacing: 2) {
                clock
                wait
            }
        }
    }

    /// Around you rather than the stop: the same board is Home's and the map's.
    private func refresh() async {
        guard let here = (try? await location.current()) ?? location.last else { return }
        await departures.loadNearby(here)
    }
}
