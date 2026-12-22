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
    /// The departures you tapped and won't be on, by ride.
    var lost: [UUID: Lost] = [:]
    /// When you can be at each ride's stop at the soonest.
    var ready: [UUID: Date] = [:]
    /// How much sooner than that a run would have you there. Not for a change: the ride before has to
    /// get in first.
    var runs: [UUID: TimeInterval] = [:]
    /// How long the walk to each ride is, to its own stop and to any other it passes that a departure leaves from.
    var ways: [UUID: TripTimeline.Ways] = [:]
    /// What each of a ride's other departures would do to when you get there: the whole route's
    /// arrival, so a later bus that still meets the same train costs nothing. By ride, then departure.
    var differences: [UUID: [String: TimeInterval]] = [:]
    /// The planned departure has gone, or won't run, and nothing says what follows: the times are the plan's.
    var hasPassed = false
    /// A ride's planned departure, cancelled with nothing to take its place: the first ride's, or a
    /// change's, whose times from there on are the plan's and no promise.
    var cancelled: Departure?
    /// The first ride's planned departure, which leaves before you can be there, with none listed after it.
    var missed: Departure?

    /// One you tapped that the route has had to let go of.
    struct Lost: Hashable, Sendable {
        enum Reason: Hashable, Sendable {
            case gone, cancelled
            /// TfL no longer lists it, or it's off the board.
            case notComing
            /// You can't be at the stop in time, hurry or not.
            case tooFar
        }
        var pick: DeparturePick
        var reason: Reason
    }

    var journey: Journey { timeline.journey }

    /// Go has to find another way: a ride on it has nothing you can catch.
    var needsAnother: Bool { hasPassed || cancelled != nil }
    /// When you get there rests on a ride past what its departures cover.
    var isGuess: Bool { timeline.steps.contains(where: \.isEstimate) }

    /// What Share can send as the arrival. One off a departure you'd have to run for is a guess.
    var shared: TripTimeline {
        guard let first = timeline.steps.indices.first(where: { journey.legs[$0].mode.isTransit }) else { return timeline }
        var timeline = timeline
        let ride = journey.legs[first]
        let there = standBy(for: ride)
        if hasPassed || there.map({ timeline.steps[first].departure < $0 }) ?? false { timeline.steps[first].isEstimate = true }
        return timeline
    }

    func board(_ ride: Leg) -> DepartureBoard? { boards[ride.id] }
    /// The departure a ride is going for.
    func service(_ ride: Leg) -> Departure? { boards[ride.id]?.planned }

    /// Which departures of a ride you could be there for.
    func reach(for ride: Leg, at now: Date) -> BusReach {
        let run = runs[ride.id]
        guard let ready = ready[ride.id], let own = ride.stop, let ways = ways[ride.id] else {
            return BusReach(ready: ready[ride.id] ?? now, run: run ?? 0, now: now, at: ride.stop)
        }
        let all = ways.to.map { way in
            BusReach(ready: ready.addingTimeInterval(way.left - ways.left(to: own)), run: run == nil ? 0 : Self.run(way.left), now: now, at: way.stop)
        }
        return all.dropFirst().reduce(all[0]) { $0.or($1) }
    }
    /// When you can be at the soonest at the stop its departure leaves from, which may be the next one along.
    func standBy(for ride: Leg) -> Date? {
        ready[ride.id]?.addingTimeInterval(service(ride)?.stop.map { Self.walkOn(to: $0, for: ride, by: ways[ride.id]) } ?? 0)
    }

    /// How much further it is to `stop` than to the ride's own: less than nothing where the walk passes it first.
    private static func walkOn(to stop: BusReach.Stop, for ride: Leg, by ways: TripTimeline.Ways?) -> TimeInterval {
        guard let own = ride.stop else { return 0 }
        return ways.map { $0.left(to: stop) - $0.left(to: own) } ?? own.walk(to: stop)
    }

    /// Aim to be at the stop this long before a live bus, whose time still moves.
    static let boardingMargin: TimeInterval = 60
    /// Late by no more than this and you may still make it.
    static let hurry: TimeInterval = 60
    /// Nobody runs for a bus for longer than this.
    static let longestRun: TimeInterval = 5 * 60
    /// What running a walk saves, at twice a walking pace.
    static func run(_ walk: TimeInterval) -> TimeInterval { min(max(0, walk) / 2, longestRun) }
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
        let ride = plan.legs[first]
        var reach = Reach.forRide(first, of: plan, leaving: time)
        if let walkLeft { reach.leadIn = walkLeft }
        let ready = reach.earliest(at: now)
        // Never setting off before the time you asked to leave at, though a planner may have.
        let start = max(now, reach.notBefore ?? now)

        var ways: [UUID: TripTimeline.Ways] = [:]
        /// How much longer the walk to the first ride is for a departure, or shorter.
        func on(_ departure: Departure?) -> TimeInterval { departure?.stop.map { walkOn(to: $0, for: ride, by: ways[ride.id]) } ?? 0 }

        var boards: [UUID: DepartureBoard] = [:]
        var lost: [UUID: Lost] = [:]
        var mine: [UUID: DeparturePick] = [:]
        for (index, leg) in plan.legs.enumerated() where leg.mode.isTransit {
            let known = board(leg)?.asOf(now)
            boards[leg.id] = known
            ways[leg.id] = plan.ways(to: index, for: (known?.departures ?? []) + [held[leg.id]?.departure].compactMap { $0 }, left: index == first ? reach.leadIn : nil)
            guard let pick = held[leg.id], pick.byYou else { continue }
            var kept = known ?? DepartureBoard(stopName: leg.fromName, departures: [])
            let yours: DeparturePick
            switch pick.standing(on: kept, at: now) {
            case .on(let found):
                yours = DeparturePick(found, byYou: true, seen: now)
            case .unseen:
                // Nothing says it isn't coming, so it stays yours, by the last time it had.
                yours = pick
                kept = kept.keeping(pick, at: now) ?? kept
            case .lost(let reason):
                lost[leg.id] = Lost(pick: pick, reason: reason)
                continue
            }
            // Running wouldn't do it: it has gone before you're there.
            let extra = on(yours.departure)
            if leg.id == ride.id, yours.time < BusReach.kept(ready: ready, run: run(reach.leadIn + extra)).addingTimeInterval(extra) {
                lost[leg.id] = Lost(pick: pick, reason: .tooFar)
                continue
            }
            kept.plannedID = yours.id
            boards[leg.id] = kept
            mine[leg.id] = yours
        }
        let insisted = Set(mine.keys)
        func timed(for departure: Departure?) -> TripTimeline {
            var all = boards
            if let departure { all[ride.id]?.plannedID = departure.id }
            return TripTimeline.make(plan.leaving(for: departure, at: first, walk: walkLeft, on: on(departure), notBefore: start), log: TripLog(began: now), current: 0,
                                     now: now, ways: first > 0 ? ways[ride.id] : nil, aim: departure?.stop, insisted: insisted) { all[$0.id] }
        }

        var chosen: Departure?
        var cancelled: Departure?
        if let known = boards[ride.id] {
            chosen = insisted.contains(ride.id) ? known.planned
                : pick(from: known, for: ride, held: held[ride.id], ready: { ready.addingTimeInterval(on($0)) }, deadline: time.deadline, now: now) { timed(for: $0).arrival }
            // One that's cancelled with nothing after it stays on show as that.
            if chosen == nil, let planned = known.planned, planned.isCancelled { cancelled = planned }
            boards[ride.id]?.plannedID = (chosen ?? cancelled)?.id
        }

        var timeline = timed(for: chosen)
        // Everything listed has gone, or goes before you can be there.
        let noneLeft = chosen == nil && boards[ride.id]?.departures.isEmpty == false
        let passed = timeline.steps[first].isEstimate || noneLeft
            || (chosen == nil && plan.departure.addingTimeInterval(TripTimeline.catchGrace) < now)
        var missed: Departure?
        if passed {
            timeline = .plan(plan)
            if cancelled == nil, let planned = board(ride)?.asOf(now).planned, !planned.isCancelled { missed = planned }
        }
        var picks = mine
        if let chosen, mine[ride.id] == nil { picks[ride.id] = DeparturePick(chosen) }
        // As the boards came: what each ride would go for if another before it changed.
        let asked = boards
        for (index, leg) in plan.legs.enumerated() where !passed && index != first && boards[leg.id] != nil {
            boards[leg.id]?.plannedID = timeline.steps[index].service?.id
            // The ride before gets in too late for the one you chose.
            if let pick = mine[leg.id], timeline.steps[index].service?.id != pick.id {
                picks[leg.id] = nil
                lost[leg.id] = Lost(pick: pick, reason: .tooFar)
            }
            // Cancelled, with nothing after it to take: nobody knows when you'd get there. The plan's
            // times stand from here on, as a guess, and the page says which one isn't running.
            if cancelled == nil, timeline.steps[index].isEstimate, let planned = asked[leg.id]?.planned, planned.isCancelled {
                cancelled = planned
                boards[leg.id]?.plannedID = planned.id
                timeline = timeline.asPlanned(plan, from: index)
            }
        }

        var atStop = [ride.id: ready]
        for (index, leg) in plan.legs.enumerated() where index > first && leg.mode.isTransit {
            atStop[leg.id] = timeline.steps[index - 1].arrival
        }
        var trip = PlannedTrip(timeline: timeline, boards: boards, picks: picks, lost: lost, ready: atStop, runs: [ride.id: run(reach.leadIn)], ways: ways,
                               hasPassed: passed, cancelled: cancelled, missed: missed)
        // With no saying when yours gets there, there's no saying what another would change.
        let isGuess = timeline.steps.contains(where: \.isEstimate)
        for (index, leg) in plan.legs.enumerated() where comparing && !passed && cancelled == nil && leg.mode.isTransit {
            guard let known = boards[leg.id] else { continue }
            guard !isGuess else { trip.differences[leg.id] = [:]; continue }
            let reached = trip.reach(for: leg, at: now)
            let open = known.departures.filter { !$0.isCancelled && $0.id != known.plannedID && !$0.isTooSoon(for: reached) }
            trip.differences[leg.id] = open.prefix(24).reduce(into: [:]) { found, departure in
                var all = asked
                all[leg.id]?.plannedID = departure.id
                let taking = index == first ? departure : chosen
                let leaving = plan.leaving(for: taking, at: first, walk: walkLeft, on: on(taking), notBefore: start)
                let other = TripTimeline.make(leaving, log: TripLog(began: now), current: 0, now: now, ways: first > 0 ? ways[ride.id] : nil, aim: taking?.stop,
                                              insisted: insisted.union([leg.id])) { all[$0.id] }
                // Past what a later ride's departures cover it would be a guess.
                guard !other.steps.contains(where: \.isEstimate) else { return }
                // Earlier, with a later ride's departures still to come in: what it could meet there isn't known.
                if departure.expected < timeline.steps[index].departure,
                   plan.legs[(index + 1)...].contains(where: { $0.mode.isTransit && boards[$0.id] == nil }) { return }
                found[departure.id] = DepartureBoard.shown(other.arrival, after: timeline.arrival)
            }
        }
        return trip
    }

    /// The first ride's departure when you haven't tapped one. A train, or a bus only the timetable
    /// knows, is the planned one until you can't make it. Live buses rarely keep to the plan, so
    /// among them it's the one that gets you all the way there first of those you can be at the stop
    /// for; arriving by a time, the one nearest the plan that still does.
    private static func pick(from board: DepartureBoard, for ride: Leg, held: DeparturePick?, ready: (Departure) -> Date, deadline: Date?, now: Date,
                             arrival: (Departure) -> Date) -> Departure? {
        let running = board.departures.filter { !$0.isCancelled && !$0.hasGone(at: now) }
        let planned = board.planned.flatMap { planned in running.first { $0.id == planned.id } }
        // One of your lines may leave from the next stop along, or one you pass: `ready` counts that walk too.
        let catchable = running.filter { $0.expected >= ready($0).addingTimeInterval($0.isTracked ? boardingMargin : 0) }
        // Rather one you may have to hurry for than none.
        let hurried = running.filter { $0.expected >= ready($0).addingTimeInterval(-hurry) }
        let open = catchable.isEmpty ? hurried : catchable
        func inTime(_ departure: Departure) -> Bool {
            deadline.map { JourneyRanker.minute(arrival(departure)) <= JourneyRanker.minute($0) } ?? true
        }
        func best() -> Departure? {
            if let deadline {
                let gap = { (departure: Departure) in abs(departure.expected.timeIntervalSince(ride.departure)) }
                // Hurrying for one that's in time comes before being late.
                for some in [open, hurried] {
                    if let made = some.filter({ $0.expected <= deadline }).sorted(by: { gap($0) < gap($1) }).first(where: inTime) { return made }
                }
                return open.min { gap($0) < gap($1) }
            }
            let target = board.planned?.expected ?? ride.departure
            return open.prefix(6).map { ($0, (arrival($0).timeIntervalSinceReferenceDate / 60).rounded()) }
                .min { a, b in
                    // Same arrival (they meet the same train): the one nearest the plan.
                    guard a.1 == b.1 else { return (a.1, a.0.expected) < (b.1, b.0.expected) }
                    return abs(a.0.expected.timeIntervalSince(target)) < abs(b.0.expected.timeIntervalSince(target))
                }?.0
        }
        guard running.contains(where: \.isTracked) else {
            if let planned, planned.expected >= ready(planned).addingTimeInterval(-hurry), inTime(planned) { return planned }
            return best()
        }
        let kept = held.flatMap { $0.find(in: board) }.flatMap { found in
            running.contains { $0.id == found.id } && found.expected >= ready(found).addingTimeInterval(-hurry / 2) ? found : nil
        }
        guard let kept else { return best() }
        guard deadline == nil else { return inTime(kept) ? kept : best() ?? kept }
        guard let other = best(), other.id != kept.id,
              arrival(kept).timeIntervalSince(arrival(other)) >= worthChanging else { return kept }
        return other
    }
}

