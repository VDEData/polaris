import Foundation

/// What TfL last said about the buses for one ride (or one line from a stop): which way along
/// which route each acceptable line goes, and when each of its buses is due at the stops ahead.
/// Plain values, so the map, a route's page, the results and Go all work out the same answer.
struct BusSnapshot: Equatable, Sendable {
    /// One of the ride's lines, matched to its TfL route and to the stops you'd use on it.
    struct Line: Equatable, Sendable {
        var line: BusWatch.WatchedLine
        var route: TfLBuses.Route
        var stopIndex: Int
        var endIndex: Int?

        var stop: TfLBuses.Route.Stop { route.stops[stopIndex] }
    }

    /// A bus still to reach your stop.
    struct Approach: Identifiable, Hashable, Sendable {
        var bus: TfLBuses.Bus
        var due: Date
        /// 0 when your stop is its next.
        var stopsAway: Int
        /// The stop it's coming up to.
        var near: String
        /// TfL lowercase line id ("380") and display name ("380") for multi-bus summaries.
        var lineID: String = ""
        var lineName: String = ""
        /// Boarding stop details for this line so multi-bus summaries can note when an alternative
        /// leaves from a nearby stop or different stop flag.
        var stopName: String = ""
        var stopLetter: String? = nil
        var stopCoordinate: Coordinate? = nil

        var id: String { bus.id }
    }

    var watch: BusWatch
    var lines: [String: Line] = [:]
    var predictions: [TfLBuses.Prediction] = []
    /// When TfL last answered about each line, by its id.
    var answered: [String: Date] = [:]
    /// Lines it couldn't be asked about since.
    var failed: Set<String> = []
    /// When TfL last gave any of these times.
    var updatedAt: Date? { answered.values.max() }

    /// - Parameter updatedAt: when TfL answered about all of them.
    init(watch: BusWatch, lines: [String: Line] = [:], predictions: [TfLBuses.Prediction] = [], updatedAt: Date? = nil) {
        self.watch = watch
        self.lines = lines
        self.predictions = predictions
        if let updatedAt { answered = Dictionary(watch.allLines.map { ($0.lineID, updatedAt) }) { first, _ in first } }
    }

    /// Older than this, the times are no longer worth more than the timetable.
    static let maxFreshness: TimeInterval = 120
    /// TfL looks about half an hour ahead. A bus whose last stop on the list is nearer than this
    /// finishes there; one further off only runs out of forecast.
    static let forecastEdge: TimeInterval = 20 * 60

    func isFresh(at now: Date) -> Bool {
        updatedAt.map { now.timeIntervalSince($0) <= Self.maxFreshness } ?? false
    }

    /// The same for one line: with several, TfL can answer about one and not another.
    func isFresh(_ lineID: String, at now: Date) -> Bool {
        answered[lineID].map { now.timeIntervalSince($0) <= Self.maxFreshness } ?? false
    }

    /// The lines TfL has just said which buses are coming for, by name: one it doesn't list isn't.
    func followed(at now: Date) -> Set<String> {
        Set(lines.values.map(\.line).filter { isFresh($0.lineID, at: now) }.map { Journey.normalise($0.lineName) })
    }

    /// The buses on one of the lines, wherever they are.
    func buses(on line: Line, at now: Date) -> [TfLBuses.Bus] {
        TfLBuses.buses(on: line.route, from: predictions, at: now, observedAt: answered[line.line.lineID]).map {
            var bus = $0
            bus.lineID = line.line.lineID
            bus.lineName = line.line.lineName
            return bus
        }
    }

