import Foundation
import Testing
@testable import Polaris

/// Go at a bus stop, where TfL's times come and go: a late bus is still the same bus, the one you
/// got on is the one Go times you by, and every time on screen has its own bus's number beside it.
@MainActor
struct GoBusTests {
    typealias T = LiveTripTests

    /// Walk to B for 10:05, the 25 from B at 10:05, at C at 10:15, then five minutes on foot.
    static func after(_ seconds: TimeInterval) -> Date { T.t0.addingTimeInterval(seconds) }

    /// A bus from B, `seconds` after ten o'clock, ten minutes to C.
    static func bus(_ id: String, _ line: String = "25", at seconds: TimeInterval, runs: TimeInterval = 600,
                    from stop: (name: String, at: Coordinate) = ("B", T.b)) -> Departure {
        Departure(id: id, line: line, mode: .bus, headsign: "Ilford", stopName: stop.name, stopCoordinate: stop.at,
                  scheduled: after(seconds), expected: after(seconds), isRealtime: id.hasPrefix("tfl-"), isCancelled: false,
                  arrivalThere: after(seconds + runs))
    }

    static func board(_ departures: [Departure], planned: String?) -> DepartureBoard {
        DepartureBoard(stopName: "B", departures: departures, plannedID: planned)
    }

    /// The 25 journey, at the stop from `seconds`, with `board` on show.
    static func drive(from seconds: TimeInterval = 240, at place: Coordinate? = T.b, _ board: DepartureBoard?,
                      others: [String] = []) -> (T.Drive, Journey) {
        var journey = T.busJourney(startingAt: T.t0)
        if !others.isEmpty { journey.legs[1].alternativeLines = others.map { Leg.AlternativeLine(line: $0) } }
        let boards = board.map { [journey.legs[1].id: $0] } ?? [:]
        // Go starts with the departure the route's page was going for.
        let picks = board?.planned.map { [journey.legs[1].id: DeparturePick($0)] } ?? [:]
        let drive = T.Drive(journey, at: after(seconds), boards: boards, fix: place, picks: picks)
        tick(drive, seconds, at: place)
        return (drive, journey)
    }

    static func tick(_ drive: T.Drive, _ seconds: TimeInterval, at place: Coordinate? = nil) {
        drive.clock = after(seconds)
        if let place { drive.fix = LiveTrip.Fix(coordinate: place, at: drive.clock) }
        drive.trip.refresh()
    }

    // MARK: The buses on the map

    /// On the way to the stop only the buses you could be there for, a run included; at it every one
    /// still to come; on the bus only yours.
    @Test func theMapShowsOnlyBusesYouCouldCatch() throws {
        let board = Self.board([Self.bus("tfl-X", at: 400), Self.bus("tfl-Y", at: 960)], planned: "tfl-X")
        let (walking, _) = Self.drive(from: 0, at: T.a, board)
        #expect(walking.trip.legIndex == 0)
        let reach = try #require(walking.trip.busReach)
        let onFoot = try #require(walking.trip.ready(for: walking.trip.journey.legs[1]))
        #expect(reach.canCatch(due: onFoot.addingTimeInterval(-90)) && reach.needsRun(due: onFoot.addingTimeInterval(-90)), "at a run")
        #expect(!reach.canCatch(due: Self.after(60)), "nobody covers it in a minute")
        #expect(!reach.needsRun(due: onFoot.addingTimeInterval(60)))
        let (there, journey) = Self.drive(board)
        #expect(there.trip.isWaiting && !there.trip.isOnBus)
        let waiting = try #require(there.trip.busReach)
        #expect(there.trip.departuresAhead?.ride.id == journey.legs[1].id)
        #expect(waiting.canCatch(due: Self.after(240)) && !waiting.needsRun(due: Self.after(240)), "nothing to run for at the stop")
        there.trip.take(.boarded(journey.legs[1]))
        Self.tick(there, 410, at: T.b)
        #expect(there.trip.busReach == nil && there.trip.isOnBus)
        #expect(there.trip.departuresAhead == nil, "you've got on one")
    }

    // MARK: A late bus

    /// The timetable's 10:05 turns out to be TfL's bus at 10:08: one bus, three minutes late. It
    /// isn't missed at 10:06, and it is asked about once it has really gone.
    @Test func aLateBusIsTheSameBusWhenItsLiveTimeComesIn() {
        let (drive, journey) = Self.drive(Self.board([Self.bus("t-5", at: 300), Self.bus("t-15", at: 900)], planned: "t-5"))
        let trip = drive.trip!
        #expect(trip.legIndex == 1 && trip.isWaiting)
        drive.boards[journey.legs[1].id] = Self.board([Self.bus("tfl-X", at: 480), Self.bus("tfl-Y", at: 960)], planned: "tfl-X")
        Self.tick(drive, 270, at: T.b)
        Self.tick(drive, 370, at: T.b)
        #expect(trip.gone == nil, "the 10:05 is on its way as TfL's 10:08")
        #expect(trip.card == nil)
        #expect(trip.rideDeparture == Self.after(480))
        // It leaves at 10:08 with you still at the stop.
        drive.boards[journey.legs[1].id] = Self.board([Self.bus("tfl-Y", at: 960)], planned: "tfl-Y")
        Self.tick(drive, 490, at: T.b)
        Self.tick(drive, 545, at: T.b)
        #expect(trip.gone?.departure == Self.after(480))
        #expect(trip.missedRide)
    }

    /// Go opened at the stop with no board in yet: the plan's own time stands in, and the first
    /// board to come in moves that bus, it doesn't replace it.
    @Test func aBoardComingInLateMovesTheSameBus() {
        for (id, isLive) in [("tfl-X", true), ("t-5", false)] {
            let (drive, journey) = Self.drive(nil)
            drive.boards[journey.legs[1].id] = Self.board([Self.bus(id, at: 420), Self.bus(isLive ? "tfl-Y" : "t-15", at: 900)], planned: id)
            Self.tick(drive, 280, at: T.b)
            Self.tick(drive, 370, at: T.b)
            #expect(drive.trip.gone == nil, "\(id)")
            #expect(drive.trip.card == nil, "\(id)")
        }
    }

