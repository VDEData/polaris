import ActivityKit
import SwiftUI
import WidgetKit

@main
struct PolarisWidgets: WidgetBundle {
    var body: some Widget {
        TripLiveActivity()
    }
}

/// The trip on the Lock Screen and in the Dynamic Island: what to do now, and a
/// countdown that keeps running without the app.
struct TripLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TripActivityAttributes.self) { context in
            LockScreenTrip(state: context.state, destination: context.attributes.destination, isStale: context.isStale)
                .activityBackgroundTint(Palette.paper)
                .activitySystemActionForegroundColor(Palette.ink)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    StepIcon(state: state, size: 40).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(state.countdownLabel).font(.caption2).foregroundStyle(.secondary)
                        Countdown(to: state.countdownTo, showsTime: state.showsTime)
                            .font(.title3.weight(.semibold))
                            .lineLimit(1)
                    }
                    // A running timer asks for little width, then wraps once it ticks.
                    .frame(minWidth: 64, alignment: .trailing)
                    .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(state.title).font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(context.isStale ? "Open Polaris to update" : state.detail).lineLimit(1)
                            Spacer()
                            Text("Arrive \(state.arrival, format: .dateTime.hour().minute())")
                        }
                        .foregroundStyle(.secondary)
                        if !context.isStale, let stops = state.stopsSummary {
                            Text(stops)
                                .fontWeight(state.approachingStop ? .semibold : .medium)
                                .foregroundStyle(state.approachingStop ? Palette.warningOnBlack : .white)
                                .lineLimit(1)
                        } else if !context.isStale, let detail = state.missDetail {
                            HStack(spacing: 5) {
                                if let cost = state.missCostText {
                                    Text("If missed \(cost)")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(state.missIsCostly ? Palette.warningOnBlack : .white)
                                }
                                Text(detail).foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                        }
                    }
                    .font(.footnote)
                    // Clear of the island's rounded bottom corners.
                    .padding(.horizontal, 10)
                }
            } compactLeading: {
                StepIcon(state: state, size: 22)
            } compactTrailing: {
                Countdown(to: state.countdownTo, showsTime: state.showsTime)
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: 52)
            } minimal: {
                StepIcon(state: state, size: 22)
            }
            .keylineTint(Palette.gold)
        }
    }
}

extension TripActivityAttributes.ContentState {
    /// A time, not a timer: once arrived, and for a ride whose departure is a guess, where Go gives
    /// the arrival beside the line ("Arrive" with a line is only ever that: `LiveTrip.noCountdown`).
    var showsTime: Bool { isArrived || (countdownLabel == "Arrive" && lineName != nil) }
}

/// The app's star-atlas colours (`Theme`), by day and by night.
private enum Palette {
    static let paper = adaptive(light: UIColor(red: 0.961, green: 0.965, blue: 0.980, alpha: 1),
                                dark: UIColor(red: 0.043, green: 0.059, blue: 0.110, alpha: 1))
    static let ink = adaptive(light: UIColor(red: 0.051, green: 0.082, blue: 0.188, alpha: 1),
                              dark: UIColor(red: 0.914, green: 0.929, blue: 0.965, alpha: 1))
    static let navy = Color(red: 0.051, green: 0.082, blue: 0.188)
    static let gold = Color(red: 0.949, green: 0.722, blue: 0.180)
    static let here = Color(red: 0.184, green: 0.435, blue: 0.922)
    static let warning = adaptive(light: UIColor(red: 0.761, green: 0.255, blue: 0.047, alpha: 1),
                                  dark: UIColor(red: 1.0, green: 0.561, blue: 0.353, alpha: 1))
    /// The Dynamic Island is black in either appearance.
    static let warningOnBlack = Color(red: 1.0, green: 0.561, blue: 0.353)