    /// Buses still to reach your stop that go as far as you do, across every line, soonest first.
    func approaching(at now: Date) -> [Approach] {
        var seen = Set<String>()
        var result: [Approach] = []
        for watched in watch.allLines {
            // One line's times gone old while the others' were kept up say nothing now. (With all of
            // them old, whoever asks says so.)
            guard let line = lines[watched.lineID], isFresh(watched.lineID, at: now) || !isFresh(at: now) else { continue }
            let stop = line.stop
            func add(_ bus: TfLBuses.Bus, due: Date, nextStop: Int) {
                guard !finishesShort(bus, on: line), seen.insert(bus.id).inserted else { return }
                result.append(Approach(bus: bus, due: due, stopsAway: line.stopIndex - nextStop, near: line.route.stops[nextStop].name,
                                       lineID: watched.lineID, lineName: watched.lineName,
                                       stopName: stop.name, stopLetter: stop.letter, stopCoordinate: stop.coordinate))
            }
            for bus in buses(on: line, at: now) where bus.nextStop <= line.stopIndex {
                if let due = bus.due[stop.id] { add(bus, due: due, nextStop: bus.nextStop) }
            }
            // Due since TfL's last answer, by our clock alone: at the stop until TfL says it has left.
            // Held at lights, it hasn't gone until an answer leaves it out.
            let placedAt = max(answered[watched.lineID] ?? now, now.addingTimeInterval(-TripTimeline.catchGrace))
            guard placedAt < now else { continue }
            for bus in buses(on: line, at: placedAt) where bus.nextStop <= line.stopIndex {
                if let due = bus.due[stop.id], due <= now { add(bus, due: due, nextStop: line.stopIndex) }
            }
        }
        return result.sorted { $0.due < $1.due }
    }

    /// A bus TfL has no time for where you get off, though it would be well inside the half hour TfL
    /// looks ahead: it turns or finishes before then. One with none past your own stop finishes there
    /// if that's where it says it's going, or if TfL does list the stops after it for another of the line.
    func finishesShort(_ bus: TfLBuses.Bus, on line: Line) -> Bool {
        guard let end = line.endIndex, let answered = answered[line.line.lineID] else { return false }
        let stops = line.route.stops
        guard let last = stops.indices.last(where: { bus.due[stops[$0].id] != nil }), last >= line.stopIndex, last < end,
              let due = bus.due[stops[last].id] else { return false }
        // It says so on the front, however far off it is: the name fits its last stop and none after it.
        if Self.isPlace(bus.destination, stops[last].name),
           !stops[(last + 1)...].contains(where: { Self.isPlace(bus.destination, $0.name) }) { return true }
        guard due < answered.addingTimeInterval(Self.forecastEdge) else { return false }
        guard last == line.stopIndex else { return true }
        let later = Set(stops[(last + 1)...end].map(\.id))
        return predictions.contains { $0.vehicleID != bus.id && $0.lineID == line.line.lineID && later.contains($0.stopID) }
    }

    /// A bus's destination names this stop: "Lewisham Station" for "Lewisham Station / Station Road".
    private static func isPlace(_ destination: String, _ stop: String) -> Bool {
        let going = BusWatch.words(destination)
        guard going.isEmpty else { return going.isSubset(of: BusWatch.words(stop)) }
        return !destination.isEmpty && destination.lowercased() == stop.lowercased()
    }

    /// Those buses as departures from the ride's stop, each with its own line and when it gets you off.
    func departures(for ride: Leg, at now: Date) -> [Departure] {
        let approaches = approaching(at: now)
        // TfL only looks about half an hour ahead, so a later bus may have no time at your stop
        // off yet: give it as long as the ride takes on one of its line that has.
        var rideTimes: [String: TimeInterval] = [:]
        for approach in approaches where rideTimes[approach.lineID] == nil {
            if let off = stopOff(approach.lineID), let due = approach.bus.due[off] {
                rideTimes[approach.lineID] = due.timeIntervalSince(approach.due)
            }
        }
        return approaches.compactMap { approach in
            guard let line = lines[approach.lineID] else { return nil }
            let off = stopOff(approach.lineID).flatMap { approach.bus.due[$0] }
            return Departure(
                id: Self.departureID(approach.bus.id), line: approach.lineName, mode: .bus,
                lineColor: line.line.color ?? ride.lineColor, headsign: approach.bus.destination,
                stopName: line.stop.name, stopCoordinate: line.stop.coordinate,
                // TfL gives the time it will come, never how that compares with a timetable.
                scheduled: approach.due, expected: approach.due, isRealtime: true, isCancelled: false,
                platform: line.stop.letter,
                arrivalThere: off ?? approach.due.addingTimeInterval(rideTimes[approach.lineID] ?? ride.duration))
        }
    }

    private func stopOff(_ lineID: String) -> String? {
        lines[lineID].flatMap { line in line.endIndex.map { line.route.stops[$0].id } }
    }

