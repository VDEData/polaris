import SwiftUI

/// When to leave, when you're there, and Go: the page's one filled button. A route with no
/// service says why instead, and has nothing to follow.
struct RouteHeader: View {
    var plan: PlannedTrip
    /// TfL's reason a ride on it has no service.
    var notRunning: String?
    var now: Date
    var onGo: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            // Go before the detail, so it's on the first screenful of a short screen too.
            VStack(alignment: .leading, spacing: 12) {
                words
                if notRunning == nil { go(fills: true) }
                if notRunning == nil, !plan.needsAnother {
                    // No figure left on a line without its unit.
                    Text(rest(with: [changes, walking]).replacing(" min", with: "\u{A0}min").replacing(" change", with: "\u{A0}change").replacing(" walk", with: "\u{A0}walk"))
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(Theme.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            HStack(spacing: 12) {
                words
                Spacer(minLength: 0)
                if notRunning == nil { go(fills: false) }
            }
        }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let notRunning {
                Text("Not running").font(.title2.weight(.bold)).foregroundStyle(Theme.warning)
                Text(notRunning).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(title)
                    .font(.title2.weight(.bold))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                    .foregroundStyle(plan.cancelled != nil ? Theme.warning : plan.needsAnother ? Theme.quiet : Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                facts
                    .font(.subheadline)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(Theme.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(.snappy, value: plan.journey.arrival)
        .accessibilityElement(children: .combine)
    }

    /// When to leave, or why this one can't be taken.
    private var title: String {
        if let off = plan.cancelled { return "\(off.scheduled.clock) cancelled" }
        if let missed = plan.missed { return missed.hasGone(at: now) ? "The \(missed.expected.clock) has gone" : "Too late for the \(missed.expected.clock)" }
        return JourneySheet.leaveText(plan.journey, now: now)
    }

    /// "Arrive 08:47 · 27 min · £3.10", with the changes and the walking where there's room. For one
    /// that can't be taken, what Go does about it.
    @ViewBuilder private var facts: some View {
        if plan.needsAnother {
            Text("Go finds another way")
        } else if typeSize.isAccessibilitySize {
            Text(arrive)
        } else {
            ViewThatFits(in: .horizontal) {
                Text(line(with: [changes, walking])).lineLimit(1)
                Text(line(with: [changes])).lineLimit(1)
                Text(line(with: []))
            }
        }
    }

    private func line(with more: [String?]) -> AttributedString { arrive + AttributedString(" · \(rest(with: more))") }

    private var arrive: AttributedString {
        // Past what a later ride's departures cover, it's about then.
        var arrive = AttributedString("Arrive \(plan.isGuess ? "about " : "")\(plan.journey.arrival.clock)")
        arrive.foregroundColor = Theme.ink
        arrive.font = .subheadline.weight(.semibold)
        return arrive
    }

    private func rest(with more: [String?]) -> String {
        ([plan.journey.duration.minutesText] + more + [plan.journey.fare]).compactMap { $0 }.joined(separator: " · ")
    }

    private var changes: String? {
        let count = plan.journey.transitLegs.count - 1
        return count > 0 ? "\(count) change\(count == 1 ? "" : "s")" : nil
    }

    private var walking: String? {
        let walk = plan.journey.legs.filter { !$0.mode.isTransit }.reduce(0) { $0 + $1.duration }
        return walk >= 60 && !plan.journey.isWalkOnly ? "\(walk.minutesText) walk" : nil
    }

    private func go(fills: Bool) -> some View {
        Button(action: onGo) {
            Label("Go", systemImage: "location.north.fill")
                .font(.headline)
                .padding(.horizontal, 10)
                .frame(maxWidth: fills ? .infinity : nil, minHeight: 32)
        }
        .buttonStyle(.glassProminent)
        .tint(Theme.tint)
        .accessibilityHint("Follows you along the journey with live walking directions")
    }
}

/// Under the route: the same trip in another app, and who found it.
struct RouteFoot: View {
    var journey: Journey
    var query: JourneyQuery
    @State private var showSources = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Menu {
                ForEach(OpenIn.allCases) { app in
                    Button(app.name, systemImage: app.symbol) { app.open(query) }
                }
            } label: {
                HStack(spacing: 8) {
                    Text("Open in another app").foregroundStyle(Theme.ink)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.forward.app").foregroundStyle(Theme.tint)
                }
                .font(.subheadline)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 48)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 16)
            Button {
                withAnimation(.snappy) { showSources.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("Found by \(journey.providers.map(\.name).formatted(.list(type: .and)))")
                        .foregroundStyle(Theme.ink)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showSources ? 180 : 0))
                }
                .font(.subheadline)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 48)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint(showSources ? "Hides how each found it" : "Shows how each found it")
            if showSources {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(journey.providers, id: \.self) { provider in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(provider.name).font(.footnote.weight(.medium))
                            Text(journey.sources.filter { $0.provider == provider }.map(\.variant).joined(separator: ", "))
                                .font(.footnote)
                                .foregroundStyle(Theme.quiet)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        }
        .surface()
    }
}
