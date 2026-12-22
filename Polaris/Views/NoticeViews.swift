import SwiftUI

// How service notices look on the results and journey pages: the folded banner, a route card's
// worst notice, a ride's own notices and an operator's status line. They live together so the
// wording and icons change in one place.

/// Which notices the results page shows.
enum Notices {
    /// Everything reported about the lines and stations these routes use, worst first, each message
    /// once. The banner sits among the route cards, each of which says its own worst notice, so
    /// what a card on show already says isn't said again; what only routes further down meet stays.
    /// What came with one ride (`Leg.reports`) is about that route alone: its card and page say it.
    static func shown(for ranked: JourneyRanker.Ranked) -> [ServiceNotice] {
        var all = (ranked.top + ranked.more).flatMap { option in
            let reported = Set(option.journey.legs.flatMap { $0.reports ?? [] }.map(\.detail))
            return option.journey.notices.filter { $0.severity != .minor || !reported.contains($0.detail) }
        }
        #if DEBUG
        if Demo.addsNotices, !ranked.top.isEmpty { all += Demo.notices }
        #endif
        let said = ranked.top.compactMap { $0.journey.notRunning ?? $0.journey.worstNotice }
        return shown(all, besides: said)
    }

    /// The banner's rows, leaving out what the cards on show already say.
    /// A card's notice is said there, its stretch with it; another route's stretch of the same
    /// message is not, so it keeps a row of its own.
    static func shown(_ all: [ServiceNotice], besides said: [ServiceNotice]) -> [ServiceNotice] {
        shown(all.filter { notice in
            !said.contains { key($0) == key(notice) && $0.title == notice.title && $0.section == notice.section }
        })
    }

    /// One row per message, worst first. TfL's words about a line or a closure reach every ride
    /// that meets it, each told the part it meets; the row is the worst of them, naming each part.
    static func shown(_ notices: [ServiceNotice]) -> [ServiceNotice] {
        var groups: [String: [ServiceNotice]] = [:]
        var order: [String] = []
        for notice in notices {
            let key = key(notice)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(notice)
        }
        return order.compactMap { key -> ServiceNotice? in
            guard let group = groups[key], var worst = group.max(by: { $0.severity < $1.severity }) else { return nil }
            var sections: [String] = []
            for notice in group where notice.severity == worst.severity && notice.title == worst.title {
                if let section = notice.section, !sections.contains(section) { sections.append(section) }
            }
            worst.section = sections.isEmpty ? nil : sections.joined(separator: " and ")
            if group.contains(where: { $0.isClosure == true }) { worst.isClosure = true }
            return worst
        }
        .sorted { $0.severity != $1.severity ? $0.severity > $1.severity : $0.title < $1.title }
    }

    /// Which message a notice tells: TfL's words without the line they open with, or its title.
    static func key(_ notice: ServiceNotice) -> String {
        notice.detail.isEmpty ? notice.title : ServiceNotice.reason(notice.detail).lowercased()
    }
}

/// How a notice looks: a warning, or only worth knowing. A closure or suspension is always a
/// warning, even where it only touches the ride.
enum NoticeStyle {
    static func warns(_ notice: ServiceNotice) -> Bool { notice.severity != .minor || notice.isClosure == true }
    static func symbol(_ notice: ServiceNotice) -> String { warns(notice) ? "exclamationmark.triangle.fill" : "info.circle" }
    static func color(_ notice: ServiceNotice) -> AnyShapeStyle { warns(notice) ? AnyShapeStyle(Theme.warning) : AnyShapeStyle(.secondary) }

    /// On a ride, whose line is beside it: "Severe delays, Ealing Broadway to White City".
    static func onRide(_ notice: ServiceNotice) -> String {
        guard let section = notice.section else { return notice.title }
        let status = notice.title.range(of: " on ").map { String(notice.title[..<$0.lowerBound]) } ?? notice.title
        return "\(status), \(section)"
    }

