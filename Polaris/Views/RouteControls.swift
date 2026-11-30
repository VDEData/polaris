import SwiftUI

/// The line under From and To on the routes page, as Maps keeps its choices behind one Options
/// button: the time always, then the sort and the filters only when they aren't the usual.
enum RouteOptions {
    /// "Leave now", "Arrive by 10:31 · Fastest first · 2 filters".
    static func summary(time: TimeMode, sort: SortOrder, filters: Int) -> String {
        var parts = [timeLabel(time)]
        if sort != .best { parts.append("\(sort.label) first") }
        if filters > 0 { parts.append(filters == 1 ? "1 filter" : "\(filters) filters") }
        return parts.joined(separator: " · ")
    }

    static func timeLabel(_ time: TimeMode) -> String {
        switch time {
        case .leaveNow: "Leave now"
        case .departAt(let date): "Depart \(date.clock)"
        case .arriveBy(let date): "Arrive by \(date.clock)"
        }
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

    /// Options opens on the trip's time. Asked again while it's up (its button stays tappable
    /// beside the panel on the open Duo), it keeps what's on the wheel.
    func show(current: TimeMode) {
        guard !isShowing else { return }
        time = current
        isShowing = true
    }

    /// Switching to Depart at or Arrive by keeps a time already on the wheel, or starts from now.
    func pick(_ kind: RouteOptions.TimeKind, now: Date = .now) {
        time = kind.time(at: time == .leaveNow ? now : time.date)
    }

    /// The wheel moved: the same kind, at the new time. Leave now has no wheel.
    func setDate(_ date: Date) {
        guard time != .leaveNow else { return }
        time = kind.time(at: date)
    }

    /// Time, order and rules back to the usual.
    func reset() {
        time = .leaveNow
        settings.sortOrder = .best
        settings.routeFilter = RouteFilter()
    }

    /// Options closed (Done, swiped down, the panel closed) or a route opened over it: the time
    /// applies to the trip if it changed, once. When the routes page itself has gone (Back), it
    /// doesn't: nothing is searched for a page no one will see. True when the trip changed.
    @discardableResult
    func dismissed(pageStays: Bool, applyingTo query: inout JourneyQuery) -> Bool {
        guard isShowing else { return false }
        isShowing = false
        guard pageStays, time != query.time else { return false }
        query.time = time
        return true
    }
}

/// Everything that shapes the list, in one sheet as Maps' Options: when (leave now, depart at or
/// arrive by, with the wheel for the time), the order, and rules that take routes off the list.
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
                        DatePicker(model.kind == .depart ? "Depart at" : "Arrive by",
                                   selection: Binding { model.time.date } set: { model.setDate($0) },
                                   in: Date.now.addingTimeInterval(-3600)...)
                            .datePickerStyle(.wheel)
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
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

/// Segments cut their labels at the largest text sizes: a menu there instead.
struct SegmentedUnlessLarge: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize { content.pickerStyle(.menu) } else { content.pickerStyle(.segmented) }
    }
}
