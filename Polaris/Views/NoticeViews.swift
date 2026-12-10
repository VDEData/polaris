import SwiftUI

// How service notices look on the results and journey pages: the folded banner, a route card's
// worst notice, a ride's own notices and an operator's status line. They live together so the
// wording and icons change in one place.

/// Which notices the results page shows.
enum Notices {
    /// Everything reported about the lines and stations these routes use, worst first.
    static func shown(for ranked: JourneyRanker.Ranked) -> [ServiceNotice] {
        var seen = Set<String>()
        var all = (ranked.top + ranked.more).flatMap(\.journey.notices)
        #if DEBUG
        if Demo.addsNotices, !ranked.top.isEmpty { all += Demo.notices }
        #endif
        return all
            .filter { seen.insert($0.title + $0.detail).inserted }
            .sorted { $0.severity != $1.severity ? $0.severity > $1.severity : $0.title < $1.title }
    }
}

/// A route card's line for its worst notice.
struct NoticeLabel: View {
    var notice: ServiceNotice

    var body: some View {
        Label(notice.title, systemImage: notice.severity == .minor ? "info.circle" : "exclamationmark.triangle.fill")
            .font(.footnote.weight(notice.severity == .closed ? .semibold : .regular))
            .foregroundStyle(notice.severity == .minor ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
            .lineLimit(2)
    }
}

/// A ride's own notices on the journey page, each opening to the operator's words.
struct LegNotices: View {
    var notices: [ServiceNotice]

    var body: some View {
        ForEach(notices, id: \.title) { notice in
            AlertLine(alert: ServiceAlert(header: notice.title, detail: notice.detail.isEmpty ? nil : notice.detail),
                      minor: notice.severity == .minor)
        }
    }
}

/// What TfL reports wrong on the lines and stations these routes use: one row, the worst
/// notice's headline (in the warning colour for a closure or delays) and how many more, until it
/// is tapped; then each notice, whose operator's words open on a tap. A closure says where the
/// routes through it went.
struct NoticeList: View {
    var notices: [ServiceNotice]
    @State private var open: Set<String> = []
    @State private var showAll = false

    var body: some View {
        if !showAll, let worst = notices.first {
            summary(worst)
        } else {
            list
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(notices.enumerated()), id: \.element.title) { index, notice in
                if index > 0 { Divider().padding(.leading, 40) }
                row(notice)
            }
            Divider().padding(.leading, 40)
            Button("Show fewer") { withAnimation(.snappy) { showAll = false } }
                .font(.footnote.weight(.semibold))
                .padding(.leading, 40)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .padding(.vertical, 4)
        .surface()
    }

    private func summary(_ worst: ServiceNotice) -> some View {
        Button { withAnimation(.snappy) { showAll = true } } label: {
            HStack(spacing: 12) {
                icon(worst)
                Text(worst.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(worst.severity == .minor ? AnyShapeStyle(.primary) : AnyShapeStyle(Theme.warning))
                    .lineLimit(2)
                Spacer(minLength: 8)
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
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .surface()
        .accessibilityLabel(notices.count > 1 ? "\(worst.title), and \(notices.count - 1) more reported" : worst.title)
        .accessibilityHint("Shows the notices")
    }

    private func icon(_ notice: ServiceNotice) -> some View {
        Image(systemName: notice.severity == .minor ? "info.circle" : "exclamationmark.triangle.fill")
            .foregroundStyle(notice.severity == .minor ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
            .frame(width: 16)
    }

    private func row(_ notice: ServiceNotice) -> some View {
        let key = notice.title + notice.detail
        let expanded = open.contains(key)
        return Button {
            withAnimation(.snappy) { if expanded { open.remove(key) } else { open.insert(key) } }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                icon(notice)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(notice.title).font(.subheadline.weight(.semibold))
                        Spacer(minLength: 8)
                        SourceBadge(provider: notice.source)
                    }
                    if notice.severity == .closed {
                        Text("Routes through it are listed last").font(.footnote).foregroundStyle(Theme.warning)
                    }
                    if !notice.detail.isEmpty, expanded {
                        Text(notice.detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(expanded ? nil : 2)
                            .multilineTextAlignment(.leading)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(expanded ? "Shows less" : "Shows TfL's full notice")
    }
}

/// An operator's status line ("Minor delays"), opening to the full message.
struct AlertLine: View {
    var alert: ServiceAlert
    /// Worth knowing rather than a warning.
    var minor = false
    @State private var expanded = false

    var body: some View {
        Button {
            withAnimation(.snappy) { expanded.toggle() }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: minor ? "info.circle" : "exclamationmark.triangle.fill")
                    .foregroundStyle(minor ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
                VStack(alignment: .leading, spacing: 2) {
                    Text(alert.header).font(.caption.weight(.semibold))
                    if expanded, let detail = alert.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(expanded ? "" : "Shows the full message")
    }
}