    /// The bus behind one of those departures, while it's still to come.
    func approach(_ departureID: String?, at now: Date) -> Approach? {
        departureID.flatMap { id in approaching(at: now).first { Self.departureID($0.bus.id) == id } }
    }

    private static let prefix = "tfl-"
    static func departureID(_ vehicle: String) -> String { prefix + vehicle }
    /// The registration of the bus a departure is, if TfL is following it.
    static func vehicle(_ departureID: String) -> String? {
        departureID.hasPrefix(prefix) ? String(departureID.dropFirst(prefix.count)) : nil
    }

    /// New times over old. Times already passed are kept from the last answer, so a bus moves on
    /// from the stop it just left rather than jumping back to a guess.
    static func merged(_ fresh: [TfLBuses.Prediction], over old: [TfLBuses.Prediction], at now: Date) -> [TfLBuses.Prediction] {
        func key(_ p: TfLBuses.Prediction) -> String { "\(p.lineID)|\(p.vehicleID)|\(p.stopID)" }
        let current = Set(fresh.map(key))
        return fresh + old.filter { $0.expected <= now && $0.expected > now.addingTimeInterval(-300) && !current.contains(key($0)) }
    }
}

extension Departure {
    /// A bus TfL is following on the road, rather than a timetable's.
    var isTracked: Bool { BusSnapshot.vehicle(id) != nil }
}

/// The departure a ride is going for: the one picked for you, or the one you tapped. Kept as more
/// than an id because the same bus changes id when TfL starts (or stops) following it.
struct DeparturePick: Codable, Hashable, Sendable {
    /// As it last stood, to go by while nobody can say more.
    var departure: Departure
    /// You tapped it, so it stays until it goes.
    var byYou = false
    /// When it was last on a board.
    var seen: Date?

    init(_ departure: Departure, byYou: Bool = false, seen: Date? = nil) {
        self.departure = departure
        self.byYou = byYou
        self.seen = seen
    }

    var id: String { departure.id }
    var line: String { departure.line }
    var time: Date { departure.expected }

    /// Two times this close on one line are the same bus.
    static let sameBus: TimeInterval = 4 * 60

    /// The same departure on `board`, as it stands now.
    func find(in board: DepartureBoard) -> Departure? {
        if let same = board.departures.first(where: { $0.id == id }) { return same }
        let key = Journey.normalise(line)
        let wasTracked = BusSnapshot.vehicle(id) != nil
        // Another bus TfL is following is another bus, however close behind.
        let line = board.departures.filter { Journey.normalise($0.line) == key && !(wasTracked && $0.isTracked) }
        let near = line.min { abs($0.expected.timeIntervalSince(time)) < abs($1.expected.timeIntervalSince(time)) }
        if let near, abs(near.expected.timeIntervalSince(time)) <= Self.sameBus { return near }
        // Picked off the timetable, and TfL now follows that line's buses: it is running late, and
        // is the first of them from its time on. A quarter of an hour on is another bus.
        return line.first { $0.isTracked && $0.expected > time && $0.expected <= time.addingTimeInterval(DepartureBoard.notOutYet) }
    }

    /// Whether you can still go for it, by the board as it is now.
    enum Standing: Equatable {
        case on(Departure)
        /// Not on the board, which can't say it isn't coming.
        case unseen
        case lost(PlannedTrip.Lost.Reason)
    }

    /// One of TfL's answers can miss a bus out: it takes two running to say it isn't coming.
    static let missed: TimeInterval = 45

    func standing(on board: DepartureBoard, at now: Date) -> Standing {
        if let found = find(in: board) {
            return found.isCancelled ? .lost(.cancelled) : found.hasGone(at: now) ? .lost(.gone) : .on(found)
        }
        if departure.hasGone(at: now) { return .lost(.gone) }
        if departure.isTracked {
            guard board.followed.contains(Journey.normalise(line)) else { return .unseen }
            return seen.map { now.timeIntervalSince($0) < Self.missed } ?? false ? .unseen : .lost(.notComing)
        }
        // TfL may not have picked up a timetable's bus yet, and nothing says it won't run. Due this
        // soon, one on a line TfL is following would be on the road by now.
        if departure.mode == .bus, time < now.addingTimeInterval(DepartureBoard.notOutYet),
           board.followed.contains(Journey.normalise(line)) { return .lost(.notComing) }
        guard departure.mode != .bus, let last = board.departures.last else { return .unseen }
        return last.expected >= time ? .lost(.notComing) : .unseen
    }
}

