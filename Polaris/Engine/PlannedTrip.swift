import Foundation

/// A route before you press Go, as it stands this minute: each ride with the departure you'd take,
/// and every time after it following from that. The results, a route's page, its map, what Share
/// sends and Go all start from this, so none of them can name a different bus from another.
struct PlannedTrip: Equatable, Sendable {
    /// The route re-timed (`TripTimeline`), legs and ids as planned.
    var timeline: TripTimeline
    /// Each ride's departures, with the one it's going for as the planned one.
    var boards: [UUID: DepartureBoard] = [:]
    /// The departure held for each ride: the first ride's, and any you tapped.
    var picks: [UUID: DeparturePick] = [:]
    /// The ride whose departure you tapped, once that has gone or been cancelled.
    var lost: [UUID: DeparturePick] = [:]
    /// When you can be at each ride's stop at the soonest.
    var ready: [UUID: Date] = [:]
    /// What each of a ride's other departures would do to when you get there: the whole route's
    /// arrival, so a later bus that still meets the same train costs nothing. By ride, then departure.
    var differences: [UUID: [String: TimeInterval]] = [:]
    /// The planned departure has gone and nothing says what follows: the times are the plan's.
    var hasPassed = false

    var journey: Journey { timeline.journey }

    /// What Share can send as the arrival. One off a departure you'd have to run for is a guess.
    var shared: TripTimeline {
        guard let first = timeline.steps.indices.first(where: { journey.legs[$0].mode.isTransit }) else { return timeline }
        var timeline = timeline
        let ride = journey.legs[first]
        if hasPassed || ready[ride.id].map({ timeline.steps[first].departure < $0 }) ?? false { timeline.steps[first].isEstimate = true }
        return timeline
    }

    func board(_ ride: Leg) -> DepartureBoard? { boards[ride.id] }
    /// The departure a ride is going for.
    func service(_ ride: Leg) -> Departure? { boards[ride.id]?.planned }

    /// Aim to be at the stop this long before a live bus, whose time still moves.
    static let boardingMargin: TimeInterval = 60
    /// Late by no more than this and you may still make it.
    static let hurry: TimeInterval = 60
    /// Another bus has to get you there this much sooner to take the place of the one you've been
    /// told about, so the page doesn't change its mind as TfL's times shift.
    static let worthChanging: TimeInterval = 3 * 60

