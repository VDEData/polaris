import Foundation

/// How the list is ordered. Each order weighs time against changes and walking
/// rather than sorting on one key, so a couple of minutes less walking never
/// lifts a route above one that's an hour quicker.
enum SortOrder: String, CaseIterable, Identifiable, Sendable {
    case best, fastest, fewestChanges, leastWalking

    var id: Self { self }

    var label: String {
        switch self {
        case .best: "Best"
        case .fastest: "Fastest"
        case .fewestChanges: "Fewest changes"
        case .leastWalking: "Least walking"
        }
    }

    /// Minutes of travel a change is worth, and what each minute on foot costs
    /// on top of the time it takes.
    var weights: (change: Double, walkMinute: Double) {
        switch self {
        case .best: (5, 1)
        case .fastest: (1, 0.25)
        case .fewestChanges: (25, 0.5)
        case .leastWalking: (4, 3)
        }
    }
}

/// Modes grouped the way people think about avoiding them.
enum ModeGroup: String, CaseIterable, Identifiable, Codable, Sendable {
    case tube, rail, light, bus, water

    var id: Self { self }

    var label: String {
        switch self {
        case .tube: "Underground"
        case .rail: "Trains"
        case .light: "DLR and trams"
        case .bus: "Buses and coaches"
        case .water: "Boats and cable car"
        }
    }

    var detail: String? { self == .rail ? "National Rail, Overground, Elizabeth line" : nil }

    var symbol: String {
        switch self {
        case .tube: "tram.fill.tunnel"
        case .rail: "train.side.front.car"
        case .light: "tram.fill"
        case .bus: "bus.fill"
        case .water: "ferry.fill"
        }
    }

    init?(_ mode: LegMode) {
        switch mode {
        case .tube: self = .tube
        case .rail, .overground, .elizabeth: self = .rail
        case .dlr, .tram: self = .light
        case .bus, .coach: self = .bus
        case .ferry, .cableCar: self = .water
        case .walk, .cycle, .other: return nil
        }
    }
}

struct RouteFilter: Codable, Equatable, Sendable {
    var maxChanges: Int?
    var maxWalkMinutes: Int?
    var avoided: Set<ModeGroup> = []

    var activeCount: Int { [maxChanges != nil, maxWalkMinutes != nil, !avoided.isEmpty].filter { $0 }.count }

    func allows(_ journey: Journey) -> Bool {
        if let maxChanges, journey.changes > maxChanges { return false }
        // Half a minute's grace: sources round walks differently.
        if let maxWalkMinutes, journey.walkingTime > Double(maxWalkMinutes * 60 + 30) { return false }
        return !journey.transitLegs.contains { ModeGroup($0.mode).map(avoided.contains) ?? false }
    }
}

/// One card on the list: the best-placed departure of a sequence of lines,
/// with the other departures on the same lines folded into it.
struct RouteOption: Identifiable, Hashable, Sendable {
    var journey: Journey
    /// When else you could leave and take the same lines.
    var otherDepartures: [Date] = []
    /// The sources that found this departure: what the journey's own page says found it.
    var providers: [ProviderID] = []
    /// How much later than the quickest route on the list this gets you there by the timetable
    /// (arriving by a time: how much earlier you leave), in whole minutes.
    var minutesLater = 0
    /// Why it sits where it does when the times alone don't say: what it has over a route below
    /// it that arrives sooner, the delays that put it below one arriving later, or the fare that
    /// put it above the next route on its list, which nothing else tells apart.
    var reasons: [RouteReason] = []
    /// Other route signatures folded into this card (e.g. alternative buses on the same corridor),
    /// so `StaleResults.leading` and `keeping` still match when the lead bus passes.
    var foldedSignatures: Set<String> = []
    /// Arriving by a time, "+N min" reads "leave N min earlier".
    var arriveBy = false

    var id: UUID { journey.id }

