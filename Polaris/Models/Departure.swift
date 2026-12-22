import Foundation

/// One vehicle leaving a stop, as a departure board shows it.
struct Departure: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var line: String
    var mode: LegMode
    var lineColor: RGB?
    var headsign: String
    var stopName: String
    var stopCoordinate: Coordinate
    var scheduled: Date
    /// The live estimate where the feed has one, otherwise the timetable.
    var expected: Date
    var isRealtime: Bool
    var isCancelled: Bool
    var platform: String?
    /// When it reaches the stop the journey gets off at, if it calls there.
    var arrivalThere: Date?
    /// TfL's reason it can't run, when its way there crosses a stretch with no service: the
    /// timetable still lists it. Such a departure is also `isCancelled`, so nothing counts on it.
    var notRunning: String? = nil
    /// When TfL's status that says it can't run was fetched (nil: just now). Once that's older than
    /// a search would use, the board stops striking it and says when TfL said so (`asOf`).
    var reportedClosed: Date? = nil

    var delay: TimeInterval { expected.timeIntervalSince(scheduled) }
    var isLate: Bool { delay >= 60 }
}

/// A line's own status message, from the operator's feed ("Minor delays").
struct ServiceAlert: Identifiable, Hashable, Sendable {
    var header: String
    var detail: String?

    var id: String { header + (detail ?? "") }
}

/// A stop's departures around when a journey boards there, cut down to the ones
/// that also reach that journey's next stop off.
struct DepartureBoard: Hashable, Sendable {
    var stopName: String
    /// In order of when they leave.
    var departures: [Departure]
    /// The one the journey plans to catch, when the timetable has it.
    var plannedID: String?
    var alerts: [ServiceAlert] = []
    /// Bus lines TfL has just listed every bus of (`BusSnapshot.followed`).
    var followed: Set<String> = []
    /// No board at all: only the departure you were going for, with nothing else known.
    var isOnlyYours = false
    /// TfL's live buses with no timetable after them, so nothing past the half hour it looks ahead.
    var isLiveOnly = false

    var planned: Departure? { departures.first { $0.id == plannedID } }

    /// Whether one leaving at `time` would be on it. (A board with nothing on it says nothing: a source
    /// that spells the stop off another way leaves them all out.)
    func lists(_ time: Date, at now: Date) -> Bool {
        !isOnlyYours && !departures.isEmpty && (!isLiveOnly || time < now.addingTimeInterval(Self.liveCover))
    }

    /// What the stop's own feed warns of, unless `notices` on the ride already say it: TfL's word on
    /// the line is the better one, but "Stop closed" is not about the line.
    func alert(besides notices: [ServiceNotice], line: String?) -> ServiceAlert? {
        guard !notices.isEmpty else { return alerts.first }
        return alerts.first { alert in
            let header = alert.header
            if let line, !line.isEmpty, header.range(of: "\\b\(NSRegularExpression.escapedPattern(for: line))\\b",
                                                     options: [.regularExpression, .caseInsensitive]) != nil { return false }
            return !notices.contains {
                $0.title.localizedCaseInsensitiveContains(header) || $0.detail.localizedCaseInsensitiveContains(header)
            }
        }
    }

    /// The board as it reads at `now`: a departure struck on TfL's word goes back to the timetable,
    /// keeping when TfL said so, once that word is older than a search would use. A board left
    /// open never shows old status as certain.
    func asOf(_ now: Date) -> DepartureBoard {
        var board = self
        for i in board.departures.indices {
            guard board.departures[i].notRunning != nil, let checked = board.departures[i].reportedClosed,
                  !SearchModel.isFresh(checked: checked, now: now) else { continue }
            board.departures[i].notRunning = nil
            board.departures[i].isCancelled = false
        }
        return board
    }

    private var running: [Departure] { departures.filter { !$0.isCancelled } }

    /// What missing the planned one costs: whatever leaves after it and gets
    /// there first (not just the next to leave, which may go the long way round).
    var nextAfterPlanned: Departure? {
        guard let planned else { return nil }
        return Self.soonestThere(running.filter { $0.expected > planned.expected })
    }

    /// The same, among those leaving once you can be at the stop: after yours has gone, or
    /// when you can't get there in time for it.
    func nextAfterPlanned(from earliest: Date) -> Departure? {
        guard let planned else { return nil }
        return Self.soonestThere(running.filter { $0.expected > planned.expected && $0.expected > earliest })
    }

    /// Something leaving before the planned one that gets there sooner, worth
    /// running for if it hasn't gone.
    func earlierThanPlanned(after now: Date, where isOpen: (Departure) -> Bool = { _ in true }) -> Departure? {
        guard let planned else { return nil }
        let best = Self.soonestThere(running.filter { $0.expected < planned.expected && $0.expected > now && isOpen($0) })
        guard let best, let gain = arrivalDifference(best), gain < 0 else { return nil }
        return best
    }

    private static func soonestThere(_ departures: [Departure]) -> Departure? {
        departures.min { ($0.arrivalThere ?? $0.expected, $0.expected) < ($1.arrivalThere ?? $1.expected, $1.expected) }
    }

    /// How much later you'd reach the stop off on `other` than on the planned one.
    func arrivalDifference(_ other: Departure) -> TimeInterval? {
        guard let planned else { return nil }
        let mine = planned.arrivalThere ?? planned.expected
        return (other.arrivalThere ?? other.expected).timeIntervalSince(mine)
    }

    /// The same by the clock times shown: 10:20 to 10:23 is 3 minutes, whatever the seconds.
    func shownDifference(_ other: Departure) -> TimeInterval? {
        guard let planned else { return nil }
        return Self.shown(other.arrivalThere ?? other.expected, after: planned.arrivalThere ?? planned.expected)
    }

    static func shown(_ time: Date, after other: Date) -> TimeInterval {
        TimeInterval(JourneyRanker.minute(time) - JourneyRanker.minute(other)) * 60
    }

    /// Other verified bus lines leaving this stop that also call at `leg`'s alighting stop
    /// (`DepartureProvider.parseBoard` already filters departures to those reaching `leg.toName`).
    func alternativeBusLines(for leg: Leg) -> [Leg.AlternativeLine] {
        guard leg.mode == .bus else { return [] }
        var seen = Set(leg.allLines.map(Journey.normalise))
        var extras: [Leg.AlternativeLine] = []
        for dep in running where dep.mode == .bus && !dep.line.isEmpty {
            let key = Journey.normalise(dep.line)
            guard seen.insert(key).inserted else { continue }
            extras.append(Leg.AlternativeLine(
                line: dep.line,
                lineColor: dep.lineColor ?? leg.lineColor,
                headsign: dep.headsign.isEmpty ? nil : dep.headsign,
                fromName: dep.stopName.isEmpty ? leg.fromName : dep.stopName,
                start: dep.stopCoordinate,
                end: leg.end
            ))
            if extras.count >= 4 { break }
        }
        return extras
    }
}

/// Departures within a short walk: one row per line and direction, from its nearest stop.
struct NearbyLine: Identifiable, Hashable, Sendable {
    var line: String
    var mode: LegMode
    var lineColor: RGB?
    var headsign: String
    var stopName: String
    var stopCoordinate: Coordinate
    var distance: Double
    /// The next few, soonest first.
    var departures: [Departure]

    var id: String { "\(line)|\(headsign)" }
}
