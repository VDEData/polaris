import Foundation

/// What Go is doing now. Worked out in one place, so the banner over the map, the sheet's one
/// card, its step button and the Lock Screen all say the same thing.
enum GoPhase: Equatable, Sendable {
    /// Set for later: the first ride is more than an hour off ("Tomorrow 09:12"). Go doesn't
    /// follow you (location, Lock Screen) until it's near.
    case upcoming
    /// On foot: to a ride's stop, or the last walk.
    case walking
    /// A walk between two rides inside one station: "Change here for the Circle line".
    case changing
    /// At a ride's stop and not on it. Only a tap, or being seen riding, says you're on.
    case waiting
    case riding
    /// At the destination.
    case arrived
}

/// The banner across the top of the map during Go, in words.
struct GoBanner: Equatable {
    enum Icon: Equatable {
        /// The ride's line colour and mode.
        case ride(Leg)
        /// A turn on a walk (the instruction picks the arrow).
        case maneuver(String?)
        case arrived
    }

    enum Headline: Equatable {
        case text(String)
        /// The last two minutes before a departure count down in seconds.
        case countdown(to: Date)
    }

    var icon: Icon
    var headline: Headline
    var detail: String
    /// What comes after this step, if it's worth saying.
    var then: String?
}

/// The one card under Go's header: what matters now, said once.
struct GoCard: Equatable {
    enum Tone: Equatable {
        case calm, good, warning
    }

    /// Buttons on the card itself.
    enum Action: Equatable {
        /// "I'm on it": the ride whose train/bus just left.
        case boarded(Leg)
        /// "I missed it".
        case missed
        /// "I've got off" (after overshooting).
        case gotOff(Leg)
        /// "Find a way from here" (after overshooting).
        case findWayFromHere
        /// "Open Settings" when location permission is off.
        case openSettings
    }

    var title: String
    var detail: String?
    var symbol: String
    var tone: Tone
    var actions: [Action] = []
    /// Urgent guidance (e.g. "Get off next", "Passed stop?") stays ahead of speculative offers.
    var urgent: Bool = false
    /// Asks you something about the trip ("Did you get on?"), rather than to change a setting.
    var asks: Bool { actions.contains { $0 != .openSettings } }
}

