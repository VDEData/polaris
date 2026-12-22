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
            VStack(alignment: .leading, spacing: 12) {
                words
                if notRunning == nil { go(fills: true) }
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
                Text(plan.cancelled.map { "\($0.scheduled.clock) cancelled" } ?? JourneySheet.leaveText(plan.journey, now: now))
                    .font(.title2.weight(.bold))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                    .foregroundStyle(plan.cancelled != nil ? AnyShapeStyle(Theme.warning) : plan.hasPassed ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Text(facts)
                    .font(.subheadline)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(.snappy, value: plan.journey.arrival)
        .accessibilityElement(children: .combine)
    }

    /// "Arrive 08:47 · 27 min · £3.10". For one that has gone, what Go does about it.
    private var facts: AttributedString {
        if plan.hasPassed { return AttributedString("Go finds the next one") }
        var arrive = AttributedString("Arrive \(plan.journey.arrival.clock)")
        arrive.foregroundColor = Theme.ink
        arrive.font = .subheadline.weight(.semibold)
        let rest = [plan.journey.duration.minutesText, plan.journey.fare].compactMap { $0 }.joined(separator: " · ")
        return arrive + AttributedString(" · \(rest)")
    }

    private func go(fills: Bool) -> some View {
        Button(action: onGo) {
            Label("Go", systemImage: "location.north.fill")
                .font(.headline)
                .padding(.horizontal, 10)
                .frame(maxWidth: fills ? .infinity : nil, minHeight: 36)
        }
        .buttonStyle(.glassProminent)
        .tint(Theme.tint)
        .accessibilityHint("Follows you along the journey with live walking directions")
    }
}

/// Under the route: who found it, and the same trip in another app.
struct RouteFoot: View {
    var journey: Journey
    var query: JourneyQuery
    @State private var showSources = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.snappy) { showSources.toggle() }
            } label: {
                row("Found by", value: journey.providers.map(\.name).formatted(.list(type: .and)), symbol: "chevron.down", turned: showSources)
            }
            .buttonStyle(.plain)
            .accessibilityHint(showSources ? "Hides how each found it" : "Shows how each found it")
            if showSources {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(journey.providers, id: \.self) { provider in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(provider.name).font(.subheadline.weight(.medium))
                            Text(journey.sources.filter { $0.provider == provider }.map(\.variant).joined(separator: ", "))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            Divider().padding(.leading, 16)
            Menu {
                ForEach(OpenIn.allCases) { app in
                    Button(app.name, systemImage: app.symbol) { app.open(query) }
                }
            } label: {
                row("Open in another app", value: nil, symbol: "chevron.up.chevron.down", turned: false)
            }
            .buttonStyle(.plain)
        }
        .surface()
    }

    private func row(_ title: String, value: String?, symbol: String, turned: Bool) -> some View {
        let words = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 8))
        return HStack(spacing: 8) {
            words {
                Text(title).foregroundStyle(Theme.ink)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                if let value { Text(value).foregroundStyle(.secondary) }
            }
            if typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            Image(systemName: symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(turned ? 180 : 0))
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .contentShape(.rect)
    }
}