    /// "+6 min, Central delays", "+2 min, no change", "Central delays"; nil when there's nothing to say.
    var note: String? {
        let why = RouteReason.text(reasons)
        guard minutesLater > 0 else { return why.map { $0.prefix(1).uppercased() + $0.dropFirst() } }
        let later = arriveBy ? "leave \(minutesLater)\u{00A0}min earlier" : "+\(minutesLater)\u{00A0}min"
        return why.map { "\(later), \($0)" } ?? later
    }

    /// The same, as VoiceOver reads it.
    var spokenNote: String? {
        let why = RouteReason.text(reasons)
        guard minutesLater > 0 else { return why }
        let later = arriveBy ? "leave \(minutesLater) min earlier" : "\(minutesLater) min later than the quickest"
        return why.map { "\(later), \($0)" } ?? later
    }
}

/// What a route has over one below it that arrives sooner, or what holds it back.
enum RouteReason: Hashable, Sendable {
    case noChange, fewerChanges, lessWalking
    /// A walk above a ride: it costs nothing and there's no wait.
    case free
    /// Less time on the way (it leaves later), though it arrives a little later.
    case shorterTrip
    /// The route below arrives sooner by the timetable but rides these delayed lines, which this one doesn't.
    case avoids(lines: [String], word: String)
    /// Both ride these delayed lines, this one for less of the way.
    case lessOf(lines: [String], word: String)
    /// This route rides these lines, which TfL reports delayed or disrupted.
    case delays(lines: [String], word: String)
    /// Costs this much less than the next route on its list, which nothing else on the cards tells apart.
    case cheaper(pence: Int)

    var text: String {
        switch self {
        case .noChange: "no change"
        case .fewerChanges: "fewer changes"
        case .lessWalking: "less walking"
        case .free: "free"
        case .shorterTrip: "shorter trip"
        case .avoids(let lines, let word): "avoids \(Self.join(lines)) \(word)"
        case .lessOf(let lines, let word): "less of the \(Self.join(lines)) \(word)"
        case .delays(let lines, let word): "\(Self.join(lines)) \(word)"
        case .cheaper(let pence): "\(Self.money(pence)) cheaper"
        }
    }

    /// Money as it's written in Britain: "£4.20", "£4", "50p".
    static func money(_ pence: Int) -> String {
        if pence < 100 { return "\(pence)p" }
        return pence % 100 == 0 ? "£\(pence / 100)" : String(format: "£%d.%02d", pence / 100, pence % 100)
    }

    static func text(_ reasons: [RouteReason]) -> String? {
        reasons.isEmpty ? nil : join(reasons.map(\.text))
    }

    /// "a", "a and b", "a, b and c", the same in every language the app runs in.
    static func join(_ items: [String]) -> String {
        items.count <= 1 ? items.joined() : items.dropLast().joined(separator: ", ") + " and " + items.last!
    }
}

enum JourneyRanker {
    struct Ranked: Equatable {
        /// Worth a look, in order.
        var top: [RouteOption] = []
        /// Beaten outright by another route, far behind the best, or not running.
        var more: [RouteOption] = []
        /// Routes the filters took out.
        var hidden = 0
    }

    /// Sources disagree by a minute or so; differences this small don't count.
    static let timeTolerance: TimeInterval = 60
    static let walkTolerance: TimeInterval = 120
    /// How far the route that led the last search may fall behind on the score and still lead,
    /// so the pick doesn't swap between searches a few minutes apart over noise.
    static let keepLeadWithin: Double = 3

