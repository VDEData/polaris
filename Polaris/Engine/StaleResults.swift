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

    /// The departure a card leads with at `now`: its own while it can still be caught, then the
    /// next of the same route folded into it (`otherDepartures`) that can and is running, and
    /// once none can, the last of those, greyed. `journeys` are the ones the list was ranked
    /// from. A later one has its own arrival, so the "+N min" worked out against the first is
    /// dropped; the reasons, about the lines, stay. The card, its journey page, its board and the
    /// bar all go by this.
    static func leading(_ option: RouteOption, in journeys: [Journey], now: Date) -> RouteOption {
        guard isGone(option.journey, now: now) else { return option }
        let later = folded(option, in: journeys).dropFirst().filter { !$0.isBlocked }
        guard var next = later.first(where: { !isGone($0, now: now) }) ?? later.last else { return option }
        // Carry over all folded alternative bus lines (including the previous lead bus!) onto the
        // promoted departure so the card keeps its multi-bus badges and live tracking.
        copyAlternatives(from: option.journey, into: &next)
        var promoted = option
        promoted.journey = next
        promoted.otherDepartures = option.otherDepartures.filter { $0 > next.departure }
        promoted.providers = next.providers
        promoted.minutesLater = 0
        return promoted
    }

    /// A card's own journey, then the later ones of the same route (or folded corridor alternatives)
    /// in order.
    static func folded(_ option: RouteOption, in journeys: [Journey]) -> [Journey] {
        var signatures = option.foldedSignatures
        signatures.insert(option.journey.routeSignature)
        return [option.journey] + option.otherDepartures.filter { $0 > option.journey.departure }.sorted().compactMap { time in
            journeys.first { $0.departure == time && signatures.contains($0.routeSignature) && !$0.isBlocked }
                ?? journeys.first { $0.departure == time && signatures.contains($0.routeSignature) }
        }
    }

    /// Preserves all acceptable bus lines across the old lead journey and the newly promoted
    /// departure (for instance, promoting a 380 after the 244 leaves keeps 244 as an alternative).
    private static func copyAlternatives(from previous: Journey, into promoted: inout Journey) {
        let prevLegs = previous.transitLegs
        let nextIndices = promoted.legs.indices.filter { promoted.legs[$0].mode.isTransit }
        guard prevLegs.count == nextIndices.count else { return }
        for (prevLeg, nextIdx) in zip(prevLegs, nextIndices) {
            guard prevLeg.mode == .bus, promoted.legs[nextIdx].mode == .bus else { continue }
            var alts = promoted.legs[nextIdx].alternativeLines ?? []
            var seen = Set(promoted.legs[nextIdx].allLines.map(Journey.normalise))
            var pool: [Leg.AlternativeLine] = []
            if let prevName = prevLeg.line, !prevName.isEmpty {
                pool.append(Leg.AlternativeLine(
                    line: prevName, lineColor: prevLeg.lineColor, headsign: prevLeg.headsign,
                    fromName: prevLeg.fromName.isEmpty ? nil : prevLeg.fromName,
                    start: prevLeg.start, end: prevLeg.end
                ))
            }
            pool.append(contentsOf: prevLeg.alternativeLines ?? [])
            for item in pool where alts.count < 4 && seen.insert(Journey.normalise(item.line)).inserted {
                alts.append(item)
            }
            if !alts.isEmpty {
                promoted.legs[nextIdx].alternativeLines = alts
            }
        }
    }

    /// The board a card shows for `ride`, the first ride of the departure it leads with: its own
    /// once loaded, or else one loaded for another of the card's departures (`rides`), pointed at
    /// this train (`board(_:pointedAt:)`), the nearest in time first. A card the clock moves on
    /// keeps a board this way without anything being fetched for it.
    static func boardState(for ride: Leg, among rides: [Leg],
                           lookup: (Leg) -> Loadable<DepartureBoard>?) -> Loadable<DepartureBoard>? {
        let own = lookup(ride)
        if own?.value != nil { return own }
        let borrowed = rides.filter { $0.id != ride.id }
            .sorted { abs($0.departure.timeIntervalSince(ride.departure)) < abs($1.departure.timeIntervalSince(ride.departure)) }
            .compactMap { lookup($0)?.value }.first
        return borrowed.map { .loaded(board($0, pointedAt: ride)) } ?? own
    }

    /// A board loaded for a card's first ride, pointed at another departure of that ride: the
    /// train a card leads with once its own has gone, matched as the board matched the first (the
    /// same line, within 150 s). Nothing is fetched for it; a train past what the board holds
    /// leaves it with none marked.
    static func board(_ board: DepartureBoard, pointedAt leg: Leg) -> DepartureBoard {
        let line = leg.line.map(Journey.normalise)
        let match = board.departures
            .filter { line == nil || Journey.normalise($0.line) == line }
            .map { ($0, min(abs($0.scheduled.timeIntervalSince(leg.departure)), abs($0.expected.timeIntervalSince(leg.departure)))) }
            .filter { $0.1 <= 150 }
            .min { $0.1 < $1.1 }?.0
        var pointed = board
        pointed.plannedID = match?.id
        return pointed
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

extension RouteOption {
    /// The same card with its route at its live times.
    func moved(to live: Journey) -> RouteOption {
        var option = self
        option.journey = live
        option.otherDepartures = otherDepartures.filter { $0 > live.departure }
        return option
    }

    /// Each card's "+N min" against the soonest there as the cards now stand, between the clock times
    /// they show. The order of the list doesn't change under your finger.
    static func compared(_ options: [RouteOption]) -> [RouteOption] {
        guard let soonest = options.filter({ !$0.journey.isBlocked }).map(\.journey.arrival).min() else { return options }
        return options.map { option in
            guard !option.journey.isBlocked else { return option }
            var option = option
            option.minutesLater = max(0, JourneyRanker.minute(option.journey.arrival) - JourneyRanker.minute(soonest))
            return option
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
    /// `-demoFolded`: each canned route also leaves 12 and 20 minutes later, so the list folds
    /// them into its card ("Or leave at"). With `-demoStale` a card's first has gone, and it
    /// leads with the next.
    static let folded = ProcessInfo.processInfo.arguments.contains("-demoFolded")

    /// The canned routes with their later departures, with `folded`.
    static func folding(_ journeys: [Journey]) -> [Journey] {
        guard folded else { return journeys }
        return journeys + [12.0, 20.0].flatMap { minutes in
            journeys.map { journey in
                var later = shifted(journey, by: minutes * 60)
                later.id = UUID()
                for index in later.legs.indices { later.legs[index].id = UUID() }
                return later
            }
        }
    }

    private static func shifted(_ journey: Journey, by shift: TimeInterval) -> Journey {
        var journey = journey
        journey.departure += shift
        journey.arrival += shift
        for index in journey.legs.indices {
            journey.legs[index].departure += shift
            journey.legs[index].arrival += shift
        }
        return journey
    }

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
        return journeys.map { shifted($0, by: shift) }
    }
}
#endif
