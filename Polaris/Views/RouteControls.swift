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

/// Everything that shapes the list, in one sheet as Maps' Options: when (leave now, depart at or
/// arrive by, with the wheel for the time), the order, and rules that take routes off the list.
/// The time applies on Done; the order and the rules apply as they change, and are remembered,
/// because they're usually about you ("I don't do buses") rather than the trip.
struct RouteOptionsSheet: View {
    var time: TimeMode
    var onDone: (TimeMode) -> Void
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @State private var kind: RouteOptions.TimeKind
    @State private var date: Date

    init(time: TimeMode, onDone: @escaping (TimeMode) -> Void) {
        self.time = time
        self.onDone = onDone
        _kind = State(initialValue: RouteOptions.TimeKind(time))
        _date = State(initialValue: time == .leaveNow ? .now : time.date)
    }

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            Form {
                Section("Time") {
                    Picker("Time", selection: $kind.animation(.snappy)) {
                        ForEach(RouteOptions.TimeKind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .modifier(SegmentedUnlessLarge())
                    .labelsHidden()
                    if kind != .now {
                        DatePicker(kind == .depart ? "Depart at" : "Arrive by", selection: $date, in: Date.now.addingTimeInterval(-3600)...)
                            .datePickerStyle(.wheel)
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                    }
                }

                Section("Sort by") {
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
            .navigationTitle("Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Not a cancel: it clears the rules and the time, and the sheet stays open.
                ToolbarItem(placement: .topBarLeading) {
                    Button("Reset") {
                        settings.routeFilter = RouteFilter()
                        withAnimation(.snappy) { kind = .now }
                    }
                    .disabled(settings.routeFilter.activeCount == 0 && kind == .now)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", role: .confirm) {
                        onDone(kind.time(at: date))
                        dismiss(or: paneClose)
                    }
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
