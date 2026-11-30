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

extension RouteOptions {
    /// What Options sets, as one value: the trip's time and the remembered order and rules. The
    /// routes page holds it (the time in its query, the rest in AppSettings), so the sheet keeps
    /// nothing of its own: a fold that rebuilds the sheet as a panel loses nothing, and every
    /// change applies as it's made, as in Maps' Options. Done only closes.
    struct Choices: Equatable {
        var time: TimeMode
        var sort: SortOrder
        var filter: RouteFilter

        static let usual = Choices(time: .leaveNow, sort: .best, filter: RouteFilter())

        /// Nothing differs from the usual: Reset has nothing to do.
        var isUsual: Bool { self == .usual }

        var kind: TimeKind { TimeKind(time) }

        /// Switching to Depart at or Arrive by keeps a time already on the wheel, or starts from now.
        mutating func pick(_ kind: TimeKind, now: Date = .now) {
            time = kind.time(at: time == .leaveNow ? now : time.date)
        }

        /// The wheel moved: the same kind, at the new time. Leave now has no wheel.
        mutating func setDate(_ date: Date) {
            guard time != .leaveNow else { return }
            time = kind.time(at: date)
        }

        mutating func reset() { self = .usual }
    }
}

/// Everything that shapes the list, in one sheet as Maps' Options: when (leave now, depart at or
/// arrive by, with the wheel for the time), the order, and rules that take routes off the list.
/// Each change applies as it is made; Done closes; Reset puts all three back.
struct RouteOptionsSheet: View {
    @Binding var choices: RouteOptions.Choices
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose

    var body: some View {
        NavigationStack {
            Form {
                Section("Time") {
                    Picker("Time", selection: Binding { choices.kind } set: { kind in
                        withAnimation(.snappy) { choices.pick(kind) }
                    }) {
                        ForEach(RouteOptions.TimeKind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .modifier(SegmentedUnlessLarge())
                    .labelsHidden()
                    if choices.kind != .now {
                        DatePicker(choices.kind == .depart ? "Depart at" : "Arrive by",
                                   selection: Binding { choices.time.date } set: { choices.setDate($0) },
                                   in: Date.now.addingTimeInterval(-3600)...)
                            .datePickerStyle(.wheel)
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                    }
                }

                Section {
                    Picker("Sort by", selection: $choices.sort) {
                        ForEach(SortOrder.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                }

                Section("Changes") {
                    Picker("Changes", selection: $choices.filter.maxChanges) {
                        Text("Any").tag(Int?.none)
                        Text("Up to 1").tag(Int?.some(1))
                        Text("Direct only").tag(Int?.some(0))
                    }
                    .modifier(SegmentedUnlessLarge())
                    .labelsHidden()
                }

                Section("Walking") {
                    Picker("Walking", selection: $choices.filter.maxWalkMinutes) {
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
                            get: { choices.filter.avoided.contains(group) },
                            set: { avoid in
                                if avoid { choices.filter.avoided.insert(group) } else { choices.filter.avoided.remove(group) }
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
            .navigationTitle("Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Not a cancel: it puts time, order and rules back, and the sheet stays open.
                ToolbarItem(placement: .topBarLeading) {
                    Button("Reset") { withAnimation(.snappy) { choices.reset() } }
                        .disabled(choices.isUsual)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", role: .confirm) { dismiss(or: paneClose) }
                }
            }
        }
    }
}

/// Segments cut their labels at the largest text sizes: a menu there instead.
private struct SegmentedUnlessLarge: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize { content.pickerStyle(.menu) } else { content.pickerStyle(.segmented) }
    }
}