    /// - Parameter keeping: the lines (`routeSignature`) of the route that led the last search for
    ///   this trip. It keeps the lead while it's within `keepLeadWithin` of the best and every
    ///   route it stays above still reads honestly beside it.
    /// - Parameter asOf: when the trip starts from: the time asked for, or the search. A planner can
    ///   answer with a trip that set off minutes before it. Its card leads with the route's next one,
    ///   so that is what it's ranked by, and a route with no other goes below every one still to catch.
    static func rank(_ journeys: [Journey], arriveBy: Bool, sort: SortOrder = .best, filter: RouteFilter = .init(),
                     keeping: String? = nil, asOf: Date? = nil) -> Ranked {
        let allowed = journeys.filter(filter.allows)
        let gone = missed(allowed, asOf: asOf)
        let hidden = Set(journeys.map(\.routeSignature)).subtracting(allowed.map(\.routeSignature)).count

        let cost = { (journey: Journey) in score(journey, arriveBy: arriveBy, sort: sort) }
        let precedes = { (a: Journey, b: Journey) -> Bool in
            // A route that isn't running goes after every one that is.
            if a.isBlocked != b.isBlocked { return !a.isBlocked }
            if gone.contains(a.id) != gone.contains(b.id) { return gone.contains(b.id) }
            let (ca, cb) = (cost(a), cost(b))
            if ca != cb { return ca < cb }
            if a.departure != b.departure { return a.departure > b.departure }
            return a.routeSignature < b.routeSignature
        }
        let groupedOptions = Dictionary(grouping: allowed, by: \.routeSignature).values
            .map { group in
                let sorted = group.sorted(by: precedes)
                let lead = sorted[0]
                // Leave times a minute or so apart are the same train, timed by different sources.
                var others: [Date] = []
                for departure in sorted.dropFirst().map(\.departure).sorted()
                where ([lead.departure] + others).allSatisfy({ abs($0.timeIntervalSince(departure)) >= 120 }) {
                    others.append(departure)
                }
                return RouteOption(journey: lead, otherDepartures: lead.isBlocked ? [] : others,
                                   providers: lead.providers, arriveBy: arriveBy)
            }
            .sorted { precedes($0.journey, $1.journey) }
        // Fold equivalent bus-corridor trips (e.g. 244 and 380 between the same/adjacent stops)
        // into one card with alternative bus badges, as Google Maps does.
        let options = foldAlternativeBuses(groupedOptions)

        // A route earns a card if it's close to the best on the balanced score, or on the chosen
        // order's own terms, or gets you there sooner than the best does (it's never filed under
        // "slower"). Switching order can bring routes up (a direct one for "Fewest changes") but
        // never hides the balanced picks. Anything beaten outright on time, changes and walking
        // stays under "more", as does anything not running.
        let orders = sort == .best ? [SortOrder.best] : [.best, sort]
        let thresholds = orders.compactMap { order -> (SortOrder, Double)? in
            let cost = { (journey: Journey) in score(journey, arriveBy: arriveBy, sort: order) }
            guard let lead = options.filter({ !$0.journey.isBlocked && !gone.contains($0.id) }).min(by: { cost($0.journey) < cost($1.journey) }) else { return nil }
            return (order, cost(lead.journey) + max(10, lead.journey.duration / 60 * 0.35))
        }
        let leader = options.first { !$0.journey.isBlocked && !gone.contains($0.id) }?.journey
        var ranked = Ranked(hidden: hidden)
        for option in options {
            // Only a route that should work can beat another; one not running never leads.
            let beaten = options.contains { !$0.journey.isBlocked && !gone.contains($0.id) && dominates($0.journey, option.journey, arriveBy: arriveBy) }
            let close = thresholds.contains { order, limit in score(option.journey, arriveBy: arriveBy, sort: order) <= limit }
                || leader.map { sooner(option.journey, than: $0, arriveBy: arriveBy) } ?? false
            if option.journey.isBlocked || beaten || !close {
                ranked.more.append(option)
            } else {
                ranked.top.append(option)
            }
        }

        // The last search's pick stays first while it's nearly as good and nothing it would sit
        // above arrives sooner without a reason the screen can give.
        if let keeping, let i = ranked.top.firstIndex(where: {
            $0.journey.routeSignature == keeping || $0.foldedSignatures.contains(keeping)
        }), i > 0, !gone.contains(ranked.top[i].id) {
            let kept = ranked.top[i]
            if cost(kept.journey) <= cost(ranked.top[0].journey) + keepLeadWithin,
               ranked.top[..<i].allSatisfy({ !mustFollow(kept.journey, $0.journey, arriveBy: arriveBy) }) {
                ranked.top.remove(at: i)
                ranked.top.insert(kept, at: 0)
            }
        }
        // One that's gone has no time to be put by: it keeps its place at the end of its list.
        let (missedTop, missedMore) = (ranked.top.filter { gone.contains($0.id) }, ranked.more.filter { gone.contains($0.id) })
        ranked.top.removeAll { gone.contains($0.id) }
        ranked.more.removeAll { gone.contains($0.id) }
        honour(&ranked, arriveBy: arriveBy)
        explain(&ranked, arriveBy: arriveBy)
        ranked.top += missedTop
        ranked.more.insert(contentsOf: missedMore, at: ranked.more.firstIndex { $0.journey.isBlocked } ?? ranked.more.endIndex)
        return ranked
    }

