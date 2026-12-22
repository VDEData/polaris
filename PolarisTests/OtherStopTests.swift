import Foundation
import Testing
@testable import Polaris

/// One line of a ride leaves from its own stop and another from the next one along: Go times each stop
/// from where you are, so what it offers, what it goes for and what its card says are the same buses.
@MainActor
struct OtherStopTests {
    typealias T = LiveTripTests

    private static func at(_ seconds: TimeInterval) -> Date { T.t0.addingTimeInterval(seconds) }
    private static func stop(_ place: Coordinate) -> BusReach.Stop { BusReach.Stop(place, platform: nil) }
    private static func bus(_ id: String, _ line: String, _ seconds: TimeInterval, from place: Coordinate = T.b) -> Departure {
        GoBusTests.bus(id, line, at: seconds, from: (place == T.b ? "B" : "Station Road", place))
    }

    /// The 25 from B, and the 205 that would do, from wherever its departures say.
    private static let either: Journey = {
        var plan = T.busJourney(startingAt: T.t0)
        plan.legs[1].alternativeLines = [Leg.AlternativeLine(line: "205")]
        return plan
    }()

    /// The same with a walk of `metres` to B.
    private static func walking(_ metres: Double) -> Journey {
        var plan = either
        let end = at((metres / Connection.walkingSpeed).rounded(.down))
        plan.legs[0].path = [T.alongRide(-metres), T.b]
        plan.legs[0].distanceMeters = metres
        plan.legs[0].arrival = end
        plan.legs[1].departure = end
        plan.legs[1].arrival = end.addingTimeInterval(600)
        return plan
    }

    private static func go(_ buses: [Departure], yours: Departure, plan: Journey = either, start: Coordinate = T.a, byYou: Bool = false) async -> T.Drive {
        let ride = plan.legs[1]
        let drive = T.Drive(plan, at: at(0), boards: [ride.id: GoBusTests.board(buses, planned: yours.id)], fix: start,
                            picks: [ride.id: DeparturePick(yours, byYou: byYou)])
        for second in [0.0, 1, 2] { await stand(drive, second, start) }
        return drive
    }

    private static func stand(_ drive: T.Drive, _ second: TimeInterval, _ place: Coordinate, speed: Double? = nil) async {
        drive.clock = at(second)
        drive.fix = LiveTrip.Fix(coordinate: place, at: drive.clock, speed: speed)
        drive.trip.refresh()
        // Directions are asked for, and there are none: the plan's own walk stands in a moment later.
        for _ in 0..<50 { await Task.yield() }
        drive.trip.refresh()
    }

    private static func goingFor(_ drive: T.Drive) -> String? { drive.trip.timeline.steps[1].service?.id }
    private static func walks(_ reach: BusReach, _ second: TimeInterval, from place: Coordinate) -> Bool {
        reach.canCatch(due: at(second), at: stop(place)) && !reach.needsRun(due: at(second), at: stop(place))
    }

    /// On the way past B to the 205's stop, B's own bus is nearer: tapped, it's yours.
    @Test func aBusYouPassOnTheWayCanBeTaken() async throws {
        let far = T.alongRide(400), own = Self.bus("tfl-N", "25", 250), other = Self.bus("tfl-Z", "205", 900, from: far)
        let drive = await Self.go([own, other], yours: other)
        let ride = drive.trip.journey.legs[1]
        #expect(Self.goingFor(drive) == "tfl-Z")
        #expect(Self.walks(try #require(drive.trip.busReach), 250, from: T.b))
        #expect(drive.trip.differences(for: ride)["tfl-N"].map { Int($0 / 60) } == -11, "\(drive.trip.differences(for: ride))")
        drive.trip.pick(own, for: ride)
        #expect(Self.goingFor(drive) == "tfl-N")
        await Self.stand(drive, 3, T.a)
        #expect(abs(try #require(drive.trip.remainingWalk) - 277) < 3)
    }

    /// One nobody could get to at the far stop doesn't put off the one a minute ahead of you.
    @Test func aBusOutOfReachFromAnotherStopHidesNoneFromYours() async throws {
        let far = T.alongRide(400)
        var cancelled = Self.bus("tfl-OLD", "25", 300)
        cancelled.isCancelled = true
        let drive = await Self.go([cancelled, Self.bus("tfl-Z", "205", 380, from: far), Self.bus("tfl-OK", "25", 420), Self.bus("tfl-LATE", "25", 900)], yours: cancelled)
        await Self.stand(drive, 240, T.a)
        await Self.stand(drive, 290, T.alongRide(-60))
        await Self.stand(drive, 300, T.alongRide(-60))
        #expect(!(try #require(drive.trip.busReach)).canCatch(due: Self.at(380), at: Self.stop(far)))
        #expect(Self.goingFor(drive) == "tfl-OK")
    }

