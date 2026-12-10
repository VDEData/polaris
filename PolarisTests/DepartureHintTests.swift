import Foundation
import Testing
@testable import Polaris

/// What a ride's departure strip says beside its times: whose train each one is, which is yours,
/// and hints only about trains it shows. The strip is a view, so its rules run on the main actor.
@MainActor struct DepartureHintTests {
    static let liverpoolStreet = Coordinate(latitude: 51.5178, longitude: -0.0823)
    static let sixPM = Time.iso("2026-10-31T18:00:00Z")!

    /// The Circle from King's Cross to Liverpool Street at 18:09, where the Metropolitan and the
    /// Hammersmith & City call too.
    static func circleLeg() -> Leg {
        let departure = Time.iso("2026-10-31T18:09:00Z")!
        return Leg(mode: .tube, line: "Circle", headsign: "via Liverpool Street", fromName: "King's Cross St. Pancras",
                   toName: "Liverpool Street", departure: departure, arrival: departure.addingTimeInterval(7 * 60),
                   path: [DepartureTests.kingsCross, liverpoolStreet])
    }

    // MARK: Whose train

    @Test func anotherLinesTrainCarriesItsLine() throws {
        let leg = Self.circleLeg()
        let board = try DepartureTests.board(leg)
        let planned = try #require(board.planned)
        #expect(planned.line == "Circle")
        let met = try #require(board.departures.first { $0.line == "Metropolitan" })
        #expect(DepartureStrip.lineLabel(met, for: leg) == "Metropolitan")
        #expect(DepartureStrip.lineLabel(planned, for: leg) == nil)

        // The hints name the line of a train that isn't on yours: the ones they're about, by id.
        let said = try #require(DepartureStrip(leg: leg, state: .loaded(board)).verdict(board, now: Self.sixPM)?.text)
        let named = [board.earlierThanPlanned(after: Self.sixPM), board.nextAfterPlanned].compactMap { $0 }
        let others = named.filter { DepartureStrip.lineLabel($0, for: leg) != nil }
        #expect(!others.isEmpty, "\(said)")
        for departure in others {
            #expect(said.contains("the \(departure.expected.clock) \(departure.line) line"), "\(said)")
        }
    }

    // MARK: Only what it shows

