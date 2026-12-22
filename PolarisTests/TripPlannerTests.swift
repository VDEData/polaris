import Foundation
import Testing
@testable import Polaris

/// The departures a ride offers, what each says, and the planner behind the route's page: which
/// bus it goes for, what a tap does, and that Go starts from the same one.
@MainActor
struct TripPlannerTests {
    typealias Plan = PlannedTripTests

    final class Clock: @unchecked Sendable {
        var now = PlannedTripTests.t0
    }

    // MARK: The control

    private func choices(_ departures: [Departure], planned: String?, ready: Double, now: Double = 0, room: Int = 4) -> DepartureChoices {
        let ride = Plan.bus().legs[1]
        return DepartureChoices.make(Plan.board(departures, planned: planned), for: ride, ready: Plan.at(ready), now: Plan.at(now), room: room)
    }

    @Test func theControlStartsOneBeforeTheFirstYouCanMake() {
        let all = [2, 4, 9, 15, 22, 30].map { Plan.departure("d\(Int($0))", at: $0) }
        let shown = choices(all, planned: "d9", ready: 6)
        #expect(shown.choices.map(\.id) == ["d4", "d9", "d15", "d22"])
        #expect(shown.choices.map(\.caption) == ["too soon", "in 9 min", "+6 min", "+13 min"])
        #expect(shown.choices.map(\.isYours) == [false, true, false, false])
        #expect(shown.more == 2)
    }

    @Test func itDoesntMoveUnderYourFinger() {
        let all = [4, 9, 15, 22, 30].map { Plan.departure("d\(Int($0))", at: $0) }
        let before = choices(all, planned: "d9", ready: 6)
        let after = choices(all, planned: "d15", ready: 6)
        #expect(before.choices.map(\.id) == after.choices.map(\.id))
        #expect(after.choices.map(\.caption) == ["too soon", "−6 min", "in 15 min", "+7 min"])
        // One off the end is brought in, with the one after it.
        #expect(choices(all, planned: "d30", ready: 6, room: 3).choices.map(\.id) == ["d15", "d22", "d30"])
        #expect(choices(all, planned: "d22", ready: 6, room: 3).choices.map(\.id) == ["d15", "d22", "d30"])
    }

    @Test func oneThatHasGoneOrIsCancelledIsNoChoice() {
        let all = [Plan.departure("gone", at: -3), Plan.departure("off", at: 7, cancelled: true), Plan.departure("next", at: 12)]
        let shown = choices(all, planned: "next", ready: 6)
        #expect(shown.choices.map(\.id) == ["off", "next"])
        #expect(shown.choices[0].isOff && shown.choices[0].caption == "cancelled")
    }

    @Test func anotherLineIsNamedAndSpokenWhole() {
        let ride = Plan.bus().legs[1]
        let board = Plan.board([Plan.departure("a", at: 9), Plan.departure("b", "380", at: 12)], planned: "a")
        let shown = DepartureChoices.make(board, for: ride, ready: Plan.at(6), now: Plan.t0, room: 4)
        #expect(shown.choices.map(\.line) == [nil, "380"])
        let clock = { Plan.at($0).clock }
        #expect(DepartureChoices.spoken(shown.choices[0], ride: ride, now: Plan.t0) == "\(clock(9)), leaves in 9 min, live")
        #expect(DepartureChoices.spoken(shown.choices[1], ride: ride, now: Plan.t0) == "\(clock(12)), 380, gets you there 3 min later, live")
        #expect(DepartureChoices.spoken(shown.choices[0], ride: ride, now: Plan.t0, isShared: true) == "\(clock(9)), 244, leaves in 9 min, live", "each says whose it is")
    }

    @Test func theControlShowsOnlyWhatFitsWhole() {
        // The Duo's cover, a 390 pt phone and the largest: each after the rail and the page's margins.
        #expect(DeparturePicker.room(width: 298, segment: 58) == 4)
        #expect(DeparturePicker.room(width: 318, segment: 58) == 4)
        #expect(DeparturePicker.room(width: 368, segment: 58) == 5)
        #expect(DeparturePicker.room(width: 80, segment: 58) == 1)
    }

