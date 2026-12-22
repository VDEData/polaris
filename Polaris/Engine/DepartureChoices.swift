import Foundation

/// The few departures a ride's row offers, around yours, and what each would mean.
struct DepartureChoices: Equatable, Sendable {
    struct Choice: Identifiable, Equatable, Sendable {
        var departure: Departure
        /// The one the route is going for.
        var isYours: Bool
        /// Under the time: how long until yours goes, or what another does to when you get there.
        var caption: String
        /// The caption is the time until it leaves, where nothing says what it would do to the trip.
        var isWait = false
        /// You can't be at the stop by then, even at a run.
        var isTooSoon = false
        /// Walking wouldn't get you there in time for it; running would.
        var needsRun = false
        /// Its line, where it isn't the ride's.
        var line: String?

        var id: String { departure.id }
        /// Struck through: cancelled, or on a line with no service.
        var isOff: Bool { departure.isCancelled || departure.notRunning != nil }
    }

    var choices: [Choice] = []
    /// How many more there are on the full list.
    var more = 0

    var yours: Choice? { choices.first(where: \.isYours) }

    /// - Parameters:
    ///   - ready: when you can be at the stop at the soonest.
    ///   - run: how much sooner than that a run would have you there.
    ///   - differences: what each would do to when you get there, where the route has worked it out;
    ///     one it leaves out is past what the later rides' departures cover.
    ///   - room: how many fit.
    static func make(_ board: DepartureBoard?, for ride: Leg, ready: Date, run: TimeInterval = 0, now: Date, differences: [String: TimeInterval]? = nil,
                     room: Int) -> DepartureChoices {
        guard let board else { return DepartureChoices() }
        // Gone ones are no choice; yours stays until the route moves on from it.
        let open = board.departures.filter { !$0.hasGone(at: now) || $0.id == board.plannedID }
        guard !open.isEmpty, room > 0 else { return DepartureChoices() }
        // From the one before the first you can make, so there's one to run for. It doesn't move when
        // you tap: what you tapped stays under your finger.
        let first = open.firstIndex { !$0.isCancelled && !$0.isTooSoon(for: ride, ready: ready) } ?? open.count - 1
        var start = max(0, first - 1)
        if let yours = open.firstIndex(where: { $0.id == board.plannedID }) {
            if yours < start { start = yours }
            // With one after it, to see what missing it costs.
            if yours > start + room - 1 { start = yours - room + (yours < open.count - 1 && room > 1 ? 2 : 1) }
        }
        start = max(0, min(start, open.count - room))
        let shown = open[start..<min(open.count, start + room)]
        return DepartureChoices(choices: shown.map { departure in
            choice(departure, on: board, for: ride, ready: ready, run: run, now: now, difference: differences?[departure.id], isWholeRoute: differences != nil)
        }, more: open.count - shown.count)
    }

    private static func choice(_ departure: Departure, on board: DepartureBoard, for ride: Leg, ready: Date, run: TimeInterval, now: Date,
                               difference: TimeInterval?, isWholeRoute: Bool) -> Choice {
        let yours = departure.id == board.plannedID
        let tooSoon = !yours && departure.isTooSoon(for: ride, ready: ready, run: run)
        let isWait = yours || (isWholeRoute && difference == nil)
        let caption: String = if departure.notRunning != nil {
            "not running"
        } else if departure.isCancelled {
            "cancelled"
        } else if departure.reportedClosed != nil {
            "may not run"
        } else if tooSoon {
            "too soon"
        } else if isWait {
            // Yours; or past what the later rides' boards cover: when it leaves, not a comparison of another kind.
            wait(until: departure.expected, now: now) ?? (yours ? "yours" : "later")
        } else {
            change(difference ?? board.shownDifference(departure) ?? departure.expected.timeIntervalSince(ride.departure))
        }
        let line = ride.line.flatMap { Journey.normalise($0) == Journey.normalise(departure.line) ? nil : LinePill.shortName(departure.line) }
        return Choice(departure: departure, isYours: yours, caption: caption, isWait: isWait, isTooSoon: tooSoon,
                      needsRun: !tooSoon && departure.needsRun(for: ride, ready: ready, now: now), line: line)
    }

    /// "in 6 min", "now". Past an hour the time above says enough.
    static func wait(until date: Date, now: Date) -> String? {
        let minutes = Int((date.timeIntervalSince(now) / 60).rounded(.down))
        return minutes < 1 ? "now" : minutes < 60 ? "in \(minutes) min" : nil
    }

    /// What another departure does to when you get there: "+3 min", "−6 min", "same".
    static func change(_ seconds: TimeInterval) -> String {
        abs(seconds) < 30 ? "same" : seconds.signedMinutesText
    }