extension DepartureBoard {
    /// How far ahead TfL lists a line's buses: half an hour, from the first stop of a route to the last.
    static let liveCover: TimeInterval = 28 * 60
    /// Further off than this, a bus TfL isn't following may be one that hasn't started its run.
    static let notOutYet: TimeInterval = 15 * 60
    /// A live bus this much later than the timetable's is still that bus.
    static let lateBus: TimeInterval = 6 * 60

    /// A ride's departures from TfL's live buses, with the timetable after them. As far ahead as TfL
    /// looks, the buses it follows are the ones really coming, so the timetable's for the same line
    /// are left out: they are the same buses, or buses that aren't running. Later ones follow on,
    /// not marked live, so what missing the last live bus costs is still there to see. A line TfL
    /// has nothing for keeps its timetable.
    static func merging(_ live: [Departure], for ride: Leg, with timetable: DepartureBoard?, at now: Date) -> DepartureBoard {
        let last = Dictionary(live.map { (Journey.normalise($0.line), $0.expected) }, uniquingKeysWith: max)
        let after = (timetable?.departures ?? []).filter { departure in
            guard departure.mode == .bus, let last = last[Journey.normalise(departure.line)] else { return true }
            // The plan's own, far enough off that it may not have set out yet, and none of the live ones is it.
            if departure.id == timetable?.plannedID, departure.expected > now.addingTimeInterval(notOutYet),
               nearest(to: departure.expected, line: departure.line, in: live)
                .map({ $0.expected.timeIntervalSince(departure.expected) > lateBus }) ?? true { return true }
            return departure.expected > max(last.addingTimeInterval(5 * 60), now.addingTimeInterval(liveCover))
        }
        var board = DepartureBoard(stopName: live.first?.stopName ?? timetable?.stopName ?? ride.fromName,
                                   departures: (live + after).sorted { $0.expected < $1.expected },
                                   plannedID: nil, alerts: timetable?.alerts ?? [], isLiveOnly: timetable == nil)
        board.plannedID = nearest(to: timetable?.planned?.expected ?? ride.departure, line: ride.line,
                                  in: board.departures.filter { !$0.isCancelled })?.id
        return board
    }

    /// Which departure the plan means, when nothing has been picked: one of the ride's own line
    /// within a few minutes of the planned time (so an earlier bus of another line that can't be
    /// reached on foot never stands in for it), failing that the first to come after it.
    static func nearest(to target: Date, line: String?, in departures: [Departure]) -> Departure? {
        let key = line.map(Journey.normalise)
        let gap = { (departure: Departure) in abs(departure.expected.timeIntervalSince(target)) }
        let early = target.addingTimeInterval(-DeparturePick.sameBus)
        return departures.filter {
            key != nil && Journey.normalise($0.line) == key && $0.expected >= early && $0.expected <= target.addingTimeInterval(lateBus)
        }.min { gap($0) < gap($1) }
            ?? departures.filter { $0.expected >= target }.min { $0.expected < $1.expected }
            ?? departures.filter { $0.expected >= early }.min { gap($0) < gap($1) }
    }

    /// The board with the departure you tapped, by the last time it had, where it isn't listed and nothing
    /// says it isn't coming: one of TfL's answers can miss a bus out. Nil where it's listed, or lost.
    func keeping(_ pick: DeparturePick, at now: Date) -> DepartureBoard? {
        guard pick.byYou, pick.standing(on: self, at: now) == .unseen else { return nil }
        var last = pick.departure
        last.isRealtime = false
        var board = self
        board.departures = (departures + [last]).sorted { $0.expected < $1.expected }
        board.plannedID = last.id
        return board
    }

    /// The board with `pick` as the one the ride is going for, where it's still on it.
    func going(for pick: DeparturePick?) -> DepartureBoard {
        guard let found = pick?.find(in: self) else { return self }
        var board = self
        board.plannedID = found.id
        return board
    }
}