extension Leg {
    /// This ride on `service`, which may be another of its lines or leave from the next stop along: the
    /// line, stop and direction you'd look for. The planned line stays, as one you could take instead.
    func taking(_ service: Departure) -> Leg {
        var leg = self
        let isOther = line.map { Journey.normalise($0) != Journey.normalise(service.line) } ?? false
        if isOther, let line, !service.line.isEmpty {
            leg.line = service.line
            leg.lineColor = service.lineColor ?? LineColors.color(line: service.line, mode: service.mode)
            leg.headsign = service.headsign.isEmpty ? headsign : service.headsign
            leg.alternativeLines = [AlternativeLine(line: line, lineColor: lineColor, headsign: headsign, fromName: fromName, start: start, end: end)]
                + (alternativeLines ?? []).filter { Journey.normalise($0.line) != Journey.normalise(service.line) }
        }
        let isElsewhere = service.otherStop(from: self) != nil
        if isElsewhere, !service.stopName.isEmpty { leg.fromName = service.stopName }
        leg.platform = isOther || isElsewhere ? service.platform : service.platform ?? platform
        return leg
    }
}

extension Departure {
    /// Gone, with a minute's grace for doors closing and a board a little behind.
    func hasGone(at now: Date) -> Bool { expected.addingTimeInterval(TripTimeline.catchGrace) < now }