    /// `change` in words, for VoiceOver.
    static func spokenChange(_ change: String) -> String {
        guard change != "same" else { return "gets you there at the same time" }
        return "gets you there \(change.drop { $0 == "+" || $0 == "−" }) \(change.hasPrefix("−") ? "sooner" : "later")"
    }

    /// A choice in words, for VoiceOver. Where more than one line serves the ride, each says whose it is.
    static func spoken(_ choice: Choice, ride: Leg, now: Date, isShared: Bool = false) -> String {
        var parts = [choice.departure.expected.clock]
        if let line = choice.line ?? (isShared ? ride.line.map(LinePill.shortName) : nil) { parts.append(line) }
        if choice.isOff || choice.departure.reportedClosed != nil || choice.isTooSoon {
            parts.append(choice.isTooSoon ? "leaves before you can get there" : choice.caption)
        } else if choice.isWait {
            let wait = wait(until: choice.departure.expected, now: now)
            if let wait { parts.append(wait == "now" ? "leaving now" : "leaves \(wait)") } else if choice.isYours { parts.append("yours") }
        } else {
            parts.append(spokenChange(choice.caption))
        }
        if choice.needsRun, !choice.isOff { parts.append("if you run") }
        if choice.departure.isRealtime, !choice.isOff { parts.append("live") }
        return parts.joined(separator: ", ")
    }
}

/// One line about the departure a ride is going for: where the bus is, whether the train is on
/// time, or why it isn't the one you chose.
enum RideStatus: Equatable, Sendable {
    case live(String)
    case onTime
    case late(String)
    case warning(String)
    case quiet(String)
    case looking

    /// - Parameters:
    ///   - bus: yours, on the road.
    ///   - lost: the one you tapped, let go of since.
    ///   - state: what TfL can say about a bus ride's buses.
    ///   - notRunningShown: the page has already said why the ride has no service.
    static func make(_ service: Departure?, bus: BusSnapshot.Approach?, lost: PlannedTrip.Lost?, state: RideTimes.State?,
                     ready: Date, now: Date, notRunningShown: Bool) -> RideStatus? {
        if let service {
            if let reason = service.notRunning { return notRunningShown ? nil : .warning("The \(service.scheduled.clock) isn't running. \(reason)") }
            if let checked = service.reportedClosed {
                return .warning("TfL said at \(checked.clock) that the \(service.scheduled.clock) wasn't running. Check before you go.")
            }
            if service.isCancelled { return .warning("The \(service.scheduled.clock) is cancelled.") }
        }
        if let lost {
            let time = lost.pick.time.clock
            let went = switch lost.reason {
            case .cancelled: "The \(time) is cancelled."
            case _ where lost.pick.time < now: "The \(time) has gone."
            case .gone, .notComing: "The \(time) isn't coming."
            case .tooFar: "You can't make the \(time) now."
            }
            return .warning(service.map { "\(went) This is the \($0.expected.clock)." } ?? went)
        }
        guard let service else { return nil }
        // Leaving before you can walk there: worth hurrying for, or a run. At the stop already it's neither.
        let short = ready > now.addingTimeInterval(Departure.atStop) ? ready.timeIntervalSince(service.expected) : 0
        if let bus {
            let place = LiveBusSummary.stopsAway(bus)
            return .live(short > PlannedTrip.hurry ? "Run for this one. \(place)" : short > 0 ? "Tight: hurry for this one. \(place)" : place)
        }
        if short > 0 { return .warning(short > PlannedTrip.hurry ? "You'd have to run for this one" : "Tight: you'd have to hurry") }
        if service.isLate { return .late("\(Int((service.delay / 60).rounded())) min late") }
        switch state {
        case .loading: return .looking
        case .unavailable: return .quiet("Live times unavailable")
        // Due inside the half hour TfL looks ahead, and it isn't following one: worth knowing.
        case .live where !service.isTracked && service.mode == .bus && service.expected < now.addingTimeInterval(DepartureBoard.liveCover),
             .noBuses where service.expected < now.addingTimeInterval(DepartureBoard.liveCover):
            return .quiet("Timetable only, no live bus yet")
        default: return service.isRealtime && !service.isTracked && service.mode != .bus ? .onTime : nil
        }
    }
}

extension Departure {
    /// It leaves before you could be at its stop, even running there.
    func isTooSoon(for ride: Leg, ready: Date, run: TimeInterval = 0) -> Bool {
        expected < ready.addingTimeInterval(extraWalk(from: ride) - run - PlannedTrip.hurry)
    }

    /// Walking, you'd be there after it has left.
    func needsRun(for ride: Leg, ready: Date, now: Date) -> Bool {
        let there = ready.addingTimeInterval(extraWalk(from: ride))
        return there > now.addingTimeInterval(Self.atStop) && expected < there
    }

    /// This near to being at a stop, you're there: there's nothing to run for.
    static let atStop: TimeInterval = 30
}