    /// The trips that had set off before `asOf`, unless that's all there are.
    private static func missed(_ journeys: [Journey], asOf: Date?) -> Set<UUID> {
        guard let asOf else { return [] }
        let gone = journeys.filter { StaleResults.isGone($0, now: asOf) }
        return journeys.contains { !$0.isBlocked && !StaleResults.isGone($0, now: asOf) } ? Set(gone.map(\.id)) : []
    }

    /// `a` can't sit above `b`: `b`'s card shows a sooner time and the screen has no reason to give
    /// for `a` coming first.
    static func mustFollow(_ a: Journey, _ b: Journey, arriveBy: Bool) -> Bool {
        !a.isBlocked && !b.isBlocked && shownSooner(b, than: a, arriveBy: arriveBy) && reasons(a, over: b, arriveBy: arriveBy).isEmpty
    }

    /// Nothing on the cards tells `a` and `b` apart: the same time shown, and no reason either way.
    /// Only then does a fare decide which goes first; it never lifts a route that's later.
    static func tied(_ a: Journey, _ b: Journey, arriveBy: Bool) -> Bool {
        !a.isBlocked && !b.isBlocked && !shownSooner(a, than: b, arriveBy: arriveBy) && !shownSooner(b, than: a, arriveBy: arriveBy)
            && reasons(a, over: b, arriveBy: arriveBy).isEmpty && reasons(b, over: a, arriveBy: arriveBy).isEmpty
    }

    /// How much less `a` costs than `b`, a route it's tied with, when both fares are known.
    static func saving(_ a: Journey, over b: Journey, arriveBy: Bool) -> Int? {
        guard let mine = pence(a.fare), let theirs = pence(b.fare), theirs > mine, tied(a, b, arriveBy: arriveBy) else { return nil }
        return theirs - mine
    }

    /// Nothing sits above a route whose card shows a sooner time unless the screen can say why: a
    /// card under "more" that has to come before one on top joins the top, and each list then
    /// keeps its order except where a later card has to move up. (Each such move goes towards a
    /// sooner shown time, so they can't go round in a circle.) Last, fares break ties.
    static func honour(_ ranked: inout Ranked, arriveBy: Bool) {
        while let i = ranked.more.firstIndex(where: { option in ranked.top.contains { mustFollow($0.journey, option.journey, arriveBy: arriveBy) } }) {
            ranked.top.append(ranked.more.remove(at: i))
        }
        ranked.top = cheaperFirst(settled(ranked.top, arriveBy: arriveBy), arriveBy: arriveBy)
        ranked.more = cheaperFirst(settled(ranked.more, arriveBy: arriveBy), arriveBy: arriveBy)
    }

