import SwiftUI

/// A line's label in its own colour: mode icon plus its name.
struct LinePill: View {
    var mode: LegMode
    var line: String?
    var color: RGB?
    var compact = false
    @Environment(\.colorScheme) private var colorScheme

    init(leg: Leg, compact: Bool = false) {
        (mode, line, color, self.compact) = (leg.mode, leg.line, leg.lineColor, compact)
    }

    init(mode: LegMode, line: String?, color: RGB?, compact: Bool = false) {
        (self.mode, self.line, self.color, self.compact) = (mode, line, color, compact)
    }

    var body: some View {
        let luminance = color?.luminance ?? 0.4
        HStack(spacing: 4) {
            Image(systemName: mode.symbol).imageScale(.small)
            if let line { Text(Self.shortName(line)).lineLimit(1) }
        }
        .font((compact ? Font.caption : .footnote).weight(.semibold))
        .foregroundStyle(luminance < 0.6 ? Color.white : Color.black)
        .padding(.horizontal, compact ? 6 : 8)
        .frame(minHeight: compact ? 20 : 24)
        .background(color.map(Color.init) ?? .gray, in: .rect(cornerRadius: 6))
        .overlay {
            // Pale lines (the Circle, Hammersmith & City) need an edge on white,
            // and the Northern line's black needs one at night.
            if colorScheme == .dark ? luminance < 0.2 : luminance > 0.7 {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
        }
    }

    nonisolated static func shortName(_ line: String) -> String {
        let name = line.replacingOccurrences(of: " line", with: "")
            .replacingOccurrences(of: "Hammersmith & City", with: "H&C")
            .replacingOccurrences(of: "Waterloo & City", with: "W&C")
        // Some operators brand in lower case ("southeastern"); match the rest of the list.
        guard name == name.lowercased(), name.first?.isLetter == true else { return name }
        return name.prefix(1).uppercased() + name.dropFirst()
    }
}

/// Compact sibling badge for an acceptable alternative line beside a primary `LinePill`
/// (e.g. `[bus 244] [380] [178]`), without repeating the mode icon.
struct AltLinePill: View {
    var line: String
    var color: RGB?
    var compact = false
    /// Beside the one you're going for: a line that would do as well, not faded as if it weren't running.
    var outlined = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let luminance = color?.luminance ?? 0.4
        Text(LinePill.shortName(line))
            .lineLimit(1)
            .font((compact ? Font.caption : .footnote).weight(.semibold))
            .foregroundStyle(outlined ? Theme.ink : luminance < 0.6 ? Color.white : Color.black)
            .padding(.horizontal, compact ? 5 : 6)
            .frame(minHeight: compact ? 20 : 24)
            .background(outlined ? .clear : color.map(Color.init) ?? .gray, in: .rect(cornerRadius: 6))
            .overlay {
                if outlined {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line(color), lineWidth: 1.5)
                } else if colorScheme == .dark ? luminance < 0.2 : luminance > 0.7 {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 0.5)
                }
            }
    }
}

/// The journey at a glance: its lines in order, plus any walk long enough to
/// matter (the total walking is spelled out under it).
struct LegStrip: View {
    var legs: [Leg]
    @Environment(Router.self) private var router: Router?

    static let notableWalk: TimeInterval = 5 * 60

    var body: some View {
        let notable = legs.filter { $0.mode.isTransit || $0.duration >= Self.notableWalk }
        let shown = notable.isEmpty ? legs : notable
        if router?.isNarrow == true, shown.contains(where: \.mode.isTransit) {
            // Under 400 pt a walk wrapping onto a line of its own reads as a stray number. Keep
            // one line by dropping the walk at the end, then every walk (the row below says how
            // long the walking is); wrap only if the lines alone don't fit.
            let withoutLastWalk = shown.last?.mode.isTransit == false ? Array(shown.dropLast()) : shown
            ViewThatFits(in: .horizontal) {
                strip(shown, wraps: false)
                strip(withoutLastWalk, wraps: false)
                strip(shown.filter(\.mode.isTransit), wraps: false)
                strip(shown, wraps: true)
            }
        } else {
            strip(shown, wraps: true)
        }
    }

    @ViewBuilder private func strip(_ shown: [Leg], wraps: Bool) -> some View {
        if wraps {
            FlowLayout(spacing: 5) { items(shown) }
        } else {
            HStack(spacing: 5) { items(shown) }.fixedSize()
        }
    }

    @ViewBuilder private func items(_ shown: [Leg]) -> some View {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, leg in
                if index > 0 {
                    Image(systemName: "chevron.compact.right").font(.footnote).foregroundStyle(.tertiary)
                }
                if leg.mode.isTransit {
                    let alts = leg.alternativeLines ?? []
                    if alts.isEmpty {
                        LinePill(leg: leg)
                    } else {
                        HStack(spacing: 3) {
                            LinePill(leg: leg)
                            ForEach(alts.prefix(2), id: \.self) { alt in
                                Text("/")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                                AltLinePill(line: alt.line, color: alt.lineColor ?? leg.lineColor)
                            }
                            if alts.count > 2 {
                                Text("+\(alts.count - 2)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(leg.allLines.formatted(.list(type: .or)))
                    }
                } else {
                    HStack(spacing: 2) {
                        Image(systemName: "figure.walk")
                        Text("\(Int((leg.duration / 60).rounded()))")
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Walk \(leg.duration.minutesText)")
                }
            }
    }
}

/// Which source found a journey. Plain on purpose: the lines carry the colour.
struct SourceBadge: View {
    var provider: ProviderID

    var body: some View {
        Text(provider.name)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.ink.opacity(0.06), in: .capsule)
            .accessibilityLabel(provider.name)
    }
}

extension SectionHeader where Trailing == EmptyView {
    /// A heading that opens something itself ("Your lines ›").
    init(_ title: String, opens action: @escaping () -> Void) {
        self.title = title
        self.action = action
        self.trailing = EmptyView()
    }
}

/// A heading over a group of rows on the sheet, as Maps sets them: bold, sentence case. With an
/// action, the heading itself opens it and carries a chevron ("Your lines ›"); room on the right
/// for a small action of its own (refresh).
struct SectionHeader<Trailing: View>: View {
    var title: String
    var action: (() -> Void)?
    @ViewBuilder var trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if let action {
                Button(action: action) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(title)
                        Image(systemName: "chevron.right").font(.body.weight(.bold)).foregroundStyle(.secondary)
                    }
                    .tapRoom(vertical: 10)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
            } else {
                Text(title).accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 8)
            trailing.font(.subheadline)
        }
        .font(.title3.weight(.bold))
        .padding(.horizontal, 4)
        .padding(.top, 8)
    }
}

