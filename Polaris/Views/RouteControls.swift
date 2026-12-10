import SwiftUI

/// The line under From and To on the routes page, as Maps keeps its choices behind one Options
/// button: the time always, then the sort and the filters only when they aren't the usual.
enum RouteOptions {
    /// "Leave now", "Arrive by 10:31 · Fastest first · 2 filters".
    static func summary(time: TimeMode, sort: SortOrder, filters: Int, now: Date = .now, calendar: Calendar = .current) -> String {
        var parts = [timeLabel(time, now: now, calendar: calendar)]
        if sort != .best { parts.append("\(sort.label) first") }
        if filters > 0 { parts.append(filters == 1 ? "1 filter" : "\(filters) filters") }
        return parts.joined(separator: " · ")
    }

    /// "Depart 18:00", "Arrive by 09:00 tomorrow", "Depart 09:00 Sat 12 Dec": the day whenever it
    /// isn't today.
    static func timeLabel(_ time: TimeMode, now: Date = .now, calendar: Calendar = .current) -> String {
        let words: String, date: Date
        switch time {
        case .leaveNow: return "Leave now"
        case .departAt(let at): (words, date) = ("Depart", at)
        case .arriveBy(let at): (words, date) = ("Arrive by", at)
        }
        return [words, clock(date, calendar: calendar), day(date, now: now, calendar: calendar)].compactMap { $0 }.joined(separator: " ")
    }

    /// A depart-at time gone by less than this runs as set: it's as good as leaving now, and the
    /// routes already gone show greyed. An arrival time that has passed never runs.
    static let departGrace: TimeInterval = 10 * 60