    /// Where two neighbours on a list are tied, the cheaper known fare goes first. Only neighbours
    /// swap, so a fare never moves a route past any other: a tie with a route between stays as it is.
    /// (Each swap puts one tied pair cheaper first and leaves every other pair as it was, so it ends.)
    static func cheaperFirst(_ options: [RouteOption], arriveBy: Bool) -> [RouteOption] {
        var options = options
        var swapped = true
        while swapped {
            swapped = false
            for i in options.indices.dropLast() where saving(options[i + 1].journey, over: options[i].journey, arriveBy: arriveBy) != nil {
                options.swapAt(i, i + 1)
                swapped = true
            }
        }
        return options
    }

    /// The same cards, each as early as it was, after every card it has to follow.
    static func settled(_ options: [RouteOption], arriveBy: Bool) -> [RouteOption] {
        var left = options
        var placed: [RouteOption] = []
        while !left.isEmpty {
            let next = left.firstIndex { option in !left.contains { mustFollow(option.journey, $0.journey, arriveBy: arriveBy) } } ?? 0
            placed.append(left.remove(at: next))
        }
        return placed
    }

    /// Fills in each running card's "+N" against the quickest running route on the list, and why
    /// it sits above a route that arrives sooner, or below one that arrives later.
    static func explain(_ ranked: inout Ranked, arriveBy: Bool) {
        let shown = (ranked.top + ranked.more).filter { !$0.journey.isBlocked }.map(\.journey)
        guard let reference = arriveBy ? shown.map(\.departure).max() : shown.map(\.arrival).min() else { return }
        let order = ranked.top + ranked.more
        func fill(_ option: inout RouteOption, at index: Int, next: RouteOption?) {
            guard !option.journey.isBlocked else { return }
            let journey = option.journey
            // Between the clock times the cards show (to the minute, seconds dropped), so "+7 min"
            // is what you'd work out from 12:28 and 12:35.
            let gap = arriveBy ? minute(reference) - minute(journey.departure) : minute(journey.arrival) - minute(reference)
            option.minutesLater = max(0, gap)
            var reasons: [RouteReason] = []
            for below in order[(index + 1)...] where !below.journey.isBlocked && shownSooner(below.journey, than: journey, arriveBy: arriveBy) {
                for reason in Self.reasons(journey, over: below.journey, arriveBy: arriveBy).prefix(1) where !reasons.contains(reason) {
                    reasons.append(reason)
                }
            }
            // Delays say what a "+N" is up against, or why the soonest route isn't first; the
            // first card has nothing to explain.
            if reasons.isEmpty, let delays = delays(journey),
               option.minutesLater > 0 || order[..<index].contains(where: { shownSooner(journey, than: $0.journey, arriveBy: arriveBy) }) {
                reasons = [delays]
            }
            // A fare put it above the next route on its list, which nothing else tells apart.
            if let next, let saved = saving(journey, over: next.journey, arriveBy: arriveBy) {
                reasons.append(.cheaper(pence: saved))
            }
            option.reasons = reasons
        }
        for i in ranked.top.indices {
            let next = i + 1 < ranked.top.count ? ranked.top[i + 1] : nil
            fill(&ranked.top[i], at: i, next: next)
        }
        for i in ranked.more.indices {
            let next = i + 1 < ranked.more.count ? ranked.more[i + 1] : nil
            fill(&ranked.more[i], at: ranked.top.count + i, next: next)
        }
    }

    /// A fare in pence, when it's in pounds ("£2.80"); nil for anything else, which is never compared.
    static func pence(_ fare: String?) -> Int? {
        guard let text = fare?.trimmingCharacters(in: .whitespaces), let match = text.wholeMatch(of: /£(\d+)(?:\.(\d{2}))?/),
              let pounds = Int(match.1) else { return nil }
        return pounds * 100 + (match.2.flatMap { Int($0) } ?? 0)
    }

    /// The whole minute a time falls in, as a clock shows it.
    static func minute(_ date: Date) -> Int { Int((date.timeIntervalSince1970 / 60).rounded(.down)) }