    /// Another line's bus, or one much later, isn't the bus you were waiting for running late.
    @Test func aDifferentBusIsNotTheLateOne() {
        for next in [Self.bus("tfl-Z", "205", at: 480), Self.bus("tfl-Y", at: 900)] {
            let (drive, journey) = Self.drive(Self.board([Self.bus("t-5", at: 300)], planned: "t-5"))
            drive.boards[journey.legs[1].id] = Self.board([next], planned: next.id)
            Self.tick(drive, 270, at: T.b)
            Self.tick(drive, 370, at: T.b)
            #expect(drive.trip.gone?.departure == Self.after(300), "\(next.id)")
        }
    }

    /// TfL's times drop out just before the live bus comes, and the board is the timetable's again:
    /// Go keeps the live bus until its own time is past, and asks about that one, not about the
    /// timetable's 10:05 it already knew was late.
    @Test func liveTimesDroppingOutKeepTheLiveBus() {
        let (drive, journey) = Self.drive(Self.board([Self.bus("tfl-X", at: 480), Self.bus("tfl-Y", at: 960)], planned: "tfl-X"))
        let trip = drive.trip!
        drive.boards[journey.legs[1].id] = Self.board([Self.bus("t-5", at: 300), Self.bus("t-24", at: 1440)], planned: "t-5")
        Self.tick(drive, 330, at: T.b)
        Self.tick(drive, 370, at: T.b)
        #expect(trip.gone == nil)
        Self.tick(drive, 470, at: T.b)
        #expect(trip.gone == nil)
        Self.tick(drive, 545)
        #expect(trip.gone?.departure == Self.after(480))
        #expect(trip.card?.title == "Did you get on the \(Self.after(480).clock)?")
    }

    // MARK: The bus you're going for

    /// TfL's answer for the 25: a bus due at B and at C at these times.
    nonisolated static func arrivals(_ buses: [(id: String, due: TimeInterval)]) -> Data {
        let rows = buses.flatMap { bus in
            [("s1", "B", bus.due), ("s2", "C", bus.due + 600)].map { stop, name, due in
                """
                {"vehicleId":"\(bus.id)","lineId":"25","lineName":"25","direction":"outbound","naptanId":"\(stop)",
                 "stationName":"\(name)","destinationName":"Ilford","expectedArrival":"\(Time.isoString(T.t0.addingTimeInterval(due)))"}
                """
            }
        }
        return Data("[\(rows.joined(separator: ","))]".utf8)
    }

    nonisolated static let route = Data("""
    {"lineId":"25","direction":"outbound","lineStrings":["[[[-0.1400,51.5300],[-0.1260,51.5300],[-0.1000,51.5300]]]"],
     "stopPointSequences":[{"direction":"outbound","stopPoint":[
       {"id":"s0","name":"Before B","lat":51.5300,"lon":-0.1400},
       {"id":"s1","name":"B","stopLetter":"K","lat":51.5300,"lon":-0.1260},
       {"id":"s2","name":"C","lat":51.5300,"lon":-0.1000}]}]}
    """.utf8)

    /// What TfL says and when it's asked.
    final class Feed: @unchecked Sendable {
        var now: Date
        var buses: [(id: String, due: TimeInterval)]
        init(now: Date, buses: [(id: String, due: TimeInterval)]) {
            self.now = now
            self.buses = buses
        }
    }

