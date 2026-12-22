import Foundation
import Testing
@testable import Polaris

/// Where the route's page, the list and Go could each have named a different bus, or promised one
/// nobody could be on.
@MainActor struct RightBusEdgeTests {
    typealias P = PlannedTripTests

    private func query(_ time: TimeMode = .leaveNow) -> JourneyQuery {
        JourneyQuery(origin: Place(name: "Home", coordinate: P.home), destination: Place(name: "Work", coordinate: P.off), time: time)
    }

    private func trip(_ journey: Journey, leaving time: TimeMode = .leaveNow, picks: [UUID: DeparturePick] = [:],
                      clock: @escaping @MainActor () -> Date = { P.t0 }, board: @escaping @MainActor (Leg) -> DepartureBoard?) -> LiveTrip {
        LiveTrip(journey: journey, query: query(time), location: LocationService(), departures: DepartureStore(), clock: clock, fix: { nil },
                 boards: board, loadBoard: { _ in }, routeWalk: { _, _ in nil }, alerts: SmartTripDetectionTests.RecordingAlerts(),
                 isOnline: { false }, picks: picks)
    }

    private func reason(_ trip: LiveTrip, board: (Leg) -> DepartureBoard?) -> Replan.Reason? {
        Replan.reason(plan: trip.journey, timeline: trip.timeline, log: trip.log, current: trip.legIndex, missedRide: false, board: board)
    }

    // MARK: Out of reach

    @Test func goLetsGoOfABusYouCantReachAndLooksForAnotherWay() {
        let journey = P.bus()
        let board = P.board([P.departure("tfl-A", at: 1)], planned: "tfl-A")
        let trip = trip(journey) { $0.mode == .bus ? board : nil }
        #expect(trip.timeline.steps[1].service == nil && trip.timeline.steps[1].isEstimate)
        #expect(reason(trip) { _ in board }?.key == "late.1")
        let alerts = TripAlerts.plan(trip.timeline, from: 0, log: trip.log, destination: "Work", now: P.t0)
        #expect(alerts.isEmpty, "no bus to leave for, or get off")
    }

    @Test func oneYoureGoingForIsStillWorthARunInGo() {
        let journey = P.bus()
        let board = P.board([P.departure("tfl-A", at: 2), P.departure("tfl-B", at: 12)], planned: "tfl-A")
        let held = trip(journey, picks: [journey.legs[1].id: DeparturePick(P.departure("tfl-A", at: 2))]) { _ in board }
        #expect(held.timeline.steps[1].service?.id == "tfl-A")
        #expect(trip(journey) { _ in board }.timeline.steps[1].service?.id == "tfl-B", "never told to go for it")
    }

    /// Off the first bus, the connection the next stop along is no nearer than it was.
    @Test func gettingOffDoesntSendYouRunningToAnotherStop() {
        var journey = P.change()
        journey.legs[2].mode = .bus
        journey.legs[2].line = "53"
        journey.legs[2].departure = P.at(19)
        var far = P.departure("tfl-C", "380", at: 19)
        far.stopCoordinate = Coordinate(latitude: 51.4928, longitude: 0.085)
        let onward = P.board([far, P.departure("tfl-D", "53", at: 26)], planned: "tfl-C")
        var log = TripLog(began: P.t0)
        log.boardings[1] = .init(at: P.at(6))
        log.ended[0] = P.at(5)
        log.ended[1] = P.at(18)
        for (current, now) in [(1, 17.0), (2, 18.0), (2, 19.0)] {
            if current == 1 { log.ended[1] = nil } else { log.ended[1] = P.at(18) }
            let timeline = TripTimeline.make(journey, log: log, current: current, now: P.at(now)) { $0.line == "53" ? onward : nil }
            #expect(timeline.steps[2].service?.id == "tfl-D", "leg \(current) at \(now)")
        }
    }

    // MARK: Nothing to promise

