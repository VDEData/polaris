import Foundation
import Testing
@testable import Polaris

/// Rides through a stretch TfL reports with no service: never runnable, never first, and their
/// trains struck from the boards. The District case is TfL's recorded status; the Piccadilly one
/// is the offline demo's (`Demo.disruptedNetwork`), shaped as TfL sends it on such a day.
struct NotRunningTests {
    static let afternoon = Time.iso("2026-11-08T16:00:00Z")!
    /// While the recorded District status was current.
    static let districtMorning = Time.iso("2026-11-09T12:00:00Z")!

    static func ride(_ line: String, from: String, to: String, via: [String] = [], at: Date = afternoon, minutes: Double = 10) -> Leg {
        Leg(mode: .tube, line: line, fromName: from, toName: to, departure: at, arrival: at + minutes * 60, intermediateStops: via)
    }

    /// The recorded line status alone, with no station notices: District part suspended,
    /// "No service between Earl's Court and Edgware Road …".
    static func district() throws -> NetworkStatus {
        try NetworkStatus.parse(lines: ProviderParsingTests.fixture("tfl-line-status-detail"), stops: Data("[]".utf8))
    }

    // MARK: Which rides

    @Test func theLineStatusAloneMarksARideThroughTheStretch() throws {
        let status = try Self.district()
        let through = Self.ride("District", from: "Earl's Court", to: "Edgware Road",
                                via: ["High Street Kensington", "Notting Hill Gate", "Bayswater", "Paddington"], at: Self.districtMorning)
        let closed = try #require(status.closure(for: through))
        #expect(closed.severity == .closed)
        #expect(closed.reason(firstSentence: true)
            == "No service between Earl's Court and Edgware Road while we fix a points failure in the High Street Kensington area")
    }

    @Test func aRideAwayFromTheStretchStillRuns() throws {
        let status = try Self.district()
        let away = Self.ride("District", from: "Earl's Court", to: "Wimbledon",
                             via: ["West Brompton", "Fulham Broadway", "Parsons Green", "Putney Bridge"], at: Self.districtMorning)
        #expect(status.closure(for: away) == nil)
        // Still told the line is part suspended (and has minor delays), as something worth knowing.
        let notices = status.notices(for: away)
        #expect(notices.contains { $0.title == "Part suspended on the District" })
        #expect(notices.allSatisfy { $0.severity == .minor })
    }

    @Test func stationNoticesMarkARideStartingInsideTheStretch() {
        let status = Demo.disruptedNetwork
        // From Uxbridge through every station on the stretch.
        let whole = Self.ride("Piccadilly", from: "Uxbridge", to: "Acton Town", via: Demo.branch + ["Rayners Lane", "South Harrow"])
        #expect(status.closure(for: whole) != nil)
        // From a station inside it: only that one station is on the ride, and it's enough.
        let inside = Self.ride("Piccadilly", from: "Eastcote", to: "Acton Town", via: ["Rayners Lane", "South Harrow"])
        #expect(status.closure(for: inside) != nil)
        // From Rayners Lane, the stretch's end, away from it: running.
        let fromTheEnd = Self.ride("Piccadilly", from: "Rayners Lane", to: "Acton Town", via: ["South Harrow", "Sudbury Hill"])
        #expect(status.closure(for: fromTheEnd) == nil)
    }

    @Test func anotherLineOnTheSameTrackStillRuns() {
        // The notices are listed at stations the Metropolitan shares, but they're about the Piccadilly.
        let met = Self.ride("Metropolitan", from: "Uxbridge", to: "Baker Street", via: Demo.branch + ["Rayners Lane", "Harrow-on-the-Hill"])
        #expect(Demo.disruptedNetwork.closure(for: met) == nil)
        #expect(!Demo.disruptedNetwork.notices(for: met).contains { $0.severity == .closed })
    }

    @Test func readsTheStretchFromTfLsWording() {
        let stretches = NetworkStatus.stretches("PICCADILLY LINE: No service between Rayners Lane and Uxbridge while we fix a signal failure.")
        #expect(stretches.count == 1)
        #expect(stretches.first?.from == ["rayners lane"])
        #expect(stretches.first?.to == ["uxbridge"])
        // "Operates between" is a replacement bus, not the stretch.
        #expect(NetworkStatus.stretches("Replacement buses operate between Rayners Lane and Uxbridge.").isEmpty)
        #expect(NetworkStatus.ridesThrough("No service between Rayners Lane and Uxbridge.", calls: ["Uxbridge", "Hillingdon", "Rayners Lane"]))
        #expect(!NetworkStatus.ridesThrough("No service between Rayners Lane and Uxbridge.", calls: ["Rayners Lane", "South Harrow"]))
    }

    @Test func tfLsReasonReadsAsASentence() {
        #expect(ServiceNotice.reason("PICCADILLY LINE: No service between Rayners Lane and Uxbridge while we fix a signal failure. Use the Metropolitan line.",
                                     firstSentence: true)
            == "No service between Rayners Lane and Uxbridge while we fix a signal failure")
        // "St." isn't the end of a sentence.
        #expect(ServiceNotice.reason("Severe delays at St. Pancras. Use the Northern line.", firstSentence: true)
            == "Severe delays at St. Pancras")
        #expect(ServiceNotice.reason("no service on this stretch") == "No service on this stretch")
    }

    // MARK: Routes

    /// The demo's routes with the demo's TfL status applied, as a search applies it.
    static func demoRoutes() -> [Journey] {
        let query = JourneyQuery(origin: Demo.origin, destination: Demo.destination, time: .leaveNow)
        return Demo.disruptedJourneys(query).map { journey in
            var journey = journey
            journey.notices = Demo.disruptedNetwork.notices(for: journey)
            return journey
        }
    }

    @Test func aRouteThatIsntRunningGoesBelowEveryOneThatIs() {
        let routes = Self.demoRoutes()
        for sort in SortOrder.allCases {
            let ranked = JourneyRanker.rank(routes, arriveBy: false, sort: sort)
            #expect(ranked.top.allSatisfy { $0.journey.notRunning == nil }, "\(sort)")
            let order = ranked.top + ranked.more
            let firstStopped = order.firstIndex { $0.journey.notRunning != nil } ?? order.count
            #expect(order[firstStopped...].allSatisfy { $0.journey.notRunning != nil }, "\(sort)")
            #expect(order.filter { $0.journey.notRunning != nil }.count == 2, "\(sort)")
        }
    }

    @Test func aRouteThatIsntRunningOffersNoOtherTimesAndNoDelta() throws {
        let ranked = JourneyRanker.rank(Self.demoRoutes(), arriveBy: false)
        let stopped = try #require(ranked.more.first { $0.journey.notRunning != nil })
        #expect(stopped.otherDepartures.isEmpty)
        #expect(stopped.note == nil)
        #expect(stopped.journey.notRunning?.reason(firstSentence: true)
            == "No service between Rayners Lane and Uxbridge while we fix a signal failure")
        // The Central and Piccadilly route via Holborn runs, but is beaten by the Metropolitan.
        #expect(ResultsSheet.moreLabel(ranked.more) == "3 more routes, 2 not running")
        #expect(ResultsSheet.moreLabel(ranked.more.filter(\.journey.isBlocked)) == "2 routes not running")
    }

    @Test func notRunningNamesTheFirstRideThatIsnt() throws {
        let routes = Self.demoRoutes()
        let direct = try #require(routes.first { $0.transitLegs.map(\.line) == ["Piccadilly"] })
        let notice = try #require(direct.notRunning)
        #expect(notice.leg == direct.transitLegs[0].id)
        // The Piccadilly from Holborn to King's Cross is nowhere near the stretch.
        let viaHolborn = try #require(routes.first { $0.transitLegs.last?.line == "Piccadilly" && $0.transitLegs.count == 3 })
        #expect(viaHolborn.notRunning == nil)
    }

    // MARK: Boards

    @Test func theBoardStrikesTrainsThatWouldRideThroughTheStretch() throws {
        let direct = try #require(Self.demoRoutes().first { $0.transitLegs.map(\.line) == ["Piccadilly"] })
        let leg = direct.transitLegs[0]
        let board = try DepartureProvider.parseBoard(Demo.boardData(for: leg), for: leg, network: Demo.disruptedNetwork)
        let piccadilly = board.departures.filter { $0.line == "Piccadilly" }
        let met = board.departures.filter { $0.line == "Metropolitan" }
        #expect(!piccadilly.isEmpty && !met.isEmpty)
        #expect(piccadilly.allSatisfy { $0.notRunning != nil && $0.isCancelled })
        #expect(met.allSatisfy { $0.notRunning == nil && !$0.isCancelled })
        // Yours isn't running, so what to take instead is a train that is.
        #expect(board.planned?.notRunning != nil)
        #expect(board.nextAfterPlanned?.line == "Metropolitan")
    }

    @Test func withoutTfLsStatusTheBoardIsAsBefore() throws {
        let direct = try #require(Self.demoRoutes().first { $0.transitLegs.map(\.line) == ["Piccadilly"] })
        let leg = direct.transitLegs[0]
        let board = try DepartureProvider.parseBoard(Demo.boardData(for: leg), for: leg)
        #expect(board.departures.allSatisfy { $0.notRunning == nil && !$0.isCancelled })
    }

    @Test func nearbyLeavesOutTrainsHeadedThroughTheStretch() throws {
        func stopTime(_ line: String, at stop: String, headsign: String, minutes: Double) -> [String: Any] {
            let at = Time.isoString(Self.afternoon + minutes * 60)
            return ["place": ["name": stop, "lat": 51.56, "lon": -0.45, "departure": at, "scheduledDeparture": at],
                    "mode": "SUBWAY", "realTime": false, "headsign": headsign, "tripId": "\(line)-\(stop)-\(minutes)",
                    "routeShortName": line, "agencyName": "London Underground"]
        }
        let data = try JSONSerialization.data(withJSONObject: ["stopTimes": [
            stopTime("Piccadilly", at: "Ickenham", headsign: "Cockfosters", minutes: 3),
            stopTime("Metropolitan", at: "Ickenham", headsign: "Aldgate", minutes: 5),
        ]])
        let center = Coordinate(latitude: 51.56, longitude: -0.45)
        let lines = try DepartureProvider.parseNearby(data, around: center, now: Self.afternoon, network: Demo.disruptedNetwork)
        #expect(lines.map(\.line) == ["Metropolitan"])
        let unchecked = try DepartureProvider.parseNearby(data, around: center, now: Self.afternoon)
        #expect(Set(unchecked.map(\.line)) == ["Piccadilly", "Metropolitan"])
    }
}
