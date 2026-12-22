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

    // MARK: TfL's wording

    @Test func aBracketDoesntEndTheStretchAndAllTerminalsMeansEveryOne() {
        // Recorded (tfl-line-status-strikes.json): westbound Elizabeth line rides between Christmas and New Year.
        let text = "ELIZABETH LINE: Sunday 27 to Wednesday 30 December, no service between Paddington and Heathrow (all terminals) / Reading. Use GWR services between Slough and Reading."
        #expect(NetworkStatus.ridesThrough(text, calls: ["Paddington", "Hayes & Harlington", "Heathrow Terminal 4"]))
        #expect(NetworkStatus.ridesThrough(text, calls: ["Paddington", "Slough", "Reading"]))
        #expect(!NetworkStatus.ridesThrough(text, calls: ["Paddington", "Ealing Broadway"]))
        // The same on the "from" side (tfl-line-status-weekend.json).
        let weekend = "ELIZABETH LINE: Saturday 28 and Sunday 29 November, no service between Maidenhead / Heathrow (all terminals) and Abbey Wood / Shenfield. Use PICCADILLY LINE services."
        #expect(NetworkStatus.ridesThrough(weekend, calls: ["Heathrow Terminals 2 & 3", "Paddington", "Whitechapel", "Abbey Wood"]))
        // Other brackets are left out: "(for Iver)" isn't a station.
        #expect(NetworkStatus.stretches("No service between West Drayton and Langley (for Iver) while we fix a fault.").first?.to == ["langley"])
    }

    @Test func stDoesntEndAStationsName() {
        let text = "CENTRAL LINE: No service between Bank and St. Paul's while we fix a signal failure."
        #expect(NetworkStatus.stretches(text).first?.to.map(NetworkStatus.stationKey) == ["stpauls"])
        #expect(NetworkStatus.ridesThrough(text, calls: ["Bank", "St. Paul's"]))
        #expect(NetworkStatus.stretches("No service between St. Pancras and Farringdon.").first?.from.map(NetworkStatus.stationKey) == ["stpancras"])
    }

    @Test func theRecordedHeathrowClosureStopsAWestboundRide() throws {
        let status = try NetworkStatus.parse(lines: ProviderParsingTests.fixture("tfl-line-status-strikes"), stops: Data("[]".utf8))
        let at = Time.iso("2026-12-28T12:00:00Z")!
        let west = Leg(mode: .elizabeth, line: "Elizabeth line", fromName: "Paddington", toName: "Heathrow Terminal 4",
                       departure: at, arrival: at + 30 * 60, intermediateStops: ["Ealing Broadway", "Hayes & Harlington", "Heathrow Terminals 2 & 3"])
        #expect(status.closure(for: west)?.severity == .closed)
        let east = Leg(mode: .elizabeth, line: "Elizabeth line", fromName: "Farringdon", toName: "Canary Wharf",
                       departure: at, arrival: at + 10 * 60, intermediateStops: ["Liverpool Street", "Whitechapel"])
        #expect(status.closure(for: east) == nil)
    }

    // MARK: A ride whose source gives no stops

    static let throughStops = ["Ealing Common", "North Ealing", "Park Royal", "Alperton", "Sudbury Town", "Sudbury Hill", "South Harrow",
                               "Rayners Lane"] + Demo.branch.reversed()

    func acton(_ provider: ProviderID, leaves: Double, stops: [String]) -> Journey {
        let at = Self.afternoon + leaves * 60
        let leg = Leg(mode: .tube, line: "Piccadilly", fromName: "Acton Town", toName: "Uxbridge", departure: at, arrival: at + 40 * 60,
                      intermediateStops: stops)
        return Journey(departure: at, arrival: at + 40 * 60, legs: [leg], sources: [SourceTag(provider: provider, variant: "Fastest")])
    }

    @Test func aMergedRideTakesItsStopsFromTheCopyThatHasThem() throws {
        // Google gives no calling points and leads the merge over Transitous.
        let merged = JourneyMerger.merge([acton(.transitous, leaves: 1, stops: Self.throughStops), acton(.google, leaves: 0, stops: [])])
        let journey = try #require(merged.first)
        #expect(merged.count == 1)
        #expect(journey.sources.first?.provider == .google)
        #expect(journey.transitLegs[0].intermediateStops == Self.throughStops)
        // So the card says what the board will: not running, with no Go.
        #expect(Demo.disruptedNetwork.closure(for: journey.transitLegs[0]) != nil)
    }

    @Test func aRideNoCopyGaveStopsForBorrowsThemFromTheSameRideAnotherTime() {
        let merged = JourneyMerger.merge([acton(.google, leaves: 0, stops: []), acton(.transitous, leaves: 20, stops: Self.throughStops)])
        #expect(merged.count == 2)
        #expect(merged.allSatisfy { $0.transitLegs[0].intermediateStops == Self.throughStops })
    }

    @Test func stopsComeOnlyFromARideThatCallsAsOftenAndTakesAsLong() {
        // Same line and ends is not always the same way (the Northern line's two branches): a ride
        // that calls a different number of times, or at another time takes a different time, gives none.
        var google = acton(.google, leaves: 0, stops: [])
        google.legs[0].stopCount = Self.throughStops.count + 1
        #expect(JourneyMerger.merge([google, acton(.transitous, leaves: 1, stops: Self.throughStops)])[0].transitLegs[0].intermediateStops
            == Self.throughStops)
        google.legs[0].stopCount = 9
        #expect(JourneyMerger.merge([google, acton(.transitous, leaves: 1, stops: Self.throughStops)])[0].transitLegs[0].intermediateStops.isEmpty)
        var slower = acton(.transitous, leaves: 20, stops: Self.throughStops)
        slower.legs[0].arrival += 5 * 60
        slower.arrival += 5 * 60
        let apart = JourneyMerger.merge([acton(.google, leaves: 0, stops: []), slower])
        #expect(apart.first { $0.sources.first?.provider == .google }?.transitLegs[0].intermediateStops.isEmpty == true)
    }

    @MainActor @Test func withoutStopsAnywhereThePageFollowsTheBoard() throws {
        // Nobody gave the ride's stops, so its own check sees only the ends; the board's trip has them.
        let lone = acton(.google, leaves: 0, stops: [])
        var journey = lone
        journey.notices = Demo.disruptedNetwork.notices(for: lone)
        #expect(journey.notRunning == nil)
        let leg = journey.transitLegs[0]
        // The board's trips come with their stops, as Transitous's do.
        let trip = acton(.transitous, leaves: 0, stops: Self.throughStops).transitLegs[0]
        let board = try DepartureProvider.parseBoard(Demo.boardData(for: trip), for: leg, network: Demo.disruptedNetwork)
        let struck = try #require(board.planned?.notRunning)
        // Header, Go and the board's line agree: not running, for the board's reason.
        #expect(JourneySheet.notRunning(journey, boards: [board]) == struck)
        #expect(JourneySheet.notRunning(journey, boards: [nil]) == nil)
        // Under a header that doesn't say so, the ride says it itself.
        #expect(Self.said(board, at: Self.afternoon) == .warning("The \(board.planned!.scheduled.clock) isn't running. \(struck)"))
        #expect(Self.said(board, at: Self.afternoon, notRunningShown: true) == nil)
    }

    // MARK: How old TfL's word is

    /// What a ride says under its times about the departure it's going for.
    static func said(_ board: DepartureBoard, at now: Date, notRunningShown: Bool = false) -> RideStatus? {
        RideStatus.make(board.asOf(now).planned, bus: nil, lost: nil, state: nil, ready: now, now: now, notRunningShown: notRunningShown)
    }

    @MainActor @Test func aBoardOnlyStrikesTrainsWhileTfLsStatusIsFresh() throws {
        let direct = try #require(Self.demoRoutes().first { $0.transitLegs.map(\.line) == ["Piccadilly"] })
        let leg = direct.transitLegs[0]
        let checked = Self.afternoon - 60
        let fresh = try DepartureProvider.parseBoard(Demo.boardData(for: leg), for: leg, network: Demo.disruptedNetwork,
                                                     checked: checked, now: Self.afternoon)
        #expect(fresh.planned?.notRunning != nil && fresh.planned?.isCancelled == true)
        // Ten minutes on, the signal may be fixed: said as TfL's report, and nothing counts on it.
        let stale = try DepartureProvider.parseBoard(Demo.boardData(for: leg), for: leg, network: Demo.disruptedNetwork,
                                                     checked: checked, now: Self.afternoon + 10 * 60)
        let planned = try #require(stale.planned)
        #expect(planned.notRunning == nil && !planned.isCancelled)
        #expect(planned.reportedClosed == checked)
        #expect(Self.said(stale, at: Self.afternoon + 10 * 60)
            == .warning("TfL said at \(checked.clock) that the \(planned.scheduled.clock) wasn't running. Check before you go."))
        // Nearby leaves nothing out on an old report.
        #expect(SearchModel.isFresh(checked: checked, now: Self.afternoon + 60))
        #expect(!SearchModel.isFresh(checked: checked, now: Self.afternoon + 10 * 60))
    }

    @MainActor @Test func aBoardStruckWhileFreshSoftensAsItAges() throws {
        // Parsed with fresh status and left open: ten minutes on it says what the stale parse says.
        let direct = try #require(Self.demoRoutes().first { $0.transitLegs.map(\.line) == ["Piccadilly"] })
        let leg = direct.transitLegs[0]
        let checked = Self.afternoon - 60
        let board = try DepartureProvider.parseBoard(Demo.boardData(for: leg), for: leg, network: Demo.disruptedNetwork,
                                                     checked: checked, now: Self.afternoon)
        let struck = try #require(board.planned?.notRunning)
        let later = Self.afternoon + 10 * 60
        let aged = try #require(board.asOf(later).planned)
        #expect(aged.notRunning == nil && !aged.isCancelled && aged.reportedClosed == checked)
        #expect(Self.said(board, at: later)
            == .warning("TfL said at \(checked.clock) that the \(aged.scheduled.clock) wasn't running. Check before you go."))
        // The page and Go follow: certain while fresh, not after.
        var journey = direct
        journey.notices = []
        #expect(JourneySheet.notRunning(journey, boards: [board], now: Self.afternoon) == struck)
        #expect(JourneySheet.notRunning(journey, boards: [board], now: later) == nil)
    }

    @Test func nearbyStillLeavesOutTrainsIntoAStretchNamedInWords() throws {
        // The recorded Elizabeth line closure, Paddington to Heathrow and Reading: a Reading train
        // from Paddington doesn't run, though only the line status names the stretch.
        let status = try NetworkStatus.parse(lines: ProviderParsingTests.fixture("tfl-line-status-strikes"), stops: Data("[]".utf8))
        let now = Time.iso("2026-12-28T12:00:00Z")!
        let at = Time.isoString(now + 180)
        let data = try JSONSerialization.data(withJSONObject: ["stopTimes": [
            ["place": ["name": "Paddington", "lat": 51.5154, "lon": -0.1755, "departure": at, "scheduledDeparture": at],
             "mode": "SUBWAY", "realTime": false, "headsign": "Reading", "tripId": "e1", "routeShortName": "Elizabeth line",
             "agencyName": "Elizabeth line"] as [String: Any],
            ["place": ["name": "Paddington", "lat": 51.5154, "lon": -0.1755, "departure": at, "scheduledDeparture": at],
             "mode": "SUBWAY", "realTime": false, "headsign": "Abbey Wood", "tripId": "e2", "routeShortName": "Elizabeth line",
             "agencyName": "Elizabeth line"] as [String: Any],
        ]])
        let lines = try DepartureProvider.parseNearby(data, around: Coordinate(latitude: 51.5154, longitude: -0.1755), now: now, network: status)
        #expect(lines.map(\.headsign) == ["Abbey Wood"])
    }

    @Test func nearbyKeepsTrainsTowardsAClosedTerminus() throws {
        // Uxbridge shut: trains towards it still run as far as the stop before.
        let shut = NetworkStatus(lines: [], stops: [
            .init(name: "Uxbridge", key: "uxbridge", mode: .tube, isClosure: true, description: "Uxbridge station is closed.", period: nil, line: nil),
        ])
        let at = Time.isoString(Self.afternoon + 180)
        let data = try JSONSerialization.data(withJSONObject: ["stopTimes": [
            ["place": ["name": "Acton Town", "lat": 51.5, "lon": -0.28, "departure": at, "scheduledDeparture": at],
             "mode": "SUBWAY", "realTime": false, "headsign": "Uxbridge", "tripId": "p1", "routeShortName": "Piccadilly",
             "agencyName": "London Underground"] as [String: Any],
        ]])
        let lines = try DepartureProvider.parseNearby(data, around: Coordinate(latitude: 51.5, longitude: -0.28), now: Self.afternoon, network: shut)
        #expect(lines.map(\.line) == ["Piccadilly"])
    }
}