/// Taps land this far outside a view too: room for a finger around something drawn small, with
/// nothing around it moved.
private struct TapRoom: Shape {
    var horizontal: CGFloat = 0
    var top: CGFloat
    var bottom: CGFloat
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX - horizontal, y: rect.minY - top, width: rect.width + 2 * horizontal, height: rect.height + top + bottom))
    }
}

/// A plain button that keeps its words' own colours when it can't be tapped: the system fades them
/// by half, and what's gone or cancelled is already as quiet as can be read.
struct SteadyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.5 : 1)
    }
}

extension View {
    /// For a button's label: see `TapRoom`.
    func tapRoom(horizontal: CGFloat = 0, vertical: CGFloat = 0) -> some View {
        contentShape(TapRoom(horizontal: horizontal, top: vertical, bottom: vertical))
    }
    /// More room on one side than the other, where another button is close.
    func tapRoom(above: CGFloat, below: CGFloat) -> some View {
        contentShape(TapRoom(top: above, bottom: below))
    }
}

/// An action as wide as the card it closes ("Show 3 more", "Try again"): all of the row takes the tap.
struct RowButton: View {
    var title: String
    var symbol: String?
    var action: () -> Void

    init(_ title: String, symbol: String? = nil, action: @escaping () -> Void) {
        (self.title, self.symbol, self.action) = (title, symbol, action)
    }

    var body: some View {
        Button(action: action) {
            Group {
                if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
            }
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .tint(Theme.tint)
    }
}

/// Why there are no departures to show, over the button that asks again: greyed until asking
/// would do anything (`DepartureStore.canLoadNearby`), and a spinner while it is.
struct AskAgain: View {
    var why: String
    var button: String
    var isAsking: Bool
    var isReady: () -> Bool
    var action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text(why)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            Divider().padding(.leading, 12)
            if isAsking {
                ProgressView().frame(maxWidth: .infinity, minHeight: 44).accessibilityLabel("Finding departures near you")
            } else {
                // It becomes ready with the clock, not with anything the page watches.
                TimelineView(.periodic(from: .now, by: 5)) { _ in
                    RowButton(button, symbol: "arrow.clockwise", action: action).disabled(!isReady())
                }
            }
        }
    }
}

/// A fare beside a journey's time, as Maps sets "£3.10": small, in a grey capsule.
struct FareTag: View {
    var fare: String

    var body: some View {
        Text(fare)
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.fill.tertiary, in: .capsule)
            .accessibilityLabel("Fare \(fare)")
    }
}

/// A journey's facts in a line, each with its symbol: "11:04 → 11:36", changes, walking.
struct JourneyMetrics: View {
    var journey: Journey
    var showsTimes = true

    var body: some View {
        FlowLayout(spacing: 12) {
            if showsTimes {
                HStack(spacing: 3) {
                    Text(journey.departure.clock)
                    Image(systemName: "arrow.right").imageScale(.small)
                    Text(journey.arrival.clock)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(journey.departure.clock) to \(journey.arrival.clock)")
            }
            metric(Self.changesText(journey.changes), symbol: "arrow.triangle.swap")
            if let walk = Self.walkText(journey.walkingTime) { metric(walk, symbol: "figure.walk") }
        }
        .font(.subheadline)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private func metric(_ text: String, symbol: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).imageScale(.small)
            Text(text)
        }
        .accessibilityElement(children: .combine)
    }

    static func changesText(_ changes: Int) -> String {
        changes == 0 ? "Direct" : changes == 1 ? "1 change" : "\(changes) changes"
    }

    /// "12 min walk"; nothing for a journey with no walking, as the list always said it.
    static func walkText(_ seconds: TimeInterval) -> String? {
        let minutes = Int((seconds / 60).rounded())
        return minutes > 0 ? "\(minutes) min walk" : nil
    }
}

/// Live dot: the time comes from the operator's live feed, not the timetable.
struct LiveDot: View {
    var body: some View {
        Image(systemName: "dot.radiowaves.up.forward")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Theme.live)
            .accessibilityLabel("Live")
    }
}

/// One tap to ask Citymapper, Google Maps or Apple Maps about the same trip.
struct OpenInRow: View {
    var query: JourneyQuery

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Check with another app").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            HStack(spacing: 8) {
                ForEach(OpenIn.allCases) { app in
                    Button { app.open(query) } label: {
                        Text(app.name)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.tint)
                }
            }
        }
    }
}

/// Wraps children onto new lines, for leg strips too long for one row.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if !rows[rows.count - 1].indices.isEmpty, rows[rows.count - 1].width + spacing + size.width > width {
                rows.append(Row())
            }
            var row = rows[rows.count - 1]
            row.width += (row.indices.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            rows[rows.count - 1] = row
        }
        return rows
    }
}