    /// What a tap would do to the arrival at the top of the page, not just to the next stop.
    @Test func aLaterBusThatMeetsTheSameTrainCostsNothing() throws {
        var journey = Plan.bus()
        journey.legs[2] = Leg(mode: .rail, line: "Mildmay", fromName: "Abbey Wood", toName: "Work", departure: Plan.at(25), arrival: Plan.at(35), path: [Plan.off, Plan.home])
        journey.arrival = Plan.at(35)
        let (bus, train) = (journey.legs[1], journey.legs[2])
        let buses = Plan.board([Plan.departure("tfl-A", at: 8), Plan.departure("tfl-B", at: 11), Plan.departure("tfl-C", at: 16)])
        let trains = Plan.board([25, 40].map { Plan.departure("t\(Int($0))", "Mildmay", at: $0, ride: 10, mode: .rail) }, planned: "t25")
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, now: Plan.t0, comparing: true) { $0.id == bus.id ? buses : trains }
        #expect(plan.service(bus)?.id == "tfl-A")
        #expect(plan.differences[bus.id]?.mapValues { Int($0 / 60) } == ["tfl-B": 0, "tfl-C": 15])
        #expect(plan.differences[train.id]?.mapValues { Int($0 / 60) } == ["t40": 15])
        let choices = DepartureChoices.make(plan.board(bus), for: bus, ready: try #require(plan.ready[bus.id]), now: Plan.t0,
                                            differences: plan.differences[bus.id] ?? [:], room: 4)
        #expect(choices.choices.map(\.caption) == ["in 8 min", "same", "+15 min"])
        // And tapping it does exactly that.
        let taken = PlannedTrip.make(journey, leaving: .leaveNow, held: [bus.id: DeparturePick(buses.departures[2], byYou: true)], now: Plan.t0) { $0.id == bus.id ? buses : trains }
        #expect(taken.journey.arrival == plan.journey.arrival + 15 * 60)
    }

    /// Said once over the list instead of on every row, and only when it's true of them all.
    @Test func whatEveryDepartureSharesIsSaidOnce() {
        let (first, other) = (Plan.departure("a", "73", at: 3), Plan.departure("b", "476", at: 6))
        let both = BoardSheet.Shared([first, other])
        #expect(both.heading == "73 or 476 to \(StopName.short(first.headsign))")
        #expect(!both.isOneLine && both.isOnePlatform)
        var elsewhere = other
        elsewhere.headsign = "Tottenham Hale"
        #expect(BoardSheet.Shared([first, elsewhere]).heading == nil)
        var untimed = other
        untimed.arrivalThere = nil
        #expect(BoardSheet.Shared([first, untimed]).heading == nil)
    }

    @Test func theFullListKeepsTheLastCoupleThatHaveGone() {
        let all = [-20, -12, -5, 3, 9].map { Plan.departure("d\(Int($0))", at: $0) }
        #expect(BoardSheet.listed(Plan.board(all), now: Plan.t0).map(\.id) == ["d-12", "d-5", "d3", "d9"])
    }

    // MARK: The line under it

    @Test func theLineSaysWhereYourBusIsOrWhyItIsnt() {
        let service = Plan.departure("tfl-A", at: 9)
        func status(_ service: Departure?, lost: PlannedTrip.Lost? = nil, state: RideTimes.State? = .live, ready: Double = 6, now: Double = 0) -> RideStatus? {
            RideStatus.make(service, bus: nil, lost: lost, state: state, ready: Plan.at(ready), now: Plan.at(now), notRunningShown: false)
        }
        #expect(status(service) == nil, "nothing to add to the control")
        #expect(status(service, ready: 10) == .warning("Tight: you'd have to hurry"))
        let timetable = Departure(id: "t", line: "244", mode: .bus, headsign: "", stopName: "Stop A", stopCoordinate: Plan.stop,
                                  scheduled: Plan.at(9), expected: Plan.at(9), isRealtime: false, isCancelled: false)
        #expect(status(timetable, state: .loading) == .looking)
        #expect(status(timetable, state: .unavailable) == .quiet("Live times unavailable"))
        #expect(status(timetable, state: .noBuses) == .quiet("Timetable only, no live bus yet"))
        // Outside London there's nothing live to miss, so nothing is said.
        #expect(status(timetable, state: .notTfL) == nil)
        let lost = { PlannedTrip.Lost(pick: DeparturePick(Plan.departure("tfl-Z", at: $0), byYou: true), reason: $1) }
        #expect(status(service, lost: lost(-2, .gone)) == .warning("The \(Plan.at(-2).clock) has gone. This is the \(Plan.at(9).clock)."))
        #expect(status(service, lost: lost(5, .tooFar)) == .warning("You can't make the \(Plan.at(5).clock) now. This is the \(Plan.at(9).clock)."))
        #expect(status(service, lost: lost(5, .notComing)) == .warning("The \(Plan.at(5).clock) isn't coming. This is the \(Plan.at(9).clock)."))
    }

    // MARK: Which stop

    @Test func theSameLetterIsTheSameStopHoweverFarApartTheSourcesPutIt() {
        var ride = Plan.bus().legs[1]
        var bus = Plan.departure("tfl-A", at: 9)
        bus.stopCoordinate = Coordinate(latitude: Plan.stop.latitude + 0.0005, longitude: Plan.stop.longitude) // 56 m
        #expect(bus.otherStop(from: ride) == nil, "no letters: near enough to be one stop")
        (ride.platform, bus.platform) = ("E", "Stop E")
        #expect(bus.otherStop(from: ride) == nil)
        bus.platform = "F"
        #expect(bus.otherStop(from: ride).map { Int($0) } == 55)
    }

    // MARK: The planner

    private func planner(_ departures: [Departure], clock: Clock, planned: String? = nil) -> (TripPlanner, DepartureStore) {
        let store = DepartureStore(clock: { clock.now }) { _ in Plan.board(departures, planned: planned) }
        let buses = LiveBusStore(transport: { _ in throw URLError(.notConnectedToInternet) }, clock: { clock.now })
        return (TripPlanner(departures: store, buses: buses, clock: { clock.now }), store)
    }

    @Test func aTapTakesADepartureAndTappingItsOwnChoiceHandsItBack() async throws {
        let clock = Clock()
        let journey = Plan.bus()
        let ride = journey.legs[1]
        let trains = [Plan.departure("a", at: 6, mode: .rail), Plan.departure("b", at: 12, mode: .rail), Plan.departure("c", at: 20, mode: .rail)]
        let (planner, store) = planner(trains, clock: clock, planned: "a")
        await store.load(ride)
        let plan = { planner.plan(journey, leaving: .leaveNow, at: clock.now) }
        #expect(plan().service(ride)?.id == "a")
        planner.take(trains[1], for: ride, of: journey, leaving: .leaveNow)
        #expect(plan().service(ride)?.id == "b")
        #expect(Plan.minutes(plan().journey.arrival) == 26, "and the rest of the route goes with it")
        #expect(planner.picks[ride.id]?.byYou == true)
        planner.take(trains[0], for: ride, of: journey, leaving: .leaveNow)
        #expect(plan().service(ride)?.id == "a")
        #expect(planner.picks[ride.id]?.byYou == false, "its own choice: free to move on when that's gone")

        // Taken, then gone: it says so, and goes for the next.
        planner.take(trains[1], for: ride, of: journey, leaving: .leaveNow)
        clock.now = Plan.at(14)
        let after = plan()
        #expect(after.lost[ride.id]?.pick.id == "b")
        planner.settle(after)
        #expect(planner.lost[ride.id]?.pick.id == "b")
        #expect(plan().service(ride)?.id == "c")
        planner.settle(plan())
        #expect(planner.lost[ride.id]?.pick.id == "b", "still said, until you tap another")
        planner.take(trains[2], for: ride, of: journey, leaving: .leaveNow)
        #expect(planner.lost[ride.id] == nil)
    }

    @Test func theWalkLeftCountsOnlyOnTheWay() throws {
        let journey = Plan.bus()
        let half = Coordinate(latitude: (Plan.home.latitude + Plan.stop.latitude) / 2, longitude: (Plan.home.longitude + Plan.stop.longitude) / 2)
        let left = try #require(TripPlanner.walkLeft(journey, from: half))
        #expect(abs(left - 150) < 5, "half of five minutes")
        #expect(TripPlanner.walkLeft(journey, from: Plan.home) == nil, "all of it still to go: the plan's own")
        #expect(TripPlanner.walkLeft(journey, from: Plan.off) == nil, "looking at it from somewhere else")
    }

    @Test func aRouteForThisEveningKeepsItsTimetable() {
        let clock = Clock()
        let (planner, _) = planner([], clock: clock)
        #expect(planner.watches(Plan.bus(leaves: 20), at: clock.now).count == 1)
        #expect(planner.watches(Plan.bus(leaves: 90), at: clock.now).isEmpty)
        #expect(planner.liveState(Plan.bus(leaves: 90).legs[1], at: clock.now) == nil)
    }

    // MARK: The map

    @Test func theMapShowsTheNextFewComingYoursAndTheOneYouTapped() {
        func bus(_ id: String, due: Double?, waiting: Bool = false) -> BusRenderState.Bus {
            BusRenderState.Bus(id: id, lineID: "244", lineName: "244", coordinate: Plan.stop, destination: "", dueAtStop: due.map(Plan.at), waiting: waiting)
        }
        let all = [bus("a", due: 1), bus("b", due: 4, waiting: true), bus("c", due: 6), bus("d", due: 9), bus("e", due: 15), bus("f", due: 22), bus("past", due: nil)]
        #expect(BusRenderState.coming(all, yours: "e", selected: nil).map(\.id) == ["a", "c", "d", "e"])
        #expect(BusRenderState.coming(all, yours: nil, selected: "past").map(\.id) == ["a", "c", "d", "past"])
    }

    /// Half an hour from the stop, the bus a minute away from it is nobody's.
    @Test func aBusYouCantBeThereForIsNotOnTheMap() {
        func bus(_ id: String, due: Double?) -> BusRenderState.Bus {
            BusRenderState.Bus(id: id, lineID: "244", lineName: "244", coordinate: Plan.stop, destination: "", dueAtStop: due.map { Plan.at($0) }, waiting: false)
        }
        let all = [bus("a", due: 1), bus("b", due: 9), bus("c", due: 26), bus("d", due: 28), bus("past", due: nil)]
        let from = BusRenderState.from(ready: Plan.at(27))
        #expect(from == Plan.at(26), "a minute late is a run")
        #expect(BusRenderState.coming(all, yours: nil, selected: nil, from: from).map(\.id) == ["c", "d"])
        #expect(BusRenderState.coming(all, yours: "b", selected: "a", from: from).map(\.id) == ["a", "b", "c", "d"])
        #expect(BusRenderState.catchable(all, yours: nil, selected: nil, from: from).map(\.id) == ["c", "d", "past"])
        #expect(BusRenderState.catchable(all, yours: "a", selected: nil, from: from).map(\.id) == ["a", "c", "d", "past"])
        #expect(BusRenderState.catchable(all, yours: nil, selected: nil, from: nil).count == 5, "on the bus, all of them as before")
    }

    /// The bus behind yours doesn't sit on the minutes under yours; one a little way off still shows.
    @Test func aDotNeverCoversWhenYoursIsDue() {
        let yours = Coordinate(latitude: 51.53, longitude: -0.12), scale = 0.0001
        func under(down: Double, across: Double = 0) -> Bool {
            BusRenderState.isUnder(yours, Coordinate(latitude: 51.53 - down * scale, longitude: -0.12 + across * scale), degreesPerPoint: scale)
        }
        #expect(under(down: 20) && under(down: 20, across: 30) && under(down: -10))
        #expect(!under(down: 60) && !under(down: -30) && !under(down: 10, across: 70))
        #expect(!BusRenderState.isUnder(yours, yours, degreesPerPoint: 0))
    }

    /// Coming down to the stop from the north, its minutes go over it: the stop and you are under it.
    @Test func minutesGoOverABusThatIsJustAboveItsStop() {
        let stop = Coordinate(latitude: 51.53, longitude: -0.12), scale = 0.0001
        func isOver(up: Double, across: Double = 0) -> Bool {
            BusRenderState.isMinutesPlace(of: Coordinate(latitude: 51.53 + up * scale, longitude: -0.12 + across * scale), stop, degreesPerPoint: scale)
        }
        #expect(isOver(up: 25) && isOver(up: 0) && isOver(up: 25, across: 20))
        #expect(!isOver(up: 60) && !isOver(up: -20) && !isOver(up: 25, across: 80))
        #expect(!BusRenderState.isMinutesPlace(of: stop, stop, degreesPerPoint: 0))
    }

    @Test func onlyYoursSaysWhenItsDueAndNoneIsDrawnOverAnother() {
        let scale = 0.0001
        func bus(_ id: String, across: Double, due: Double) -> BusRenderState.Bus {
            BusRenderState.Bus(id: id, lineID: "244", lineName: "244", coordinate: Coordinate(latitude: 51.53, longitude: -0.12 + across * scale / cos(51.53 * .pi / 180)),
                               destination: "", dueAtStop: Plan.at(due), waiting: false)
        }
        let all = [bus("yours", across: 0, due: 3), bus("under", across: 10, due: 4), bus("next", across: 120, due: 6), bus("beside", across: 160, due: 7),
                   bus("far", across: 400, due: 9)]
        func marks(yours: String?, selected: String? = nil, whole: Bool = false, at degrees: Double = scale) -> [String: BusRenderState.Mark] {
            BusRenderState.marks(all, yours: yours, selected: selected, isWholeRoute: whole, degreesPerPoint: degrees)
        }
        #expect(marks(yours: "yours") == ["yours": .due, "next": .line, "beside": .dot, "far": .line])
        #expect(marks(yours: "yours", selected: "far")["far"] == .due, "one you tapped says too")
        #expect(marks(yours: "yours", whole: true) == ["yours": .due, "next": .dot, "beside": .dot, "far": .dot])
        // None is yours: the soonest say when, as far as there's room.
        #expect(marks(yours: nil) == ["yours": .due, "under": .dot, "next": .due, "beside": .dot, "far": .due])
        #expect(marks(yours: "yours", at: 0).count == 5, "the map's scale isn't known yet")
    }

    @Test func aBoardThatDidntComeIsAskedForAgainByItself() async throws {
        let clock = Clock()
        let journey = Plan.change()
        let train = journey.legs[2]
        var asked: [TimeInterval] = []
        let store = DepartureStore(clock: { clock.now }) { leg in
            if leg.id == train.id {
                asked.append(clock.now.timeIntervalSince(Plan.t0))
                if asked.count < 3 { throw URLError(.timedOut) }
            }
            return Plan.board([Plan.departure("a", at: 6)], planned: "a")
        }
        let planner = TripPlanner(departures: store, buses: LiveBusStore(transport: { _ in throw URLError(.notConnectedToInternet) }), clock: { clock.now },
                                  sleeper: { seconds in
                                      // The boards' wait is the one that moves the clock on.
                                      guard seconds == 15 else { return await Self.pause() }
                                      await MainActor.run { clock.now += seconds }
                                      await Task.yield()
                                  })
        let following = Task { await planner.follow(journey, leaving: .leaveNow) { nil } }
        for _ in 0..<400 where store.board(train)?.value == nil { try await Task.sleep(for: .milliseconds(5)) }
        following.cancel()
        #expect(asked.count >= 3 && Array(asked.prefix(3)) == [0, 60, 120], "once a minute until it answers, though it isn't the next ride")
    }

    /// The map asked 20 seconds before the page opened: from then on both hear TfL's times together,
    /// so a bus on the map never says other minutes than the page.
    @Test func thePageHearsTfLsTimesWhenTheMapDoes() async throws {
        let clock = Clock()
        let journey = Plan.bus()
        let buses = LiveBusStore(transport: { request in
            let path = request.url?.path ?? ""
            if path.contains("/Arrivals") { return Self.arrivals([("LTZ244", "244", 8)]) }
            guard path.contains("outbound") else { throw ProviderError.http(404) }
            return Self.route("244")
        }, budget: TfLRequestBudget(limit: 100), clock: { clock.now })
        let planner = TripPlanner(departures: DepartureStore(clock: { clock.now }) { _ in throw URLError(.notConnectedToInternet) },
                                  buses: buses, clock: { clock.now }, sleeper: { seconds in
                                      guard seconds == 1.5, clock.now < Plan.t0 + 40 else { return await Self.pause() }
                                      await MainActor.run { clock.now += seconds }
                                      await Task.yield()
                                  })
        let watch = try #require(planner.watch(journey.legs[1]))
        await buses.rides.refresh([watch], appKey: nil)
        clock.now += 20
        let following = Task { await planner.follow(journey, leaving: .leaveNow) { nil } }
        for _ in 0..<400 where clock.now < Plan.t0 + 40 { try await Task.sleep(for: .milliseconds(5)) }
        following.cancel()
        let heard = try #require(buses.rides.snapshot(watch)?.updatedAt)
        #expect((30...32).contains(heard.timeIntervalSince(Plan.t0)))
    }

    private nonisolated static func pause() async { try? await Task.sleep(for: .seconds(3600)) }

    @Test func busesStopWhenTfLStopsAnswering() {
        let render = BusRenderState()
        render.buses = [BusRenderState.Bus(id: "a", lineID: "244", lineName: "244", coordinate: Plan.stop, destination: "", dueAtStop: Plan.at(3), stopsAway: 2, waiting: false)]
        render.hold(for: 150)
        #expect(render.isStale)
        #expect(render.buses.count == 1 && render.buses[0].dueAtStop == nil, "where it was, with no minutes")
        render.hold(for: 400)
        #expect(render.buses.isEmpty)
    }

    // MARK: The list of routes

    /// A card's times are its page's, off the same live bus.
    @Test func aCardGoesByTheSameBusAsItsPage() async throws {
        let clock = Clock()
        let journey = Plan.bus()
        let ride = journey.legs[1]
        let buses = LiveBusStore(transport: { request in
            let path = request.url?.path ?? ""
            if path.contains("/Arrivals") { return Self.arrivals([("LTZ244", "244", 8)]) }
            guard path.contains("outbound") else { throw ProviderError.http(404) }
            return Self.route("244")
        }, budget: TfLRequestBudget(limit: 100), clock: { clock.now })
        let planner = TripPlanner(departures: DepartureStore(clock: { clock.now }) { _ in throw URLError(.notConnectedToInternet) },
                                  buses: buses, clock: { clock.now })
        #expect(planner.live(journey, leaving: .leaveNow, at: clock.now) == nil, "nothing live yet: the search's times stand")
        await buses.rides.refresh(planner.firstBuses([journey], at: clock.now), appKey: nil)
        let card = try #require(planner.live(journey, leaving: .leaveNow, at: clock.now))
        let page = planner.plan(journey, leaving: .leaveNow, at: clock.now).journey
        #expect(card.departure == page.departure && card.arrival == page.arrival)
        #expect(Plan.minutes(card.arrival) == 22)
        #expect(card.legs[1].isRealtime == true)
        // Tapped on the page, it's on the card too.
        planner.take(Plan.departure("tfl-LTZ999", at: 19), for: ride, of: journey, leaving: .leaveNow)
        #expect(planner.live(journey, leaving: .leaveNow, at: clock.now)?.arrival == planner.plan(journey, leaving: .leaveNow, at: clock.now).journey.arrival)
        #expect(planner.live(Plan.bus(leaves: 90), leaving: .leaveNow, at: clock.now) == nil)
    }

    /// The card says what the route's page does: by its departures once they're had, and by the one you
    /// chose, whether or not anything is following it.
    @Test func aCardGoesByTheTrainYouChose() async throws {
        let clock = Clock()
        let journey = Plan.bus()
        let ride = journey.legs[1]
        let trains = [Plan.departure("a", at: 10), Plan.departure("b", at: 16)]
        let (planner, store) = planner(trains, clock: clock, planned: "a")
        let page = { planner.plan(journey, leaving: .leaveNow, at: clock.now).journey }
        #expect(planner.live(journey, leaving: .leaveNow, at: clock.now) == nil, "none had: the search's times")
        await store.load(ride)
        #expect(planner.live(journey, leaving: .leaveNow, at: clock.now)?.arrival == page().arrival)
        planner.take(trains[1], for: ride, of: journey, leaving: .leaveNow)
        let card = try #require(planner.live(journey, leaving: .leaveNow, at: clock.now))
        #expect(card.arrival == planner.plan(journey, leaving: .leaveNow, at: clock.now).journey.arrival)
        #expect(card.legs[1].departure == trains[1].expected)
        planner.take(trains[0], for: ride, of: journey, leaving: .leaveNow)
        let own = try #require(planner.live(journey, leaving: .leaveNow, at: clock.now))
        #expect(own.legs[1].departure == trains[0].expected && own.arrival == page().arrival)
    }

    /// The best route follows every line you could take, the rest their own alone: each new line is
    /// two more requests.
    @Test func theListAsksForNoMoreThanItNeeds() {
        let (planner, _) = planner([], clock: Clock())
        func route(_ line: String, leaves: Double = 10) -> Journey {
            var journey = Plan.bus(leaves: leaves)
            journey.legs[1].line = line
            journey.legs[1].alternativeLines = [Leg.AlternativeLine(line: "380", headsign: "", fromName: "Stop A", start: Plan.stop, end: Plan.off)]
            return journey
        }
        let watches = planner.firstBuses([route("244"), route("53"), route("244"), route("99", leaves: 80)], at: Plan.t0)
        #expect(watches.map { $0.allLines.map(\.lineID) } == [["244", "380"], ["53"]])
    }

    // MARK: The page and Go

    nonisolated static func route(_ line: String, letter: String = "K") -> Data {
        Data("""
        {"lineId":"\(line)","direction":"outbound","lineStrings":["[[[0.055,51.491],[0.065,51.491],[0.075,51.491],[0.085,51.491]]]"],
         "stopPointSequences":[{"direction":"outbound","stopPoint":[
           {"id":"\(line)-s0","name":"Before","lat":51.491,"lon":0.055},
           {"id":"\(line)-s1","name":"Stop A","stopLetter":"\(letter)","lat":51.491,"lon":0.065},
           {"id":"\(line)-s2","name":"Middle","lat":51.491,"lon":0.075},
           {"id":"\(line)-s3","name":"Abbey Wood","lat":51.491,"lon":0.085}]}]}
        """.utf8)
    }

    nonisolated static func arrivals(_ buses: [(id: String, line: String, at: Double)]) -> Data {
        let calls = buses.flatMap { bus in [("s1", 0.0), ("s3", 12.0)].map { stop, after in
            """
            {"vehicleId":"\(bus.id)","lineId":"\(bus.line)","lineName":"\(bus.line)","direction":"outbound","naptanId":"\(bus.line)-\(stop)",
             "stationName":"Stop","destinationName":"Abbey Wood","expectedArrival":"\(Time.isoString(PlannedTripTests.at(bus.at + after)))"}
            """
        } }
        return Data("[\(calls.joined(separator: ","))]".utf8)
    }

    /// The bus the page has said all along is the one Go starts with, off the same live answer: not
    /// the 380 due before you could be there.
    @Test func goStartsWithThePagesBus() async throws {
        let clock = Clock()
        var journey = Plan.bus()
        journey.legs[1].alternativeLines = [Leg.AlternativeLine(line: "380", headsign: "Abbey Wood", fromName: "Stop A", start: Plan.stop, end: Plan.off)]
        let ride = journey.legs[1]
        let answer = Self.arrivals([("LTZ380", "380", 3), ("LTZ244", "244", 8), ("LTZ999", "244", 19)])
        let buses = LiveBusStore(transport: { request in
            let path = request.url?.path ?? ""
            if path.contains("/Arrivals") { return answer }
            guard path.contains("outbound") else { throw ProviderError.http(404) }
            return Self.route(path.contains("/380/") ? "380" : "244")
        }, budget: TfLRequestBudget(limit: 100), clock: { clock.now })
        let departures = DepartureStore(clock: { clock.now }) { _ in throw URLError(.notConnectedToInternet) }
        let planner = TripPlanner(departures: departures, buses: buses, clock: { clock.now })

        #expect(planner.liveState(ride, at: clock.now) == .loading)
        await buses.rides.refresh(planner.watches(journey, at: clock.now), appKey: nil)
        #expect(planner.liveState(ride, at: clock.now) == .live)
        let plan = planner.plan(journey, leaving: .leaveNow, at: clock.now)
        #expect(plan.board(ride)?.departures.map(\.line) == ["380", "244", "244"])
        #expect(plan.service(ride)?.id == "tfl-LTZ244")
        #expect(Plan.minutes(plan.journey.arrival) == 22)
        #expect(planner.bus(plan.service(ride), for: ride, at: clock.now)?.stopsAway == 0)

        let query = JourneyQuery(origin: Place(name: "Home", coordinate: Plan.home), destination: Place(name: "Work", coordinate: Plan.home), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: departures, buses: buses,
                            clock: { clock.now }, fix: { LiveTrip.Fix(coordinate: Plan.home, at: clock.now) }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: SmartTripDetectionTests.RecordingAlerts(), isOnline: { true }, picks: plan.picks)
        #expect(trip.board(for: ride)?.planned?.id == "tfl-LTZ244")
        #expect(trip.timeline.journey.arrival == plan.journey.arrival)

        // Closed and opened again, it's still that one.
        #expect(trip.saved.picks?[ride.id]?.id == "tfl-LTZ244")

        // Tapping the later one, before Go or during it, comes to the same thing.
        let later = try #require(plan.board(ride)?.departures.last)
        planner.take(later, for: ride, of: journey, leaving: .leaveNow)
        #expect(planner.plan(journey, leaving: .leaveNow, at: clock.now).service(ride)?.id == "tfl-LTZ999")
        trip.pick(later, for: ride)
        #expect(trip.board(for: ride)?.planned?.id == "tfl-LTZ999")
        #expect(trip.timeline.journey.arrival == planner.plan(journey, leaving: .leaveNow, at: clock.now).journey.arrival)
    }

    /// The plan's bus has gone and the page has moved on to the next: Go starts you on the walk to
    /// that one, not at the stop as if the first were still yours.
    @Test func goStartsOnTheWalkToTheBusThePageHas() {
        let clock = Clock()
        clock.now = Plan.at(7)
        let journey = Plan.bus()
        let ride = journey.legs[1]
        let board = Plan.board([Plan.departure("a", at: 6), Plan.departure("b", at: 16)], planned: "a")
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, now: clock.now) { $0.id == ride.id ? board : nil }
        #expect(plan.service(ride)?.id == "b")
        let query = JourneyQuery(origin: Place(name: "Home", coordinate: Plan.home), destination: Place(name: "Work", coordinate: Plan.home), time: .leaveNow)
        func trip(from timed: Journey?) -> LiveTrip {
            LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(clock: { clock.now }) { _ in board },
                     clock: { clock.now }, fix: { nil }, boards: { $0.id == ride.id ? board : nil }, loadBoard: { _ in },
                     routeWalk: { _, _ in nil }, alerts: SmartTripDetectionTests.RecordingAlerts(), isOnline: { true },
                     picks: plan.picks, startingFrom: timed)
        }
        #expect(trip(from: plan.journey).legIndex == 0)
        #expect(trip(from: nil).legIndex > 0)
    }
}