    /// - Parameters:
    ///   - time: what the search asked for.
    ///   - held: the departures picked so far, by ride.
    ///   - walkLeft: walking still to do to the first ride's stop, when you've been seen on the way.
    ///   - comparing: work out what the other departures would do too, where they're on show.
    ///   - board: a ride's departures as they stand (live and timetable merged), nil until loaded.
    static func make(_ plan: Journey, leaving time: TimeMode, held: [UUID: DeparturePick] = [:], now: Date,
                     walkLeft: TimeInterval? = nil, comparing: Bool = false, board: (Leg) -> DepartureBoard?) -> PlannedTrip {
        guard let first = plan.legs.firstIndex(where: \.mode.isTransit) else {
            // A walk all the way starts when you do.
            let late = max(0, now.timeIntervalSince(plan.departure))
            return PlannedTrip(timeline: .plan(late > 0 ? plan.moved(by: late, legs: plan.legs.indices) : plan))
        }
        var boards: [UUID: DepartureBoard] = [:]
        var lost: [UUID: DeparturePick] = [:]
        var insisted: Set<UUID> = []
        for leg in plan.transitLegs {
            guard var known = board(leg)?.asOf(now) else { continue }
            if let pick = held[leg.id], pick.byYou {
                let found = pick.find(in: known)
                if let found, !found.isCancelled, !found.hasGone(at: now) {
                    known.plannedID = found.id
                    insisted.insert(leg.id)
                } else if found != nil || pick.time.addingTimeInterval(TripTimeline.catchGrace) < now {
                    lost[leg.id] = pick
                }
            }
            boards[leg.id] = known
        }

        let ride = plan.legs[first]
        var reach = Reach.forRide(first, of: plan, leaving: time)
        if let walkLeft { reach.leadIn = walkLeft }
        let ready = reach.earliest(at: now)
        func timed(for departure: Departure?) -> TripTimeline {
            var all = boards
            if let departure { all[ride.id]?.plannedID = departure.id }
            return TripTimeline.make(plan.leaving(for: departure, at: first, walk: walkLeft, now: now), log: TripLog(began: now), current: 0,
                                     now: now, insisted: insisted) { all[$0.id] }
        }

        var chosen: Departure?
        if let known = boards[ride.id] {
            chosen = insisted.contains(ride.id) ? known.planned
                : pick(from: known, for: ride, held: held[ride.id], ready: ready, byArrival: time.isArriveBy, now: now) { timed(for: $0).arrival }
            boards[ride.id]?.plannedID = chosen?.id
        }

        var timeline = timed(for: chosen)
        let passed = timeline.steps[first].isEstimate
            || (chosen == nil && plan.departure.addingTimeInterval(TripTimeline.catchGrace) < now)
        if passed { timeline = .plan(plan) }
        for (index, leg) in plan.legs.enumerated() where !passed && index != first && boards[leg.id] != nil {
            boards[leg.id]?.plannedID = timeline.steps[index].service?.id
        }

        var picks: [UUID: DeparturePick] = [:]
        if let chosen { picks[ride.id] = DeparturePick(chosen, byYou: insisted.contains(ride.id)) }
        for leg in plan.transitLegs where leg.id != ride.id && insisted.contains(leg.id) { picks[leg.id] = held[leg.id] }
        var atStop = [ride.id: ready]
        for (index, leg) in plan.legs.enumerated() where index > first && leg.mode.isTransit {
            atStop[leg.id] = timeline.steps[index - 1].arrival
        }
        var differences: [UUID: [String: TimeInterval]] = [:]
        for (index, leg) in plan.legs.enumerated() where comparing && !passed && leg.mode.isTransit {
            guard let known = boards[leg.id], let ready = atStop[leg.id] else { continue }
            let open = known.departures.filter { !$0.isCancelled && $0.id != known.plannedID && $0.expected >= ready.addingTimeInterval(-hurry) }
            differences[leg.id] = open.prefix(12).reduce(into: [:]) { found, departure in
                var all = boards
                all[leg.id]?.plannedID = departure.id
                let start = plan.leaving(for: index == first ? departure : chosen, at: first, walk: walkLeft, now: now)
                let other = TripTimeline.make(start, log: TripLog(began: now), current: 0, now: now, insisted: insisted.union([leg.id])) { all[$0.id] }
                // Past what a later ride's departures cover it would be a guess.
                guard !other.steps.contains(where: \.isEstimate) else { return }
                found[departure.id] = other.arrival.timeIntervalSince(timeline.arrival)
            }
        }
        return PlannedTrip(timeline: timeline, boards: boards, picks: picks, lost: lost, ready: atStop, differences: differences, hasPassed: passed)
    }

    /// The first ride's departure when you haven't tapped one. A train, or a bus only the timetable
    /// knows, is the planned one until you can't make it. Live buses rarely keep to the plan, so
    /// among them it's the one that gets you all the way there first of those you can be at the stop
    /// for; arriving by a time, the one nearest the plan.
    private static func pick(from board: DepartureBoard, for ride: Leg, held: DeparturePick?, ready: Date, byArrival: Bool, now: Date,
                             arrival: (Departure) -> Date) -> Departure? {
        let running = board.departures.filter { !$0.isCancelled && !$0.hasGone(at: now) }
        let planned = board.planned.flatMap { planned in running.first { $0.id == planned.id } }
        // One of your lines may leave from the next stop along: that walk counts too.
        let ready = { (departure: Departure) in ready.addingTimeInterval(departure.extraWalk(from: ride)) }
        let catchable = running.filter { $0.expected >= ready($0).addingTimeInterval($0.isTracked ? boardingMargin : 0) }
        // Rather one you may have to hurry for than none.
        let candidates = Array((catchable.isEmpty ? running.filter { $0.expected >= ready($0).addingTimeInterval(-hurry) } : catchable).prefix(6))
        let target = board.planned?.expected ?? ride.departure
        func best() -> Departure? {
            if byArrival {
                return candidates.min { abs($0.expected.timeIntervalSince(target)) < abs($1.expected.timeIntervalSince(target)) }
            }
            return candidates.map { ($0, (arrival($0).timeIntervalSinceReferenceDate / 60).rounded()) }
                .min { a, b in
                    // Same arrival (they meet the same train): the one nearest the plan.
                    guard a.1 == b.1 else { return (a.1, a.0.expected) < (b.1, b.0.expected) }
                    return abs(a.0.expected.timeIntervalSince(target)) < abs(b.0.expected.timeIntervalSince(target))
                }?.0
        }
        guard running.contains(where: \.isTracked) else {
            if let planned, planned.expected >= ready(planned).addingTimeInterval(-hurry) { return planned }
            return best() ?? planned
        }
        let kept = held.flatMap { $0.find(in: board) }.flatMap { found in
            running.contains { $0.id == found.id } && found.expected >= ready(found).addingTimeInterval(-hurry / 2) ? found : nil
        }
        guard let kept else { return best() ?? planned }
        guard !byArrival, let other = best(), other.id != kept.id,
              arrival(kept).timeIntervalSince(arrival(other)) >= worthChanging else { return kept }
        return other
    }
}