    /// Metres from the ride's own stop to the one this leaves from, where it's another stop. The
    /// letters on their flags settle it; without them, sources put one stop up to 60 m apart.
    func otherStop(from ride: Leg) -> Double? {
        guard let stop, let own = ride.start.map({ BusReach.Stop($0, platform: ride.platform) }) else { return nil }
        return Self.otherStop(from: own, to: stop)
    }

    private static func otherStop(from own: BusReach.Stop, to other: BusReach.Stop) -> Double? {
        let metres = own.at.distance(to: other.at)
        guard metres < 1_000 else { return nil }
        if let own = own.letter, let other = other.letter { return own == other ? nil : metres }
        return metres > 60 ? metres : nil
    }

    /// The letter on a bus stop's flag: "E" from "E", "Stop E" or "stop e".
    static func flag(_ platform: String) -> String? {
        let letters = platform.lowercased().replacingOccurrences(of: "stop", with: "").filter { $0.isLetter || $0.isNumber }
        return letters.isEmpty ? nil : letters
    }

    /// The walk on to that stop, at a walking pace along streets.
    func extraWalk(from ride: Leg) -> TimeInterval { otherStop(from: ride).map(Self.walk) ?? 0 }
    /// The walk from the stop another one leaves from.
    func extraWalk(from other: Departure) -> TimeInterval {
        guard let stop else { return 0 }
        return Self.extraWalk(from: BusReach.Stop(other.stopCoordinate, platform: other.platform), to: stop)
    }
    private static func walk(_ metres: Double) -> TimeInterval { metres * alongStreets / Connection.walkingSpeed }
    /// How much further it is along the streets than in a straight line.
    static let alongStreets = 1.3
    /// The walk on from one bus stop to another: the same rule for the buses on the map.
    static func extraWalk(from own: BusReach.Stop, to other: BusReach.Stop) -> TimeInterval { otherStop(from: own, to: other).map(walk) ?? 0 }
}

