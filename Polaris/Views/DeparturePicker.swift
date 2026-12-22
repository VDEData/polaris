import SwiftUI

/// Earlier and later departures for one ride, as one control: yours is the raised one, and a tap
/// on another takes it, re-timing the whole route. The last segment opens every departure.
struct DeparturePicker: View {
    let board: DepartureBoard?
    let ride: Leg
    /// When you can be at the stop at the soonest.
    var ready: Date
    var now: Date
    /// What each would do to when you get there.
    var differences: [String: TimeInterval] = [:]
    var onPick: (Departure) -> Void
    var onAll: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var segment = 58
    @ScaledMetric(relativeTo: .subheadline) private var height = 46
    @State private var width: CGFloat = 320
    @Namespace private var namespace

    /// How many times fit beside the button for them all with their words whole. None are cut: fewer show instead.
    static func room(width: CGFloat, segment: CGFloat) -> Int {
        max(1, min(6, Int((width - 2 * inset - more) / segment)))
    }

    static let inset: CGFloat = 3
    /// The button for them all.
    static let more: CGFloat = 44

    var body: some View {
        if typeSize.isAccessibilitySize {
            rows
        } else {
            control
        }
    }

    /// Second to the times, and still read at a glance on the control's own grey.
    private static let quiet = Theme.ink.opacity(0.7)

    // MARK: One control

    private var control: some View {
        let shown = DepartureChoices.make(board, for: ride, ready: ready, now: now, differences: differences, room: Self.room(width: width, segment: segment))
        let mixed = shown.choices.contains { $0.line != nil }
        return HStack(spacing: 0) {
            ForEach(shown.choices) { choice in
                button(choice, mixed: mixed)
            }
            // A door, not another time.
            Capsule().fill(Theme.hairline).frame(width: 1, height: 22)
            Button(action: onAll) {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Self.quiet)
                    .frame(width: Self.more - 1)
                    .frame(maxHeight: .infinity)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("All departures from \(StopName.short(board?.stopName ?? ride.fromName))")
        }
        .frame(maxWidth: .infinity, minHeight: mixed ? height + 14 : height)
        .fixedSize(horizontal: false, vertical: true)
        .padding(Self.inset)
        .background(.fill.tertiary, in: .rect(cornerRadius: 13))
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
                        .foregroundStyle(choice.isYours ? Theme.ink : Self.quiet)
                }
                Text(choice.departure.expected.clock)
                    .font(.subheadline.weight(choice.isYours ? .bold : .medium))
                    .monospacedDigit()
                    .strikethrough(choice.isOff)
                    .foregroundStyle(choice.isOff || choice.departure.isLate ? Theme.warning : Theme.ink)
                    // On the time it's true of, and hung off it so the times stay in line.
                    .overlay(alignment: .topTrailing) {
                        if choice.departure.isRealtime, !choice.isOff, !choice.isTooSoon {
                            LiveDot().imageScale(.small).fixedSize().offset(x: 9, y: -2)
                        }
                    }
                Text(choice.caption)
                    .font(.caption2.weight(choice.isYours ? .semibold : .medium))
                    .monospacedDigit()
                    .foregroundStyle(choice.isYours ? Theme.ink : Self.quiet)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(choice.isTooSoon || choice.isOff ? 0.5 : 1)
            .background {
                if choice.isYours {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Theme.raised)
                        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                        .matchedGeometryEffect(id: "yours", in: namespace)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(choice.isOff)
        .accessibilityLabel(DepartureChoices.spoken(choice, ride: ride, now: now))
        .accessibilityAddTraits(choice.isYours ? .isSelected : [])
        .accessibilityHint(choice.isYours || choice.isOff ? "" : "Takes this one")
    }

    // MARK: The largest text

    /// Side by side they would be cut off: one under another, yours ticked.
    private var rows: some View {
        let shown = DepartureChoices.make(board, for: ride, ready: ready, now: now, differences: differences, room: 4)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(shown.choices) { choice in
                Button { if !choice.isYours { onPick(choice.departure) } } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text([choice.line, choice.departure.expected.clock].compactMap { $0 }.joined(separator: " · "))
                                .font(.body.weight(choice.isYours ? .bold : .medium))
                                .monospacedDigit()
                                .strikethrough(choice.isOff)
                                .foregroundStyle(choice.isOff || choice.departure.isLate ? Theme.warning : Theme.ink)
                            Text(choice.caption).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if choice.isYours { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.tint) }
                    }
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(choice.isTooSoon || choice.isOff ? 0.5 : 1)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(choice.isOff)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(DepartureChoices.spoken(choice, ride: ride, now: now))
                .accessibilityAddTraits(choice.isYours ? [.isButton, .isSelected] : .isButton)
                Divider()
            }
            Button(action: onAll) {
                Text("All departures")
                    .font(.body)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }
}
