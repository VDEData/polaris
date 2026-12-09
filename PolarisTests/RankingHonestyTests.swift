import Foundation
import Testing
@testable import Polaris

/// The list never puts a route above one that gets you there sooner without saying why, its
/// "+N min" is what the clock times on the cards say, delays count against a route, and the top
/// pick holds still between searches a few minutes apart.
struct RankingHonestyTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    struct Ride {
        var line: String
        var minutes: Double
        var mode: LegMode = .tube
        var delayed = false
        var closed = false
    }

    /// Walks `walk` minutes, then takes each ride in turn; leaves `leaves` minutes after t0.
    func journey(_ rides: [Ride], leaves: Double = 0, walk: Double = 0, fare: String? = nil,
                 from provider: ProviderID = .tfl) -> Journey {
        let start = t0 + leaves * 60
        var legs = [Leg(mode: .walk, fromName: "A", toName: "B", departure: start, arrival: start + walk * 60)]
        var notices: [ServiceNotice] = []
        var at = start + walk * 60
        for ride in rides {
            let leg = Leg(mode: ride.mode, line: ride.line, fromName: "B", toName: "C", departure: at, arrival: at + ride.minutes * 60)
            if ride.delayed {
                notices.append(ServiceNotice(title: "Severe delays on the \(ride.line)", detail: "", severity: .delays, source: .tfl, leg: leg.id))
            }
            if ride.closed {
                notices.append(ServiceNotice(title: "Part closure on the \(ride.line)", detail: "No service.", severity: .closed, source: .tfl, leg: leg.id))
            }
            legs.append(leg)
            at += ride.minutes * 60
        }
        return Journey(departure: start, arrival: at, legs: legs, sources: [SourceTag(provider: provider, variant: "Fastest")],
                       fare: fare, notices: notices)
    }

    func walkAll(_ minutes: Double, leaves: Double = 0) -> Journey {
        let start = t0 + leaves * 60
        return Journey(departure: start, arrival: start + minutes * 60,
                       legs: [Leg(mode: .walk, fromName: "A", toName: "D", departure: start, arrival: start + minutes * 60)],
                       sources: [SourceTag(provider: .google, variant: "Walk")])
    }

    // MARK: The rule, over many lists

    /// Every running card above a running card whose shown time is sooner says why, and every reason
    /// it gives is true; nothing that runs comes after something that doesn't; "+N" is the gap
    /// between the clock times shown.
    func checkHonest(_ ranked: JourneyRanker.Ranked, arriveBy: Bool, _ comment: Comment) {
        let order = ranked.top + ranked.more
        let running = order.filter { !$0.journey.isBlocked }
        if let firstStopped = order.firstIndex(where: \.journey.isBlocked) {
            let afterwards = order[firstStopped...].allSatisfy { $0.journey.isBlocked }
            #expect(afterwards, comment)
        }
        // The card below each one on its own list: a fare speaks only of that one.
        var next: [UUID: Journey] = [:]
        for list in [ranked.top, ranked.more] {
            for (upper, lower) in zip(list, list.dropFirst()) { next[upper.journey.id] = lower.journey }
        }
        for (i, card) in running.enumerated() {
            let sooner = running[(i + 1)...].filter { JourneyRanker.shownSooner($0.journey, than: card.journey, arriveBy: arriveBy) }
            if !sooner.isEmpty {
                #expect(!card.reasons.isEmpty, "\(comment): \(card.journey.routeSignature) above a sooner route, no reason")
                #expect(card.note != nil, comment)
            }
            for reason in card.reasons {
                let isTrue = Self.isTrue(reason, of: card.journey, over: sooner.map(\.journey), next: next[card.journey.id], arriveBy: arriveBy)
                #expect(isTrue, "\(comment): \(card.journey.routeSignature) says \"\(reason.text)\"")
            }
        }
        // Tied neighbours on a list go cheaper first.
        for list in [ranked.top, ranked.more] {
            for (upper, lower) in zip(list, list.dropFirst()) {
                #expect(Self.saving(lower.journey, over: upper.journey, arriveBy: arriveBy) == nil,
                        "\(comment): \(upper.journey.routeSignature) above a tied, cheaper neighbour")
            }
        }
        guard let reference = arriveBy ? running.map(\.journey.departure).max() : running.map(\.journey.arrival).min() else { return }
        for card in running {
            let shown = arriveBy ? JourneyRanker.minute(reference) - JourneyRanker.minute(card.journey.departure)
                : JourneyRanker.minute(card.journey.arrival) - JourneyRanker.minute(reference)
            #expect(card.minutesLater == shown, comment)
            if card.minutesLater > 0 {
                #expect(card.note?.hasPrefix(arriveBy ? "leave \(shown)\u{00A0}min earlier" : "+\(shown)\u{00A0}min") == true, comment)
            }
        }
        for card in order where card.journey.isBlocked {
            #expect(card.note == nil && card.otherDepartures.isEmpty, comment)
        }
    }

    static func delayedLines(_ journey: Journey) -> Set<String> {
        if case .delays(let lines, _)? = JourneyRanker.delays(journey) { return Set(lines) }
        return []
    }

    /// Nothing on the cards tells them apart: both running, the same time shown, and no reason
    /// either way. (Routes that aren't running say nothing, a fare included.)
    static func isTied(_ a: Journey, _ b: Journey, arriveBy: Bool) -> Bool {
        let shown = { (j: Journey) in JourneyRanker.minute(arriveBy ? j.departure : j.arrival) }
        return !a.isBlocked && !b.isBlocked && shown(a) == shown(b) && JourneyRanker.reasons(a, over: b, arriveBy: arriveBy).isEmpty
            && JourneyRanker.reasons(b, over: a, arriveBy: arriveBy).isEmpty
    }

    /// How much less `a` costs than `b` when they're tied and both fares are known.
    static func saving(_ a: Journey, over b: Journey, arriveBy: Bool) -> Int? {
        guard isTied(a, b, arriveBy: arriveBy), let mine = JourneyRanker.pence(a.fare), let theirs = JourneyRanker.pence(b.fare),
              theirs > mine else { return nil }
        return theirs - mine
    }

    /// A fare only swaps routes nothing else tells apart. Ranked again without fares, every route is
    /// on the same list, and any two the fares put the other way round are tied, the cheaper first.
    func checkFaresOnlyBreakTies(_ ranked: JourneyRanker.Ranked, from journeys: [Journey], arriveBy: Bool, sort: Polaris.SortOrder,
                                 _ comment: Comment) {
        let fareless = JourneyRanker.rank(journeys.map { var j = $0; j.fare = nil; return j }, arriveBy: arriveBy, sort: sort)
        for (list, plain) in [(ranked.top, fareless.top), (ranked.more, fareless.more)] {
            #expect(Set(list.map(\.journey.id)) == Set(plain.map(\.journey.id)), comment)
            let place = Dictionary(uniqueKeysWithValues: plain.enumerated().map { ($1.journey.id, $0) })
            for (i, upper) in list.enumerated() {
                for lower in list[(i + 1)...] where place[upper.journey.id, default: 0] > place[lower.journey.id, default: 0] {
                    #expect(Self.saving(upper.journey, over: lower.journey, arriveBy: arriveBy) != nil,
                            "\(comment): a fare moved \(upper.journey.routeSignature) above \(lower.journey.routeSignature)")
                }
            }
        }
    }

    /// What a reason says holds: of the card itself, and against a route below it that the clock
    /// shows sooner (for a fare, the next card on its list, which it's tied with).
    static func isTrue(_ reason: RouteReason, of a: Journey, over below: [Journey], next: Journey? = nil, arriveBy: Bool) -> Bool {
        switch reason {
        case .cheaper(let pence): next.flatMap { saving(a, over: $0, arriveBy: arriveBy) } == pence
        case .delays(let lines, _): Set(lines).isSubset(of: delayedLines(a))
        case .avoids(let lines, _): delayedLines(a).isDisjoint(with: lines) && below.contains { Set(lines).isSubset(of: delayedLines($0)) }
        case .lessOf(let lines, _):
            Set(lines).isSubset(of: delayedLines(a))
                && below.contains { Set(lines).isSubset(of: delayedLines($0)) && JourneyRanker.allowance($0) > JourneyRanker.allowance(a) }
        case .noChange: a.changes == 0 && below.contains { $0.changes > 0 }
        case .fewerChanges: below.contains { $0.changes > a.changes }
        case .free: a.isWalkOnly && below.contains { !$0.isWalkOnly }
        case .lessWalking: below.contains { $0.walkingTime - a.walkingTime >= JourneyRanker.timeTolerance }
        case .shorterTrip: !arriveBy && below.contains { $0.duration - a.duration > JourneyRanker.timeTolerance }
        }
    }

    @Test func neverAboveASoonerRouteWithoutAReason() {
        var random = SeededGenerator(seed: 2026)
        let lines = ["Central", "Jubilee", "Victoria", "Northern", "DLR", "Elizabeth", "25", "Piccadilly"]
        var fareTies = 0
        for round in 0..<400 {
            let count = Int.random(in: 2...6, using: &random)
            let fares = [nil, "£1.75", "£2.80", "£3.10", "£4.20"]
            var journeys: [Journey] = []
            for _ in 0..<count {
                if Int.random(in: 0..<8, using: &random) == 0 {
                    journeys.append(walkAll(Double(Int.random(in: 20...60, using: &random))))
                    continue
                }
                let rides = (0..<Int.random(in: 1...3, using: &random)).map { _ in
                    Ride(line: lines.randomElement(using: &random)!, minutes: Double(Int.random(in: 4...30, using: &random)),
                         delayed: Int.random(in: 0..<4, using: &random) == 0, closed: Int.random(in: 0..<10, using: &random) == 0)
                }
                // Seconds too: sources time to the second, the cards to the minute.
                let leaves = Double(Int.random(in: 0...20, using: &random)) + Double(Int.random(in: 0...59, using: &random)) / 60
                let walk = Double(Int.random(in: 0...15, using: &random))
                journeys.append(journey(rides, leaves: leaves, walk: walk, fare: fares.randomElement(using: &random)!))
                // Sometimes a twin on other lines, up to 40 seconds apart on the leave time or the walk:
                // usually a tie only a fare can break, scored a little differently so that other
                // routes can fall between the two.
                if Int.random(in: 0..<4, using: &random) == 0 {
                    let twin = rides.map { Ride(line: $0.line + " twin", minutes: $0.minutes, delayed: $0.delayed, closed: $0.closed) }
                    let nudge = Double(Int.random(in: 0...40, using: &random)) / 60
                    let onWalk = Bool.random(using: &random)
                    journeys.append(journey(twin, leaves: leaves + (onWalk ? 0 : nudge), walk: walk + (onWalk ? nudge : 0),
                                            fare: fares.randomElement(using: &random)!))
                }
            }
            for sort in SortOrder.allCases {
                for arriveBy in [false, true] {
                    let ranked = JourneyRanker.rank(journeys, arriveBy: arriveBy, sort: sort)
                    checkHonest(ranked, arriveBy: arriveBy, "round \(round), \(sort), arrive by \(arriveBy)")
                    checkFaresOnlyBreakTies(ranked, from: journeys, arriveBy: arriveBy, sort: sort, "round \(round), \(sort), arrive by \(arriveBy)")
                    fareTies += (ranked.top + ranked.more).filter { $0.reasons.contains { if case .cheaper = $0 { true } else { false } } }.count
                }
            }
        }
        // The rounds include ties a fare breaks, so the fare rule is checked too.
        #expect(fareTies > 0)
    }

    @Test func theDemoDayIsHonestToo() {
        let routes = NotRunningTests.demoRoutes()
        for sort in SortOrder.allCases {
            checkHonest(JourneyRanker.rank(routes, arriveBy: false, sort: sort), arriveBy: false, "demo, \(sort)")
        }
    }

    // MARK: What the review saw

    @Test func avoidsNamesOnlyLinesTheRouteDoesntRide() throws {
        // Both ride the delayed Central; the Victoria route rides 15 minutes of it, the Jubilee one 40.
        let short = journey([Ride(line: "Victoria", minutes: 30), Ride(line: "Central", minutes: 15, delayed: true)], leaves: 3)
        let long = journey([Ride(line: "Jubilee", minutes: 5), Ride(line: "Central", minutes: 40, delayed: true)])
        let ranked = JourneyRanker.rank([long, short], arriveBy: false)
        let cards = ranked.top + ranked.more
        #expect(cards.map(\.journey.id) == [short.id, long.id])
        #expect(cards[0].note == "+3\u{00A0}min, less of the Central delays")
        checkHonest(ranked, arriveBy: false, "shared Central")
    }

    @Test func aLaterTimeNeverSitsAboveASoonerOneWithoutAReason() {
        // 12:39 against 12:38, the same changes, 30 seconds' less walking: nothing the screen can
        // name separates them, so the one the clock shows sooner goes first.
        let later = journey([Ride(line: "Victoria", minutes: 29.5)], walk: 9.5)
        let sooner = journey([Ride(line: "Jubilee", minutes: 28)], walk: 10)
        for sort in SortOrder.allCases {
            let ranked = JourneyRanker.rank([later, sooner], arriveBy: false, sort: sort)
            let cards = ranked.top + ranked.more
            #expect(cards.map(\.journey.id) == [sooner.id, later.id], "\(sort)")
            #expect(cards.last?.note == "+1\u{00A0}min", "\(sort)")
            checkHonest(ranked, arriveBy: false, "tie, \(sort)")
        }
    }

    // MARK: Fares

    @Test func aFareBreaksATieAndSaysSo() {
        // Both at 12:38, no change, 30 seconds' walking apart: nothing else tells them apart, so the
        // cheaper goes first, saying why.
        let dear = journey([Ride(line: "Victoria", minutes: 28.5)], walk: 9.5, fare: "£7.00")
        let cheap = journey([Ride(line: "Jubilee", minutes: 28)], walk: 10, fare: "£2.80")
        for sort in SortOrder.allCases {
            let ranked = JourneyRanker.rank([dear, cheap], arriveBy: false, sort: sort)
            let cards = ranked.top + ranked.more
            #expect(cards.map(\.journey.id) == [cheap.id, dear.id], "\(sort)")
            #expect(cards.first?.note == "£4.20 cheaper", "\(sort)")
            #expect(cards.last?.note == nil, "\(sort)")
            checkHonest(ranked, arriveBy: false, "fare tie, \(sort)")
        }
    }

    @Test func aFareNeverLiftsALaterRoute() {
        let sooner = journey([Ride(line: "Victoria", minutes: 28)], walk: 10, fare: "£7.00")    // 12:38
        let cheaper = journey([Ride(line: "Jubilee", minutes: 29)], walk: 10, fare: "£2.80")    // 12:39
        for sort in SortOrder.allCases {
            let ranked = JourneyRanker.rank([cheaper, sooner], arriveBy: false, sort: sort)
            let cards = ranked.top + ranked.more
            #expect(cards.map(\.journey.id) == [sooner.id, cheaper.id], "\(sort)")
            #expect(cards.last?.note == "+1\u{00A0}min", "\(sort)")
        }
    }

    @Test func aFareNeverMovesARoutePastAnother() {
        // A and B are tied (12:38, 30 seconds' walking apart) and B is cheaper, but W sits between
        // them: it gets in at 12:40 and walks 2.5 minutes less. Putting B above A would mean moving
        // B past W, or W past A, and a fare decides only between routes nothing else tells apart.
        let a = journey([Ride(line: "Jubilee", minutes: 28)], walk: 10, fare: "£7.00")
        let w = journey([Ride(line: "Northern", minutes: 33.25)], walk: 7.5, fare: "£3.10")
        let b = journey([Ride(line: "Victoria", minutes: 28)], walk: 10.5, fare: "£2.80")
        let ranked = JourneyRanker.rank([b, w, a], arriveBy: false)
        #expect(ranked.top.map(\.journey.id) == [a.id, w.id, b.id])
        #expect(ranked.top.map(\.note) == [nil, "+2\u{00A0}min, less walking", nil])
        checkHonest(ranked, arriveBy: false, "a fare tie with a route between")
    }

    @Test func anUnknownFareSaysNothing() {
        let dear = journey([Ride(line: "Victoria", minutes: 28.5)], walk: 9.5)
        let cheap = journey([Ride(line: "Jubilee", minutes: 28)], walk: 10, fare: "£2.80")
        let ranked = JourneyRanker.rank([dear, cheap], arriveBy: false)
        let cards = ranked.top + ranked.more
        #expect(cards.map(\.journey.id) == [dear.id, cheap.id])
        #expect(cards.allSatisfy { $0.note == nil })
    }

    @Test func faresReadAsBritishMoney() {
        #expect(RouteReason.cheaper(pence: 420).text == "£4.20 cheaper")
        #expect(RouteReason.cheaper(pence: 400).text == "£4 cheaper")
        #expect(RouteReason.cheaper(pence: 50).text == "50p cheaper")
        #expect(RouteReason.cheaper(pence: 105).text == "£1.05 cheaper")
        #expect(JourneyRanker.pence("£2.80") == 280)
        #expect(JourneyRanker.pence("£12") == 1200)
        #expect(JourneyRanker.pence(" £3.10 ") == 310)
        #expect(JourneyRanker.pence("€3.00") == nil)
        #expect(JourneyRanker.pence("Free") == nil)
        #expect(JourneyRanker.pence(nil) == nil)
    }

    @Test func searchingLastsUntilTfLsStatusIsIn() {
        // The top pick is remembered once searching ends; delays mustn't arrive after that.
        #expect(SearchModel.isStillSearching([.tfl: .done(3), .transitous: .done(2)], checkingNetwork: true))
        #expect(!SearchModel.isStillSearching([.tfl: .done(3), .transitous: .done(2)], checkingNetwork: false))
        #expect(SearchModel.isStillSearching([.tfl: .loading, .transitous: .done(2)], checkingNetwork: false))
    }

    // MARK: What the critics saw

    /// A direct Central ride getting in at 13:48 listed above a route getting in at 13:42, with
    /// only "+6 min" beside it: now it says what it has over the sooner one.
    @Test func aLaterDirectRouteSaysWhyItsFirst() throws {
        let direct = journey([Ride(line: "Central", minutes: 40)], leaves: 8)          // 13:00 + 48
        let twoChanges = journey([Ride(line: "Victoria", minutes: 12), Ride(line: "District", minutes: 12),
                                  Ride(line: "Hammersmith & City", minutes: 12)], leaves: 6) // gets in at 13:42
        let ranked = JourneyRanker.rank([twoChanges, direct], arriveBy: false)
        let first = try #require(ranked.top.first)
        #expect(first.journey.id == direct.id)
        #expect(first.note == "+6\u{00A0}min, no change")
        #expect(ranked.top.dropFirst().first?.note == nil)
    }

    /// The same, with severe delays on the Central: the sooner route leads and the Central card
    /// says what's holding it back.
    @Test func delaysPutARouteBelowAndSaySo() throws {
        let direct = journey([Ride(line: "Central", minutes: 40, delayed: true)], leaves: 8)
        let oneChange = journey([Ride(line: "Victoria", minutes: 18), Ride(line: "Elizabeth", minutes: 18)], leaves: 6)
        let ranked = JourneyRanker.rank([direct, oneChange], arriveBy: false)
        let order = ranked.top + ranked.more
        #expect(order.map(\.journey.id) == [oneChange.id, direct.id])
        #expect(order[1].note == "+6\u{00A0}min, Central delays")
        #expect(order[1].spokenNote == "6 min later than the quickest, Central delays")
    }

    /// A route that gets there sooner on the timetable but rides a delayed line, below one that
    /// doesn't: the one above names the delays it avoids.
    @Test func theRouteAboveADelayedOneNamesWhatItAvoids() throws {
        let met = journey([Ride(line: "Metropolitan", minutes: 47)], leaves: 3)
        let central = journey([Ride(line: "U1", minutes: 10, mode: .bus), Ride(line: "Central", minutes: 28, delayed: true),
                               Ride(line: "Victoria", minutes: 5)], leaves: 0, walk: 1)
        let ranked = JourneyRanker.rank([central, met], arriveBy: false)
        // Sooner on paper, so it stays on the list rather than under "more".
        #expect(ranked.top.map(\.journey.id) == [met.id, central.id])
        #expect(ranked.top[0].note == "+6\u{00A0}min, avoids Central delays")
        #expect(ranked.top[1].note == "Central delays")
    }

    /// A £9.90 boat listed above a free walk that gets there first. A walk all the way now counts
    /// its minutes at half, so a walk well ahead leads; a boat that's still first says why.
    @Test func aFreeWalkThatsClearlySoonerLeadsAPaidBoat() throws {
        let walk = walkAll(25)
        let boat = journey([Ride(line: "RB1", minutes: 22, mode: .ferry)], leaves: 3, walk: 8, fare: "£9.90")  // gets in at :33
        let ranked = JourneyRanker.rank([boat, walk], arriveBy: false)
        #expect(ranked.top.first?.journey.id == walk.id)
        #expect((ranked.top + ranked.more).first { $0.journey.id == boat.id }?.note == "+8\u{00A0}min")
    }

    @Test func aPaidBoatAboveASoonerWalkSaysWhy() throws {
        let walk = walkAll(30)
        let boat = journey([Ride(line: "RB1", minutes: 22, mode: .ferry)], leaves: 3, walk: 8, fare: "£9.90")  // gets in at :33
        let ranked = JourneyRanker.rank([boat, walk], arriveBy: false)
        #expect(ranked.top.map(\.journey.id) == [boat.id, walk.id])
        #expect(ranked.top[0].note == "+3\u{00A0}min, less walking")
    }

    /// A route that gets there sooner than the best was folded under "slower or longer routes".
    @Test func aSoonerRouteIsNeverFiledUnderSlower() throws {
        let direct = journey([Ride(line: "Piccadilly", minutes: 40)], walk: 4)
        let quicker = journey([Ride(line: "Victoria", minutes: 6), Ride(line: "Northern", minutes: 8),
                               Ride(line: "Jubilee", minutes: 10)], leaves: 2, walk: 14)
        let ranked = JourneyRanker.rank([direct, quicker], arriveBy: false)
        #expect(ranked.top.map(\.journey.id) == [direct.id, quicker.id])
        #expect(ranked.more.isEmpty)
        #expect(ranked.top[0].note == "+4\u{00A0}min, no change")
    }

    @Test func plusMinutesMatchTheClocks() throws {
        // 12:28:40 and 12:35:00 show as 12:28 and 12:35: seven minutes, not six and a third.
        var early = journey([Ride(line: "Elizabeth", minutes: 26)])
        early.arrival = t0 + 28 * 60 + 40
        early.legs[1].arrival = early.arrival
        let late = journey([Ride(line: "Jubilee", minutes: 35)])
        let ranked = JourneyRanker.rank([early, late], arriveBy: false)
        let card = try #require((ranked.top + ranked.more).first { $0.journey.id == late.id })
        let shown = JourneyRanker.minute(late.arrival) - JourneyRanker.minute(early.arrival)
        #expect(card.minutesLater == shown)
        #expect(card.note?.hasPrefix("+\(shown)\u{00A0}min") == true)
    }

    // MARK: Holding still

    @Test func theLastLeadKeepsItsPlaceWhileNearlyAsGood() {
        let a = journey([Ride(line: "Jubilee", minutes: 25)], walk: 5)    // arrives :30, 5 min walk
        let b = journey([Ride(line: "Northern", minutes: 23)], walk: 7)   // arrives :30 too, 7 min walk
        #expect(JourneyRanker.rank([a, b], arriveBy: false).top.first?.journey.id == a.id)
        let kept = JourneyRanker.rank([a, b], arriveBy: false, keeping: b.routeSignature)
        #expect(kept.top.first?.journey.id == b.id)
        checkHonest(kept, arriveBy: false, "kept")
        // A minute later on the clock with nothing to show for it, it gives way: "+1 min" above
        // a card without one, and no reason, is what the list never shows.
        let later = journey([Ride(line: "Northern", minutes: 24)], walk: 7)   // arrives :31, 7 min walk
        let givesWay = JourneyRanker.rank([a, later], arriveBy: false, keeping: later.routeSignature)
        #expect(givesWay.top.first?.journey.id == a.id)
        checkHonest(givesWay, arriveBy: false, "gives way")
    }

    @Test func theLastLeadGivesWayWhenClearlyBeaten() {
        let a = journey([Ride(line: "Jubilee", minutes: 20)], walk: 5)    // arrives :25
        let b = journey([Ride(line: "Northern", minutes: 24)], walk: 7)   // arrives :31
        let ranked = JourneyRanker.rank([a, b], arriveBy: false, keeping: b.routeSignature)
        #expect(ranked.top.first?.journey.id == a.id)
    }

    @Test func theLastLeadNeverJumpsASoonerRouteItCantExplain() {
        // Same changes, same walking; `b` only kept on the score would sit above a sooner `a`.
        let a = journey([Ride(line: "Jubilee", minutes: 25)], walk: 5)
        let b = journey([Ride(line: "Northern", minutes: 27)], walk: 5)
        let ranked = JourneyRanker.rank([a, b], arriveBy: false, keeping: b.routeSignature)
        #expect(ranked.top.first?.journey.id == a.id)
    }

    @MainActor @Test func aTripsLeadIsRememberedForAFewMinutes() {
        let query = JourneyQuery(origin: Place(name: "A", coordinate: .init(latitude: 51.5, longitude: -0.1)),
                                 destination: Place(name: "B", coordinate: .init(latitude: 51.52, longitude: -0.12)), time: .leaveNow)
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        SearchModel.remember(lead: "rail:jubilee", for: query, sort: .best, now: now)
        #expect(SearchModel.lastLead(for: query, sort: .best, now: now + 5 * 60) == "rail:jubilee")
        #expect(SearchModel.lastLead(for: query, sort: .fastest, now: now + 5 * 60) == nil)
        #expect(SearchModel.lastLead(for: query, sort: .best, now: now + 16 * 60) == nil)
        var moved = query
        moved.destination.coordinate.latitude += 0.01
        #expect(SearchModel.lastLead(for: moved, sort: .best, now: now + 60) == nil)
    }
}