    /// The bus you're going for is held at the lights: its time passes, and TfL's next answer, up
    /// to 45 seconds later, still has it coming. It's still yours, not the one behind it.
    @Test func aBusHeldAtTheLightsIsStillYours() async throws {
        let feed = Feed(now: Self.after(240), buses: [("X", 300), ("Y", 660)])
        let store = LiveBusStore(transport: { request in
            request.url!.path.contains("/Arrivals") ? Self.arrivals(feed.buses) : Self.route
        }, budget: TfLRequestBudget(limit: 100), clock: { feed.now })
        let journey = T.busJourney(startingAt: T.t0)
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a), destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(), buses: store,
                            clock: { feed.now }, fix: { LiveTrip.Fix(coordinate: T.b, at: feed.now) }, boards: { _ in nil },
                            loadBoard: { _ in }, routeWalk: { _, _ in nil }, alerts: T.RecordedAlerts(), isOnline: { true })
        let watch = try #require(BusWatch(leg: journey.legs[1]))
        await store.refreshForGo(watch, appKey: nil)
        trip.refresh()
        #expect(trip.timeline.steps[1].service?.id == "tfl-X")
        // Ten seconds past its time, with nothing new from TfL.
        feed.now = Self.after(310)
        trip.refresh()
        // TfL's next answer: a minute and a half late, and still coming.
        feed.now = Self.after(315)
        feed.buses = [("X", 390), ("Y", 660)]
        await store.refreshForGo(watch, appKey: nil)
        trip.refresh()
        #expect(trip.timeline.steps[1].service?.id == "tfl-X")
        #expect(trip.rideDeparture == Self.after(390))
        // Gone from TfL's next answer, it has left: the one behind is yours.
        feed.now = Self.after(400)
        feed.buses = [("Y", 660)]
        await store.refreshForGo(watch, appKey: nil)
        trip.refresh()
        #expect(trip.timeline.steps[1].service?.id == "tfl-Y")
    }

    /// Riding, one look asks which bus is yours for the map, the banner, the Lock Screen and the
    /// alerts alike: it's worked out when something it goes by has changed, not for each of them.
    @Test func yourBusIsWorkedOutOnceALook() async throws {
        let feed = Feed(now: Self.after(290), buses: [("X", 300), ("Y", 660)])
        let store = LiveBusStore(transport: { request in
            request.url!.path.contains("/Arrivals") ? Self.arrivals(feed.buses) : Self.route
        }, budget: TfLRequestBudget(limit: 100), clock: { feed.now })
        let journey = T.busJourney(startingAt: T.t0)
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a), destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
        var place = T.b
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(), buses: store,
                            clock: { feed.now }, fix: { LiveTrip.Fix(coordinate: place, at: feed.now) }, boards: { _ in nil },
                            loadBoard: { _ in }, routeWalk: { _, _ in nil }, alerts: T.RecordedAlerts(), isOnline: { true })
        let watch = try #require(BusWatch(leg: journey.legs[1]))
        await store.refreshForGo(watch, appKey: nil)
        trip.refresh()
        feed.now = Self.after(305)
        trip.take(.boarded(journey.legs[1]))
        // Straight after the tap, with no look in between.
        #expect(trip.yourBus?.id == "X")

        feed.now = Self.after(330)
        place = T.alongRide(200)
        let before = trip.busMatches
        trip.refresh()
        _ = (trip.banner, trip.card, trip.activityState(), trip.markedBusID, trip.busWatch)
        #expect(trip.busMatches - before <= 2, "once, and once more if it settles which is yours")
        #expect(trip.yourBus?.id == "X")
        // TfL's next answer is looked at without waiting for the clock.
        feed.now = Self.after(340)
        trip.refresh()
        #expect(trip.rideArrival == Self.after(900))
        feed.buses = [("X", 480), ("Y", 660)]
        feed.now = Self.after(400)
        await store.refreshForGo(watch, appKey: nil)
        trip.refresh()
        #expect(trip.busMatches > before + 2)
    }

    // MARK: The bus you got on

    /// TfL's board drops a bus the moment its time passes, so by the time you say "I'm on it" only
    /// the one behind is on it. The answer is still about the bus that left.
    @Test func onItIsTheBusThatLeftNotTheOneBehind() {
        let (drive, journey) = Self.drive(Self.board([Self.bus("tfl-X", at: 300, runs: 480), Self.bus("tfl-Y", at: 450)], planned: "tfl-X"))
        let trip = drive.trip!
        drive.boards[journey.legs[1].id] = Self.board([Self.bus("tfl-Y", at: 450)], planned: "tfl-Y")
        Self.tick(drive, 330)
        Self.tick(drive, 365)
        #expect(trip.card?.title == "Did you get on the \(Self.after(300).clock)?")
        drive.clock = Self.after(370)
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.yourDeparture?.id == "tfl-X")
        #expect(trip.rideArrival == Self.after(780), "timed by its own run, not the one behind's")
    }

    /// The same with a plain tap seconds after it leaves, at the stop or still down as walking to it.
    @Test func aTapJustAfterItLeavesIsThatBus() {
        for place in [T.b, T.a] {
            let (drive, journey) = Self.drive(at: place, Self.board([Self.bus("tfl-X", at: 300), Self.bus("tfl-Y", at: 420)], planned: "tfl-X"))
            let trip = drive.trip!
            #expect(trip.legIndex == (place == T.b ? 1 : 0))
            drive.boards[journey.legs[1].id] = Self.board([Self.bus("tfl-Y", at: 420)], planned: "tfl-Y")
            Self.tick(drive, 310, at: place)
            drive.clock = Self.after(330)
            trip.take(.boarded(journey.legs[1]))
            #expect(trip.yourDeparture?.id == "tfl-X")
            // Taken back and tapped again, it's the same bus.
            trip.undo()
            trip.take(.boarded(journey.legs[1]))
            #expect(trip.yourDeparture?.id == "tfl-X")
        }
    }

    /// Any acceptable bus counts, not only the one you were going for.
    @Test func aTapJustAfterAnotherLineLeavesIsThatBus() {
        let (drive, journey) = Self.drive(Self.board([Self.bus("tfl-Z", "205", at: 260), Self.bus("tfl-X", at: 450)], planned: "tfl-X"), others: ["205"])
        drive.boards[journey.legs[1].id] = Self.board([Self.bus("tfl-X", at: 450)], planned: "tfl-X")
        Self.tick(drive, 265, at: T.b)
        drive.clock = Self.after(280)
        drive.trip.take(.boarded(journey.legs[1]))
        #expect(drive.trip.yourDeparture?.id == "tfl-Z")
        #expect(drive.trip.activeLeg(at: 1).line == "205")
    }

    /// "I missed it" rules out the one you missed, and one TfL stopped reporting before its time never came.
    @Test func aBusYouMissedOrThatNeverCameIsNotTheOneYouGotOn() {
        let (drive, journey) = Self.drive(Self.board([Self.bus("tfl-X", at: 300), Self.bus("tfl-Y", at: 450)], planned: "tfl-X"))
        drive.boards[journey.legs[1].id] = Self.board([Self.bus("tfl-Y", at: 450)], planned: "tfl-Y")
        Self.tick(drive, 330)
        Self.tick(drive, 365)
        drive.clock = Self.after(368)
        drive.trip.missedIt()
        drive.clock = Self.after(372)
        drive.trip.take(.boarded(journey.legs[1]))
        #expect(drive.trip.yourDeparture?.id == "tfl-Y")

        let (other, trip) = Self.drive(Self.board([Self.bus("tfl-X", at: 300), Self.bus("tfl-Y", at: 450)], planned: "tfl-X"))
        other.boards[trip.legs[1].id] = Self.board([Self.bus("tfl-Y", at: 450)], planned: "tfl-Y")
        Self.tick(other, 250, at: T.b)
        other.clock = Self.after(400)
        other.trip.take(.boarded(trip.legs[1]))
        #expect(other.trip.yourDeparture?.id == "tfl-Y")
    }

    /// The bus that left is kept with the trip, so the answer is the same after Polaris was closed;
    /// a trip saved before it was kept still opens.
    @Test func theBusThatLeftIsKeptForARelaunch() throws {
        let (drive, journey) = Self.drive(Self.board([Self.bus("tfl-X", at: 300), Self.bus("tfl-Y", at: 450)], planned: "tfl-X"))
        let next = Self.board([Self.bus("tfl-Y", at: 450)], planned: "tfl-Y")
        drive.boards[journey.legs[1].id] = next
        Self.tick(drive, 330)
        Self.tick(drive, 365)
        let data = try JSONEncoder().encode(drive.trip.saved)
        let saved = try JSONDecoder().decode(SavedTrip.self, from: data)
        let again = TripRestoreTests.Reopened(saved, at: Self.after(380), boards: [journey.legs[1].id: next], fix: nil, store: TripRestoreTests.store())
        again.trip.catchUp()
        #expect(again.trip.gone == drive.trip.gone)
        again.trip.take(.boarded(journey.legs[1]))
        #expect(again.trip.yourDeparture?.id == "tfl-X")

        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var gone = try #require(object["gone"] as? [String: Any])
        gone["service"] = nil
        object["gone"] = gone
        let older = try JSONDecoder().decode(SavedTrip.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.gone?.departure == Self.after(300))
    }

    // MARK: Each time with its own number

    /// The plan's 25 isn't coming, so the timeline has you on the 205: every place that gives the
    /// 205's time says 205, and the tap logs it.
    @Test func everyTimeHasItsOwnBusNumber() throws {
        let (drive, journey) = Self.drive(from: 0, at: T.a, Self.board([Self.bus("tfl-Z", "205", at: 480), Self.bus("tfl-Y", at: 900)], planned: "tfl-Z"),
                                          others: ["205"])
        let trip = drive.trip!
        #expect(trip.legIndex == 0)
        #expect(trip.banner.then == "Then 205 at \(Self.after(480).clock)")
        #expect(trip.card?.title.hasSuffix("for the \(Self.after(480).clock) 205") == true)
        let step = try #require(trip.manualStep)
        #expect(step == .boarded(journey.legs[1]), "the step is still the plan's ride")
        #expect(trip.title(of: step) == "I'm on the 205")
        // At the stop, the same.
        Self.tick(drive, 440, at: T.b)
        #expect(trip.banner.detail == "205 leaves towards Ilford")
        #expect(trip.title(of: try #require(trip.manualStep)) == "I'm on the 205")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.undoLabel == "On the 205")
        #expect(trip.yourDeparture?.id == "tfl-Z")
        trip.take(.gotOff(journey.legs[1]))
        #expect(trip.undoLabel == "Got off the 205")
    }

    /// Two buses equally near the tap: the one named on the button.
    @Test func theTapPrefersTheLineOnTheButton() {
        let (drive, journey) = Self.drive(Self.board([Self.bus("tfl-X", at: 350), Self.bus("tfl-Z", "205", at: 350)], planned: "tfl-Z"), others: ["205"])
        #expect(drive.trip.title(of: .boarded(journey.legs[1])) == "I'm on the 205")
        drive.trip.take(.boarded(journey.legs[1]))
        #expect(drive.trip.yourDeparture?.id == "tfl-Z")
    }

    /// Undo names the bus Go took the tap to mean, when that's another line's that had just left.
    @Test func undoNamesTheBusItLogged() {
        let (drive, journey) = Self.drive(from: 270, Self.board([Self.bus("tfl-Z", "205", at: 280), Self.bus("tfl-X", at: 500)], planned: "tfl-X"), others: ["205"])
        drive.boards[journey.legs[1].id] = Self.board([Self.bus("tfl-X", at: 500)], planned: "tfl-X")
        drive.clock = Self.after(290)
        drive.trip.take(.boarded(journey.legs[1]))
        #expect(drive.trip.yourDeparture?.id == "tfl-Z")
        #expect(drive.trip.undoLabel == "On the 205")
    }

    /// The 25 leaves and the 205 is next: missed (or asked about) by its own number.
    @Test func theOneThatLeftKeepsItsOwnNumber() throws {
        for seen in [true, false] {
            let (drive, journey) = Self.drive(Self.board([Self.bus("tfl-X", at: 300), Self.bus("tfl-Z", "205", at: 450)], planned: "tfl-X"), others: ["205"])
            let trip = drive.trip!
            drive.boards[journey.legs[1].id] = Self.board([Self.bus("tfl-Z", "205", at: 450)], planned: "tfl-Z")
            Self.tick(drive, 365, at: seen ? T.b : nil)
            let card = try #require(trip.card)
            let left = Self.after(300).clock, next = Self.after(450).clock
            if seen {
                #expect(card.title == "Missed the \(left) 25")
                #expect(card.detail?.hasPrefix("Next is the 205 at \(next)") == true)
                #expect(trip.activityState().detail == "Missed the \(left) 25")
            } else {
                #expect(card.title == "Did you get on the \(left) 25?")
                #expect(card.detail?.hasPrefix("If not, the \(next) 205 gets you there at") == true)
                #expect(trip.activityState().detail == "On the \(left) 25? Open Polaris to say")
            }
            #expect(trip.activityState().lineName == "205")
        }
    }

    /// What you'd catch instead, and an earlier one worth hurrying for, are named when they're
    /// another line's.
    @Test func theNextOneIsNamedWhenItsAnotherLines() throws {
        // 280 m to go with four minutes to the 25: about half a minute to spare.
        let (tight, _) = Self.drive(from: 60, at: T.a, Self.board([Self.bus("tfl-X", at: 330), Self.bus("tfl-Z", "205", at: 480)], planned: "tfl-X"), others: ["205"])
        #expect(tight.trip.card?.title.hasPrefix("Tight") == true)
        #expect(tight.trip.card?.detail?.hasPrefix("The next is the \(Self.after(480).clock) 205") == true)
        let (early, _) = Self.drive(from: 0, at: T.a, Self.board([Self.bus("tfl-Z", "205", at: 310), Self.bus("tfl-X", at: 450)], planned: "tfl-X"), others: ["205"])
        #expect(early.trip.card?.detail?.hasPrefix("You could make the \(Self.after(310).clock) 205:") == true)
    }

    /// One you'd have to run for is offered as that, taken it's yours, and one gone before you could
    /// run there isn't mentioned.
    @Test func anEarlierBusYoudRunForIsOfferedAsARun() throws {
        let board = Self.board([Self.bus("tfl-W", at: 60), Self.bus("tfl-Z", at: 170), Self.bus("tfl-X", at: 450)], planned: "tfl-X")
        let (drive, journey) = Self.drive(from: 0, at: T.a, board)
        let ride = journey.legs[1]
        #expect(drive.trip.card?.detail?.hasPrefix("Run and you could make the \(Self.after(170).clock):") == true, "\(drive.trip.card?.detail ?? "nothing")")
        #expect(drive.trip.differences(for: ride)["tfl-Z"].map { Int($0 / 60) } == -5, "\(drive.trip.differences(for: ride))")
        #expect(drive.trip.differences(for: ride)["tfl-W"] == nil)
        // They're at the top of the page while you walk, not after you've scrolled for them.
        let ahead = try #require(drive.trip.departuresAhead)
        #expect(ahead.ride.id == ride.id && ahead.board.departures.count == 3)
        drive.trip.pick(try #require(board.departures.first { $0.id == "tfl-Z" }), for: ride)
        #expect(drive.trip.nextRideDeparture == Self.after(170))
        #expect(drive.trip.card?.detail?.contains("Run and") != true)
        // You know a walk won't do: it says run, until a run wouldn't do either.
        #expect(drive.trip.card?.title.hasPrefix("Run for the \(Self.after(170).clock) 25") == true, "\(drive.trip.card?.title ?? "nothing")")
        Self.tick(drive, 110, at: T.a)
        #expect(drive.trip.card?.title.hasPrefix("At this pace you'll miss the \(Self.after(170).clock) 25") == true, "\(drive.trip.card?.title ?? "nothing")")
    }

    /// A walk just does it: that's a brisk one, not a run, on the card as on the map. (The card counts
    /// half a minute more for getting to the pole.)
    @Test func theCardSaysRunOnlyWhereTheMapDoes() async throws {
        func walking(to planned: String, _ due: Double) async -> T.Drive {
            let (drive, _) = Self.drive(from: 0, at: T.a, Self.board([Self.bus("tfl-Z", at: due), Self.bus("tfl-X", at: 700)], planned: planned))
            // Its way there is found a moment later.
            for _ in 0..<200 where drive.trip.walkProgress == nil { await Task.yield() }
            Self.tick(drive, 0, at: T.a)
            #expect(drive.trip.walkProgress != nil)
            return drive
        }
        var seen: Set<String> = []
        for due in stride(from: 100.0, through: 260, by: 10) {
            let drive = await walking(to: "tfl-Z", due)
            guard drive.trip.nextRideDeparture == Self.after(due) else { continue }
            let runs = try #require(drive.trip.busReach).needsRun(due: Self.after(due))
            let title = try #require(drive.trip.card?.title)
            #expect(title.hasPrefix("Run for") == runs, "\(due) s: \(title)")
            #expect(!title.hasPrefix("At this pace"), "\(due) s: one on the map is one you can make")
            seen.insert(title.components(separatedBy: " ")[0])
            // And one that isn't yours is offered in the same words.
            let other = await walking(to: "tfl-X", due)
            let detail = other.trip.card?.detail ?? ""
            if detail.contains("ou could make the \(Self.after(due).clock)") { #expect(detail.hasPrefix("Run and") == runs, "\(due) s: \(detail)") }
        }
        #expect(seen.isSuperset(of: ["Run", "Tight:"]), "\(seen)")
    }

    /// Stood at the stop as it went by without stopping: iOS sends nothing while the phone is still,
    /// so the last fix is from before. It's a miss, not a question. With no word on whether you've
    /// moved, Go asks.
    @Test func stoodStillAtTheStopItIsMissed() {
        for isStill in [true, false] {
            let (drive, _) = Self.drive(Self.board([Self.bus("tfl-X", at: 300), Self.bus("tfl-Y", at: 960)], planned: "tfl-X"))
            drive.fix = LiveTrip.Fix(coordinate: T.b, at: Self.after(240), isStill: isStill)
            Self.tick(drive, 290)
            #expect(!drive.trip.missedRide)
            drive.boards = drive.boards.mapValues { _ in Self.board([Self.bus("tfl-Y", at: 960)], planned: "tfl-Y") }
            Self.tick(drive, 400)
            Self.tick(drive, 420)
            #expect(drive.trip.missedRide == isStill)
            #expect(drive.trip.card?.title.hasPrefix(isStill ? "Missed the" : "Did you get on the") == true, "\(drive.trip.card?.title ?? "nothing")")
        }
    }

    /// A later ride the same: running late onto another line, its number is the one with that time.
    @Test func aLaterRideIsNamedByTheOneYoullCatch() {
        let journey = T.bakerloo
        var boards = T.bakerlooBoards(journey)
        boards[journey.legs[3].id] = {
            var board = boards[journey.legs[3].id]!
            for i in board.departures.indices where board.departures[i].expected == T.at("06:59:00") { board.departures[i].line = "Metropolitan" }
            return board
        }()
        let drive = T.Drive(journey, at: T.at("06:38:00"), boards: boards, fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.clock = T.at("06:44:10")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.replanStatus?.title == "Running late: the 06:59 Metropolitan")
        #expect(trip.replanStatus?.short == "Late: 06:59 Metropolitan, arrive 07:24")
        #expect(trip.banner.then == "Then walk 3 min")
        drive.tick("06:52:10", at: T.bakerStreet)
        #expect(trip.card?.title.contains("06:59 Metropolitan") == true)
    }

    /// The reminder to leave names the bus whose time it gives.
    @Test func theReminderToLeaveNamesItsBus() {
        let (drive, _) = Self.drive(from: -600, at: T.a, Self.board([Self.bus("tfl-Z", "205", at: 360)], planned: "tfl-Z"), others: ["205"])
        #expect(drive.alerts.pending.first { $0.id == "leave" }?.body.hasSuffix("for the \(Self.after(360).clock) 205.") == true)
    }

    // MARK: At the stop, one that comes first

    /// Waiting for the 25 with the 205 a minute away and there sooner: the banner and the Lock
    /// Screen say so. Go still counts down to the 25, so letting the 205 go isn't missing it.
    @Test func atTheStopASoonerBusIsSaid() {
        let (drive, journey) = Self.drive(Self.board([Self.bus("tfl-Z", "205", at: 330), Self.bus("tfl-X", at: 540)], planned: "tfl-X"), others: ["205"])
        let trip = drive.trip!
        #expect(trip.phase == .waiting)
        #expect(trip.banner.then == "205 in 1 min, 4 min sooner")
        #expect(trip.banner.detail == "25 leaves towards Morden")
        #expect(trip.activityState().detail == "205 at \(Self.after(330).clock), 4 min sooner")
        #expect(trip.rideDeparture == Self.after(540))
        Self.tick(drive, 290, at: T.b)
        #expect(trip.banner.then == "205 due now, 4 min sooner")
        drive.boards[journey.legs[1].id] = Self.board([Self.bus("tfl-X", at: 540)], planned: "tfl-X")
        Self.tick(drive, 400, at: T.b)
        #expect(trip.gone == nil && trip.card == nil)
        #expect(trip.banner.then == nil)
    }

    /// Standing still, the phone sends no new fix: the last one at the stop still has you there.
    @Test func aSoonerBusIsStillSaidStandingStill() {
        let (drive, _) = Self.drive(Self.board([Self.bus("tfl-Z", "205", at: 420), Self.bus("tfl-X", at: 660)], planned: "tfl-X"), others: ["205"])
        #expect(drive.trip.banner.then == "205 in 3 min, 4 min sooner")
        Self.tick(drive, 330)
        #expect(drive.trip.banner.then == "205 in 1 min, 4 min sooner")
        // Walking off sends fixes again.
        Self.tick(drive, 340, at: T.a)
        #expect(drive.trip.banner.then == nil)
    }

    /// Its own stop is said when it leaves from another one.
    @Test func aSoonerBusFromAcrossTheRoadSaysItsStop() {
        let across = Coordinate(latitude: T.b.latitude + 0.0013, longitude: T.b.longitude)
        var other = Self.bus("tfl-Z", "205", at: 390, from: ("Station Road", across))
        other.platform = "G"
        let (drive, _) = Self.drive(Self.board([other, Self.bus("tfl-X", at: 540)], planned: "tfl-X"), others: ["205"])
        #expect(drive.trip.banner.then == "205 in 2 min from stop\u{00A0}G, 3 min sooner")
        other.platform = nil
        let (unnamed, _) = Self.drive(Self.board([other, Self.bus("tfl-X", at: 540)], planned: "tfl-X"), others: ["205"])
        #expect(unnamed.trip.banner.then == "205 in 2 min from Station Road, 3 min sooner")
    }

    /// Quicker to the stop than the page thought: the 25 before yours is still to come. One you
    /// chose to let go isn't said, nor one only the timetable has.
    @Test func atTheStopAnEarlierOneOfYoursIsSaid() {
        let buses = [Self.bus("tfl-W", at: 330), Self.bus("tfl-X", at: 780)]
        let (drive, journey) = Self.drive(Self.board(buses, planned: "tfl-X"))
        #expect(drive.trip.banner.then == "An earlier 25 in 1 min, 8 min sooner")
        #expect(drive.trip.activityState().detail == "An earlier 25 at \(Self.after(330).clock), 8 min sooner")
        #expect(drive.trip.rideDeparture == Self.after(780))
        Self.tick(drive, 290, at: T.b)
        #expect(drive.trip.banner.then == "An earlier 25 due now, 8 min sooner")
        let (listed, _) = Self.drive(Self.board([Self.bus("t-W", at: 330), buses[1]], planned: "tfl-X"))
        #expect(listed.trip.banner.then == nil)
        let chosen = T.Drive(journey, at: Self.after(240), boards: [journey.legs[1].id: Self.board(buses, planned: "tfl-X")], fix: T.b,
                             picks: [journey.legs[1].id: DeparturePick(buses[1], byYou: true)])
        Self.tick(chosen, 240, at: T.b)
        #expect(chosen.trip.phase == .waiting && chosen.trip.banner.then == nil)
    }

    /// Two 25s running together: the first isn't news.
    @Test func anEarlierOneOfYoursAMinuteAheadIsnt() {
        let (drive, _) = Self.drive(Self.board([Self.bus("tfl-W", at: 720), Self.bus("tfl-X", at: 780)], planned: "tfl-X"))
        #expect(drive.trip.phase == .waiting && drive.trip.banner.then == nil)
    }

    /// A faster way is held back while the bus coming to your stop does as well, and back once it's let go.
    @Test func aFasterWayWaitsWhileTheNextBusDoesAsWell() async {
        for (arrives, isShown) in [(1230.0, false), (900.0, true)] {
            let way = Journey(departure: Self.after(300), arrival: Self.after(arrives), legs: [
                Leg(mode: .tube, line: "Northern", fromName: "B", toName: "C", departure: Self.after(360), arrival: Self.after(arrives - 300), path: [T.b, T.c]),
                Leg(mode: .walk, fromName: "C", toName: "D", departure: Self.after(arrives - 300), arrival: Self.after(arrives), path: [T.c, T.d]),
            ], sources: [SourceTag(provider: .tfl, variant: "Fastest")])
            let planner = ReplanTests.Planner([way])
            let journey = T.busJourney(startingAt: T.t0), ride = journey.legs[1].id, yours = Self.bus("tfl-X", at: 780)
            let drive = T.Drive(journey, at: Self.after(240), boards: [ride: Self.board([Self.bus("tfl-W", at: 330), yours], planned: "tfl-X")], fix: T.b,
                                search: planner.search, picks: [ride: DeparturePick(yours)])
            Self.tick(drive, 240, at: T.b)
            drive.trip.findFaster()
            await drive.trip.replanTask?.value
            #expect(drive.trip.offer != nil)
            #expect((drive.trip.offerMessage != nil) == isShown)
            drive.boards[ride] = Self.board([yours], planned: "tfl-X")
            Self.tick(drive, 350, at: T.b)
            #expect(drive.trip.offer == nil || drive.trip.offerMessage != nil)
            #expect(drive.trip.banner.then == nil)
        }
    }

    /// Nothing is said on the walk, by the clock with no fix, or for a bus that gets there no sooner.
    @Test func aSoonerBusIsSaidOnlyWhereYouCanTakeIt() {
        let sooner = Self.bus("tfl-Z", "205", at: 330), yours = Self.bus("tfl-X", at: 540)
        let across = Coordinate(latitude: T.b.latitude + 0.0013, longitude: T.b.longitude)
        for (place, buses) in [(T.a, [sooner, yours]), (nil, [sooner, yours]),
                               (T.b, [Self.bus("tfl-Z", "205", at: 330, runs: 900), yours]),
                               // Too soon to walk to its stop across the road.
                               (T.b, [Self.bus("tfl-Z", "205", at: 390, from: ("Station Road", across)), yours])] {
            let (drive, _) = Self.drive(from: 302, at: place, Self.board(buses, planned: "tfl-X"), others: ["205"])
            #expect(drive.trip.banner.then?.contains("sooner") != true)
            #expect(!drive.trip.activityState().detail.contains("sooner"))
        }
    }

    // MARK: Which bus, and from where

    /// The map picks out the bus the banner counts down to, walking or waiting; a timetable's
    /// departure has no bus to pick out.
    @Test func theMapMarksTheBusYoureGoingFor() {
        for place in [T.a, T.b] {
            let (drive, journey) = Self.drive(at: place, Self.board([Self.bus("tfl-X", at: 420), Self.bus("tfl-Y", at: 660)], planned: "tfl-X"))
            #expect(drive.trip.markedBusID == "X")
            drive.boards[journey.legs[1].id] = Self.board([Self.bus("t-5", at: 420)], planned: "t-5")
            Self.tick(drive, 250, at: place)
            #expect(drive.trip.markedBusID == nil)
            #expect(drive.trip.heldBusID == "X", "still the one to show, where it last was")
        }
    }

    /// An acceptable bus from a stop across the road is said to leave from that stop; the plan's own
    /// stop keeps the plan's name for it, however TfL spells it.
    @Test func aBusFromAnotherStopNamesThatStop() {
        let across = Coordinate(latitude: T.b.latitude + 0.0013, longitude: T.b.longitude)
        for (stop, name) in [(("Station Road", across), "Station Road"), (("B / High Street", T.b), "B")] {
            let bus = Self.bus("tfl-Z", "205", at: 480, from: stop)
            let (walking, _) = Self.drive(from: 0, at: T.a, Self.board([bus], planned: "tfl-Z"), others: ["205"])
            #expect(walking.trip.activeLeg(at: 1).fromName == name)
            #expect(walking.trip.banner.headline == .text("Walk to \(name)"))
            #expect(walking.trip.activityState().title == "Walk to \(name)")
            let (waiting, _) = Self.drive(at: stop.1, Self.board([bus], planned: "tfl-Z"), others: ["205"])
            #expect(waiting.trip.activityState().title == "205 from \(name)")
        }
    }

    /// The bus you're taking leaves from across the road: the plan's own stop isn't the end of the
    /// walk, and the directions go on to the right one.
    @Test func theWalkGoesToTheStopYourBusLeavesFrom() async throws {
        let across = Coordinate(latitude: T.b.latitude + 0.0013, longitude: T.b.longitude)
        let bus = Self.bus("tfl-Z", "205", at: 480, from: ("Station Road", across))
        let (drive, _) = Self.drive(from: 0, at: T.b, Self.board([bus], planned: "tfl-Z"), others: ["205"])
        #expect(drive.trip.legIndex == 0, "at the plan's stop, with a road still to cross")
        try await Task.sleep(for: .milliseconds(20))
        #expect(drive.walks.last?.distance(to: across) ?? .infinity < 1)
        Self.tick(drive, 60, at: across)
        #expect(drive.trip.legIndex == 1)
    }

    // MARK: From another stop

    private static func stop(_ coordinate: Coordinate) -> BusReach.Stop { BusReach.Stop(coordinate, platform: nil) }

    /// Walking to a 205 from the stop two hundred metres past the 25's, with the way there found.
    private func walkingPast(_ due: TimeInterval, _ others: [Departure] = [], stop: Coordinate, from: Coordinate = T.a) async -> T.Drive {
        let bus = Self.bus("tfl-Z", "205", at: due, from: ("Station Road", stop))
        let (drive, _) = Self.drive(from: 0, at: from, Self.board([bus] + others, planned: "tfl-Z"), others: ["205"])
        drive.findsWalks = true
        // The first look asked before there was a way to be found.
        for second in [31.0, 32] {
            for _ in 0..<50 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(5))
            Self.tick(drive, second, at: from)
        }
        return drive
    }

    /// The walk there is measured once: the bus you've time for isn't one to run for, and the ones from
    /// the stop you pass on the way are reached sooner, not later.
    @Test func theWalkToAnotherStopIsCountedOnce() async throws {
        let along = T.alongRide(200)
        let drive = await walkingPast(660, [Self.bus("tfl-N", at: 200), Self.bus("tfl-X", at: 900)], stop: along)
        let trip = drive.trip!, ride = trip.journey.legs[1]
        #expect(trip.legIndex == 0 && abs((trip.remainingWalk ?? 0) - 477) < 10, "\(trip.remainingWalk ?? 0) m")
        // 353 s to the 205's stop, 205 s to the 25's on the way.
        let reach = try #require(trip.busReach), there = Self.stop(along), own = Self.stop(T.b)
        #expect(reach.canCatch(due: Self.after(660), at: there) && !reach.needsRun(due: Self.after(660), at: there))
        #expect(!reach.needsRun(due: Self.after(400), at: there), "a walk still does it")
        #expect(reach.needsRun(due: Self.after(300), at: there))
        #expect(!reach.canCatch(due: Self.after(160), at: there), "and no run would")
        #expect(reach.needsRun(due: Self.after(200), at: own))
        #expect(!reach.needsRun(due: Self.after(250), at: own))
        #expect(!reach.canCatch(due: Self.after(100), at: own))
        #expect(trip.card?.title.hasPrefix("Run") != true, "\(trip.card?.title ?? "nothing")")
        let standBy = try #require(trip.standBy(for: ride))
        #expect(abs(standBy.timeIntervalSince(Self.after(32 + 353))) < 10, "\(standBy.timeIntervalSince(T.t0))")
        #expect(trip.differences(for: ride)["tfl-N"] != nil, "the 25 you'd run for is still on offer")
    }

    /// Its stop is the nearer one: getting there isn't by way of the ride's own.
    @Test func aNearerStopIsReachedSooner() async throws {
        let nearer = T.alongRide(-150)
        let drive = await walkingPast(300, stop: nearer)
        let reach = try #require(drive.trip.busReach)
        #expect(!reach.needsRun(due: Self.after(140), at: Self.stop(nearer)), "a minute and a half's walk")
        #expect(reach.needsRun(due: Self.after(200), at: Self.stop(T.b)) && !reach.needsRun(due: Self.after(250), at: Self.stop(T.b)))
    }

    /// Standing at it, there's nothing to run for there; the ride's own stop is the one that's a walk away,
    /// and still is once that bus has gone.
    @Test func waitingAtAnotherStopItIsTheOneYoureAt() async throws {
        let along = T.alongRide(200), there = Self.stop(along), own = Self.stop(T.b)
        let drive = await walkingPast(520, [Self.bus("tfl-X", at: 900)], stop: along)
        let trip = drive.trip!, ride = trip.journey.legs[1]
        for place in [along, nil] as [Coordinate?] {
            Self.tick(drive, place == nil ? 440 : 400, at: along)
            if place == nil { drive.fix = nil; trip.refresh() }
            #expect(trip.legIndex == 1 && trip.isWaiting)
            let now = trip.now.timeIntervalSince(T.t0), reach = try #require(trip.busReach)
            #expect(reach.canCatch(due: Self.after(now + 5), at: there) && !reach.needsRun(due: Self.after(now + 5), at: there))
            #expect(!reach.canCatch(due: Self.after(now + 60), at: own) && reach.needsRun(due: Self.after(now + 150), at: own))
            let choices = DepartureChoices.make(trip.board(for: ride), for: ride, reach: reach, now: trip.now, room: 4).choices
            #expect(choices.first?.id == "tfl-Z" && choices.allSatisfy { !$0.needsRun }, "\(choices)")
        }
        // It has gone, and the next is the 25 from its own stop. You're still where you were.
        drive.boards[ride.id] = Self.board([Self.bus("tfl-X", at: 900)], planned: "tfl-X")
        Self.tick(drive, 600, at: along)
        #expect(try #require(trip.busReach).needsRun(due: Self.after(770), at: own))
    }

    /// At the ride's own stop, and you take one from the next stop along: that's a walk from here.
    @Test func takingOneFromTheNextStopAlongItIsAWalkFromHere() throws {
        let along = T.alongRide(200), far = Self.bus("tfl-Z", "205", at: 480, from: ("Station Road", along))
        let (drive, journey) = Self.drive(Self.board([Self.bus("tfl-X", at: 420), far], planned: "tfl-X"), others: ["205"])
        drive.trip.pick(far, for: journey.legs[1])
        Self.tick(drive, 250, at: T.b)
        let reach = try #require(drive.trip.busReach)
        #expect(reach.canCatch(due: Self.after(260), at: Self.stop(T.b)) && !reach.needsRun(due: Self.after(260), at: Self.stop(T.b)))
        #expect(!reach.canCatch(due: Self.after(340), at: Self.stop(along)) && reach.needsRun(due: Self.after(400), at: Self.stop(along)))
    }

    /// At a change too: the bus from the other stop you're walking to isn't refused for a walk
    /// that's already in the time left.
    @Test func aChangeOnToAnotherStopIsTimedOnce() throws {
        var journey = T.bakerloo
        journey.legs[3].mode = .bus
        journey.legs[3].platform = nil
        let ride = journey.legs[3], start = try #require(ride.start), now = journey.legs[1].arrival
        let along = Coordinate(latitude: start.latitude + 200 / 111_195, longitude: start.longitude)
        let extra = Self.stop(along).walk(to: Self.stop(start))
        #expect(abs(extra - 193) < 2)
        var log = TripLog(began: journey.departure)
        log.boardings[1] = .init(at: journey.legs[1].departure, departure: nil)
        log.ended[0] = journey.legs[0].arrival
        log.ended[1] = now
        /// Five minutes' walk to it, with the bus due `due` seconds from now.
        func service(_ due: TimeInterval, elsewhere: Bool, current: Int = 2) -> String? {
            let bus = Departure(id: "tfl-Z", line: "205", mode: .bus, headsign: "", stopName: "Station Road", stopCoordinate: along,
                                scheduled: now.addingTimeInterval(due), expected: now.addingTimeInterval(due), isRealtime: true, isCancelled: false,
                                arrivalThere: now.addingTimeInterval(due + 600))
            var there = log
            if current == 3 { there.ended[2] = now }
            let left = current == 2 ? 300.0 : 0
            let ways = TripTimeline.Ways(to: [.init(stop: Self.stop(along), left: left), .init(stop: Self.stop(start), left: abs(left - extra))])
            return TripTimeline.make(journey, log: there, current: current, now: now, walkLeft: current == 2 ? 300 : nil,
                                     ways: elsewhere ? ways : nil, aim: elsewhere && current == 2 ? Self.stop(along) : nil,
                                     insisted: [ride.id], held: [ride.id]) {
                $0.id == ride.id ? DepartureBoard(stopName: "", departures: [bus], plannedID: "tfl-Z") : nil
            }.steps[3].service?.id
        }
        #expect(service(330, elsewhere: true) == "tfl-Z")
        #expect(service(170, elsewhere: true) == "tfl-Z", "at a run")
        #expect(service(170, elsewhere: false) == nil, "from the ride's own stop it would be another three minutes")
        #expect(service(60, elsewhere: true, current: 3) == "tfl-Z", "at its stop, with it due in a minute")
    }

    /// Running for it, the faster you go the sooner you're there.
    @Test func runningFasterIsNeverLater() async throws {
        let (drive, journey) = Self.drive(from: 0, at: T.a, Self.board([Self.bus("tfl-X", at: 400)], planned: "tfl-X"))
        for _ in 0..<200 where drive.trip.walkProgress == nil { await Task.yield() }
        #expect(drive.trip.walkProgress != nil)
        var before = Date.distantFuture
        for speed in [1.4, 2.2, 2.9, 3.3, 4.5] {
            drive.clock = drive.clock.addingTimeInterval(0.01)
            drive.fix = LiveTrip.Fix(coordinate: T.a, at: drive.clock, speed: speed)
            drive.trip.refresh()
            let ready = try #require(drive.trip.ready(for: journey.legs[1]))
            // As fast as most can keep up, and no faster.
            #expect(speed > 3.3 ? abs(ready.timeIntervalSince(before)) < 0.1 : ready < before.addingTimeInterval(-1), "\(speed) m/s")
            before = ready
        }
    }
}