    /// The earliest the time can be set to: the start of today, so an hour earlier today is never
    /// refused (a refused hour kept its minutes: 09:00 typed at 14:08 became 14:00). No earlier day.
    static func earliest(now: Date, calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: now)
    }

    /// The trip's own time has gone by: a departure more than `departGrace` ago, an arrival at or
    /// before now.
    static func hasPassed(_ time: TimeMode, now: Date) -> Bool {
        switch time {
        case .leaveNow: false
        case .departAt(let date): date < now.addingTimeInterval(-departGrace)
        case .arriveBy(let date): date <= now
        }
    }

    /// When `hasPassed` turns true for this time: just after then it has passed, and not before.
    static func passesAt(_ time: TimeMode) -> Date? {
        switch time {
        case .leaveNow: nil
        case .departAt(let date): date.addingTimeInterval(departGrace)
        case .arriveBy(let date): date
        }
    }

    /// The moments the note under the time (`passedNote`) can next change: as the time passes, and
    /// at midnight, when its day words move on. The sheet redraws the note then, so it says what
    /// Done would do at any moment.
    static func noteChanges(_ time: TimeMode, now: Date, calendar: Calendar = .current) -> [Date] {
        let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
        return [passesAt(time).map { $0.addingTimeInterval(0.001) }, midnight].compactMap { $0 }.filter { $0 > now }.sorted()
    }

    /// The time as Options applies it: one that has passed today moves to the same time tomorrow
    /// (`passedNote` says so while it's set, and every label then says "tomorrow").
    static func settled(_ time: TimeMode, now: Date, calendar: Calendar = .current) -> TimeMode {
        var time = time
        for _ in 0..<7 where hasPassed(time, now: now) {
            guard let later = calendar.date(byAdding: .day, value: 1, to: time.date) else { break }
            time = RouteOptions.TimeKind(time).time(at: later)
        }
        return time
    }

    /// "09:00 has passed today, so this plans for tomorrow, Fri 11 Dec": said under the time while
    /// it's set to one that will move. Just past midnight yesterday's time moves to later today:
    /// "23:50 has passed, so this plans for later today". Nil while it won't move.
    static func passedNote(_ time: TimeMode, now: Date, calendar: Calendar = .current) -> String? {
        let settled = settled(time, now: now, calendar: calendar)
        guard settled != time else { return nil }
        let passed = "\(clock(time.date, calendar: calendar)) has passed\(calendar.isDate(time.date, inSameDayAs: now) ? " today" : "")"
        guard let day = day(settled.date, now: now, calendar: calendar) else { return "\(passed), so this plans for later today" }
        let date = calendar.isDate(settled.date, inSameDayAs: calendar.date(byAdding: .day, value: 1, to: now) ?? now)
            ? ", \(dateWords(settled.date, calendar: calendar))" : ""
        return "\(passed), so this plans for \(day)\(date)"
    }

    /// The day a time is on when it isn't today: "tomorrow", "Sat 12 Dec".
    static func day(_ date: Date, now: Date, calendar: Calendar = .current) -> String? {
        if calendar.isDate(date, inSameDayAs: now) { return nil }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow"
        }
        return dateWords(date, calendar: calendar)
    }

    /// The day in full for a heading, when it isn't today: "Tomorrow, Fri 11 Dec", "Sat 12 Dec".
    static func dayHeading(_ date: Date, now: Date, calendar: Calendar = .current) -> String? {
        guard let day = day(date, now: now, calendar: calendar) else { return nil }
        return day == "tomorrow" ? "Tomorrow, \(dateWords(date, calendar: calendar))" : day
    }

    /// "Sat 12 Dec", in the calendar's time zone and locale.
    static func dateWords(_ date: Date, calendar: Calendar = .current) -> String {
        date.formatted(format(calendar).weekday(.abbreviated).day().month(.abbreviated))
    }

    /// "14:05" as `Date.clock` says it, in the calendar's time zone, for the labels that also say
    /// the day: the two always agree.
    static func clock(_ date: Date, calendar: Calendar = .current) -> String {
        date.formatted(format(calendar).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    private static func format(_ calendar: Calendar) -> Date.FormatStyle {
        Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
    }

    /// The three ways to set the time, as the segmented control offers them.
    enum TimeKind: String, CaseIterable, Identifiable {
        case now = "Leave now", depart = "Depart at", arrive = "Arrive by"
        var id: Self { self }

        init(_ time: TimeMode) {
            switch time {
            case .leaveNow: self = .now
            case .departAt: self = .depart
            case .arriveBy: self = .arrive
            }
        }

        func time(at date: Date) -> TimeMode {
            switch self {
            case .now: .leaveNow
            case .depart: .departAt(date)
            case .arrive: .arriveBy(date)
            }
        }
    }
}

/// Options' state, owned by the routes page so a fold that rebuilds the sheet as a panel (or the
/// panel as a sheet) finds it as it was, and observed by the sheet so the panel redraws as it
/// changes. The order and the rules are remembered settings and apply as they change: no
/// request is needed, the list re-ranks. The time is the trip's: it is held here while Options
/// is open and applies once, when Options closes, whichever way it closes, so a search runs once.
@MainActor @Observable
final class RouteOptionsModel {
    /// The time as Options shows it, pending until Options closes.
    var time: TimeMode = .leaveNow
    /// Options is up (a sheet, or the panel beside the list).
    private(set) var isShowing = false
    let settings: AppSettings

    init(settings: AppSettings) { self.settings = settings }

    var kind: RouteOptions.TimeKind { RouteOptions.TimeKind(time) }

    /// Nothing differs from the usual: Reset has nothing to do.
    var isUsual: Bool {
        time == .leaveNow && settings.sortOrder == .best && settings.routeFilter.activeCount == 0
    }

    /// The trip's time when Options opened: left as it was, it applies as it was, even if it has
    /// passed since (the routes page says so), rather than moving to tomorrow unasked.
    private var opened: TimeMode = .leaveNow

    /// Options opens on the trip's time. Asked again while it's up (its button stays tappable
    /// beside the panel on the open Duo), it keeps what's set.
    func show(current: TimeMode) {
        guard !isShowing else { return }
        time = current
        opened = current
        isShowing = true
    }

    /// Switching to Depart at or Arrive by keeps a time already set. From Leave now, Depart at
    /// starts now and Arrive by an hour ahead, on the next five minutes: an arrival now has
    /// already passed.
    func pick(_ kind: RouteOptions.TimeKind, now: Date = .now) {
        guard time == .leaveNow else {
            time = kind.time(at: time.date)
            return
        }
        let start = kind == .arrive
            ? Date(timeIntervalSinceReferenceDate: (now.addingTimeInterval(3600).timeIntervalSinceReferenceDate / 300).rounded(.up) * 300)
            : now
        time = kind.time(at: start)
    }

    /// The wheel moved: the same kind, at the new time. Leave now has no wheel.
    func setDate(_ date: Date) {
        guard time != .leaveNow else { return }
        time = kind.time(at: date)
    }

    /// What the sheet says under the time: the one set has passed, and closing plans it for
    /// tomorrow. Nothing for the trip's own time left as it was, which applies as it was.
    func rollNote(now: Date = .now, calendar: Calendar = .current) -> String? {
        time == opened ? nil : RouteOptions.passedNote(time, now: now, calendar: calendar)
    }

    /// Time, order and rules back to the usual.
    func reset() {
        time = .leaveNow
        settings.sortOrder = .best
        settings.routeFilter = RouteFilter()
    }

    /// Options closed (Done, swiped down, the panel closed) or a route opened over it: the time
    /// applies to the trip if it changed, once; set to one that has passed today, it applies as
    /// tomorrow's (`RouteOptions.settled`). A time left as it opened touches nothing, so a bar tap
    /// or a pull while the panel was up (wide open) keeps the trip it set. When the routes page
    /// itself has gone (Back), nothing applies: nothing is searched for a page no one will see.
    /// True when the trip changed.
    @discardableResult
    func dismissed(pageStays: Bool, applyingTo query: inout JourneyQuery, now: Date = .now,
                   calendar: Calendar = .current) -> Bool {
        guard isShowing else { return false }
        isShowing = false
        guard pageStays, time != opened else { return false }
        let applied = RouteOptions.settled(time, now: now, calendar: calendar)
        guard applied != query.time else { return false }
        query.time = applied
        return true
    }
}

/// Everything that shapes the list, in one sheet as Maps' Options: when (leave now, depart at or
/// arrive by, with buttons for the day and the time), the order, and rules that take routes off the list.
/// The order and rules apply as they change; the time applies when Options closes; Reset puts
/// all three back.
struct RouteOptionsSheet: View {
    @Bindable var model: RouteOptionsModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @Environment(Router.self) private var router

    var body: some View {
        @Bindable var settings = model.settings
        NavigationStack {
            // The note under the time is worked out at the timeline's own moments: now, the moment
            // the time passes, and midnight, the only times it can change, so it always says what
            // Done would do. Only `moment` is read inside: SwiftUI can draw a timeline's later
            // moments ahead of time, and the clock read then is too early. Around the whole form,
            // as a row of its own left an empty row while there was no note.
            let drawn = Date.now
            TimelineView(.explicit([drawn] + RouteOptions.noteChanges(model.time, now: drawn))) { context in
                let moment = context.date
                Form {
                    Section("Time") {
                        Picker("Time", selection: Binding { model.kind } set: { kind in
                            withAnimation(.snappy) { model.pick(kind) }
                        }) {
                            ForEach(RouteOptions.TimeKind.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .modifier(SegmentedUnlessLarge())
                        .labelsHidden()
                        if model.kind != .now {
                            // The day and the time as buttons, as the alert editor's times are: a
                            // wheel here turned under a swipe meant for the sheet (Thu 10 Dec became
                            // Sat 26 Dec). From the start of today, so no hour today is refused.
                            let title = model.kind == .depart ? "Depart at" : "Arrive by"
                            let date = Binding { model.time.date } set: { model.setDate($0) }
                            if router.isPane {
                                InlineDayAndTime(title: title, date: date, earliest: RouteOptions.earliest(now: .now))
                            } else {
                                DatePicker(title, selection: date, in: RouteOptions.earliest(now: .now)...)
                                    .datePickerStyle(.compact)
                            }
                            if let note = model.rollNote(now: moment) {
                                Label(note, systemImage: "calendar.badge.clock")
                                    .font(.footnote)
                                    .foregroundStyle(Theme.ink)
                            }
                        }
                        Picker("Sort by", selection: $settings.sortOrder) {
                            ForEach(SortOrder.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.menu)
                    }

                    Section("Changes") {
                        Picker("Changes", selection: $settings.routeFilter.maxChanges) {
                            Text("Any").tag(Int?.none)
                            Text("Up to 1").tag(Int?.some(1))
                            Text("Direct only").tag(Int?.some(0))
                        }
                        .modifier(SegmentedUnlessLarge())
                        .labelsHidden()
                    }

                    Section("Walking") {
                        Picker("Walking", selection: $settings.routeFilter.maxWalkMinutes) {
                            Text("Any").tag(Int?.none)
                            Text("Up to 10 min").tag(Int?.some(10))
                            Text("Up to 5 min").tag(Int?.some(5))
                        }
                        .modifier(SegmentedUnlessLarge())
                        .labelsHidden()
                    }

                    Section("Avoid") {
                        ForEach(ModeGroup.allCases) { group in
                            Toggle(isOn: Binding(
                                get: { settings.routeFilter.avoided.contains(group) },
                                set: { avoid in
                                    if avoid { settings.routeFilter.avoided.insert(group) } else { settings.routeFilter.avoided.remove(group) }
                                })) {
                                Label {
                                    Text(group.label)
                                    if let detail = group.detail { Text(detail) }
                                } icon: {
                                    Image(systemName: group.symbol).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .listSectionSpacing(.compact)
                // As a panel on the open Duo, the panel's material shows through, as the sheet's does.
                .scrollContentBackground(router.isPane ? .hidden : .automatic)
            }
            .navigationTitle("Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Not a cancel: it puts time, order and rules back, and the sheet stays open.
                ToolbarItem(placement: .topBarLeading) {
                    Button("Reset") { withAnimation(.snappy) { model.reset() } }
                        .disabled(model.isUsual)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", role: .confirm) { dismiss(or: paneClose) }
                }
            }
        }
    }
}

/// The day and the time as buttons that open their picker in the list, as Calendar's event
/// editor does. For Options as a panel on the open Duo's map half: that half sits under the
/// list's own sheet, so a compact picker there can't open its popover (UIKit refuses, "already
/// presenting") and its buttons only turned blue. The calendar and the wheel show only after a
/// tap, so a swipe through the list doesn't turn them by chance.
private struct InlineDayAndTime: View {
    let title: String
    @Binding var date: Date
    let earliest: Date
    @State private var open: Part?
    @Environment(\.dynamicTypeSize) private var typeSize

    private enum Part { case day, time }

    var body: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            Text(title).fixedSize(horizontal: !stacked, vertical: false)
            if !stacked { Spacer(minLength: 8) }
            // First call on the row's width, so the two sit side by side whenever they fit.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
            .layoutPriority(1)
        }
        if open == .day {
            DatePicker(title, selection: $date, in: earliest..., displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
        } else if open == .time {
            DatePicker(title, selection: $date, in: earliest..., displayedComponents: .hourAndMinute)
                .datePickerStyle(.wheel)
                .labelsHidden()
                .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var buttons: some View {
        // "Fri 11 Dec", as the routes header says it.
        button(date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)), part: .day, spoken: "Day")
        button(date.clock, part: .time, spoken: "Time")
    }

    private func button(_ text: String, part: Part, spoken: String) -> some View {
        Button {
            withAnimation(.snappy) { open = open == part ? nil : part }
        } label: {
            Text(text)
                .monospacedDigit()
                .foregroundStyle(open == part ? Theme.tint : .primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color(.tertiarySystemFill), in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(spoken), \(text)")
        .accessibilityHint(open == part ? "Hides the picker" : "Shows the picker")
    }
}

/// Segments cut their labels at the largest text sizes: a menu there instead.
struct SegmentedUnlessLarge: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize { content.pickerStyle(.menu) } else { content.pickerStyle(.segmented) }
    }
}
