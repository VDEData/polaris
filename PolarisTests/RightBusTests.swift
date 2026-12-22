import Foundation
import Testing
@testable import Polaris

/// The awkward cases of which departure you're told to go for, and what the page, the results and Go
/// say follows from it.
@MainActor struct RightBusTests {
    typealias P = PlannedTripTests

    var query: JourneyQuery {
        JourneyQuery(origin: Place(name: "Home", coordinate: P.home), destination: Place(name: "Work", coordinate: P.off), time: .leaveNow)
    }

    private func trip(_ journey: Journey, picks: [UUID: DeparturePick] = [:], from timed: Journey? = nil,
                      clock: @escaping @MainActor () -> Date = { P.t0 }, board: @escaping @MainActor (Leg) -> DepartureBoard?) -> LiveTrip {
        LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(), clock: clock, fix: { nil },
                 boards: board, loadBoard: { _ in }, routeWalk: { _, _ in nil }, alerts: SmartTripDetectionTests.RecordingAlerts(),
                 isOnline: { false }, picks: picks, startingFrom: timed)
    }

    // MARK: Before Go

    @Test func aBusYouCantReachIsntYoursEvenWithNoOther() {
        let journey = P.bus(leaves: 5)
        let ride = journey.legs[1]
        let board = DepartureBoard.merging([P.departure("tfl-A", at: 1)], for: ride, with: nil, at: P.t0)
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, now: P.t0) { _ in board }
        #expect(plan.service(ride) == nil)
        #expect(plan.hasPassed && plan.needsAnother)
        #expect(plan.missed?.id == "tfl-A")
        #expect(plan.journey.legs[0].arrival <= plan.journey.legs[1].departure)
    }

    @Test func aBusLessThanAMinuteTooSoonIsStillWorthARun() {
        let journey = P.bus(leaves: 5)
        let plan = P.make(journey, [P.departure("tfl-A", at: 4.2)])
        #expect(plan.service(journey.legs[1])?.id == "tfl-A")
        #expect(!plan.needsAnother)
    }

    @Test func leavingAtATimeNeverSetsOffBeforeIt() {
        var journey = P.bus(leaves: 18)
        journey.legs[0].departure = P.at(10)
        journey.legs[0].arrival = P.at(15)
        journey.departure = P.at(10)
        let plan = P.make(journey, [P.departure("tfl-A", at: 16)], leaving: .departAt(P.at(10)))
        #expect(P.minutes(plan.journey.departure) == 10)
    }

    @Test func arrivingByATimeHurriesRatherThanBeingLate() {
        let journey = P.bus(leaves: 6)
        let plan = P.make(journey, [P.departure("tfl-A", at: 5.5), P.departure("tfl-B", at: 12)], leaving: .arriveBy(P.at(20)))
        #expect(plan.service(journey.legs[1])?.id == "tfl-A")
        #expect(P.minutes(plan.journey.arrival) <= 20)
    }

    @Test func arrivingByATimeLooksPastTheNearestFew() {
        let journey = P.bus(leaves: 26)
        let buses = [P.departure("tfl-A", at: 15)] + (20...27).map { P.departure("tfl-\($0)", at: Double($0), ride: 22) }
        let plan = P.make(journey, buses, leaving: .arriveBy(P.at(40)))
        #expect(P.minutes(plan.journey.arrival) <= 40)
    }

    @Test func anUnknownEffectIsAWaitNotADifference() throws {
        let journey = P.change()
        let ride = journey.legs[1]
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, now: P.t0, comparing: true) { leg in
            leg.id == ride.id ? P.board([P.departure("tfl-A", at: 6), P.departure("tfl-B", at: 15)])
                : P.board([P.departure("X", "Southeastern", at: 22, ride: 10, mode: .rail)], planned: "X")
        }
        let shown = DepartureChoices.make(plan.board(ride), for: ride, reach: BusReach(ready: P.at(5), now: P.t0, at: ride.stop), now: P.t0, differences: plan.differences[ride.id], room: 4)
        let later = try #require(shown.choices.last)
        #expect(later.caption == "in 15 min" && later.isWait && !later.isYours)
        #expect(DepartureChoices.spoken(later, ride: ride, now: P.t0).contains("leaves in 15 min"))
        // An hour off and not yours, it isn't called yours.
        let far = DepartureChoices.make(P.board([P.departure("tfl-A", at: 6), P.departure("s1", at: 75)], planned: "tfl-A"),
                                        for: ride, reach: BusReach(ready: P.at(5), now: P.t0, at: ride.stop), now: P.t0, differences: [:], room: 4)
        #expect(far.choices.map(\.caption) == ["in 6 min", "later"])
    }

    @Test func aCancelledChangeWithNothingAfterItPromisesNoArrival() {
        let journey = P.change()
        let train = journey.legs[2]
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, now: P.t0) { leg in
            leg.mode == .bus ? P.board([P.departure("tfl-A", at: 6)])
                : P.board([P.departure("X", "Southeastern", at: 22, ride: 10, mode: .rail, cancelled: true)], planned: "X")
        }
        #expect(plan.cancelled?.id == "X" && plan.needsAnother && !plan.hasPassed)
        #expect(plan.service(journey.legs[1])?.id == "tfl-A", "the bus to it still runs")
        #expect(plan.service(train)?.isCancelled == true)
        #expect(P.minutes(plan.journey.arrival) == 32, "the plan's, not a time made up from where the board ends")
        #expect(plan.isGuess && plan.shared.steps.contains(where: \.isEstimate))
        let alerts = TripAlerts.plan(plan.timeline, from: 0, log: TripLog(began: P.t0), destination: "Work", now: P.t0)
        #expect(!alerts.map(\.id).contains("getoff.2"))
    }

    @Test func theWalkToAnotherStopCountsAtAChangeToo() {
        var journey = P.change()
        journey.legs[2].mode = .bus
        journey.legs[2].line = "53"
        let ride = journey.legs[2]
        var far = P.departure("tfl-C", "380", at: 19)
        far.stopCoordinate = Coordinate(latitude: 51.4928, longitude: 0.085)
        #expect(far.isTooSoon(for: ride, ready: P.at(18)))
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, held: [ride.id: DeparturePick(far, byYou: true)], now: P.t0) { leg in
            leg.id == ride.id ? P.board([far, P.departure("tfl-D", "53", at: 22)], planned: "tfl-D") : P.board([P.departure("tfl-A", at: 6)])
        }
        #expect(plan.service(ride)?.id == "tfl-D")
        #expect(plan.lost[ride.id]?.reason == .tooFar)
    }

    /// A timetable's bus due any minute, on a line TfL has listed every bus of, would be on the road.
    @Test func aTimetableBusTfLDoesntHaveIsntComing() {
        let pick = DeparturePick(P.departure("s1", at: 8), byYou: true)
        var board = P.board([P.departure("tfl-A", at: 27)])
        board.followed = [Journey.normalise("244")]
        #expect(pick.standing(on: board, at: P.t0) == .lost(.notComing))
        #expect(pick.standing(on: P.board([P.departure("tfl-A", at: 27)]), at: P.t0) == .unseen, "not listed yet")
        #expect(pick.standing(on: P.board([P.departure("tfl-A", at: 15)]), at: P.t0) == .on(P.departure("tfl-A", at: 15)), "running late")
        let later = DeparturePick(P.departure("s2", at: 20), byYou: true)
        #expect(later.standing(on: board, at: P.t0) == .on(P.departure("tfl-A", at: 27)))
    }

    // MARK: TfL's buses

    private func snapshot(_ watch: BusWatch) throws -> BusSnapshot {
        var snapshot = BusSnapshot(watch: watch)
        for line in watch.allLines {
            let route = try #require(TfLBuses.parseRoutes(TripPlannerTests.route(line.lineID)).first)
            snapshot.lines[line.lineID] = .init(line: line, route: route, stopIndex: 1, endIndex: 3)
        }
        return snapshot
    }

    private func due(_ vehicle: String, _ stop: Int, _ minutes: Double, to destination: String) -> TfLBuses.Prediction {
        .init(vehicleID: vehicle, stopID: "244-s\(stop)", direction: "outbound", destination: destination, expected: P.at(minutes), lineID: "244")
    }

    @Test func aBusThatFinishesAtYourStopIsntOffered() throws {
        let ride = P.bus().legs[1]
        var snapshot = try snapshot(BusWatch(lineID: "244", from: P.stop, to: P.off))
        snapshot.answered = ["244": P.t0]
        snapshot.predictions = [due("A", 0, 3, to: "Stop A"), due("A", 1, 6, to: "Stop A")]
        #expect(snapshot.departures(for: ride, at: P.at(1)).isEmpty, "it says so on the front")
        snapshot.predictions = [due("A", 1, 6, to: "Abbey Wood")]
        #expect(snapshot.departures(for: ride, at: P.at(1)).map(\.id) == ["tfl-A"], "nothing says it stops here")
        snapshot.predictions += [due("B", 1, 9, to: "Abbey Wood"), due("B", 3, 21, to: "Abbey Wood")]
        #expect(snapshot.departures(for: ride, at: P.at(1)).map(\.id) == ["tfl-B"], "TfL lists the stops after it for the next one")
    }

    @Test func oneLinesOldTimesDontPassForAnothersNewOnes() throws {
        let ride = P.bus().legs[1]
        var snapshot = try snapshot(BusWatch(lineID: "244", from: P.stop, to: P.off,
                                             alternatives: [.init(lineID: "380", lineName: "380", from: P.stop, to: P.off)]))
        snapshot.answered = ["244": P.t0, "380": P.at(1)]
        snapshot.predictions = [due("A", 1, 6, to: "Abbey Wood"), due("A", 3, 16, to: "Abbey Wood")]
        #expect(snapshot.departures(for: ride, at: P.at(1.5)).map(\.id) == ["tfl-A"])
        #expect(snapshot.isFresh(at: P.at(2.5)) && !snapshot.isFresh("244", at: P.at(2.5)))
        #expect(snapshot.departures(for: ride, at: P.at(2.5)).isEmpty)
    }

    /// The timetable lists another line at the stop before; it calls at yours too, so that's where you get on.
    @Test func anotherLineIsCaughtFromYourOwnStop() throws {
        let routes = try TfLBuses.parseRoutes(TripPlannerTests.route("380"))
        let before = try #require(routes.first).stops[0].coordinate, yours = try #require(routes.first).stops[1].coordinate
        let other = BusWatch.WatchedLine(lineID: "380", lineName: "380", from: before, to: P.off)
        let watch = BusWatch(lineID: "244", from: yours, to: P.off, alternatives: [other])
        #expect(BusWatch.resolve(other, for: watch, in: routes)?.stop == 1)
    }

    @Test func anAnswerForAnEarlierListDoesntBringItBack() async throws {
        let gated = LiveTimesTests.Server(), server = LiveTimesTests.Server()
        let clock = TripPlannerTests.Clock()
        let rides = LiveBusStore(transport: { request in
            let path = request.url?.path ?? ""
            if path.contains("/99/Arrivals") { return try await gated.handle(request) }
            if path.contains("/99/") { throw ProviderError.http(404) }
            return try await server.handle(request)
        }, budget: TfLRequestBudget(limit: 36), clock: { clock.now }).rides
        let watch = BusWatch(lineID: "244", from: P.stop, to: P.off), other = BusWatch(lineID: "99", from: P.stop, to: P.off)
        var fuller = watch
        fuller.alternatives = [.init(lineID: "380", lineName: "380", from: P.stop, to: P.off)]
        await rides.refresh([watch], appKey: nil)
        gated.hold()
        let old = Task { await rides.refresh([watch, other], appKey: nil) }
        for _ in 0..<200 where gated.count("/Arrivals") == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gated.count("/Arrivals") == 1)
        old.cancel()
        await rides.refresh([fuller], appKey: nil)
        #expect(rides.snapshot(fuller)?.lines.count == 2)
        gated.release()
        await old.value
        #expect(rides.snapshot(fuller)?.lines.count == 2)
    }

    // MARK: On the list

    @Test func aCardNamesTheBusItsTimesAreFor() async throws {
        var journey = P.bus()
        journey.legs[1].platform = "A"
        journey.legs[1].alternativeLines = [.init(line: "380", headsign: "X", fromName: "Stop B", start: P.stop, end: P.off)]
        let server = LiveTimesTests.Server()
        server.answer(TripPlannerTests.arrivals([("V380", "380", 8), ("V244", "244", 18)]))
        let clock = TripPlannerTests.Clock()
        let buses = LiveBusStore(transport: server.handle, budget: TfLRequestBudget(limit: 36), clock: { clock.now })
        let planner = TripPlanner(departures: DepartureStore(), buses: buses, clock: { clock.now })
        await buses.rides.refresh(planner.watches(journey, at: clock.now), appKey: nil)
        let bus = try #require(planner.plan(journey, leaving: .leaveNow, at: clock.now).service(journey.legs[1]))
        #expect(bus.line == "380")
        let card = try #require(planner.live(journey, leaving: .leaveNow, at: clock.now))
        #expect(card.legs[1].line == "380")
        #expect(card.legs[1].platform == bus.platform)
        #expect(card.legs[1].allLines == ["380", "244"], "the planned one is still one you could take")
        #expect(card.legs[1].id == journey.legs[1].id)
    }

    // MARK: In Go

    @Test func goSaysToLeaveForTheBusYouChose() throws {
        let journey = P.bus(leaves: 25)
        let ride = journey.legs[1]
        let early = P.departure("early", at: 11)
        let board = P.board([early, P.departure("a", at: 25)], planned: "a")
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, held: [ride.id: DeparturePick(early, byYou: true)], now: P.t0) { _ in board }
        let trip = trip(journey, picks: plan.picks, from: plan.journey) { _ in board }
        let leave = try #require(TripAlerts.plan(trip.timeline, from: 0, log: trip.log, destination: "Work", now: P.t0).first { $0.id == "leave" })
        #expect(P.minutes(leave.date) == 5)
        #expect(trip.timeline.steps[0].arrival <= trip.timeline.steps[1].departure)
    }

    @Test func aLaterBusChosenHoldsThroughARelaunchWithNoSignal() throws {
        let journey = P.bus(leaves: 15)
        let ride = journey.legs[1]
        let later = P.departure("later", at: 30)
        let board = P.board([P.departure("a", at: 15), later], planned: "a")
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, held: [ride.id: DeparturePick(later, byYou: true)], now: P.t0) { _ in board }
        let trip = trip(journey, picks: plan.picks, from: plan.journey) { _ in board }
        #expect(P.minutes(trip.timeline.journey.departure) == P.minutes(plan.journey.departure))
        let leave = try #require(TripAlerts.plan(trip.timeline, from: 0, log: trip.log, destination: "Work", now: P.t0).first { $0.id == "leave" })
        #expect(P.minutes(leave.date) == 24)
        var now = P.t0
        let again = LiveTrip(resuming: trip.saved, location: LocationService(), departures: DepartureStore(), clock: { now }, fix: { nil },
                             boards: { _ in nil }, loadBoard: { _ in }, routeWalk: { _, _ in nil },
                             alerts: SmartTripDetectionTests.RecordingAlerts(), isOnline: { false })
        again.catchUp()
        #expect(P.minutes(again.timeline.steps[1].departure) == 30)
        #expect(P.minutes(again.eta) == 44)
        #expect(again.timeline.steps[1].service?.isRealtime == false, "nothing says it's live")
        #expect(again.board(for: ride) == nil, "and there's no list to show")
        // Once it has gone with still nothing known, the guess is the soonest it could be, not hours off.
        now = P.at(33)
        again.refresh()
        #expect(P.minutes(again.eta) < 60)
    }

    @Test func changingYourMindAtTheStopIsntMissingTheFirst() {
        var journey = P.bus(leaves: 5)
        journey.legs.removeFirst()
        journey.departure = P.at(5)
        let ride = journey.legs[0]
        let later = P.departure("b", at: 15)
        let board = P.board([P.departure("a", at: 5), later], planned: "a")
        let clock = TripPlannerTests.Clock()
        let trip = trip(journey, clock: { clock.now }) { _ in board }
        trip.pick(later, for: ride)
        clock.now = P.at(7)
        trip.refresh()
        #expect(trip.rideDeparture == P.at(15))
        #expect(trip.gone == nil)
    }

    @Test func gettingOnTheOneYouChoseRecordsThatOne() {
        let journey = P.bus(leaves: 5)
        let ride = journey.legs[1]
        let later = P.departure("b", at: 15)
        let board = P.board([P.departure("a", at: 5), P.departure("c", "380", at: 15), later], planned: "a")
        let drive = LiveTripTests.Drive(journey, at: P.at(5), boards: [ride.id: board], fix: nil)
        let trip = drive.trip!
        trip.pick(later, for: ride)
        drive.clock = P.at(7)
        trip.refresh()
        drive.clock = P.at(15)
        trip.refresh()
        trip.take(.boarded(ride))
        #expect(trip.yourDeparture?.id == "b")
        #expect(P.minutes(trip.eta) == 29)
    }

    @Test func aTrainHeldAfterYouGotOnGetsYouThereLater() throws {
        typealias T = LiveTripTests
        let journey = T.bakerloo
        let ride = journey.legs[1]
        let drive = T.Drive(journey, at: T.at("06:41:00"), boards: T.bakerlooBoards(journey), fix: nil)
        let trip = drive.trip!
        trip.take(.boarded(ride))
        #expect(trip.yourDeparture?.id == "Bakerloo-06:41:00")
        var board = try #require(drive.boards[ride.id])
        for index in board.departures.indices where board.departures[index].id == trip.yourDeparture?.id {
            board.departures[index].arrivalThere = T.at("06:59:00")
        }
        drive.boards[ride.id] = board
        drive.tick("06:44:00")
        #expect(trip.rideArrival == T.at("06:59:00"))
        #expect(drive.alerts.time("getoff.1") == T.at("06:57:30"))
        drive.tick("06:49:30")
        #expect(trip.legIndex == 1)
    }

    @Test func getOffNextIsSaidOnceAcrossARelaunch() {
        typealias T = LiveTripTests
        let journey = T.busJourney(startingAt: T.t0)
        let alerts = SmartTripDetectionTests.RecordingAlerts()
        var clock = T.t0.addingTimeInterval(300)
        var fix: LiveTrip.Fix? = LiveTrip.Fix(coordinate: T.b, at: clock, speed: 0, accuracy: 10)
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a), destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            clock: { clock }, fix: { fix }, boards: { _ in nil }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: alerts, isOnline: { false })
        trip.take(.boarded(journey.legs[1]))
        clock = T.t0.addingTimeInterval(650)
        fix = LiveTrip.Fix(coordinate: T.alongRide(1620), at: clock, speed: 6.0, course: 90, accuracy: 10)
        trip.refresh()
        #expect(alerts.immediate.count == 1)
        let again = LiveTrip(resuming: trip.saved, location: LocationService(), departures: DepartureStore(),
                             clock: { clock }, fix: { fix }, boards: { _ in nil }, loadBoard: { _ in },
                             routeWalk: { _, _ in nil }, alerts: alerts, isOnline: { false })
        clock += 3
        fix = LiveTrip.Fix(coordinate: T.alongRide(1630), at: clock, speed: 6.0, course: 90, accuracy: 10)
        again.catchUp()
        again.refresh()
        #expect(alerts.immediate.map(\.id) == ["getoff.now.1"])
    }
}