    @Test func aHintNamesOnlyTrainsTheStripShows() throws {
        let leg = DepartureTests.northernLeg()
        let board = try DepartureTests.board(leg)
        let strip = DepartureStrip(leg: leg, state: .loaded(board))
        let all = try #require(strip.verdict(board, now: Self.sixPM)?.text)
        #expect(all.contains("Make the 18:05") && all.contains("the 18:11"), "\(all)")

        // Yours alone, as the largest text sizes show it: no time it doesn't show.
        let alone = strip.verdict(board, now: Self.sixPM, shown: [try #require(board.plannedID)])?.text
        #expect(alone == "Miss it and you reach Bank 3 min later.")

        // Each of the strip's own windows: every time a hint names is one of its ticks.
        for window in DepartureStrip.windows {
            let shown = strip.shown(board, before: window.before, after: window.after)
            let text = strip.verdict(board, now: Self.sixPM, shown: Set(shown.map(\.id)))?.text ?? ""
            for departure in board.departures where text.contains(departure.expected.clock) {
                #expect(shown.contains(departure), "\(window): \(text)")
            }
        }
    }

    @Test func makeTheEarlierOneOnlyWhenYouCanBeThereForIt() throws {
        let leg = DepartureTests.northernLeg()
        let board = try DepartureTests.board(leg)
        // The ride before gets in at 18:06, after the 18:05 has gone.
        let change = DepartureStrip(leg: leg, state: .loaded(board), reachable: Time.iso("2026-10-31T18:06:00Z")!)
        let text = try #require(change.verdict(board, now: Self.sixPM)?.text)
        #expect(!text.contains("Make the"), "\(text)")
    }

    @Test func aTrainLeavingJustAsYouGetThereIsntOffered() throws {
        let leg = DepartureTests.northernLeg()
        let board = try DepartureTests.board(leg)
        let earlier = try #require(board.departures.first { $0.expected.clock == "18:05" })
        // At the stop the second it leaves: one boundary for the dimming and the hint, and it's out.
        #expect(board.earlierThanPlanned(after: earlier.expected) == nil)
        let strip = DepartureStrip(leg: leg, state: .loaded(board), reach: Reach(notBefore: earlier.expected))
        #expect(!strip.canReach(earlier, at: Self.sixPM))
        let text = try #require(strip.verdict(board, now: Self.sixPM)?.text)
        #expect(!text.contains("Make the"), "\(text)")
        // A second earlier, it's offered.
        let sooner = DepartureStrip(leg: leg, state: .loaded(board), reach: Reach(notBefore: earlier.expected.addingTimeInterval(-1)))
        #expect(sooner.canReach(earlier, at: Self.sixPM))
        #expect(try #require(sooner.verdict(board, now: Self.sixPM)?.text).contains("Make the 18:05"))
    }

    // MARK: What missing it costs

    /// The fixture's board with the train after yours getting in `seconds` after yours does.
    static func boardWithNext(arriving seconds: TimeInterval) throws -> (Leg, DepartureBoard, Departure) {
        let leg = DepartureTests.northernLeg()
        var board = try DepartureTests.board(leg)
        let planned = try #require(board.planned)
        let next = try #require(board.nextAfterPlanned)
        let mine = try #require(planned.arrivalThere)
        let index = try #require(board.departures.firstIndex { $0.id == next.id })
        board.departures[index].arrivalThere = mine.addingTimeInterval(seconds)
        return (leg, board, board.departures[index])
    }

    @Test func missingItForATrainThatGetsThereAtTheSameTimeSaysSo() throws {
        let (leg, board, next) = try Self.boardWithNext(arriving: 20)
        #expect(board.nextAfterPlanned?.id == next.id)
        let strip = DepartureStrip(leg: leg, state: .loaded(board))
        let text = try #require(strip.verdict(board, now: Self.sixPM)?.text)
        #expect(text.contains("Miss it and the \(next.expected.clock) gets you there at the same time."), "\(text)")
        #expect(!text.contains("0 min"), "\(text)")
        let yours = try #require(board.plannedID)
        let alone = try #require(strip.verdict(board, now: Self.sixPM, shown: [yours])?.text)
        #expect(alone.contains("Miss it and you still reach Bank at the same time."), "\(alone)")
    }

    @Test func aLaterTrainThatGetsThereSoonerIsNeverLater() throws {
        let (leg, board, next) = try Self.boardWithNext(arriving: -120)
        #expect(board.nextAfterPlanned?.id == next.id)
        let strip = DepartureStrip(leg: leg, state: .loaded(board))
        let text = try #require(strip.verdict(board, now: Self.sixPM)?.text)
        #expect(text.contains("The \(next.expected.clock) leaves later but gets you there 2 min sooner."), "\(text)")
        #expect(!text.contains("later.") && !text.contains("-"), "\(text)")
        // After yours has gone, the same.
        let left = try #require(board.planned).expected.addingTimeInterval(60)
        let gone = try #require(strip.verdict(board, now: left)?.text)
        #expect(gone.hasSuffix("The \(next.expected.clock) gets you there 2 min sooner."), "\(gone)")
        let same = try Self.boardWithNext(arriving: 20)
        let sameLeft = try #require(same.1.planned).expected.addingTimeInterval(60)
        let sameGone = try #require(DepartureStrip(leg: leg, state: .loaded(same.1)).verdict(same.1, now: sameLeft)?.text)
        #expect(sameGone.hasSuffix("The \(same.2.expected.clock) gets you there at the same time."), "\(sameGone)")
    }

    // MARK: When you can be there

    static func at(_ clock: String) -> Date { Time.iso("2026-10-31T\(clock):00Z")! }

    /// Walk 18:00 to 18:04, the Northern 18:05 to 18:14, walk 18:14 to 18:17, the Circle 18:20.
    static func twoRides() -> Journey {
        func walk(_ from: String, _ to: String) -> Leg {
            Leg(mode: .walk, fromName: "", toName: "", departure: at(from), arrival: at(to))
        }
        func ride(_ line: String, _ from: String, _ to: String) -> Leg {
            Leg(mode: .tube, line: line, fromName: "", toName: "", departure: at(from), arrival: at(to))
        }
        let legs = [walk("18:00", "18:04"), ride("Northern", "18:05", "18:14"), walk("18:14", "18:17"), ride("Circle", "18:20", "18:27")]
        return Journey(departure: at("18:00"), arrival: at("18:27"), legs: legs, sources: [SourceTag(provider: .tfl, variant: "Fastest")])
    }

    @Test func aChangeIsReachedOnceTheRideBeforeIsInAndTheWalkDone() {
        let journey = Self.twoRides()
        let reach = Reach.forRide(3, of: journey, leaving: .leaveNow)
        #expect(reach == Reach(notBefore: Self.at("18:17"), leadIn: 0))
        #expect(reach.earliest(at: Self.at("18:10")) == Self.at("18:17"))
        // Already there: now.
        #expect(reach.earliest(at: Self.at("18:19")) == Self.at("18:19"))
        // A leave time doesn't move a change.
        #expect(Reach.forRide(3, of: journey, leaving: .departAt(Self.at("18:30"))) == reach)
    }

    @Test func aFirstRideIsReachedAWalkFromNowAndMovesWithTheClock() {
        let journey = Self.twoRides()
        let reach = Reach.forRide(1, of: journey, leaving: .leaveNow)
        #expect(reach == Reach(notBefore: nil, leadIn: 4 * 60))
        #expect(reach.earliest(at: Self.at("17:58")) == Self.at("18:02"))
        #expect(reach.earliest(at: Self.at("18:03")) == Self.at("18:07"))
        // Arriving by a time says nothing about when you set off.
        #expect(Reach.forRide(1, of: journey, leaving: .arriveBy(Self.at("19:00"))) == reach)
    }

    @Test func aFirstRideWithALeaveTimeIsReachedAWalkFromThen() {
        let journey = Self.twoRides()
        let reach = Reach.forRide(1, of: journey, leaving: .departAt(Self.at("18:30")))
        #expect(reach == Reach(notBefore: Self.at("18:30"), leadIn: 4 * 60))
        #expect(reach.earliest(at: Self.at("18:00")) == Self.at("18:34"))
        // The leave time has passed: a walk from now.
        #expect(reach.earliest(at: Self.at("18:40")) == Self.at("18:44"))
    }

    @Test func underWayAFirstRideIsReachedWhenTheWalkThereEnds() {
        // During Go the journey's times are the trip's as it's going, and the walk may be half done.
        let journey = Self.twoRides()
        let reach = Reach.forRide(1, of: journey, leaving: .leaveNow, underWay: true)
        #expect(reach == Reach(notBefore: Self.at("18:04"), leadIn: 0))
        #expect(reach.earliest(at: Self.at("18:02")) == Self.at("18:04"))
        // A change is the same either way.
        #expect(Reach.forRide(3, of: journey, leaving: .leaveNow, underWay: true) == Reach.forRide(3, of: journey, leaving: .leaveNow))
    }

    @Test func aRideCanBeNamedByItsLeg() {
        let journey = Self.twoRides()
        for index in journey.legs.indices {
            #expect(Reach.forRide(journey.legs[index], of: journey, leaving: .leaveNow) == Reach.forRide(index, of: journey, leaving: .leaveNow))
        }
        // A ride not in the journey: no walk known.
        let stray = Leg(mode: .bus, line: "25", fromName: "", toName: "", departure: Self.at("18:30"), arrival: Self.at("18:40"))
        #expect(Reach.forRide(stray, of: journey, leaving: .departAt(Self.at("18:30"))) == Reach(notBefore: Self.at("18:30")))
    }

    @Test func makeTheEarlierOneOnlyIfTheWalkThereLeavesTimeForIt() throws {
        let leg = DepartureTests.northernLeg()
        let board = try DepartureTests.board(leg)
        func says(leadIn minutes: Double, at now: Date) -> String {
            DepartureStrip(leg: leg, state: .loaded(board), reach: Reach(leadIn: minutes * 60)).verdict(board, now: now)?.text ?? ""
        }
        // Standing at the stop, and three minutes away at six: the 18:05 can be made.
        #expect(says(leadIn: 0, at: Self.sixPM).contains("Make the 18:05"))
        #expect(says(leadIn: 3, at: Self.sixPM).contains("Make the 18:05"))
        // Six minutes away at six, or three minutes away at 18:03: it can't.
        #expect(!says(leadIn: 6, at: Self.sixPM).contains("Make the"))
        #expect(!says(leadIn: 3, at: Self.at("18:03")).contains("Make the"))
    }

    @Test func aTrainLeavingBeforeTheWalkThereEndsIsDimmed() throws {
        let leg = DepartureTests.northernLeg()
        let board = try DepartureTests.board(leg)
        let earlier = try #require(board.departures.first { $0.expected.clock == "18:05" })
        let planned = try #require(board.planned)
        func strip(leadIn minutes: Double) -> DepartureStrip {
            DepartureStrip(leg: leg, state: .loaded(board), reach: Reach(leadIn: minutes * 60))
        }
        #expect(strip(leadIn: 3).canReach(earlier, at: Self.sixPM))
        #expect(!strip(leadIn: 6).canReach(earlier, at: Self.sixPM))
        #expect(!strip(leadIn: 3).canReach(earlier, at: Self.at("18:03")))
        // Yours, still a walk away in time.
        #expect(strip(leadIn: 6).canReach(planned, at: Self.sixPM))
    }

    // MARK: Yours has gone, or can't be reached

    /// Every train a hint names, besides yours, is one you can still get to after yours.
    static func namesOnlyCatchable(_ text: String, on board: DepartureBoard, from soonest: Date) -> Bool {
        let planned = board.planned!
        return board.departures.filter { $0.id != planned.id && text.contains("the \($0.expected.clock)") }
            .allSatisfy { $0.expected > planned.expected && $0.expected >= soonest && !$0.isCancelled }
    }

    @Test func aGoneTrainIsSaidToHaveGoneThenTheNext() throws {
        let leg = DepartureTests.northernLeg()
        let board = try DepartureTests.board(leg)
        let planned = try #require(board.planned)
        let now = planned.expected.addingTimeInterval(60)
        let hint = try #require(DepartureStrip(leg: leg, state: .loaded(board)).verdict(board, now: now))
        #expect(hint.text.hasPrefix("Your \(planned.expected.clock) has gone. The "), "\(hint.text)")
        #expect(hint.text.contains("gets you there") && hint.text.contains("min later"), "\(hint.text)")
        #expect(!hint.text.contains("Miss it") && !hint.text.contains("Make the"), "\(hint.text)")
        #expect(Self.namesOnlyCatchable(hint.text, on: board, from: now), "\(hint.text)")
        #expect(hint.warn)
    }

    @Test func aTrainYouCantGetToInTimeIsSaidSoThenTheNext() throws {
        let leg = DepartureTests.northernLeg()
        let board = try DepartureTests.board(leg)
        let planned = try #require(board.planned)
        // The walk there ends a minute after yours leaves.
        let walk = planned.expected.timeIntervalSince(Self.sixPM) + 60
        let strip = DepartureStrip(leg: leg, state: .loaded(board), reach: Reach(leadIn: walk))
        let hint = try #require(strip.verdict(board, now: Self.sixPM))
        #expect(hint.text.hasPrefix("You can't get to your \(planned.expected.clock) in time."), "\(hint.text)")
        #expect(!hint.text.contains("Miss it") && !hint.text.contains("Make the"), "\(hint.text)")
        #expect(Self.namesOnlyCatchable(hint.text, on: board, from: Self.sixPM.addingTimeInterval(walk)), "\(hint.text)")
        #expect(hint.warn)
    }

    @Test func theNextAfterAGoneTrainIsUnnamedWhenTheStripLeavesItOut() throws {
        let leg = DepartureTests.northernLeg()
        let board = try DepartureTests.board(leg)
        let planned = try #require(board.planned)
        let now = planned.expected.addingTimeInterval(60)
        let text = try #require(DepartureStrip(leg: leg, state: .loaded(board)).verdict(board, now: now, shown: [planned.id])?.text)
        #expect(text.hasPrefix("Your \(planned.expected.clock) has gone. The next you can catch gets you there "), "\(text)")
        for departure in board.departures where departure.id != planned.id {
            #expect(!text.contains("the \(departure.expected.clock)"), "\(text)")
        }
    }

    @Test func noTrainLeftToCatchSaysOnlyThatYoursHasGone() throws {
        let leg = DepartureTests.northernLeg()
        let board = try DepartureTests.board(leg)
        let planned = try #require(board.planned)
        let last = try #require(board.departures.last)
        let now = last.expected.addingTimeInterval(60)
        let text = DepartureStrip(leg: leg, state: .loaded(board)).verdict(board, now: now)?.text
        #expect(text == "Your \(planned.expected.clock) has gone.")
    }

    // MARK: Yours is the route's train

    @Test func yoursAtAnotherMinuteThanTheRouteIsTiedToIt() throws {
        // A planner's 18:09 against a board whose nearest Bank train is timetabled a minute and a half away.
        let leg = DepartureTests.northernLeg(departing: "2026-10-31T18:09:30Z")
        let board = try DepartureTests.board(leg)
        let planned = try #require(board.planned)
        #expect(planned.expected.clock != leg.departure.clock)
        let text = try #require(DepartureStrip(leg: leg, state: .loaded(board)).verdict(board, now: Self.sixPM)?.text)
        #expect(text.hasPrefix("Your \(leg.departure.clock) shows here as \(planned.expected.clock)."), "\(text)")

        // Where they agree, nothing extra.
        let agreed = DepartureTests.northernLeg()
        let same = try DepartureTests.board(agreed)
        let plain = DepartureStrip(leg: agreed, state: .loaded(same)).verdict(same, now: Self.sixPM)?.text ?? ""
        #expect(!plain.contains("shows here as"), "\(plain)")
    }

    @Test func theDemosBoardsPutYoursAtTheRoutesMinute() throws {
        for journey in NotRunningTests.demoRoutes() {
            for ride in journey.transitLegs {
                let board = try DepartureProvider.parseBoard(Demo.boardData(for: ride), for: ride)
                let planned = try #require(board.planned, "\(ride.line ?? "")")
                #expect(planned.expected.clock == ride.departure.clock, "\(ride.line ?? "") from \(ride.fromName)")
            }
        }
    }

    // MARK: The board's own line status

    /// A stop's departures as Transitous gives them, carrying one line status alert.
    static func stopTimes(for leg: Leg, header: String, description: String) -> Data {
        let leaves = Time.isoString(leg.departure)
        let time: [String: Any] = [
            "place": ["name": leg.fromName, "lat": 51.5, "lon": -0.1, "departure": leaves, "scheduledDeparture": leaves,
                      "alerts": [["headerText": header, "descriptionText": description]]],
            "mode": "SUBWAY", "realTime": false, "headsign": leg.headsign ?? "", "tripId": "trip-1",
            "routeShortName": leg.line ?? "", "agencyName": "London Underground",
            "nextStops": (leg.intermediateStops + [leg.toName]).map { ["name": $0, "lat": 0, "lon": 0, "arrival": leaves] },
        ]
        return (try? JSONSerialization.data(withJSONObject: ["stopTimes": [time]])) ?? Data()
    }

    @Test func aStatusForAStretchItCantPlaceStaysOnTheBoard() throws {
        let words = "Central Line: Severe delays between White City and Ealing Broadway while we fix a signal failure. GOOD SERVICE on the rest of the line."
        let at = Self.sixPM
        func leg(_ from: String, _ to: String, _ via: [String]) -> Leg {
            Leg(mode: .tube, line: "Central", headsign: "", fromName: from, toName: to,
                departure: at, arrival: at.addingTimeInterval(300), intermediateStops: via)
        }
        func alerts(_ leg: Leg) throws -> [ServiceAlert] {
            try DepartureProvider.parseBoard(Self.stopTimes(for: leg, header: "Severe Delays", description: words), for: leg).alerts
        }
        // Through the stretch, and inside it without touching either end: without the line's
        // station order the two can't be told from a ride elsewhere, so the alert stays on all three.
        #expect(try alerts(leg("White City", "Ealing Broadway", ["East Acton", "North Acton", "West Acton"])).count == 1)
        #expect(try alerts(leg("North Acton", "West Acton", [])).count == 1)
        #expect(try alerts(leg("Holborn", "Oxford Circus", ["Tottenham Court Road"])).count == 1)
    }

    // MARK: Said once

    /// The banner sits between the route cards: what a card already says isn't said again there.
    @Test func theBannerDoesntRepeatACard() throws {
        let ranked = JourneyRanker.rank(NotRunningTests.demoRoutes(), arriveBy: false)
        // The Metropolitan leads, with nothing to say; the Central route below it has severe delays.
        #expect(ranked.top.first?.journey.transitLegs.compactMap(\.line) == ["Metropolitan"])
        let said = ranked.top.compactMap { $0.journey.notRunning ?? $0.journey.worstNotice }
        #expect(said.contains { $0.title.contains("Central") })
        let banner = Notices.shown(for: ranked)
        for notice in banner {
            #expect(!said.contains { Notices.key($0) == Notices.key(notice) && $0.title == notice.title }, "\(notice.title)")
        }
        // What only routes further down meet still has its row.
        #expect(banner.contains { $0.title.contains("Piccadilly") })
    }
}
