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

        // The hints name the line of a train that isn't on yours.
        let said = try #require(DepartureStrip(leg: leg, state: .loaded(board)).verdict(board, now: Self.sixPM)?.text)
        let others = board.departures.filter { $0.line != "Circle" && said.contains("the \($0.expected.clock)") }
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
        let text = change.verdict(board, now: Self.sixPM)?.text ?? ""
        #expect(!text.contains("Make the"), "\(text)")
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

    @Test func aStatusForAnotherStretchIsntOnTheBoard() throws {
        let words = "Central Line: Severe delays between White City and Ealing Broadway while we fix a signal failure. GOOD SERVICE on the rest of the line."
        let at = Self.sixPM
        let holborn = Leg(mode: .tube, line: "Central", headsign: "West Ruislip", fromName: "Holborn", toName: "Oxford Circus",
                          departure: at, arrival: at.addingTimeInterval(300), intermediateStops: ["Tottenham Court Road"])
        let west = Leg(mode: .tube, line: "Central", headsign: "Ealing Broadway", fromName: "White City", toName: "Ealing Broadway",
                       departure: at, arrival: at.addingTimeInterval(600), intermediateStops: ["East Acton", "North Acton", "West Acton"])
        func alerts(_ leg: Leg) throws -> [ServiceAlert] {
            try DepartureProvider.parseBoard(Self.stopTimes(for: leg, header: "Severe Delays", description: words), for: leg).alerts
        }
        // On the part TfL says is running well, the stretch's status isn't this ride's.
        let off = try alerts(holborn)
        #expect(off.isEmpty, "\(off)")
        #expect(try alerts(west).count == 1)
        // Without the rest of the line described, it can't be placed: it stays.
        let unplaced = "Central Line: Severe delays between White City and Ealing Broadway while we fix a signal failure."
        #expect(try DepartureProvider.parseBoard(Self.stopTimes(for: holborn, header: "Severe Delays", description: unplaced),
                                                 for: holborn).alerts.count == 1)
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
