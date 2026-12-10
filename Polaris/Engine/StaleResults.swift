import Foundation

/// When a list of routes has gone out of date, worked out from the clock and where you are. It
/// only decides what the list says (a route greyed, the "times have moved on" bar): nothing here
/// searches, and neither does a clock tick or a move. A search starts from a tap.
enum StaleResults {
    /// A route counts as gone this long after its time to set off, as Go and the journey page
    /// count a departure (`TripTimeline.catchGrace`, `JourneySheet.leaveText`).
    static let grace: TimeInterval = 60
    /// A leave-now list older than this is worth asking again: live times move.
    static let maxAge: TimeInterval = 10 * 60
    /// Moved further than this from where you were when a start at your location was searched.
    static let movedDistance: Double = 400

    enum Reason: Equatable, Sendable {
        /// The trip's own time has passed (`RouteOptions.hasPassed`): a tap searches from now.
        case timePassed
        /// The best route was still catchable when found and has gone since.
        case leadGone(at: Date)
        /// A leave-now list found this many minutes ago.
        case old(minutes: Int)
        /// A start at your location, and you've moved well away since the search.
        case moved
    }

    /// Gone: its time to set off has passed, with the minute's grace. A walk all the way goes
    /// whenever you do.
    static func isGone(_ journey: Journey, now: Date) -> Bool {
        !journey.isWalkOnly && now > journey.departure.addingTimeInterval(grace)
    }

    /// The later times a card offers ("Or leave at"), less those that have gone.
    static func stillToCome(_ times: [Date], now: Date) -> [Date] {
        times.filter { now <= $0.addingTimeInterval(grace) }
    }

    /// Why the list is out of date, or nil while it still holds. Never true just after a search:
    /// a best route already gone when found, or no fix at the time, would bring the bar back after
    /// its own tap.
    /// - Parameters:
    ///   - searchedAt: when the list's search started.
    ///   - searchedFrom: where you were (your last fix) when it started, for a start at your location.
    ///   - here: where you are now.
    static func reason(time: TimeMode, lead: Journey?, searchedAt: Date?, startsHere: Bool,
                       searchedFrom: Coordinate?, here: Coordinate?, now: Date) -> Reason? {
        if RouteOptions.hasPassed(time, now: now) { return .timePassed }
        guard let searchedAt else { return nil }
        if let lead, !isGone(lead, now: searchedAt), isGone(lead, now: now) { return .leadGone(at: lead.departure) }
        // A list for a time set ahead doesn't age by the minute, and where you are now isn't
        // where you'll start from then.
        guard time == .leaveNow else { return nil }
        if startsHere, let searchedFrom, let here, searchedFrom.distance(to: here) > movedDistance { return .moved }
        let age = now.timeIntervalSince(searchedAt)
        return age > maxAge ? .old(minutes: Int(age / 60)) : nil
    }

    /// What a tap on the bar does: the same trip again, or for a time that has passed, the trip
    /// from now. A changed trip is searched by the page's task, so a tap is always one search.
    static func refreshed(_ query: JourneyQuery, for reason: Reason) -> (query: JourneyQuery, searchesAgain: Bool) {
        guard reason == .timePassed else { return (query, true) }
        var fromNow = query
        fromNow.time = .leaveNow
        return (fromNow, false)
    }

    /// The bar's line under "Times have moved on".
    static func detail(_ reason: Reason, time: TimeMode, now: Date = .now) -> String {
        switch reason {
        case .timePassed: "\(RouteOptions.timeLabel(time, now: now)) has passed"
        case .leadGone(let at): "The best route was due to leave at \(at.clock)"
        case .old(let minutes): "Found \(minutes) min ago"
        case .moved: "You've moved since these were found"
        }
    }
}

#if DEBUG
/// Launch flags for checking honest times on screen, with `-demo -demoDisrupted` (canned routes,
/// nothing fetched).
enum TimesDemo {
    /// `-demoStale`: the first list was found 9 minutes ago and its routes start 8 minutes
    /// earlier, so the first ones have gone and the bar is up. A search after that is current.
    static let stale = ProcessInfo.processInfo.arguments.contains("-demoStale")
    @MainActor private static var staleUsed = false

    /// True for the first search only, with `-demoStale`.
    @MainActor static func takeStale() -> Bool {
        defer { staleUsed = true }
        return stale && !staleUsed
    }
    /// `-demoTomorrow`: the demo trip departs at 09:00 tomorrow, and the canned routes move there.
    static let tomorrow = ProcessInfo.processInfo.arguments.contains("-demoTomorrow")

    /// `-demoOptions`: Options opens once the routes are in. With `-demoTypedNine` its time is
    /// set to 09:00 today, as if typed in the afternoon, so the sheet says it plans for tomorrow.
    static let options = ProcessInfo.processInfo.arguments.contains("-demoOptions")
    static let typedNine = ProcessInfo.processInfo.arguments.contains("-demoTypedNine")

    static var nineToday: Date {
        Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: .now) ?? .now
    }

    static var tomorrowMorning: Date {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: .now) ?? .now
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    /// The canned routes moved to the trip's time when it's set well ahead, or back for `stale`.
    static func retimed(_ journeys: [Journey], for query: JourneyQuery, stale: Bool) -> [Journey] {
        var shift: TimeInterval = stale ? -8 * 60 : 0
        if let first = journeys.map(\.departure).min(), query.time.date.timeIntervalSinceNow > 3600 {
            shift = query.time.isArriveBy
                ? query.time.date.timeIntervalSince(journeys.map(\.arrival).max() ?? first) - 5 * 60
                : query.time.date.timeIntervalSince(first) + 3 * 60
        }
        guard shift != 0 else { return journeys }
        return journeys.map { journey in
            var journey = journey
            journey.departure += shift
            journey.arrival += shift
            for index in journey.legs.indices {
                journey.legs[index].departure += shift
                journey.legs[index].arrival += shift
            }
            return journey
        }
    }
}
#endif
