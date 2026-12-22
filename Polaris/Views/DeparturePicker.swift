import SwiftUI

/// Earlier and later departures for one ride, as one control: yours is the raised one, and a tap
/// on another takes it, re-timing the whole route. The last segment opens every departure.
struct DeparturePicker: View {
    let board: DepartureBoard?
    let ride: Leg
    /// When you can be at the stop at the soonest, and how much sooner than that at a run.
    var ready: Date
    var run: TimeInterval = 0
    var now: Date
    /// What each would do to when you get there.
    var differences: [String: TimeInterval]?
    /// More than one line serves the ride, so each time says whose it is, whichever are on show.
    var isShared = false
    var onPick: (Departure) -> Void
    var onAll: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var segment = 62
    @ScaledMetric(relativeTo: .subheadline) private var height = 46
    @ScaledMetric(relativeTo: .subheadline) private var liveOffset = 8
    /// The button for them all.
    @ScaledMetric(relativeTo: .subheadline) private var more = 52
    @State private var width: CGFloat = 320
    @Namespace private var namespace

    /// How many times fit beside the button for them all with their words whole. None are cut: fewer show instead.
    static func room(width: CGFloat, segment: CGFloat, more: CGFloat = 52) -> Int {
        max(1, min(6, Int((width - 2 * inset - more) / segment)))
    }

    static let inset: CGFloat = 3
    /// One or two times don't stretch across the page.
    private static let widest: CGFloat = 132

    var body: some View {
        if typeSize.isAccessibilitySize {
            rows
        } else {
            control
        }
    }

    private static let quiet = Theme.quiet
    /// One you can't take: further back, and still dark enough to read.
    private static let faint = Theme.ink.opacity(0.62)

    // MARK: One control

