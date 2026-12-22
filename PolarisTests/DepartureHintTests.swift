import Foundation
import Testing
@testable import Polaris

/// When you can be at a ride's stop, and what its board says about the line.
@MainActor struct DepartureHintTests {
    static let sixPM = Time.iso("2026-10-31T18:00:00Z")!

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

    // MARK: Yours is the route's train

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