    /// On a route card, which may ride several lines: "Severe delays on the Central, Ealing Broadway
    /// to White City".
    static func onCard(_ notice: ServiceNotice) -> String {
        notice.section.map { "\(notice.title), \($0)" } ?? notice.title
    }
}

/// A route card's line for its worst notice.
struct NoticeLabel: View {
    var notice: ServiceNotice
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Label(NoticeStyle.onCard(notice), systemImage: NoticeStyle.symbol(notice))
            .font(.footnote.weight(notice.severity == .closed ? .semibold : .regular))
            .foregroundStyle(NoticeStyle.color(notice))
            // Whole at the largest sizes, where three lines hold only the start of it.
            .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
            .fixedSize(horizontal: false, vertical: typeSize.isAccessibilitySize)
    }
}

/// A ride's own notices on the journey page, each opening to the operator's words.
struct LegNotices: View {
    var notices: [ServiceNotice]

    var body: some View {
        ForEach(notices, id: \.self) { notice in
            AlertLine(alert: ServiceAlert(header: NoticeStyle.onRide(notice), detail: notice.detail.isEmpty ? nil : notice.detail),
                      minor: !NoticeStyle.warns(notice))
        }
    }
}

/// What TfL reports wrong on the lines and stations these routes use: one row, the worst
/// notice's short headline (in the warning colour for a closure or delays) and how many more,
/// until it is tapped; then each notice with the part of the line it covers and TfL's words,
/// which open in full on a tap. A closure says where the routes through it went.
struct NoticeList: View {
    var notices: [ServiceNotice]
    @State private var open: Set<String> = []
    @Environment(\.dynamicTypeSize) private var typeSize
    #if DEBUG
    @State private var showAll = Demo.opensNotices
    #else
    @State private var showAll = false
    #endif

    var body: some View {
        if !showAll, let worst = notices.first {
            summary(worst)
        } else {
            list
        }
    }

    /// The folded row's words, short enough to read at the largest text size: "Central delays",
    /// "Piccadilly part closed", "Burnt Oak closed". The opened list has the whole title.
    static func headline(_ notice: ServiceNotice) -> String {
        let title = notice.title
        if let on = title.range(of: " on the ") ?? title.range(of: " on ") {
            let status = title[..<on.lowerBound].lowercased()
            let line = String(title[on.upperBound...])
            if notice.isClosure == true || status.contains("closure") || status.contains("suspended") { return "\(line) part closed" }
            if status.contains("delays") { return "\(line) delays" }
            return "\(line): \(status)"
        }
        if title.hasSuffix(" station closed") { return "\(title.dropLast(" station closed".count)) closed" }
        if let part = title.range(of: " part closed") { return "\(title[..<part.lowerBound]) part closed" }
        if notice.severity == .closed, let colon = title.range(of: ": ") { return "\(title[..<colon.lowerBound]) closed" }
        return title
    }

    /// Whether an opened row shows TfL's words whole without a tap: when it is the only notice, and
    /// at the largest text sizes. Several at the default sizes keep three lines each, and a tap.
    static func wordsInFull(count: Int, accessibilitySize: Bool) -> Bool { count == 1 || accessibilitySize }