    /// `a`'s card shows a sooner time than `b`'s: an earlier arrival minute (arriving by a time, a
    /// later leave minute).
    static func shownSooner(_ a: Journey, than b: Journey, arriveBy: Bool) -> Bool {
        arriveBy ? minute(a.departure) > minute(b.departure) : minute(a.arrival) < minute(b.arrival)
    }

    /// `a` gets you there sooner than `b` by the timetable, beyond the noise between sources
    /// (arriving by a time: lets you leave later).
    static func sooner(_ a: Journey, than b: Journey, arriveBy: Bool) -> Bool {
        arriveBy ? a.departure.timeIntervalSince(b.departure) > timeTolerance : b.arrival.timeIntervalSince(a.arrival) > timeTolerance
    }

    /// What `a` has over `b`, best reason first: what may lift it above `b` though `b` arrives sooner.
    static func reasons(_ a: Journey, over b: Journey, arriveBy: Bool) -> [RouteReason] {
        var found: [RouteReason] = []
        // Reported delays first: on a bad day they're what the person needs to hear. Only the lines
        // `a` doesn't ride count as avoided; if it rides them all, it rides less of them.
        if allowance(b) > allowance(a), case .delays(let lines, _)? = delays(b) {
            let (mine, theirs) = (allowanceByLine(a), allowanceByLine(b))
            let avoided = lines.filter { mine[$0] == nil }
            let less = lines.filter { line in mine[line].map { $0 < theirs[line] ?? 0 } ?? false }
            if !avoided.isEmpty, case .delays(let lines, let word)? = delays(b, on: avoided) {
                found.append(.avoids(lines: lines, word: word))
            } else if !less.isEmpty, case .delays(let lines, let word)? = delays(b, on: less) {
                found.append(.lessOf(lines: lines, word: word))
            }
        }
        if a.changes < b.changes { found.append(a.changes == 0 ? .noChange : .fewerChanges) }
        if a.isWalkOnly, !b.isWalkOnly { found.append(.free) }
        if !a.isWalkOnly, b.walkingTime - a.walkingTime >= timeTolerance { found.append(.lessWalking) }
        if !arriveBy, b.duration - a.duration > timeTolerance { found.append(.shorterTrip) }
        return found
    }

    /// Minutes to allow for TfL's reported delays: for each ride on a line with delays or
    /// disruption, 30% of the ride, at least 5 minutes and at most 15. A guess, so the screen never
    /// shows it as a time, only names the lines; it only orders the list.
    static func allowance(_ journey: Journey) -> TimeInterval {
        allowanceByLine(journey).values.reduce(0, +)
    }

    /// The allowance for each delayed line a journey rides, by the name `delays` gives it.
    static func allowanceByLine(_ journey: Journey) -> [String: TimeInterval] {
        journey.legs.reduce(into: [:]) { found, leg in
            guard journey.notices.contains(where: { $0.leg == leg.id && $0.severity == .delays }) else { return }
            found[leg.line ?? leg.mode.label, default: 0] += min(15, max(5, (leg.duration / 60 * 0.3).rounded())) * 60
        }
    }

    /// The delayed lines a journey rides, in order: "Central delays", "Piccadilly disruption".
    /// - Parameter only: just these of them.
    static func delays(_ journey: Journey, on only: [String]? = nil) -> RouteReason? {
        var lines: [String] = []
        var allDelays = true
        for leg in journey.legs {
            let notices = journey.notices.filter { $0.leg == leg.id && $0.severity == .delays }
            let line = leg.line ?? leg.mode.label
            guard !notices.isEmpty, only?.contains(line) ?? true else { continue }
            if !lines.contains(line) { lines.append(line) }
            if !notices.contains(where: { $0.title.lowercased().contains("delay") }) { allDelays = false }
        }
        return lines.isEmpty ? nil : .delays(lines: lines, word: allDelays ? "delays" : "disruption")
    }