    private var control: some View {
        let shown = DepartureChoices.make(board, for: ride, ready: ready, run: run, now: now, differences: differences, room: Self.room(width: width, segment: segment, more: more))
        let mixed = isShared || shown.choices.contains { $0.line != nil }
        return HStack(spacing: 0) {
            ForEach(shown.choices) { choice in
                button(choice, mixed: mixed)
            }
            if shown.choices.isEmpty {
                Text("No more listed").font(.subheadline).foregroundStyle(Self.quiet).padding(.horizontal, 12)
            }
            // A door, not another time.
            Capsule().fill(Theme.hairline).frame(width: 1, height: 22)
            Button(action: onAll) {
                HStack(spacing: 3) {
                    Text("All").font(.subheadline.weight(.medium))
                    Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                }
                .foregroundStyle(Self.quiet)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: more - 1)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("All departures from \(board?.stopName ?? ride.fromName)")
        }
        .frame(minHeight: mixed ? height + 14 : height)
        .fixedSize(horizontal: false, vertical: true)
        .padding(Self.inset)
        .background(.fill.tertiary, in: .rect(cornerRadius: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .animation(.snappy(duration: 0.25), value: board?.plannedID)
        .sensoryFeedback(.selection, trigger: board?.plannedID)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Departures")
    }

    private func button(_ choice: DepartureChoices.Choice, mixed: Bool) -> some View {
        Button { if !choice.isYours { onPick(choice.departure) } } label: {
            VStack(spacing: 1) {
                if mixed {
                    Text(choice.line ?? LinePill.shortName(ride.line ?? ""))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(words(choice))
                }
                Text(choice.departure.expected.clock)
                    .font(.subheadline.weight(choice.isYours ? .bold : choice.isTooSoon ? .regular : .medium))
                    .monospacedDigit()
                    .strikethrough(choice.isOff)
                    .foregroundStyle(choice.isOff || choice.departure.isLate && !choice.isTooSoon ? Theme.warning : choice.isTooSoon ? Self.faint : Theme.ink)
                    // On the time it's true of, and hung off it so the times stay in line.
                    .overlay(alignment: .topTrailing) {
                        if choice.departure.isRealtime, !choice.isOff, !choice.isTooSoon {
                            LiveDot().imageScale(.small).fixedSize().offset(x: liveOffset, y: -2)
                        }
                    }
                Group {
                    if choice.needsRun, !choice.isOff { RunLabel(text: choice.caption) } else { Text(choice.caption).foregroundStyle(words(choice)) }
                }
                .font(.caption2.weight(choice.isYours ? .semibold : .medium))
                .monospacedDigit()
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.vertical, 5)
            .padding(.horizontal, 2)
            .frame(maxWidth: Self.widest, maxHeight: .infinity)
            .background {
                if choice.isYours, !choice.isOff {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Theme.raised)
                        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                        .matchedGeometryEffect(id: "yours", in: namespace)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(SteadyButtonStyle())
        .disabled(choice.isOff)
        .accessibilityLabel(DepartureChoices.spoken(choice, ride: ride, now: now, isShared: mixed))
        .accessibilityAddTraits(choice.isYours && !choice.isOff ? .isSelected : [])
        .accessibilityHint(choice.isYours || choice.isOff ? "" : "Takes this one")
    }

    private func words(_ choice: DepartureChoices.Choice) -> Color {
        choice.isYours ? Theme.ink : choice.isTooSoon || choice.isOff ? Self.faint : Self.quiet
    }

    // MARK: The largest text

    /// Side by side they would be cut off: one under another, yours ticked.
    private var rows: some View {
        let shown = DepartureChoices.make(board, for: ride, ready: ready, run: run, now: now, differences: differences, room: 4)
        let mixed = isShared || shown.choices.contains { $0.line != nil }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(shown.choices) { choice in
                Button { if !choice.isYours { onPick(choice.departure) } } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(choice.departure.expected.clock)
                                    .font(.body.weight(choice.isYours ? .bold : .medium))
                                    .monospacedDigit()
                                    .strikethrough(choice.isOff)
                                    .foregroundStyle(choice.isOff || choice.departure.isLate && !choice.isTooSoon ? Theme.warning : choice.isTooSoon ? Self.faint : Theme.ink)
                                if choice.departure.isRealtime, !choice.isOff, !choice.isTooSoon { LiveDot() }
                            }
                            Text([mixed ? choice.line ?? LinePill.shortName(ride.line ?? "") : nil, choice.caption, choice.needsRun && !choice.isOff ? "if you run" : nil]
                                .compactMap { $0 }.joined(separator: ", "))
                                .font(.subheadline)
                                .foregroundStyle(Self.quiet)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if choice.isYours, !choice.isOff { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.tint) }
                    }
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(SteadyButtonStyle())
                .disabled(choice.isOff)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(DepartureChoices.spoken(choice, ride: ride, now: now, isShared: mixed))
                .accessibilityAddTraits(choice.isYours && !choice.isOff ? [.isButton, .isSelected] : .isButton)
                .accessibilityHint(choice.isYours || choice.isOff ? "" : "Takes this one")
                Divider()
            }
            if shown.choices.isEmpty { Text("No more listed").font(.body).foregroundStyle(.secondary).padding(.vertical, 8) }
            Button(action: onAll) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("All departures").fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.subheadline.weight(.semibold))
                }
                .font(.body)
                .foregroundStyle(Theme.tintInk)
                .padding(.vertical, 10)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }
}

/// What a departure you'd have to run for means, with the figure its bus has on the map.
struct RunLabel: View {
    var text: String
    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "figure.run").imageScale(.small).accessibilityHidden(true)
            Text(text)
        }
        .foregroundStyle(Theme.warning)
    }
}

/// The room the control will take while its times are on the way, so nothing below jumps when they're in.
struct DeparturePickerWaiting: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 13).fill(.fill.quaternary).frame(height: 52)
            .overlay { ProgressView().controlSize(.small) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Checking departures")
    }
}
