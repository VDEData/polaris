import Foundation
import Testing
@testable import Polaris

/// Which departure a route's page goes for, and every time after it following from that.
struct PlannedTripTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let home = Coordinate(latitude: 51.4900, longitude: 0.0600)
    static let stop = Coordinate(latitude: 51.4910, longitude: 0.0650)
    static let off = Coordinate(latitude: 51.4910, longitude: 0.0850)

    static func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
    static func minutes(_ date: Date) -> Double { (date.timeIntervalSince(t0) / 6).rounded() / 10 }

    /// A 5-minute walk to the 244, twelve minutes on it, two more on foot.
    static func bus(leaves: Double = 6, walk: Double = 5) -> Journey {
        let board = at(leaves)
        let legs = [
            Leg(mode: .walk, fromName: "Home", toName: "Stop A", departure: at(leaves - walk), arrival: board, path: [home, stop]),
            Leg(mode: .bus, line: "244", headsign: "Abbey Wood", fromName: "Stop A", toName: "Abbey Wood",
                departure: board, arrival: at(leaves + 12), path: [stop, off]),
            Leg(mode: .walk, fromName: "Abbey Wood", toName: "Work", departure: at(leaves + 12), arrival: at(leaves + 14), path: [off, home]),
        ]
        return Journey(departure: legs[0].departure, arrival: legs[2].arrival, legs: legs, sources: [])
    }

    static func departure(_ id: String, _ line: String = "244", at minutes: Double, ride: Double = 12, mode: LegMode = .bus, cancelled: Bool = false) -> Departure {
        Departure(id: id, line: line, mode: mode, headsign: "Abbey Wood", stopName: "Stop A", stopCoordinate: stop,
                  scheduled: at(minutes), expected: at(minutes), isRealtime: true, isCancelled: cancelled, arrivalThere: at(minutes + ride))
    }

    static func board(_ departures: [Departure], planned: String? = nil) -> DepartureBoard {
        DepartureBoard(stopName: "Stop A", departures: departures, plannedID: planned)
    }

    static func make(_ journey: Journey, _ departures: [Departure], planned: String? = nil, leaving: TimeMode = .leaveNow,
                     held: [UUID: DeparturePick] = [:], now: Double = 0, walkLeft: TimeInterval? = nil) -> PlannedTrip {
        let ride = journey.transitLegs[0].id
        return PlannedTrip.make(journey, leaving: leaving, held: held, now: at(now), walkLeft: walkLeft) {
            $0.id == ride ? board(departures, planned: planned) : nil
        }
    }

    // MARK: Which bus

    @Test func theFirstBusYouCanWalkToIsYours() {
        let journey = Self.bus()
        let ride = journey.legs[1]
        // The 380 in three minutes is gone before a 5-minute walk is done.
        let trip = Self.make(journey, [Self.departure("tfl-A", "380", at: 3), Self.departure("tfl-B", at: 9), Self.departure("tfl-C", at: 18)])
        #expect(trip.service(ride)?.id == "tfl-B")
        // Everything follows from it: you set off to be there, get off when it does, and walk on.
        #expect(Self.minutes(trip.journey.legs[1].departure) == 9)
        #expect(Self.minutes(trip.journey.arrival) == 23)
        #expect(Self.minutes(trip.journey.departure) == 4)
        #expect(!trip.hasPassed)
    }

    @Test func aBusAlreadyLeavingAsYouArriveIsNotYours() {
        // Five minutes' walk and a bus due in five and a half: its time still moves, so it isn't promised.
        let trip = Self.make(Self.bus(), [Self.departure("tfl-A", at: 5.5), Self.departure("tfl-B", at: 12)])
        #expect(trip.service(trip.journey.legs[1])?.id == "tfl-B")
        // With nothing else coming, it's the one to hurry for.
        let only = Self.make(Self.bus(), [Self.departure("tfl-A", at: 5.5)])
        #expect(only.service(only.journey.legs[1])?.id == "tfl-A")
        #expect(Self.minutes(only.journey.departure) == 0.5)
    }

    @Test func theQuickerOfTwoLinesIsYours() {
        // The 380 leaves two minutes later and is there six minutes sooner.
        let trip = Self.make(Self.bus(), [Self.departure("tfl-A", at: 7, ride: 20), Self.departure("tfl-B", "380", at: 9, ride: 12)])
        #expect(trip.service(trip.journey.legs[1])?.id == "tfl-B")
    }

    @Test func itDoesntChangeItsMindAsTimesShift() throws {
        let journey = Self.bus()
        let ride = journey.legs[1].id
        let first = Self.make(journey, [Self.departure("tfl-A", at: 8), Self.departure("tfl-B", "380", at: 9)])
        #expect(first.picks[ride]?.id == "tfl-A")
        // A slips behind B by a minute, then two: still A.
        let slipped = Self.make(journey, [Self.departure("tfl-A", at: 11), Self.departure("tfl-B", "380", at: 9)], held: first.picks, now: 1)
        #expect(slipped.picks[ride]?.id == "tfl-A")
        #expect(slipped.picks[ride]?.time == Self.at(11), "held with its time as it now stands")
        // Four minutes is worth telling you about.
        let late = Self.make(journey, [Self.departure("tfl-A", at: 13), Self.departure("tfl-B", "380", at: 9)], held: slipped.picks, now: 2)
        #expect(late.picks[ride]?.id == "tfl-B")
    }

    @Test func oneYouCanNoLongerReachIsLetGo() {
        let journey = Self.bus()
        let ride = journey.legs[1].id
        let first = Self.make(journey, [Self.departure("tfl-A", at: 6), Self.departure("tfl-B", at: 14)])
        #expect(first.picks[ride]?.id == "tfl-A")
        // Three minutes later you're still at home, five minutes from the stop.
        let later = Self.make(journey, [Self.departure("tfl-A", at: 6), Self.departure("tfl-B", at: 14)], held: first.picks, now: 3)
        #expect(later.picks[ride]?.id == "tfl-B")
        // Two minutes of that walk already behind you: it's still yours.
        let onTheWay = Self.make(journey, [Self.departure("tfl-A", at: 6), Self.departure("tfl-B", at: 14)], held: first.picks, now: 3, walkLeft: 2.5 * 60)
        #expect(onTheWay.picks[ride]?.id == "tfl-A")
        #expect(Self.minutes(onTheWay.journey.legs[1].departure) == 6)
    }

    @Test func aTrainStaysThePlannedOneUntilYouCantMakeIt() {
        let journey = Self.bus()
        let trains = [Self.departure("early", at: 5.2, mode: .rail), Self.departure("planned", at: 6, mode: .rail), Self.departure("later", at: 9, mode: .rail)]
        #expect(Self.make(journey, trains, planned: "planned").service(journey.legs[1])?.id == "planned")
        #expect(Self.make(journey, trains, planned: "planned", now: 3).service(journey.legs[1])?.id == "later")
        // It has gone and nothing follows: the plan's own times, and it says so.
        let gone = Self.make(journey, [Self.departure("planned", at: 6, mode: .rail)], planned: "planned", now: 9)
        #expect(gone.hasPassed)
        #expect(gone.journey.arrival == journey.arrival)
    }

    @Test func arrivingByATimeKeepsToThePlan() {
        // The plan is a bus in 26 minutes; an earlier one is no use for being there by then.
        let trip = Self.make(Self.bus(leaves: 26), [Self.departure("tfl-A", at: 9), Self.departure("tfl-B", at: 25)], leaving: .arriveBy(Self.at(40)))
        #expect(trip.service(trip.journey.legs[1])?.id == "tfl-B")
        let now = Self.make(Self.bus(leaves: 26), [Self.departure("tfl-A", at: 9), Self.departure("tfl-B", at: 25)])
        #expect(now.service(now.journey.legs[1])?.id == "tfl-A")
    }

    @Test func leavingLaterSkipsWhatGoesBefore() {
        let trip = Self.make(Self.bus(leaves: 16), [Self.departure("tfl-A", at: 9), Self.departure("tfl-B", at: 17)], leaving: .departAt(Self.at(10)))
        #expect(trip.service(trip.journey.legs[1])?.id == "tfl-B")
    }

    // MARK: The one you tapped

    @Test func theOneYouTappedStaysUntilItGoes() throws {
        let journey = Self.bus()
        let ride = journey.legs[1].id
        let buses = [Self.departure("tfl-A", at: 8), Self.departure("tfl-B", at: 20)]
        let mine = [ride: DeparturePick(buses[1], byYou: true)]
        let trip = Self.make(journey, buses, held: mine)
        #expect(trip.service(journey.legs[1])?.id == "tfl-B")
        #expect(trip.picks[ride]?.byYou == true)
        #expect(Self.minutes(trip.journey.departure) == 15)
        #expect(Self.minutes(trip.journey.arrival) == 34)
        // Tight, even too tight, it's still what you asked for.
        #expect(Self.make(journey, buses, held: mine, now: 17).service(journey.legs[1])?.id == "tfl-B")
        // Gone: the next, and the page can say which one went.
        let after = Self.make(journey, [Self.departure("tfl-C", at: 32)], held: mine, now: 22)
        #expect(after.service(journey.legs[1])?.id == "tfl-C")
        #expect(after.lost[ride]?.pick.time == Self.at(20))
        #expect(after.picks[ride]?.byYou == false)
    }

    @Test func aTimetableBusYouTappedBecomesTheLiveOne() {
        let journey = Self.bus()
        let ride = journey.legs[1].id
        let mine = [ride: DeparturePick(Self.departure("timetable-1", at: 20), byYou: true)]
        // TfL starts following it, two minutes behind its timetable.
        let near = Self.make(journey, [Self.departure("tfl-A", at: 9), Self.departure("tfl-B", at: 22)], held: mine)
        #expect(near.service(journey.legs[1])?.id == "tfl-B")
        #expect(near.lost.isEmpty)
        // Seven behind: still the first of that line from its time on, never the one before it.
        let late = Self.make(journey, [Self.departure("tfl-A", at: 9), Self.departure("tfl-B", at: 27)], held: mine)
        #expect(late.service(journey.legs[1])?.id == "tfl-B")
    }

    @Test func aLaterRideKeepsTheOneYouTapped() throws {
        var journey = Self.bus()
        let train = Leg(mode: .rail, line: "Southeastern", fromName: "Abbey Wood", toName: "Dartford",
                        departure: Self.at(22), arrival: Self.at(32), path: [Self.off, Self.home])
        journey.legs.append(train)
        journey.arrival = train.arrival
        let trains = [Self.departure("t1", "Southeastern", at: 22, ride: 10, mode: .rail), Self.departure("t2", "Southeastern", at: 37, ride: 10, mode: .rail)]
        let bus = journey.legs[1].id
        let make = { (held: [UUID: DeparturePick]) in
            PlannedTrip.make(journey, leaving: .leaveNow, held: held, now: Self.t0) {
                $0.id == bus ? Self.board([Self.departure("tfl-A", at: 6)]) : Self.board(trains, planned: "t1")
            }
        }
        #expect(make([:]).service(train)?.id == "t1")
        let mine = make([train.id: DeparturePick(trains[1], byYou: true)])
        #expect(mine.service(train)?.id == "t2")
        #expect(Self.minutes(mine.journey.arrival) == 47)
        #expect(mine.picks[train.id]?.byYou == true)
    }

    /// A bus you tapped is yours while running could still get you there, and no longer.
    @Test func oneYouTappedIsLetGoOnceYouCantReachIt() {
        let journey = Self.bus()
        let ride = journey.legs[1].id
        let buses = [Self.departure("tfl-A", at: 20), Self.departure("tfl-B", at: 29)]
        let mine = [ride: DeparturePick(buses[0], byYou: true)]
        #expect(Self.make(journey, buses, held: mine, now: 17).service(journey.legs[1])?.id == "tfl-A")
        let late = Self.make(journey, buses, held: mine, now: 19)
        #expect(late.service(journey.legs[1])?.id == "tfl-B")
        #expect(late.lost[ride] == .init(pick: mine[ride]!, reason: .tooFar))
        #expect(Self.minutes(late.journey.arrival) == 43, "timed by the one you'll catch")
        // Most of the walk behind you, there's still time.
        #expect(Self.make(journey, buses, held: mine, now: 19, walkLeft: 90).service(journey.legs[1])?.id == "tfl-A")
    }

    /// TfL stops listing it: not swapped without a word, and not on one answer alone.
    @Test func oneYouTappedThatTfLNoLongerListsIsSaidToBeGone() {
        let journey = Self.bus()
        let ride = journey.legs[1].id
        let mine = [ride: DeparturePick(Self.departure("tfl-A", at: 12), byYou: true, seen: Self.at(2))]
        func make(_ now: Double, followed: Set<String>) -> PlannedTrip {
            PlannedTrip.make(journey, leaving: .leaveNow, held: mine, now: Self.at(now)) {
                guard $0.id == ride else { return nil }
                var board = Self.board([Self.departure("tfl-B", at: 24)])
                board.followed = followed
                return board
            }
        }
        #expect(make(2.5, followed: ["244"]).service(journey.legs[1])?.id == "tfl-A")
        let gone = make(3, followed: ["244"])
        #expect(gone.service(journey.legs[1])?.id == "tfl-B")
        #expect(gone.lost[ride]?.reason == .notComing)
        // Nobody to say so: it stays yours by the last time it had, and isn't called live.
        let cut = make(5, followed: [])
        #expect(cut.service(journey.legs[1])?.id == "tfl-A")
        #expect(cut.service(journey.legs[1])?.isRealtime == false)
        #expect(cut.lost.isEmpty)
        // Its time past, it has gone whoever says so.
        #expect(make(14, followed: []).lost[ride]?.reason == .gone)
    }

    @Test func oneYouTappedOutlastsABoardThatCantBeLoaded() {
        let journey = Self.bus()
        let ride = journey.legs[1].id
        let mine = [ride: DeparturePick(Self.departure("tfl-A", at: 20), byYou: true, seen: Self.t0)]
        let trip = PlannedTrip.make(journey, leaving: .leaveNow, held: mine, now: Self.at(1)) { _ in nil }
        #expect(trip.service(journey.legs[1])?.id == "tfl-A")
        #expect(Self.minutes(trip.journey.arrival) == 34)
    }

    /// Nothing runs instead: no arrival is promised, and it says why.
    @MainActor @Test func aCancelledOneWithNothingAfterItPromisesNothing() {
        let journey = Self.bus()
        let trip = Self.make(journey, [Self.departure("off", at: 6, mode: .rail, cancelled: true)], planned: "off")
        #expect(trip.cancelled?.id == "off")
        #expect(trip.hasPassed)
        #expect(trip.service(journey.legs[1])?.isCancelled == true)
        #expect(!JourneySheet.shareText(journey, live: trip.shared, destination: "Work", now: Self.t0).contains("Arriving"))
        // With one after it, that's yours.
        let next = Self.make(journey, [Self.departure("off", at: 6, mode: .rail, cancelled: true), Self.departure("on", at: 16, mode: .rail)], planned: "off")
        #expect(next.cancelled == nil && next.service(journey.legs[1])?.id == "on")
    }

    /// The stop round the corner is further to walk: you leave sooner for it, and Share names its line.
    @MainActor @Test func aBusFromTheNextStopCountsTheWalkThere() throws {
        let journey = Self.bus()
        var other = Self.departure("tfl-B", "380", at: 9)
        other.stopCoordinate = Coordinate(latitude: 51.4930, longitude: 0.0650) // 222 m on
        let trip = Self.make(journey, [other])
        #expect(trip.service(journey.legs[1])?.id == "tfl-B")
        let extra = other.extraWalk(from: journey.legs[1])
        #expect(extra > 180 && extra < 260)
        #expect(abs(trip.journey.legs[0].duration - (5 * 60 + extra)) < 1)
        #expect(trip.journey.legs[0].arrival <= Self.at(9))
        #expect(JourneySheet.shareText(journey, live: trip.shared, destination: "Work", now: Self.t0).contains("taking the 380"))
        #expect(!other.isTooSoon(for: journey.legs[1], ready: Self.at(5)))
        #expect(other.isTooSoon(for: journey.legs[1], ready: Self.at(7)))
    }

    // MARK: Changes

    /// Bus then train: a 5-minute walk, twelve minutes on the bus, then the train at 22.
    static func change(trainAt: Double = 22) -> Journey {
        var journey = bus()
        journey.legs.removeLast()
        journey.legs.append(Leg(mode: .rail, line: "Southeastern", fromName: "Abbey Wood", toName: "Dartford",
                                departure: at(trainAt), arrival: at(trainAt + 10), path: [off, home]))
        journey.arrival = at(trainAt + 10)
        return journey
    }

    /// The train is running early and goes before the bus gets in: it isn't the one you'll be on.
    @Test func aConnectionThatLeavesBeforeYouArriveIsntPromised() {
        let journey = Self.change(trainAt: 20)
        let train = journey.legs[2]
        var early = Self.departure("t1", "Southeastern", at: 20, ride: 10, mode: .rail)
        early.expected = Self.at(17.5)
        early.arrivalThere = Self.at(27.5)
        let trains = Self.board([early, Self.departure("t2", "Southeastern", at: 35, ride: 10, mode: .rail)], planned: "t1")
        let make = { (board: DepartureBoard) in
            PlannedTrip.make(journey, leaving: .leaveNow, now: Self.t0) { $0.id == train.id ? board : Self.board([Self.departure("tfl-A", at: 6)]) }
        }
        #expect(make(trains).service(train)?.id == "t2")
        #expect(Self.minutes(make(trains).journey.arrival) == 45)
        // As tight as the plan always had it is no reason to give it up.
        #expect(make(Self.board([Self.departure("t1", "Southeastern", at: 20, ride: 10, mode: .rail)], planned: "t1")).service(train)?.id == "t1")
    }

    /// Two buses, one after the other: the second one you picked is held as itself, and let go of by name.
    @Test func aLaterRidesPickIsItselfOrSaidToBeLost() {
        let journey = Self.change()
        let (bus, train) = (journey.legs[1].id, journey.legs[2])
        let trains = [22.0, 37, 52].map { Self.departure("t\(Int($0))", "Southeastern", at: $0, ride: 10, mode: .rail) }
        let mine = [train.id: DeparturePick(trains[1], byYou: true, seen: Self.t0)]
        func make(bus leaves: Double, trains: [Departure]) -> PlannedTrip {
            PlannedTrip.make(journey, leaving: .leaveNow, held: mine, now: Self.t0) {
                $0.id == bus ? Self.board([Self.departure("tfl-A", at: leaves)]) : Self.board(trains, planned: "t22")
            }
        }
        var moved = trains
        moved[1].id = "t37-again"
        moved[1].expected = Self.at(38)
        #expect(make(bus: 6, trains: moved).picks[train.id]?.id == "t37-again", "kept as the one it was found to be")
        let late = make(bus: 28, trains: trains)
        #expect(late.service(train)?.id == "t52")
        #expect(late.lost[train.id]?.reason == .tooFar)
        #expect(late.picks[train.id] == nil)
    }

    /// The caption says what a tap would do, from the same boards the tap would start from.
    @Test func whatALaterBusCostsIsWhatTappingItDoes() {
        let journey = Self.change()
        let (bus, train) = (journey.legs[1], journey.legs[2])
        // Yours gets in late for the 22; one after it meets the 37 all the same.
        let buses = [Self.departure("tfl-A", at: 11), Self.departure("tfl-B", at: 14)]
        let trains = [22.0, 27, 37].map { Self.departure("t\(Int($0))", "Southeastern", at: $0, ride: 10, mode: .rail) }
        let make = { (held: [UUID: DeparturePick]) in
            PlannedTrip.make(journey, leaving: .leaveNow, held: held, now: Self.t0, comparing: true) {
                $0.id == bus.id ? Self.board(buses) : Self.board(trains, planned: "t22")
            }
        }
        let trip = make([:])
        #expect(trip.service(bus)?.id == "tfl-A" && trip.service(train)?.id == "t27")
        let taken = make([bus.id: DeparturePick(buses[1], byYou: true)])
        #expect(trip.differences[bus.id]?["tfl-B"] == taken.journey.arrival.timeIntervalSince(trip.journey.arrival))
    }

    /// 10:20 to 10:23 is three minutes, whatever the seconds behind them.
    @Test func aCaptionAgreesWithTheClocksBesideIt() {
        let journey = Self.bus()
        let trip = PlannedTrip.make(journey, leaving: .leaveNow, now: Self.t0, comparing: true) { _ in
            Self.board([Self.departure("tfl-A", at: 8.9), Self.departure("tfl-B", at: 12.1)])
        }
        let (a, b) = (Self.at(8.9 + 14), Self.at(12.1 + 14))
        #expect(trip.differences[journey.legs[1].id]?["tfl-B"] == TimeInterval(JourneyRanker.minute(b) - JourneyRanker.minute(a)) * 60)
    }

    // MARK: Being there by a time

    @Test func arrivingByATimeIsNeverMissedForANearerBus() {
        let journey = Self.bus(leaves: 26)
        let ride = journey.legs[1]
        // Nearest the plan's 26 is the 28, which gets there a minute late.
        let buses = [Self.departure("tfl-A", at: 9), Self.departure("tfl-B", at: 21), Self.departure("tfl-C", at: 28)]
        #expect(Self.make(journey, buses, leaving: .arriveBy(Self.at(41))).service(ride)?.id == "tfl-B")
        #expect(Self.make(journey, buses, leaving: .arriveBy(Self.at(42))).service(ride)?.id == "tfl-C")
    }

    /// Too far off for TfL to be following it: the timetable's stays, and the buses on the road now
    /// don't take its place.
    @Test func aBusThatHasntSetOutKeepsItsPlace() {
        let ride = Self.bus(leaves: 26).legs[1]
        let timetable = Self.board([Self.departure("s1", at: 16), Self.departure("s2", at: 26), Self.departure("s3", at: 36)], planned: "s2")
        let far = DepartureBoard.merging([Self.departure("tfl-A", at: 5)], for: ride, with: timetable, at: Self.t0)
        #expect(far.departures.map(\.id) == ["tfl-A", "s2", "s3"])
        #expect(far.plannedID == "s2")
        // Followed at last, it's the live one.
        let live = DepartureBoard.merging([Self.departure("tfl-A", at: 5), Self.departure("tfl-B", at: 28)], for: ride, with: timetable, at: Self.t0)
        #expect(live.departures.map(\.id) == ["tfl-A", "tfl-B", "s3"])
        #expect(live.plannedID == "tfl-B")
    }

    // MARK: Live and timetable together

    @Test func liveBusesTakeThePlaceOfTheTimetablesWhereTfLIsLooking() {
        let ride = Self.bus().legs[1]
        let timetable = Self.board([
            Self.departure("s1", at: 6), Self.departure("s2", at: 14), Self.departure("s3", at: 22),
            Self.departure("s4", at: 30), Self.departure("s5", at: 38), Self.departure("x1", "380", at: 10),
        ], planned: "s1")
        let board = DepartureBoard.merging([Self.departure("tfl-A", at: 8), Self.departure("tfl-B", at: 26)], for: ride, with: timetable, at: Self.t0)
        // The 244's own timetable up to half an hour out is the same buses, or ones that aren't
        // running; the one just after the last live bus is that bus. The 380 TfL said nothing of stays.
        #expect(board.departures.map(\.id) == ["tfl-A", "x1", "tfl-B", "s5"])
        #expect(board.plannedID == "tfl-A")
        // Nothing live for the line at all: its timetable stands.
        #expect(DepartureBoard.merging([], for: ride, with: timetable, at: Self.t0).departures.count == 6)
    }
}