    /// Generalised cost in minutes: when you arrive (or, arriving by a deadline, how early you
    /// have to leave), allowing for reported delays, plus what the changes and walking are worth.
    /// A walk all the way counts its minutes at half on the balanced order: no wait, no fare and
    /// nothing to be delayed.
    static func score(_ journey: Journey, arriveBy: Bool, sort: SortOrder) -> Double {
        let allowance = allowance(journey)
        let time = arriveBy ? -journey.departure.timeIntervalSinceReferenceDate + allowance : journey.arrival.timeIntervalSinceReferenceDate + allowance
        let weights = sort.weights
        let walkMinute = sort == .best && journey.isWalkOnly ? weights.walkMinute / 2 : weights.walkMinute
        return time / 60 + weights.change * Double(journey.changes) + walkMinute * journey.walkingTime / 60
    }

    /// `a` is no worse than `b` on time (by the timetable and allowing for reported delays), time on
    /// the way, changes and walking, allowing for noise between sources, and is clearly better on at
    /// least one.
    static func dominates(_ a: Journey, _ b: Journey, arriveBy: Bool) -> Bool {
        guard a.id != b.id else { return false }
        // Beaten on the timetable and once delays are allowed for: the allowance is a guess, so it
        // can put a route lower but never hide one that's sooner on paper.
        let planned = arriveBy ? a.departure.timeIntervalSince(b.departure) : b.arrival.timeIntervalSince(a.arrival)
        let timeGain = min(planned, planned + allowance(b) - allowance(a))
        // Less time on the way: a route that leaves later and gets in a little later isn't beaten.
        let tripGain = arriveBy ? 0 : b.duration - a.duration
        let walkGain = b.walkingTime - a.walkingTime
        let noWorse = timeGain >= -timeTolerance && tripGain >= -timeTolerance && a.changes <= b.changes && walkGain >= -walkTolerance
        let better = timeGain > timeTolerance || tripGain > timeTolerance || a.changes < b.changes || walkGain > walkTolerance
        return noWorse && better
    }

    // MARK: Multi-bus corridor folding

    /// Folds equivalent bus-corridor options (e.g. 244 and 380 serving the same or adjacent stops
    /// on the same journey shape) into the leading option, attaching each extra bus line onto its
    /// matching leg so results, the journey detail, Go, and the live bus map show all acceptable
    /// buses together.
    static func foldAlternativeBuses(_ options: [RouteOption]) -> [RouteOption] {
        var kept: [RouteOption] = []
        for option in options {
            if let index = kept.firstIndex(where: { canFoldBusOption(option, into: $0) }) {
                fold(option, into: &kept[index])
            } else {
                kept.append(option)
            }
        }
        return kept
    }