    private static func adaptive(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

    static func line(_ hex: String?) -> Color? {
        rgb(hex).map { Color(red: $0.r, green: $0.g, blue: $0.b) }
    }

    /// Pale lines (the Circle) take ink on top, not white.
    static func isPale(_ hex: String?) -> Bool {
        guard let c = rgb(hex) else { return false }
        return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b > 0.6
    }

    private static func rgb(_ hex: String?) -> (r: Double, g: Double, b: Double)? {
        guard let hex, hex.count == 6, let v = UInt32(hex, radix: 16) else { return nil }
        return (Double((v >> 16) & 0xFF) / 255, Double((v >> 8) & 0xFF) / 255, Double(v & 0xFF) / 255)
    }
}

private struct LockScreenTrip: View {
    var state: TripActivityAttributes.ContentState
    var destination: String
    var isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                StepIcon(state: state, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title).font(.headline).lineLimit(2)
                    Text(state.detail).font(.subheadline).foregroundStyle(Palette.ink.opacity(0.65)).lineLimit(2)
                }
                // The second line when it's needed, not "platform…" on one, and a little smaller
                // before the second line is cut.
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                Spacer(minLength: 4)
                // How long you have, and what it costs you if that isn't enough:
                // together they say whether to run or there's time for a coffee.
                VStack(alignment: .trailing, spacing: 0) {
                    Text(state.countdownLabel).font(.caption).foregroundStyle(Palette.ink.opacity(0.65))
                    Countdown(to: state.countdownTo, showsTime: state.showsTime, keepsWidth: true).font(.title3.weight(.semibold))
                    if !isStale, let cost = state.missCostText {
                        // Whole: the words on the left wrap instead. Not the timer, which asks for any width.
                        Text("If missed").font(.caption).foregroundStyle(Palette.ink.opacity(0.65)).padding(.top, 3)
                            .fixedSize()
                        Text(cost)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(state.missIsCostly ? Palette.warning : Palette.ink)
                            .fixedSize()
                    }
                }
                .lineLimit(1)
                .frame(minWidth: 64, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 3) {
                // Why it costs what it does, or live stops remaining while riding.
                if !isStale, let stops = state.stopsSummary {
                    Text(stops)
                        .fontWeight(state.approachingStop ? .semibold : .medium)
                        .foregroundStyle(state.approachingStop ? Palette.warning : Palette.ink)
                        .minimumScaleFactor(0.85)
                } else if !isStale, let detail = state.missDetail {
                    Text(detail).fontWeight(.medium).foregroundStyle(Palette.ink).minimumScaleFactor(0.85)
                }
                HStack(spacing: 6) {
                    Text(isStale ? "Open Polaris to update" : "Step \(state.step) of \(state.stepCount)")
                    Spacer(minLength: 4)
                    // A long name gives way; the time doesn't.
                    HStack(spacing: 0) {
                        Text(destination)
                        Text(" at \(state.arrival, format: .dateTime.hour().minute())").fixedSize()
                    }
                }
                .foregroundStyle(Palette.ink.opacity(0.65))
            }
            .lineLimit(1)
            // A little smaller before a name is cut.
            .minimumScaleFactor(0.85)
            .font(.footnote)
        }
        .foregroundStyle(Palette.ink)
        .padding(16)
        // The Lock Screen gives a Live Activity a fixed height: past this the words are cut.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

/// The mode, in the line's own colour when there is one.
private struct StepIcon: View {
    var state: TripActivityAttributes.ContentState
    var size: CGFloat

    var body: some View {
        // Walks take the blue that marks you on the map.
        let fill = Palette.line(state.lineColor) ?? Palette.here
        Image(systemName: state.symbol)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(Palette.isPale(state.lineColor) ? Palette.navy : .white)
            .frame(width: size, height: size)
            .background(fill, in: .circle)
            .overlay(Circle().strokeBorder(.white.opacity(0.5), lineWidth: 1))
    }
}

/// Counts down to a time, then holds at zero instead of counting up. More than an hour off it
/// says the time ("09:12"), as a timer would read "1:12:40"; once you've arrived, when.
/// `keepsWidth`: takes the room of "00:00" whatever it shows, so a time or a timer of ten
/// minutes or more is never cut ("12:…") by the words beside it, at any text size.
private struct Countdown: View {
    var to: Date
    var showsTime = false
    var keepsWidth = false

    var body: some View {
        if keepsWidth {
            Text(verbatim: "00:00").monospacedDigit().hidden().fixedSize()
                .overlay(alignment: .trailing) { value }
        } else {
            value
        }
    }

    @ViewBuilder private var value: some View {
        let left = to.timeIntervalSinceNow
        if showsTime || left > 60 * 60 {
            Text(to, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                .monospacedDigit()
        } else if left > 0 {
            Text(timerInterval: Date.now...to, countsDown: true)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        } else {
            Text("Now")
        }
    }
}