extension Journey {
    /// The same journey with these legs moved in time (and its own ends with them).
    fileprivate func moved(by seconds: TimeInterval, legs indices: Range<Int>) -> Journey {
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
    /// planned (three minutes at most).
    /// - Parameters:
    ///   - walk: walking still to do, when some of it is behind you.
    ///   - on: how much longer that is to the stop it really leaves from: less than nothing where it's on the way.
    ///   - notBefore: the soonest you can set off.
    func leaving(for service: Departure?, at first: Int, walk: TimeInterval?, on: TimeInterval, notBefore: Date) -> Journey {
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
        let slack = min(max(0, legs[first].departure.timeIntervalSince(journey.legs[first - 1].arrival)), 3 * 60)
        journey.legs[first - 1].arrival = max(journey.legs[first - 1].departure, journey.legs[first - 1].arrival.addingTimeInterval(on))
        let arrives = journey.legs[first - 1].arrival
        let meets = service.map { $0.expected.addingTimeInterval(-slack).timeIntervalSince(arrives) } ?? 0
        let late = notBefore.timeIntervalSince(journey.legs[0].departure.addingTimeInterval(meets))
        return journey.moved(by: meets + max(0, late), legs: 0..<first)
    }

    /// How long the walk to the bus at `index` is, with `left` of it to do to its own stop (the whole walk
    /// if nil): to that, and to each other stop its departures leave from that the walk passes first. The
    /// rest are a walk on from one of those.
    func ways(to index: Int, for departures: [Departure], left: TimeInterval? = nil) -> TripTimeline.Ways? {
        guard let own = legs[index].stop else { return nil }
        let walk = legs[safe: index - 1].flatMap { $0.mode.isTransit ? nil : $0 }
        let all = left ?? walk?.duration ?? 0
        let passed = departures.stops(besides: own).compactMap { stop -> TripTimeline.Ways.Way? in
            guard let path = walk?.path, let there = Self.onTheWay(to: stop, on: path, left: all),
                  there < all + own.walk(to: stop) - Self.worthCounting else { return nil }
            return .init(stop: stop, left: there)
        }
        return TripTimeline.Ways(to: [.init(stop: own, left: all)] + passed)
    }

    /// How much longer the plan's walk to the bus at `index` is to `stop` than to its own: less than
    /// nothing where it passes it first.
    func walkOn(to stop: BusReach.Stop, for index: Int) -> TimeInterval {
        guard let own = legs[index].stop, case let further = own.walk(to: stop), further > 0 else { return 0 }
        guard let walk = legs[safe: index - 1], !walk.mode.isTransit, let there = Self.onTheWay(to: stop, on: walk.path, left: walk.duration),
              there - walk.duration < further - Self.worthCounting else { return further }
        return there - walk.duration
    }

    /// How long it is to a stop beside a walk with `left` of it to do: off it where that comes nearest, or
    /// that far back once passed.
    private static func onTheWay(to stop: BusReach.Stop, on path: [Coordinate], left: TimeInterval) -> TimeInterval? {
        guard path.count > 1, let off = PathProgress.locate(stop.at, on: path) else { return nil }
        return abs(left - off.remaining / Connection.walkingSpeed) + off.distanceFromPath * Departure.alongStreets / Connection.walkingSpeed
    }

    /// A stop that's no sooner than this by the walk itself is taken to be on from the ride's own.
    private static let worthCounting: TimeInterval = 15
}

extension [Departure] {
    /// The stops these leave from besides `own`, each once.
    func stops(besides own: BusReach.Stop) -> [BusReach.Stop] {
        var found = [own]
        for stop in compactMap(\.stop) where !found.contains(where: { $0.walk(to: stop) == 0 }) { found.append(stop) }
        found.removeFirst()
        return found
    }
}