    @Test func aConnectionThatIsntListedIsNoPromise() {
        let journey = P.change()
        let gone = P.board([P.departure("X", "Southeastern", at: 12, mode: .rail)])
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, now: P.t0, comparing: true) { leg in
            leg.mode == .bus ? P.board([P.departure("tfl-A", at: 6), P.departure("tfl-B", at: 15)]) : gone
        }
        #expect(plan.isGuess && !plan.needsAnother)
        #expect(P.minutes(plan.journey.arrival) == 32, "the plan's time, as a guess")
        #expect(plan.differences[journey.legs[1].id] == [:])
        let alerts = TripAlerts.plan(plan.timeline, from: 0, log: TripLog(began: P.t0), destination: "Work", now: P.t0)
        #expect(!alerts.map(\.id).contains("getoff.2"))
        #expect(alerts.first { $0.id == "getoff.1" }?.body.contains(P.at(22).clock) == false)
        // One that is listed is what you'd catch, though the plan's own isn't there.
        let next = P.board([P.departure("Y", "Southeastern", at: 25, ride: 10, mode: .rail)])
        let other = PlannedTrip.make(journey, leaving: .leaveNow, now: P.t0) { $0.mode == .bus ? P.board([P.departure("tfl-A", at: 6)]) : next }
        #expect(other.service(journey.legs[2])?.id == "Y" && !other.isGuess)
        // Nothing listed at all is a source that spells the stop another way: the plan stands.
        let blank = PlannedTrip.make(journey, leaving: .leaveNow, now: P.t0) { $0.mode == .bus ? P.board([P.departure("tfl-A", at: 6)]) : P.board([]) }
        #expect(!blank.isGuess)
    }

    /// TfL only looks half an hour ahead: a later bus not on its list yet may well be coming.
    @Test func aBusPastWhereTfLLooksIsntMissing() {
        var journey = P.change()
        journey.legs[2].mode = .bus
        journey.legs[2].line = "53"
        let ride = journey.legs[2]
        func plan(at minutes: Double) -> PlannedTrip {
            let now = P.at(minutes)
            let live = DepartureBoard.merging([P.departure("tfl-C", "53", at: minutes + 4)], for: ride, with: nil, at: now)
            return PlannedTrip.make(journey, leaving: .leaveNow, now: now) { $0.id == ride.id ? live : nil }
        }
        #expect(!plan(at: -10).isGuess)
        #expect(plan(at: -5).isGuess)
    }

    @Test func aGuessAtWhenYoursGetsThereComparesWithNothing() {
        let journey = P.change()
        let ride = journey.legs[1], train = journey.legs[2]
        let boards = [ride.id: P.board([P.departure("tfl-A", at: 6), P.departure("tfl-B", at: 15)]),
                      train.id: P.board([P.departure("X", "Southeastern", at: 22, ride: 10, mode: .rail)], planned: "X")]
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, held: [ride.id: DeparturePick(P.departure("tfl-B", at: 15), byYou: true)],
                                    now: P.t0, comparing: true) { boards[$0.id] }
        #expect(plan.isGuess)
        #expect(plan.differences[ride.id] == [:], "not −30 min against a time nobody knows")
        let trip = trip(journey, picks: plan.picks) { boards[$0.id] }
        #expect(trip.differences(for: ride).isEmpty)
    }

    /// An earlier bus, with the train after it still loading: it may meet an earlier train.
    @Test func whatAnEarlierBusWouldMeetIsntKnownUntilItsListed() {
        let journey = P.change()
        let ride = journey.legs[1]
        let buses = P.board([P.departure("tfl-A", at: 6), P.departure("tfl-B", at: 9)])
        let held = [ride.id: DeparturePick(P.departure("tfl-B", at: 9), byYou: true)]
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, held: held, now: P.t0, comparing: true) { $0.id == ride.id ? buses : nil }
        #expect(plan.differences[ride.id]?["tfl-A"] == nil)
    }

    @Test func leavingAtATimeHoldsWhateverThePlannerSaid() {
        var journey = P.bus(leaves: 15)
        journey.legs[0].departure = P.at(7)
        journey.legs[0].arrival = P.at(12)
        journey.departure = P.at(7)
        let board = [P.departure("tfl-A", at: 16)]
        let plan = P.make(journey, board, leaving: .departAt(P.at(10)))
        #expect(P.minutes(plan.journey.departure) == 10)
        #expect(plan.service(journey.legs[1])?.id == "tfl-A")
        let trip = trip(journey, leaving: .departAt(P.at(10)), picks: plan.picks) { $0.mode == .bus ? P.board(board) : nil }
        #expect(P.minutes(trip.timeline.journey.departure) == 10)
    }

    // MARK: TfL's buses

    private func snapshot(_ lines: [String]) throws -> BusSnapshot {
        var snapshot = BusSnapshot(watch: BusWatch(lineID: "244", from: P.stop, to: P.off))
        for id in lines {
            let route = try #require(TfLBuses.parseRoutes(TripPlannerTests.route(id)).first)
            snapshot.lines[id] = .init(line: .init(lineID: id, lineName: id, from: P.stop, to: P.off), route: route, stopIndex: 1, endIndex: 3)
        }
        return snapshot
    }

    @Test func aBusGoingNoFurtherThanYourStopIsLeftOutHoweverFarOff() throws {
        let ride = P.bus().legs[1]
        var snapshot = try snapshot(["244"])
        snapshot.answered = ["244": P.t0]
        func due(_ stop: Int, _ minutes: Double, to destination: String) -> TfLBuses.Prediction {
            .init(vehicleID: "A", stopID: "244-s\(stop)", direction: "outbound", destination: destination, expected: P.at(minutes), lineID: "244")
        }
        let here = snapshot.lines["244"]!.stop.name, end = snapshot.lines["244"]!.route.stops[3].name
        snapshot.predictions = [due(0, 20, to: here), due(1, 23, to: here)]
        #expect(snapshot.departures(for: ride, at: P.t0).isEmpty)
        snapshot.predictions = [due(0, 20, to: end), due(1, 23, to: end)]
        #expect(snapshot.departures(for: ride, at: P.t0).count == 1, "its forecast only runs out there")
    }

    @Test func oneMissedAnswerDoesntLoseGoTheBusYouChose() {
        var journey = P.bus(leaves: 20)
        journey.legs[1].line = "244"
        let ride = journey.legs[1]
        let yours = P.departure("tfl-B", at: 20)
        let clock = TripPlannerTests.Clock()
        clock.now = P.at(0.5)
        var others = P.board([P.departure("tfl-A", at: 12), P.departure("tfl-C", at: 28)], planned: "tfl-A")
        others.followed = [Journey.normalise("244")]
        let pick = DeparturePick(yours, byYou: true, seen: P.t0)
        #expect(others.keeping(pick, at: clock.now)?.plannedID == "tfl-B")
        #expect(others.keeping(pick, at: P.at(1)) == nil, "twice running, it isn't coming")
        #expect(others.keeping(DeparturePick(yours, seen: P.t0), at: clock.now) == nil, "picked for you, another will do")
        let trip = trip(journey, picks: [ride.id: pick], clock: { clock.now }) { $0.id == ride.id ? others : nil }
        #expect(trip.timeline.steps[1].service?.id == "tfl-B")
    }

    // MARK: In Go

    @Test func aTrainCancelledStaysCancelledAcrossARelaunchWithNoSignal() throws {
        let journey = P.bus(leaves: 12)
        let ride = journey.legs[1]
        let pick = [ride.id: DeparturePick(P.departure("a", at: 12))]
        func again(_ board: DepartureBoard) -> LiveTrip {
            let trip = trip(journey, picks: pick) { $0.id == ride.id ? board : nil }
            let again = LiveTrip(resuming: trip.saved, location: LocationService(), departures: DepartureStore(), clock: { P.t0 }, fix: { nil },
                                 boards: { _ in nil }, loadBoard: { _ in }, routeWalk: { _, _ in nil },
                                 alerts: SmartTripDetectionTests.RecordingAlerts(), isOnline: { false })
            again.catchUp()
            return again
        }
        let moved = again(P.board([P.departure("a", at: 12, cancelled: true), P.departure("b", at: 27)], planned: "a"))
        #expect(P.minutes(moved.timeline.steps[1].departure) == 27)
        #expect(P.minutes(moved.eta) == 41)
        let none = again(P.board([P.departure("a", at: 12, cancelled: true)], planned: "a"))
        #expect(none.timeline.steps[1].isEstimate)
        #expect(TripAlerts.plan(none.timeline, from: 0, log: none.log, destination: "Work", now: P.t0).isEmpty)
    }

    @Test func theAlertToLeaveNamesTheStopYourBusLeavesFrom() throws {
        var journey = P.bus(leaves: 20)
        journey.legs[1].platform = "A"
        var other = P.departure("tfl-A", "380", at: 20)
        other.stopName = "Stop B"
        other.stopCoordinate = Coordinate(latitude: 51.4928, longitude: 0.0650)
        other.platform = "B"
        let trip = trip(journey, picks: [journey.legs[1].id: DeparturePick(other)]) { $0.mode == .bus ? P.board([other], planned: "tfl-A") : nil }
        let leave = try #require(TripAlerts.plan(trip.timeline, from: 0, log: trip.log, destination: "Work", now: P.t0).first { $0.id == "leave" })
        #expect(leave.body.contains("Stop B") && !leave.body.contains("Stop A"))
        #expect(trip.walkingTo == "Stop B")
    }

    // MARK: On the list

    @Test func aCardGoesByTheTrainAfterOneThatsCancelled() async throws {
        let journey = P.change()
        let clock = TripPlannerTests.Clock()
        let boards = [journey.legs[1].id: P.board([P.departure("a", at: 6, cancelled: true), P.departure("b", at: 9), P.departure("c", at: 20)], planned: "a"),
                      journey.legs[2].id: P.board([P.departure("X", "Southeastern", at: 22, ride: 10, mode: .rail),
                                                   P.departure("Y", "Southeastern", at: 42, ride: 10, mode: .rail)], planned: "X")]
        let store = DepartureStore(clock: { clock.now }) { boards[$0.id]! }
        let planner = TripPlanner(departures: store, buses: LiveBusStore(transport: { _ in throw URLError(.notConnectedToInternet) }), clock: { clock.now })
        #expect(planner.live(journey, leaving: .leaveNow, at: clock.now) == nil, "nothing known: the search's times stand")
        await planner.loadDepartures(journey)
        #expect(P.minutes(try #require(planner.live(journey, leaving: .leaveNow, at: clock.now)).legs[1].departure) == 9)
        // A later train chosen moves the card as it moves the page.
        planner.take(boards[journey.legs[2].id]!.departures[1], for: journey.legs[2], of: journey, leaving: .leaveNow)
        let card = try #require(planner.live(journey, leaving: .leaveNow, at: clock.now))
        #expect(P.minutes(card.arrival) == 52)
        // Once the first has gone, the next is there to say when you could go.
        clock.now = P.at(7)
        #expect(!StaleResults.isGone(try #require(planner.live(journey, leaving: .leaveNow, at: clock.now)), now: clock.now))
    }

    @Test func aRouteThatHasGoneIsNothingToBeLaterThan() {
        func option(_ leaves: Double, _ arrives: Double) -> RouteOption {
            var journey = P.bus(leaves: leaves + 5)
            journey.departure = P.at(leaves)
            journey.arrival = P.at(arrives)
            return RouteOption(journey: journey)
        }
        let options = RouteOption.compared([option(4, 28), option(-4, 15), option(6, 33)], now: P.t0)
        #expect(options.map(\.minutesLater) == [0, 0, 5])
    }
}