    private static func canFoldBusOption(_ candidate: RouteOption, into leader: RouteOption) -> Bool {
        let a = leader.journey, b = candidate.journey
        guard !a.isBlocked, !b.isBlocked, !a.hasDisruption, !b.hasDisruption else { return false }
        // Never fold a delayed/disrupted bus silently behind a clean one (or vice versa).
        guard b.notices.allSatisfy({ $0.severity < .delays }),
              a.notices.allSatisfy({ $0.severity < .delays }) else { return false }
        let legsA = a.transitLegs, legsB = b.transitLegs
        guard !legsA.isEmpty, legsA.count == legsB.count else { return false }
        guard abs(a.walkingTime - b.walkingTime) <= 4 * 60,
              abs(a.duration - b.duration) <= 10 * 60 else { return false }

        var hasDifferentBus = false
        for (la, lb) in zip(legsA, legsB) {
            let lineA = la.line.map(Journey.normalise) ?? ""
            let lineB = lb.line.map(Journey.normalise) ?? ""
            if la.mode.family == lb.mode.family && !lineA.isEmpty && lineA == lineB {
                // Same non-differing leg: must connect essentially the same stops when known.
                if (la.start != nil && lb.start != nil) || (!la.fromName.isEmpty && !lb.fromName.isEmpty) {
                    guard sameStopArea(nameA: la.fromName, coordA: la.start, nameB: lb.fromName, coordB: lb.start, maxMeters: 250),
                          sameStopArea(nameA: la.toName, coordA: la.end, nameB: lb.toName, coordB: lb.end, maxMeters: 250) else {
                        return false
                    }
                }
                continue
            }
            guard la.mode == .bus, lb.mode == .bus, !lineA.isEmpty, !lineB.isEmpty else { return false }
            guard sameStopArea(nameA: la.fromName, coordA: la.start, nameB: lb.fromName, coordB: lb.start, maxMeters: 220),
                  sameStopArea(nameA: la.toName, coordA: la.end, nameB: lb.toName, coordB: lb.end, maxMeters: 250),
                  abs(la.duration - lb.duration) <= 6 * 60 else {
                return false
            }
            // Enforce BusWatch's 4-alternative cap BEFORE folding so we never swallow a bus line
            // that the resulting card cannot watch live.
            let existingKeys = Set(la.allLines.map(Journey.normalise))
            let newKeys = Set(lb.allLines.map(Journey.normalise)).subtracting(existingKeys)
            guard (la.alternativeLines?.count ?? 0) + newKeys.count <= 4 else { return false }
            hasDifferentBus = true
        }
        return hasDifferentBus
    }

    private static func sameStopArea(nameA: String, coordA: Coordinate?, nameB: String, coordB: Coordinate?, maxMeters: Double) -> Bool {
        if let coordA, let coordB {
            return coordA.distance(to: coordB) <= maxMeters
        }
        guard !nameA.isEmpty, !nameB.isEmpty else { return false }
        return NetworkStatus.stationKey(nameA) == NetworkStatus.stationKey(nameB)
    }

    private static func fold(_ candidate: RouteOption, into leader: inout RouteOption) {
        let leadIndices = leader.journey.legs.indices.filter { leader.journey.legs[$0].mode.isTransit }
        let altLegs = candidate.journey.transitLegs
        guard leadIndices.count == altLegs.count else { return }

        leader.foldedSignatures.insert(leader.journey.routeSignature)
        leader.foldedSignatures.insert(candidate.journey.routeSignature)
        leader.foldedSignatures.formUnion(candidate.foldedSignatures)

        for (legIndex, altLeg) in zip(leadIndices, altLegs) {
            guard leader.journey.legs[legIndex].mode == .bus, altLeg.mode == .bus else { continue }
            var existing = leader.journey.legs[legIndex].alternativeLines ?? []
            var seen = Set(leader.journey.legs[legIndex].allLines.map(Journey.normalise))
            var incoming: [Leg.AlternativeLine] = []
            if let name = altLeg.line, !name.isEmpty {
                incoming.append(Leg.AlternativeLine(
                    line: name, lineColor: altLeg.lineColor, headsign: altLeg.headsign,
                    fromName: altLeg.fromName.isEmpty ? nil : altLeg.fromName,
                    start: altLeg.start, end: altLeg.end
                ))
            }
            incoming.append(contentsOf: altLeg.alternativeLines ?? [])
            for alt in incoming where existing.count < 4 && seen.insert(Journey.normalise(alt.line)).inserted {
                existing.append(alt)
            }
            if !existing.isEmpty {
                leader.journey.legs[legIndex].alternativeLines = existing
            }
        }

        // Fold distinct departure times onto the card's other departures.
        let candidates = ([candidate.journey.departure] + candidate.otherDepartures).sorted()
        for departure in candidates
        where ([leader.journey.departure] + leader.otherDepartures).allSatisfy({ abs($0.timeIntervalSince(departure)) >= 120 }) {
            leader.otherDepartures.append(departure)
        }
        leader.otherDepartures.sort()
    }
}