    /// Waiting where the 205 stops, with it gone from the board: not the 25 leaving B, three minutes back, in ten seconds.
    @Test func waitingAtAnotherStopTheNextIsOneYouCanReach() async throws {
        let along = T.alongRide(200), yours = Self.bus("tfl-Z", "205", 520, from: along)
        let drive = await Self.go([yours], yours: yours)
        await Self.stand(drive, 400, along)
        #expect(drive.trip.isWaiting)
        drive.boards = drive.boards.mapValues { _ in GoBusTests.board([Self.bus("tfl-IMP", "25", 610), Self.bus("tfl-LATER", "25", 900)], planned: nil) }
        await Self.stand(drive, 600, along)
        #expect(!(try #require(drive.trip.busReach)).canCatch(due: Self.at(610), at: Self.stop(T.b)))
        #expect(Self.goingFor(drive) == "tfl-LATER")
    }

    /// Paddington to Baker Street, then a bus there or from `metres` along the road.
    @MainActor private struct Change {
        var journey = T.bakerloo
        let ride: Leg, own: Coordinate, along: Coordinate, back: TimeInterval, got: Date
        var log: TripLog

        init(_ metres: Double) throws {
            journey.legs[3].mode = .bus
            journey.legs[3].platform = nil
            ride = journey.legs[3]
            own = try #require(ride.start)
            along = Coordinate(latitude: own.latitude + metres / 111_195, longitude: own.longitude)
            back = OtherStopTests.stop(along).walk(to: OtherStopTests.stop(own))
            got = journey.legs[1].arrival
            log = TripLog(began: journey.departure)
            log.boardings[1] = .init(at: journey.legs[1].departure, departure: nil)
            log.ended[0] = journey.legs[0].arrival
            log.ended[1] = got
        }

        func bus(_ id: String, _ due: Date) -> Departure {
            Departure(id: id, line: "25", mode: .bus, headsign: "", stopName: "Own", stopCoordinate: own, scheduled: due, expected: due,
                      isRealtime: true, isCancelled: false, arrivalThere: due.addingTimeInterval(600))
        }

        func board(_ leg: Leg, _ buses: [Departure], planned: String? = nil) -> DepartureBoard? {
            leg.id == ride.id ? DepartureBoard(stopName: "", departures: buses, plannedID: planned) : nil
        }
    }

    /// At a change too, however long you've stood there.
    @Test func waitingAtAnotherStopOfAChangeTheNextIsOneYouCanReach() throws {
        var change = try Change(200)
        change.log.ended[2] = change.got
        let now = change.got.addingTimeInterval(300)
        let timeline = TripTimeline.make(change.journey, log: change.log, current: 3, now: now,
                                         ways: .init(to: [.init(stop: Self.stop(change.along), left: 0), .init(stop: Self.stop(change.own), left: change.back)])) {
            change.board($0, [change.bus("tfl-IMP", now.addingTimeInterval(10)), change.bus("tfl-LATER", now.addingTimeInterval(400))])
        }
        #expect(timeline.steps[3].service?.id == "tfl-LATER")
    }

    /// The run to a stop you pass is a run to there, not to the far one.
    @Test func aRunToAStopOnTheWayIsMeasuredToThatStop() throws {
        let change = try Change(400)
        func service(_ due: TimeInterval) -> String? {
            TripTimeline.make(change.journey, log: change.log, current: 2, now: change.got, walkLeft: 590,
                              ways: .init(to: [.init(stop: Self.stop(change.along), left: 590), .init(stop: Self.stop(change.own), left: 205)]),
                              aim: Self.stop(change.along), insisted: [change.ride.id], held: [change.ride.id]) {
                change.board($0, [change.bus("tfl-IMP", change.got.addingTimeInterval(due)), change.bus("tfl-LATER", change.got.addingTimeInterval(600))], planned: "tfl-IMP")
            }.steps[3].service?.id
        }
        #expect(service(5) == "tfl-LATER")
        #expect(service(110) == "tfl-IMP", "three and a half minutes' walk, at a run")
    }

    /// The phone loses you on the way: you're where you were last seen, not at a stop beyond it.
    @Test func losingTheFixPutsYouAtNoStop() async throws {
        let nearer = T.alongRide(-150), yours = Self.bus("tfl-Z", "205", 500, from: nearer)
        let drive = await Self.go([yours], yours: yours)
        drive.clock = Self.at(132)
        drive.trip.refresh()
        #expect(drive.trip.trustedPosition == nil)
        let reach = try #require(drive.trip.busReach)
        #expect(!Self.walks(reach, 137, from: T.b))
        #expect(!reach.canCatch(due: Self.at(137), at: Self.stop(nearer)))
    }