/// How Go says times and places.
enum GoWords {
    /// The day, when it isn't today: "Tomorrow", "Thu", "10 Dec".
    static func day(_ date: Date, now: Date, calendar: Calendar = .current) -> String? {
        if calendar.isDate(date, inSameDayAs: now) { return nil }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        if days == 1 { return "Tomorrow" }
        if days > 1 && days < 7 { return date.formatted(.dateTime.weekday(.abbreviated)) }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// "Tomorrow 09:12", "Today 18:20": a time that isn't soon, with its day.
    static func when(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        "\(day(date, now: now, calendar: calendar) ?? "Today") \(date.clock)"
    }

    /// The same inside a sentence: "tomorrow at 09:12", "at 18:20".
    static func inSentence(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        guard let day = day(date, now: now, calendar: calendar) else { return "at \(date.clock)" }
        return "\(day == "Tomorrow" ? "tomorrow" : day) at \(date.clock)"
    }

    /// The service by name, as you'd say it: "the Circle line", "the 277", "the DLR", "the SWR".
    static func service(_ leg: Leg) -> String {
        let name = LinePill.shortName(leg.line ?? leg.mode.label)
        switch leg.mode {
        case .tube, .overground, .elizabeth:
            return name.lowercased().hasSuffix("line") || name.lowercased().hasSuffix("overground") ? "the \(name)" : "the \(name) line"
        case .dlr: return "the DLR"
        default: return "the \(name)"
        }
    }

    /// A walking instruction with the place it means: MapKit's "The destination is on your left"
    /// becomes "Liverpool Street is on your left" (on a walk to a ride it's the stop, not where
    /// you're going).
    static func instruction(_ text: String, place: String) -> String {
        text.replacingOccurrences(of: "The destination", with: place)
            .replacingOccurrences(of: "the destination", with: place)
            .replacingOccurrences(of: "Proceed to the route", with: "Head for the route")
    }

    /// A number and the unit after it ("46 min", "170 m", "1.2 km") joined by a no-break space.
    static func keepingUnits(_ text: String) -> String {
        text.replacingOccurrences(of: #"(\d) (min|m|km)\b"#, with: "$1\u{00A0}$2", options: .regularExpression)
    }

    /// Whole minutes from one time to another as the clock shows them, each to its minute: 07:20:40
    /// against 07:20 is 0 ("07:20", so on time), 07:19:40 is -1.
    static func minutes(from planned: Date, to date: Date) -> Int {
        let minute = { (date: Date) in (date.timeIntervalSinceReferenceDate / 60).rounded(.down) }
        return Int(minute(date) - minute(planned))
    }

    /// "41 min", "1 h 05", from one time to another as the clock shows them (`minutes`): what's
    /// said beside a time on screen ("Arrive 11:41") agrees with it and the clock.
    static func minutesText(from date: Date, to later: Date) -> String {
        TimeInterval(minutes(from: date, to: later) * 60).minutesText
    }

    /// "2 min early", "on time", "4 min late": an arrival against the plan's, by the minutes shown,
    /// so the header, the banner and the Lock Screen say the same beside the same time.
    static func againstPlan(_ arrival: Date, planned: Date) -> String {
        let minutes = minutes(from: planned, to: arrival)
        if minutes == 0 { return "on time" }
        return minutes < 0 ? "\(-minutes) min early" : "\(minutes) min late"
    }
}

extension LiveTrip {
    /// Set for later: more than this before the first ride, Go waits to follow you.
    static let followLead: TimeInterval = 60 * 60

    /// The first ride more than `followLead` off, and nothing done yet.
    var isUpcoming: Bool {
        guard !arrived, log.boardings.isEmpty, log.ended.isEmpty,
              let first = journey.legs.firstIndex(where: \.mode.isTransit), legIndex <= first,
              let leaves = timeline.steps[safe: first]?.departure else { return false }
        return leaves.timeIntervalSince(now) > Self.followLead
    }

    var phase: GoPhase {
        if arrived { return .arrived }
        if isUpcoming { return .upcoming }
        if leg.mode.isTransit { return boarded ? .riding : .waiting }
        return isChange(at: legIndex) ? .changing : .walking
    }

    /// A walk between two rides inside one station: the two stops beside each other, or the same
    /// station by name not far apart. Names keep what's in brackets, which is how TfL tells apart
    /// two stations of one name ("Edgware Road (Bakerloo)", "Edgware Road (Circle Line)"), a
    /// street walk apart, and "Underground Station" against "Rail Station" (West Hampstead,
    /// Shadwell) is two stations however close. Never where a bus, tram or boat is involved: their
    /// stops are outside, and the walk needs its directions.
    func isChange(at index: Int) -> Bool {
        let legs = journey.legs
        guard legs.indices.contains(index), !legs[index].mode.isTransit, index > 0, index + 1 < legs.count else { return false }
        // TfL routes a change inside a station with no walk at all (Baker Street, Liverpool Street,
        // Bank, Highbury & Islington), so its walk between two rides goes from one station to
        // another (West Hampstead, 124 m; Shadwell, 80 m), and its parser has already dropped the
        // "Underground" and "Rail" that tell them apart. For legs added by a mid-trip re-plan,
        // consult the re-plan offer's source rather than the original journey's.
        let sourceProvider = (splicedFrom.map { index >= $0 } ?? false) ? splicedProvider : journey.sources.first?.provider
        if sourceProvider == .tfl { return false }
        let before = legs[index - 1], after = legs[index + 1]
        let inside: Set<LegMode> = [.tube, .rail, .overground, .elizabeth, .dlr]
        guard inside.contains(before.mode), inside.contains(after.mode) else { return false }
        let from = Self.station(before.toName), to = Self.station(after.fromName)
        if let a = from.kind, let b = to.kind, a != b { return false }
        let apart = before.end.flatMap { end in after.start.map { end.distance(to: $0) } }
        if let apart, apart < 100 { return true }
        return from.name == to.name && (apart ?? 0) < 300
    }

    /// A station's name to compare by, brackets kept, and the kind of station its name says, if
    /// it says: "Liverpool Street Underground Station" is "liverpoolstreet", an Underground one;
    /// "Liverpool Street" and "Liverpool Street Station" are the same name, kind unsaid.
    static func station(_ name: String) -> (name: String, kind: String?) {
        var name = name.lowercased().trimmingCharacters(in: .whitespaces)
        var kind: String?
        for suffix in [" underground station", " rail station", " dlr station"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
            kind = suffix
        }
        if kind == nil, name.hasSuffix(" station") { name.removeLast(" station".count) }
        let compared = name.replacingOccurrences(of: "&", with: "and").filter { $0.isLetter || $0.isNumber || $0 == "(" || $0 == ")" }
        return (compared, kind)
    }

    /// When you got there, once you have.
    var arrivedAt: Date? { log.ended[journey.legs.count - 1] }

    /// You've been seen standing at the stop since the one you were at left, past the minute it
    /// could still be caught in (doors held, a board a little behind): you missed it. Uses a tight
    /// radius for buses so a bus waiting at traffic lights down the road doesn't count as missed,
    /// and ignores moving riders. Standing still, iOS sends nothing newer, and at a bus stop the last
    /// fix is as good as one now; on a platform there may simply be no signal, so that isn't taken.
    var missedSeen: Bool {
        guard let gone, gone.leg == legIndex, !boarded, let fix = latestFix,
              (fix.isStill && leg.mode == .bus ? now : fix.at) > gone.departure.addingTimeInterval(TripTimeline.catchGrace),
              let start = leg.start else { return false }
        if let speed = fix.speed, speed >= 3.0 { return false }
        return fix.coordinate.distance(to: start) < TripProgress.atStartDistance(for: leg)
    }

    // MARK: The step

    /// The step button's words, naming the line whose time is on the banner.
    func title(of step: Step) -> String {
        switch step {
        case .boarded(let ride):
            let shown = journey.legs.firstIndex { $0.id == ride.id }.map(activeLeg(at:)) ?? ride
            return shown.line.map { "I'm on the \(LinePill.shortName($0))" } ?? "I'm on it"
        case .gotOff: return isLastLeg ? "I'm there" : "I've got off"
        case .here: return "I'm here"
        }
    }

    // MARK: Banner

    var banner: GoBanner {
        if abandoned {
            return GoBanner(icon: .arrived, headline: .text("Journey ended"),
                            detail: query.destination.name,
                            then: "Live tracking stopped after the trip passed its finish time.")
        }
        let leg = leg
        switch phase {
        case .arrived:
            let at = arrivedAt ?? eta
            return GoBanner(icon: .arrived, headline: .text("You've arrived"), detail: query.destination.name,
                            then: "\(at.clock), \(GoWords.againstPlan(at, planned: journey.arrival))")
        case .upcoming:
            let first = journey.legs.firstIndex(where: \.mode.isTransit) ?? legIndex
            let ride = activeLeg(at: first)
            let leaves = timeline.steps[first].departure
            // When to leave is the card's; the banner is the ride.
            return GoBanner(icon: .ride(ride), headline: .text(GoWords.when(leaves, now: now)), detail: self.leaves(ride, index: first), then: nil)
        case .changing:
            guard let ride = nextRide else { break }
            let active = activeLeg(at: legIndex + 1)
            return GoBanner(icon: .ride(active), headline: .text("Change here for \(GoWords.service(active))"),
                            detail: changeLeaves(ride), then: active.headsign.map { towards($0) })
        case .waiting:
            let step = timeline.steps[legIndex]
            let active = activeLeg(at: legIndex)
            let line = Replan.ride(active)
            let left = step.departure.timeIntervalSince(now)
            let headline: GoBanner.Headline
            if step.isEstimate && left < 60 {
                headline = .text("Next \(line)")
            } else if left <= 0 {
                headline = .text("Now")
            } else if left < 120 {
                headline = .countdown(to: step.departure)
            } else if left < Self.followLead {
                // In minutes, as the boards say it: "18:20" would read as a time of day beside the clock.
                headline = .text("\(Int(left / 60)) min")
            } else {
                headline = .text(GoWords.when(step.departure, now: now))
            }
            return GoBanner(icon: .ride(active), headline: headline, detail: (gone?.leg == legIndex ? "Next " : "") + leaves(active, index: legIndex),
                            then: soonerBus.map { soonerText($0.bus, sooner: $0.sooner) })
        case .riding:
            let active = activeLeg(at: legIndex)
            let arrival = rideArrival
            // Beside the time it says, so by the clock's minutes ("in 9 min, at 11:09" at 11:00:40).
            let minutes = max(0, GoWords.minutes(from: now, to: arrival))
            let when = minutes == 0 ? "Next stop" : "In \(minutes) min, at \(arrival.clock)"
            // The train/bus you're on, once Go knows which, not the one the plan had.
            let detail = yourDeparture.map { "On the \($0.expected.clock), \(when.prefix(1).lowercased() + when.dropFirst())" } ?? when
            let then: String? = afterRide ?? rideProgress.flatMap { progress in
                guard let left = progress.stopsLeft, left > 0 else { return nil }
                let count: String = if progress.isEstimated {
                    left == 1 ? "About 1 stop left" : "About \(left) stops left"
                } else {
                    left == 1 ? "1 stop left" : "\(left) stops left"
                }
                if !progress.isEstimated, let next = progress.nextStopName, next != leg.toName, !next.isEmpty {
                    return "\(count) · Next: \(StopName.short(next))"
                }
                return count
            }
            return GoBanner(icon: .ride(active), headline: .text("Get off at \(StopName.short(leg.toName))"), detail: detail, then: then)
        case .walking:
            break
        }
        // On foot.
        let place = walkingTo
        if let guidance, let instruction = guidance.instruction {
            // As Maps' banner: the turn in large type, how far under it.
            return GoBanner(icon: .maneuver(instruction), headline: .text(GoWords.instruction(instruction, place: place)),
                            detail: "In \(Self.distanceText(guidance.distance))", then: afterWalk)
        }
        return GoBanner(icon: .maneuver(isLastLeg ? "arrive" : nil),
                        headline: .text("Walk to \(nextRide == nil ? place : StopName.short(activeLeg(at: legIndex + 1).fromName))"),
                        detail: walkLeftText, then: afterWalk)
    }

    /// "Northern leaves towards Morden, platform 2". "via Liverpool Street" stands alone.
    private func leaves(_ ride: Leg, index: Int) -> String {
        "\(Replan.ride(ride)) leaves"
            + (ride.headsign.map { $0.lowercased().hasPrefix("via") ? " \($0)" : " towards \(StopName.short($0))" } ?? "")
            + (platform(for: ride).map { ", \(ride.standing(at: $0))" } ?? "")
    }

    /// At the stop, a bus that comes before the one Go counts down to and gets there sooner, with how
    /// many minutes sooner: another line's, or an earlier one of yours you were too far off for when
    /// yours was picked (not by you: then you know). A word, not a switch: letting it go isn't missing
    /// yours. One of yours only when it's seen coming, as the timetable's may be the bus you're for,
    /// and not for a minute: two that run together are as good as each other.
    /// Only with a fix there, as the clock alone can put you at a stop you're still walking to. The
    /// last one will do, however old: standing still sends no more, and walking off does.
    var soonerBus: (bus: Departure, sooner: Int)? {
        guard phase == .waiting, leg.mode == .bus, let start = leg.start,
              let fix = latestFix, (fix.accuracy ?? 0) <= 65, (fix.speed ?? 0) < 3,
              fix.at >= (log.ended[legIndex - 1] ?? log.began).addingTimeInterval(-30),
              fix.coordinate.distance(to: start) < TripProgress.atStartDistance(for: leg),
              let board = board(for: leg), let bus = board.earlierThanPlanned(after: now),
              let gain = board.arrivalDifference(bus), gain < -30,
              otherLine(bus) != nil || (bus.isRealtime && picks[leg.id]?.byYou != true && gain <= -90) else { return nil }
        if isElsewhere(bus) {
            let walk = fix.coordinate.distance(to: bus.stopCoordinate) / Connection.walkingSpeed
            guard now.addingTimeInterval(walk) < bus.expected else { return nil }
        }
        return (bus, Int((-gain / 60).rounded()))
    }

    private func isElsewhere(_ bus: Departure) -> Bool {
        leg.start.map { bus.stopCoordinate.distance(to: $0) > Self.otherStopDistance } ?? false
    }

    /// "205 in 1 min, 4 min sooner", "205 in 2 min from stop G, 3 min sooner", or "An earlier 73 due
    /// now, 8 min sooner".
    private func soonerText(_ bus: Departure, sooner: Int) -> String {
        let left = bus.expected.timeIntervalSince(now)
        return soonerText(bus, when: left < 60 ? "due now" : "in \(Int(left / 60)) min", sooner: sooner)
    }

    /// `when` in a time of day on the Lock Screen, which isn't redrawn as the minutes go.
    func soonerText(_ bus: Departure, when: String, sooner: Int) -> String {
        let from = isElsewhere(bus) ? " from \(bus.platform.map(leg.standing(at:)) ?? StopName.short(bus.stopName))" : ""
        return "\(otherLine(bus) == nil ? "An earlier " : "")\(LinePill.shortName(bus.line)) \(when)\(from), \(sooner) min sooner"
    }

    private func towards(_ headsign: String) -> String {
        headsign.lowercased().hasPrefix("via") ? headsign.prefix(1).uppercased() + headsign.dropFirst() : "Towards \(StopName.short(headsign))"
    }

    /// "Leaves in 9 min, platform 2".
    private func changeLeaves(_ ride: Leg) -> String {
        let departure = nextRideDeparture ?? ride.departure
        let left = departure.timeIntervalSince(now)
        let when: String
        if timeline.steps[safe: legIndex + 1]?.isEstimate == true || left >= Self.followLead {
            when = "Leaves \(departure.clock)"
        } else if left < 60 {
            when = "Leaves now"
        } else {
            when = "Leaves in \(Int(left / 60)) min"
        }
        return when + (platform(for: ride).map { ", \(ride.standing(at: $0))" } ?? "")
    }

    /// The walk still ahead: "3 min walk", from where you are where Go knows.
    private var walkLeftText: String {
        guard let remaining = remainingWalk else { return "\(leg.duration.minutesText) walk" }
        let minutes = max(1, Int((remaining / Connection.walkingSpeed / 60).rounded()))
        return "\(minutes) min walk"
    }

    /// After a walk: the ride it leads to.
    private var afterWalk: String? {
        guard nextRide != nil, let departure = nextRideDeparture else { return nil }
        let ride = activeLeg(at: legIndex + 1)
        let when = timeline.steps[safe: legIndex + 1]?.isEstimate == true ? "" : " at \(departure.clock)"
        // The platform with it: it decides where you walk to inside the station.
        return "Then \(Replan.ride(ride))\(when)" + (platform(for: ride).map { ", \(ride.standing(at: $0))" } ?? "")
    }

    /// After a ride: the walk or the ride that follows.
    private var afterRide: String? {
        let index = legIndex + 1
        guard journey.legs.indices.contains(index) else { return nil }
        let next = activeLeg(at: index)
        guard next.mode.isTransit else {
            if isChange(at: index) || next.isNoWalk, journey.legs.indices.contains(index + 1) {
                let ride = activeLeg(at: index + 1)
                return "Then change for \(GoWords.service(ride))"
            }
            guard !next.isNoWalk else { return nil }
            return "Then walk \(next.duration.minutesText)"
        }
        let step = timeline.steps[index]
        let when = step.isEstimate ? "" : " at \(step.departure.clock)"
        return "Then \(Replan.ride(next))\(when)" + (platform(for: next).map { ", \(next.standing(at: $0))" } ?? "")
    }

    /// Where the walk you're on ends, as the banner and the directions name it.
    var walkingTo: String { nextRide == nil ? query.destination.name : StopName.short(activeLeg(at: legIndex + 1).fromName) }

    /// The walk's turn-by-turn, with MapKit's "the destination" named.
    var walkDirections: WalkRoute? {
        guard var walk else { return nil }
        let place = walkingTo
        walk.steps = walk.steps.map { WalkRoute.Step(instruction: GoWords.instruction($0.instruction, place: place), distance: $0.distance) }
        return walk
    }

    // MARK: Header

    var headerTitle: String {
        if abandoned { return "Journey ended" }
        switch phase {
        case .arrived: return "Arrived \((arrivedAt ?? eta).clock)"
        case .upcoming:
            guard let day = GoWords.day(eta, now: now) else { return "Arrive \(eta.clock)" }
            return "Arrive \(day == "Tomorrow" ? "tomorrow" : day) \(eta.clock)"
        default: return "Arrive \(eta.clock)"
        }
    }

    /// Where to, how long is left, and the walk still ahead when on foot. Each number stays on
    /// the line with its unit when the header wraps ("46 min", "170 m").
    var headerDetail: String { GoWords.keepingUnits(headerParts) }

    private var headerParts: String {
        let destination = query.destination.name
        if abandoned { return "\(destination) · Live tracking stopped" }
        switch phase {
        case .arrived:
            return "\(destination) · \(GoWords.againstPlan(arrivedAt ?? eta, planned: journey.arrival))"
        case .upcoming:
            return "\(destination) · \(GoWords.minutesText(from: timeline.journey.departure, to: eta)) journey"
        default:
            // Beside "Arrive 11:41" and the clock: 11:00:40 is 41 min to go, as they read.
            let left = GoWords.minutes(from: now, to: eta)
            var parts = [destination, left > 0 ? "\(GoWords.minutesText(from: now, to: eta)) to go" : "Due now"]
            // Under 5 m it would read "0 m walk".
            if let walk = remainingWalk, walk >= 5, !leg.mode.isTransit { parts.append("\(Self.distanceText(walk)) walk") }
            return parts.joined(separator: " · ")
        }
    }

    // MARK: The card

    /// The one card under the header, if there's anything to say beyond the banner.
    var card: GoCard? {
        if abandoned { return nil }
        switch phase {
        case .arrived:
            // The header, its Done and the banner say it all.
            return nil
        case .upcoming:
            return upcomingCard
        case .waiting:
            return goneCard ?? shutCard() ?? permissionCard ?? statusCard
        case .riding:
            if overshotStop {
                // On a final-leg ride, omit "I've got off" so tapping it doesn't falsely claim "Arrived".
                let actions: [GoCard.Action] = isLastLeg ? [.findWayFromHere] : [.gotOff(leg), .findWayFromHere]
                return GoCard(
                    title: "Passed \(StopName.short(leg.toName))?",
                    detail: "You seem to have carried on past your stop.",
                    symbol: "exclamationmark.triangle.fill",
                    tone: .warning,
                    actions: actions,
                    urgent: true
                )
            }
            if let progress = rideProgress, progress.approachingIsLive {
                return GoCard(
                    title: "Get off next at \(StopName.short(leg.toName))",
                    detail: afterRide,
                    symbol: "bell.and.waves.left.and.right.fill",
                    tone: .warning,
                    urgent: true
                )
            }
            return shutCard() ?? permissionCard ?? statusCard
        case .walking, .changing:
            // Time to spare for a train that isn't running is no use; for a later one, this train comes first.
            if let card = shutCard(nextOnly: true) ?? connectionCard ?? shutCard() ?? statusCard ?? permissionCard { return card }
            if position == nil { return GoCard(title: "Waiting for your location", symbol: "location.slash", tone: .calm) }
            return nil
        }
    }

    /// A ride still ahead (or only the next one) that TfL has shut on the way, in its words.
    private func shutCard(nextOnly: Bool = false) -> GoCard? {
        let ahead = journey.legs.dropFirst(boarded ? legIndex + 1 : legIndex).prefix(nextOnly ? 2 : .max)
            .filter { shutOnTheWay.contains($0.id) }.map(\.id)
        guard let notice = journey.notices.first(where: { $0.severity == .closed && ahead.contains($0.leg) }) else { return nil }
        let reason = notice.reason(firstSentence: true)
        return GoCard(title: notice.title, detail: notice.detail.isEmpty ? nil : reason + (reason.hasSuffix(".") ? "" : "."),
                      symbol: "exclamationmark.triangle.fill", tone: .warning)
    }

    /// What Settings stop Go from doing, with the way there: seeing where you are, or telling you
    /// to get off a ride still to come.
    private var permissionCard: GoCard? {
        if locationDenied {
            return GoCard(title: "Location is off",
                          detail: "Turn on Location in Settings so Go can follow your walk and tell you when to get off.",
                          symbol: "location.slash", tone: .warning, actions: [.openSettings])
        }
        if locationIsApproximate {
            return GoCard(title: "Precise Location is off", detail: "Turn it on in Settings so Go can follow you.",
                          symbol: "location.slash", tone: .warning, actions: [.openSettings])
        }
        guard alertsBlocked, journey.legs.dropFirst(legIndex).contains(where: \.mode.isTransit) else { return nil }
        return GoCard(title: "Get-off alerts are off", detail: "Turn on notifications in Settings to be told when to get off.",
                      symbol: "bell.slash", tone: .warning, actions: [.openSettings])
    }

    /// What End stops, for its question. Not alerts that weren't going to come.
    var endingStops: String {
        alertsBlocked ? "Live tracking and the Lock Screen view will stop."
            : "Live tracking, get-off alerts and the Lock Screen view will stop."
    }

    private var upcomingCard: GoCard? {
        guard let first = journey.legs.firstIndex(where: \.mode.isTransit) else { return nil }
        let ride = activeLeg(at: first)
        let leaves = timeline.steps[first].departure
        let start = timeline.journey.departure
        let detail = first > 0 && !journey.legs[0].mode.isTransit
            ? "Walk \(journey.legs[0].duration.minutesText) to \(StopName.short(ride.fromName)) for the \(leaves.clock) \(Replan.ride(ride))."
            : "The \(leaves.clock) \(Replan.ride(ride)) from \(StopName.short(ride.fromName))."
        return GoCard(title: "Leave \(GoWords.inSentence(start, now: now))", detail: detail, symbol: "calendar", tone: .calm)
    }

    /// The one you were at has left with no word that you're on it: did you get on, or (seen
    /// still there, or said so) you missed it, and what the next one does.
    private var goneCard: GoCard? {
        guard let gone, gone.leg == legIndex, !boarded else { return nil }
        // The time alone doesn't say which bus, where more than one will do.
        let named = namesLine(of: gone)
        let step = timeline.steps[legIndex]
        let next = step.isEstimate ? "the next one" : "the \(step.departure.clock)" + (named ? " \(Replan.ride(activeLeg(at: legIndex)))" : "")
        if missedRide {
            let late = GoWords.minutes(from: journey.arrival, to: eta)
            let platform = platform(for: leg).map { ", \(leg.standing(at: $0))" } ?? ""
            let when = step.isEstimate ? "Next one soon"
                : (named ? "Next is the \(Replan.ride(activeLeg(at: legIndex)))" : "Next") + " at \(step.departure.clock)"
            return GoCard(title: "Missed the \(gone.departure.clock) \(lineName(of: gone))",
                          detail: "\(when)\(platform): arrive \(eta.clock)" + (late > 0 ? ", \(late) min later." : "."),
                          symbol: "arrow.clockwise", tone: .warning)
        }
        return GoCard(title: "Did you get on the \(gone.departure.clock)\(named ? " \(lineName(of: gone))" : "")?",
                      detail: "If not, \(next) gets you there at \(eta.clock).",
                      symbol: "questionmark.circle", tone: .calm, actions: [.boarded(leg), .missed])
    }

    /// The line of the one that left, which may not be the next one's.
    func lineName(of gone: Waited) -> String {
        guard let line = gone.service?.line, !line.isEmpty else { return Replan.ride(journey.legs[gone.leg]) }
        return LinePill.shortName(line)
    }

    /// Whether the one that left needs its line said: another line's bus is next, or would do.
    func namesLine(of gone: Waited) -> Bool {
        lineName(of: gone) != Replan.ride(activeLeg(at: gone.leg)) || journey.legs[gone.leg].allLines.count > 1
            || busWatch?.isMultiLine == true
    }

    /// What the timeline already did that's worth a line: an earlier or later ride, a long wait.
    private var statusCard: GoCard? {
        guard let status = replanStatus else { return nil }
        let symbol = status.title.contains("wait") ? "hourglass" : status.title.hasPrefix("Running late") ? "tortoise" : "hare"
        return GoCard(title: status.title, detail: status.detail, symbol: symbol, tone: .calm)
    }

    /// Walking to a ride: will you make it, with what the trip's timing says folded in, so
    /// "7 min to spare" and "Running late" are one card, not two that seem to argue.
    private var connectionCard: GoCard? {
        guard let connection, let ride = nextRide else { return nil }
        let departure = nextRideDeparture ?? ride.departure
        let line = Replan.ride(activeLeg(at: legIndex + 1))
        let platform = platform(for: ride).map { ", \(ride.standing(at: $0))" } ?? ""
        let spare = Int((abs(connection.spare) / 60).rounded())
        let status = Replan.status(plan: journey, timeline: timeline, log: log, current: legIndex, board: loadedBoard)
        switch connection.verdict {
        case .comfortable:
            if case .longWait(let index, _) = status, index == legIndex + 1, let words = replanStatus {
                // "10 min wait" says what "9 min to spare" would, and why.
                return GoCard(title: words.title, detail: words.detail, symbol: "hourglass", tone: .calm)
            }
            var detail = earlierAdvice(ride: ride)
            if let words = replanStatus {
                detail = (words.title.hasPrefix("Running late") ? "Running late. " : words.title.hasPrefix("You're early") ? "You're early. " : "") + words.detail
            }
            return GoCard(title: "\(spare) min to spare for the \(departure.clock) \(line)\(platform)", detail: detail,
                          symbol: "checkmark.circle.fill", tone: .good)
        case .tight:
            return GoCard(title: "Tight: walk briskly for the \(departure.clock) \(line)\(platform)", detail: missAdvice(ride: ride),
                          symbol: "figure.walk.motion", tone: .warning)
        case .missing:
            // Still offered above and on the map, and said as it's marked there.
            if isARun {
                return GoCard(title: "Run for the \(departure.clock) \(line)\(platform)", detail: missAdvice(ride: ride),
                              symbol: "figure.run", tone: .warning)
            }
            return GoCard(title: "At this pace you'll miss the \(departure.clock) \(line)\(platform)", detail: missAdvice(ride: ride),
                          symbol: "exclamationmark.triangle.fill", tone: .warning)
        }
    }

    /// "You could make the 13:38: 4 min sooner at Bank.", or, where walking wouldn't, "Run and you
    /// could make the 13:38: 4 min sooner at Bank."
    private func earlierAdvice(ride: Leg) -> String? {
        guard let board, let connection else { return nil }
        func gain(_ departure: Departure) -> TimeInterval? { board.arrivalDifference(departure).flatMap { $0 < -30 ? $0 : nil } }
        func words(_ earlier: Departure, _ gain: TimeInterval) -> String {
            "ou could make the \(earlier.expected.clock)\(otherLine(earlier).map { " \($0)" } ?? ""): \(Int((-gain / 60).rounded())) min sooner at \(StopName.short(ride.toName))."
        }
        let reach = reach(for: ride) ?? BusReach(ready: connection.ready, now: now, at: ride.stop)
        // One that may not be coming is nothing to hurry for.
        func isOpen(_ departure: Departure) -> Bool { departure.reportedClosed == nil && !departure.isTooSoon(for: reach) }
        // A bus by what marks it on the map; a train by its platform too.
        let atAWalk = board.earlierThanPlanned(after: ride.mode == .bus ? now : connection.ready) { isOpen($0) && !$0.needsRun(for: reach) }
        if let atAWalk, let gain = gain(atAWalk) { return "Y" + words(atAWalk, gain) }
        guard let atARun = board.earlierThanPlanned(after: now, where: isOpen), let gain = gain(atARun) else { return nil }
        return "Run and y" + words(atARun, gain)
    }

    /// A departure's line, where it isn't the one you're heading for: its time needs its own number.
    private func otherLine(_ departure: Departure) -> String? {
        let line = LinePill.shortName(departure.line)
        return line.isEmpty || line == Replan.ride(activeLeg(at: legIndex + (nextRide == nil ? 0 : 1))) ? nil : line
    }

    /// "The next is 08:26", or "The next is the 08:26 380" when it's another line's.
    private func theNext(_ departure: Departure) -> String {
        "The next is " + (otherLine(departure).map { "the \(departure.expected.clock) \($0)" } ?? departure.expected.clock)
    }

    /// What missing it does to the whole trip, not just this ride.
    private func missAdvice(ride: Leg) -> String? {
        let destination = query.destination.name
        guard let missed = ifMissed else {
            guard let board, let next = board.nextAfterPlanned else { return nil }
            let cost = board.arrivalDifference(next).map { ", \(Int(($0 / 60).rounded())) min later at \(StopName.short(ride.toName))" } ?? ""
            return "\(theNext(next))\(cost)."
        }
        let next = theNext(missed.next)
        let change = missed.connection.map { "the \($0.departure.clock) \(LinePill.shortName($0.line ?? $0.mode.label))" }
        let later: String? = missed.cost.map { minutes in
            if missed.costIsFloor { return "at least \(max(minutes, 1)) min later at \(destination)" }
            if minutes == 0 { return "no later at \(destination)" }
            return minutes > 0 ? "\(minutes) min later at \(destination)" : "\(-minutes) min sooner at \(destination)"
        }
        switch (change, missed.losesConnection, later) {
        case let (change?, true, later?): return "\(next). It misses \(change), so you'd be \(later)."
        case let (change?, true, nil): return "\(next). It misses \(change)."
        case let (change?, false, _) where (missed.cost ?? 0) == 0:
            return "\(next) and still makes \(change), so you'd arrive no later."
        case let (_, _, later?): return "\(next), \(later)."
        default: return "\(next)."
        }
    }
}