extension Departure {
    /// Gone, with a minute's grace for doors closing and a board a little behind.
    func hasGone(at now: Date) -> Bool { expected.addingTimeInterval(TripTimeline.catchGrace) < now }

    /// Metres from the ride's own stop to the one this leaves from, where it's another stop. The
    /// letters on their flags settle it; without them, sources put one stop up to 60 m apart.
    func otherStop(from ride: Leg) -> Double? {
        guard let start = ride.start, mode == .bus else { return nil }
        let metres = start.distance(to: stopCoordinate)
        guard metres < 1_000 else { return nil }
        if let own = ride.platform.flatMap(Self.flag), let other = platform.flatMap(Self.flag) {
            return own == other ? nil : metres
        }
        return metres > 60 ? metres : nil
    }

    /// The letter on a bus stop's flag: "E" from "E", "Stop E" or "stop e".
    private static func flag(_ platform: String) -> String? {
        let letters = platform.lowercased().replacingOccurrences(of: "stop", with: "").filter { $0.isLetter || $0.isNumber }
        return letters.isEmpty ? nil : letters
    }

    /// The walk on to that stop, at a walking pace along streets.
    func extraWalk(from ride: Leg) -> TimeInterval { otherStop(from: ride).map { $0 * 1.3 / Connection.walkingSpeed } ?? 0 }
}

private extension Journey {
    /// The same journey with these legs moved in time (and its own ends with them).
    func moved(by seconds: TimeInterval, legs indices: Range<Int>) -> Journey {
        var journey = self
        for index in indices {
            journey.legs[index].departure += seconds
            journey.legs[index].arrival += seconds
        }
        journey.departure = journey.legs.first?.departure ?? departure
        journey.arrival = journey.legs.last?.arrival ?? arrival
        return journey
    }

    /// With the way to the first ride moved to meet `departure`, getting there as long before it as
    /// planned (three minutes at most), and setting off no earlier than now.
    /// - Parameter walk: walking still to do, when some of it is behind you.
    func leaving(for service: Departure?, at first: Int, walk: TimeInterval?, now: Date) -> Journey {
        guard first > 0 else { return self }
        var journey = self
        if let walk {
            // What's left of it, shared out over the legs before the ride.
            let planned = legs[..<first].reduce(0) { $0 + $1.duration }
            let share = planned > 0 ? min(1, walk / planned) : 1
            var at = legs[first - 1].arrival
            for index in (0..<first).reversed() {
                journey.legs[index].arrival = at
                at -= legs[index].duration * share
                journey.legs[index].departure = at
            }
        }
        let arrives = journey.legs[first - 1].arrival
        let slack = min(max(0, legs[first].departure.timeIntervalSince(arrives)), 3 * 60)
        let meets = service.map { $0.expected.addingTimeInterval(-slack).timeIntervalSince(arrives) } ?? 0
        let late = now.timeIntervalSince(journey.legs[0].departure.addingTimeInterval(meets))
        return journey.moved(by: meets + max(0, late), legs: 0..<first)
    }
}