    /// Past B on the way to the 205's stop, and going back for the 25: it's the walk back, near or far.
    @Test func goingBackForABusIsTheWalkBack() async throws {
        for metres in [140.0, 160] {
            let along = T.alongRide(metres + 60), own = Self.bus("tfl-X", "25", 1_400), other = Self.bus("tfl-Z", "205", 1_600, from: along)
            let drive = await Self.go([own, other], yours: other, plan: Self.walking(1_500), start: T.alongRide(-1_500))
            await Self.stand(drive, 1_000, T.alongRide(metres))
            #expect(drive.trip.legIndex == 0)
            drive.trip.pick(own, for: drive.trip.journey.legs[1])
            await Self.stand(drive, 1_001, T.alongRide(metres))
            let left = try #require(drive.trip.remainingWalk)
            #expect((metres - 2...metres * Departure.alongStreets + 2).contains(left), "\(left) m")
            let reach = try #require(drive.trip.busReach)
            #expect(!reach.canCatch(due: Self.at(1_006), at: Self.stop(T.b)))
            #expect(Self.walks(reach, 1_400, from: T.b))
        }
    }

    /// Undo puts the trip back, and you back at the stop you were standing at.
    @Test func undoLeavesYouAtTheStopYoureAt() async throws {
        let along = T.alongRide(200), other = Self.bus("tfl-Z", "205", 520, from: along), own = Self.bus("tfl-X", "25", 900)
        let drive = await Self.go([other, own], yours: other)
        let ride = drive.trip.journey.legs[1]
        await Self.stand(drive, 400, along)
        drive.boards[ride.id] = GoBusTests.board([own], planned: "tfl-X")
        await Self.stand(drive, 600, along)
        #expect(!(try #require(drive.trip.busReach)).canCatch(due: Self.at(610), at: Self.stop(T.b)))
        drive.trip.take(.boarded(ride))
        #expect(drive.trip.boarded)
        drive.trip.undo()
        await Self.stand(drive, 602, along)
        let reach = try #require(drive.trip.busReach)
        #expect(!reach.canCatch(due: Self.at(610), at: Self.stop(T.b)))
        #expect(Self.walks(reach, 900, from: T.b))
    }

    /// Nobody's told to run for one that may not be coming.
    @Test func oneThatMayNotRunIsNoReasonToRun() async {
        var closed = Self.bus("tfl-Z", "25", 150)
        closed.reportedClosed = Self.at(0)
        let drive = await Self.go([closed, Self.bus("tfl-X", "25", 600)], yours: closed, byYou: true)
        #expect(Self.goingFor(drive) == "tfl-Z")
        #expect(!drive.trip.isARun && drive.trip.card?.title.hasPrefix("Run") != true, "\(drive.trip.card?.title ?? "nothing")")
        closed.reportedClosed = nil
        let coming = await Self.go([closed], yours: closed, byYou: true)
        #expect(coming.trip.isARun && coming.trip.card?.title.hasPrefix("Run") == true, "\(coming.trip.card?.title ?? "nothing")")
    }