    /// What the opened row says under its title: TfL's words, or that TfL said no more.
    static func words(_ notice: ServiceNotice) -> String {
        notice.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "TfL gave no more detail than this."
            : notice.reason()
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(notices.enumerated()), id: \.element) { index, notice in
                if index > 0 { Divider().padding(.leading, 40) }
                row(notice)
            }
            Divider().padding(.leading, 40)
            Button { withAnimation(.snappy) { showAll = false } } label: {
                Text("Hide notices")
                    .font(.footnote.weight(.semibold))
                    .padding(.leading, 40)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
            }
        }
        .padding(.vertical, 4)
        .surface()
    }

    private func summary(_ worst: ServiceNotice) -> some View {
        Button { withAnimation(.snappy) { showAll = true } } label: {
            Group {
                if typeSize.isAccessibilitySize {
                    // At the largest sizes the headline gets the whole width under the icon and
                    // the badge, so a line's name is never split or cut.
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            icon(worst)
                            Spacer(minLength: 8)
                            more(worst)
                        }
                        headline(worst).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HStack(spacing: 12) {
                        icon(worst)
                        headline(worst).lineLimit(2)
                        Spacer(minLength: 8)
                        more(worst)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .surface()
        .accessibilityLabel(notices.count > 1 ? "\(NoticeStyle.onCard(worst)), and \(notices.count - 1) more reported"
            : NoticeStyle.onCard(worst))
        .accessibilityHint("Shows TfL's notices")
    }

    private func headline(_ worst: ServiceNotice) -> some View {
        Text(Self.headline(worst))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(NoticeStyle.warns(worst) ? AnyShapeStyle(Theme.warning) : AnyShapeStyle(.primary))
    }

    /// How many more notices there are, or whose notice it is when it's the only one.
    @ViewBuilder private func more(_ worst: ServiceNotice) -> some View {
        if notices.count > 1 {
            Text("+\(notices.count - 1)")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Theme.ink.opacity(0.07), in: .capsule)
        } else {
            SourceBadge(provider: worst.source)
        }
    }

    private func icon(_ notice: ServiceNotice) -> some View {
        Image(systemName: NoticeStyle.symbol(notice))
            .foregroundStyle(NoticeStyle.color(notice))
            .frame(minWidth: 16)
    }

    /// What an opened row says under its title: the part of the line, where the routes
    /// through a closure went, and TfL's words.
    @ViewBuilder private func about(_ notice: ServiceNotice, expanded: Bool) -> some View {
        if let section = notice.section {
            Text(section).font(.footnote.weight(.medium))
        }
        if notice.severity == .closed {
            Text("Routes through it are listed last").font(.footnote).foregroundStyle(Theme.warning)
        }
        Text(Self.words(notice))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(expanded ? nil : 3)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ notice: ServiceNotice) -> some View {
        let key = Notices.key(notice)
        let full = Self.wordsInFull(count: notices.count, accessibilitySize: typeSize.isAccessibilitySize)
        let expanded = full || open.contains(key)
        return Button {
            guard !full else { return }
            withAnimation(.snappy) { if expanded { open.remove(key) } else { open.insert(key) } }
        } label: {
            Group {
                if typeSize.isAccessibilitySize {
                    // At the largest sizes the words get the whole width under the icon and the badge.
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            icon(notice)
                            Spacer(minLength: 8)
                            SourceBadge(provider: notice.source)
                        }
                        Text(notice.title).font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        about(notice, expanded: expanded)
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        icon(notice)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(notice.title).font(.subheadline.weight(.semibold))
                                Spacer(minLength: 8)
                                SourceBadge(provider: notice.source)
                            }
                            about(notice, expanded: expanded)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(full ? "" : expanded ? "Shows less" : "Shows TfL's whole notice")
    }
}

/// An operator's status line ("Minor delays"), opening to the full message.
struct AlertLine: View {
    var alert: ServiceAlert
    /// Worth knowing rather than a warning.
    var minor = false
    @State private var expanded = false

    var body: some View {
        // With nothing more to say it's words, not a button.
        if alert.detail == nil {
            line.accessibilityElement(children: .combine)
        } else {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                line.tapRoom(above: 8, below: 12)
            }
            .buttonStyle(.plain)
            .accessibilityHint(expanded ? "Hides the full message" : "Shows the full message")
        }
    }

    private var line: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: minor ? "info.circle" : "exclamationmark.triangle.fill")
                .foregroundStyle(minor ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(alert.header).font(.caption.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    if alert.detail != nil {
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                            .accessibilityHidden(true)
                    }
                }
                if expanded, let detail = alert.detail {
                    Text(detail).font(.caption).foregroundStyle(Theme.quiet).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .multilineTextAlignment(.leading)
    }
}