    /// A walk the planner drew no path for is still as far as the stop the bus leaves from.
    @Test func aWalkWithNoPathGoesOnToTheOtherStop() async throws {
        let along = T.alongRide(200), other = Self.bus("tfl-Z", "205", 360, from: along)
        var plan = Self.either, now = Self.at(0), place = T.a
        plan.legs[0].path = []
        let ride = plan.legs[1]
        var boards = [ride.id: GoBusTests.board([other], planned: "tfl-Z")]
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a), destination: Place(name: "End", coordinate: T.d), time: .leaveNow)
        let trip = LiveTrip(journey: plan, query: query, location: LocationService(), departures: DepartureStore(), clock: { now },
                            fix: { LiveTrip.Fix(coordinate: place, at: now, accuracy: 10) }, boards: { boards[$0.id] }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: T.RecordedAlerts(), picks: [ride.id: DeparturePick(other)])
        func look() async {
            trip.refresh()
            for _ in 0..<50 { await Task.yield() }
            trip.refresh()
        }
        await look()
        #expect(try #require(trip.busReach).needsRun(due: Self.at(360), at: Self.stop(along)))
        #expect(trip.connection?.verdict == .missing)
        now = Self.at(300)
        place = along
        await look()
        #expect(trip.legIndex == 1)
        boards[ride.id] = GoBusTests.board([Self.bus("tfl-X", "25", 900)], planned: "tfl-X")
        now = Self.at(450)
        await look()
        #expect(!(try #require(trip.busReach)).canCatch(due: Self.at(460), at: Self.stop(T.b)), "B is three minutes back")
    }

    /// The 205's stop comes first on the walk to B: its buses are timed from there, not by going on to B and back.
    @Test func aStopYouPassIsTimedFromWhereYouAre() async throws {
        let nearer = T.alongRide(-300), own = Self.bus("tfl-X", "25", 900)
        let drive = await Self.go([Self.bus("tfl-N", "205", 480, from: nearer), Self.bus("tfl-S", "205", 720, from: nearer), own], yours: own,
                                  plan: Self.walking(810), start: T.alongRide(-810))
        let reach = try #require(drive.trip.busReach)
        #expect(Self.walks(reach, 480, from: nearer) && Self.walks(reach, 720, from: nearer))
        #expect(reach.needsRun(due: Self.at(300), at: Self.stop(nearer)))
        #expect(!reach.canCatch(due: Self.at(120), at: Self.stop(nearer)))
        #expect(!Self.walks(reach, 480, from: T.b))
    }

    /// The route's page says the same before you press Go.
    @Test func aStopYouPassIsTimedFromWhereYouAreOnTheRoutesPageToo() throws {
        let nearer = T.alongRide(-300), plan = Self.walking(810), ride = plan.legs[1]
        let gone = Self.bus("tfl-GONE", "205", 120, from: nearer), run = Self.bus("tfl-R", "205", 300, from: nearer)
        let early = Self.bus("tfl-N", "205", 480, from: nearer), own = Self.bus("tfl-X", "25", 900)
        func page(_ held: Departure? = nil) -> PlannedTrip {
            PlannedTrip.make(plan, leaving: .leaveNow, held: held.map { [ride.id: DeparturePick($0, byYou: true)] } ?? [:], now: Self.at(0), comparing: true) {
                $0.id == ride.id ? GoBusTests.board([gone, run, early, own], planned: "tfl-X") : nil
            }
        }
        let trip = page()
        let reach = trip.reach(for: ride, at: Self.at(0))
        #expect(!early.isTooSoon(for: reach) && !early.needsRun(for: reach))
        #expect(run.needsRun(for: reach))
        #expect(gone.isTooSoon(for: reach))
        #expect(trip.service(ride)?.id == "tfl-N", "the first you can walk to")
        let chosen = page(run)
        #expect(chosen.service(ride)?.id == "tfl-R" && chosen.lost.isEmpty)
        // Six and a bit minutes to that stop, where B is ten.
        #expect(abs(try #require(chosen.standBy(for: ride)).timeIntervalSince(Self.at(0)) - 378) < 5)
        // It's nearer, where the next stop along is further on.
        #expect(plan.walkOn(to: Self.stop(nearer), for: 1) < 0)
        #expect(plan.walkOn(to: Self.stop(T.alongRide(200)), for: 1) > 0)
    }

    /// Ambling along, the card and the map go by one pace.
    @Test func aSlowWalkIsOnePace() async throws {
        let yours = Self.bus("tfl-X", "25", 1_410), start = T.alongRide(-1_000)
        let drive = await Self.go([yours], yours: yours, plan: Self.walking(1_000), start: start)
        await Self.stand(drive, 4, start, speed: 0.65)
        #expect(drive.trip.connection?.verdict == .comfortable)
        #expect(Self.walks(try #require(drive.trip.busReach), 1_410, from: T.b))
    }

    /// Woken well off the walk, the far stop is as far as it is, once.
    @Test func wokenOffTheWalkTheOtherStopIsCountedOnce() async throws {
        let along = T.alongRide(200), other = Self.bus("tfl-Z", "205", 1_500, from: along)
        let drive = await Self.go([other], yours: other)
        let off = Coordinate(latitude: T.b.latitude - 500 / 111_195, longitude: T.b.longitude)
        await Self.stand(drive, 102, off)
        let there = try #require(drive.trip.standBy(for: drive.trip.journey.legs[1])).timeIntervalSince(Self.at(102))
        let straight = off.distance(to: along) / Connection.walkingSpeed
        #expect((straight - 5...straight * Departure.alongStreets + 5).contains(there), "\(there) s for \(straight) s in a straight line")
    }

    /// Off the walk altogether, the nearer stop is the sooner.
    @Test func offTheWalkTheNearerStopIsTheSooner() async throws {
        let along = T.alongRide(200), other = Self.bus("tfl-Z", "205", 1_600, from: along)
        let drive = await Self.go([other], yours: other)
        await Self.stand(drive, 35, Coordinate(latitude: T.b.latitude - 1_350 / 111_195, longitude: T.b.longitude))
        let reach = try #require(drive.trip.busReach)
        for due in stride(from: 1_035.0, through: 1_535, by: 30) {
            if Self.walks(reach, due, from: along) { #expect(Self.walks(reach, due, from: T.b), "\(due) s") }
            if reach.canCatch(due: Self.at(due), at: Self.stop(along)) { #expect(reach.canCatch(due: Self.at(due), at: Self.stop(T.b)), "\(due) s") }
        }
    }
}
