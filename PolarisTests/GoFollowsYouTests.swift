import Foundation
import Testing
@testable import Polaris

/// Go moving on by where you are, not only by the clock: one card at a time, a change inside a
/// station said as one, "I've got off" only once you're on, an arrival you can make, a missed
/// train as an event, and an arrived state at the end.
@MainActor
struct GoFollowsYouTests {
    typealias T = LiveTripTests
    typealias R = ReplanTests
    static func at(_ clock: String) -> Date { T.at(clock) }
    /// "platform 3" as Go writes it, with a space that doesn't break.
    static let platform3 = "platform\u{00A0}3"

    static func headline(_ trip: LiveTrip) -> String? {
        if case .text(let text) = trip.banner.headline { return text }
        return nil
    }

    // MARK: Live times

    /// Started after the planned Bakerloo left, seen once on the platform, then nothing new from
    /// the phone (standing still, so no fresh fix). The trip is timed from a train you can still
    /// catch, never one that has gone: the arrival is one you can make.
    @Test func arrivalComesFromATrainYouCanStillCatch() {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:45:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:45:30", at: T.paddington)
        #expect(trip.legIndex == 1)
        // The 06:48: Baker Street 06:56, a minute's margin on the change, the 07:03 Jubilee, there 07:28.
        #expect(trip.rideDeparture == Self.at("06:48:00"))
        #expect(trip.eta == Self.at("07:28:00"))
        // At 06:50 the 06:48 has gone and the phone has said nothing new: the 06:52, not the 06:48.
        drive.tick("06:50:00")
        #expect(trip.rideDeparture == Self.at("06:52:00"))
        #expect(trip.rideDeparture >= drive.clock.addingTimeInterval(-TripTimeline.catchGrace))
        // Off at 07:00, the 07:07 Jubilee, Canary Wharf 07:27, there 07:32.
        #expect(trip.eta == Self.at("07:32:00"))
        #expect(trip.headerTitle == "Arrive 07:32")
    }

    // MARK: Before boarding

    /// Walking to the first ride: one card (will you make it), the step is "I'm on the
    /// Bakerloo", never "I've got off".
    @Test func walkingToTheFirstRide() throws {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:30:00"), boards: T.bakerlooBoards(journey), fix: T.start)
        let trip = drive.trip!
        drive.tick("06:30:00", at: T.start)
        #expect(trip.phase == .walking)
        #expect(Self.headline(trip) == "Walk to Paddington")
        #expect(trip.banner.then == "Then Bakerloo at 06:41, \(Self.platform3)")
        let card = try #require(trip.card)
        #expect(card.title.hasSuffix("min to spare for the 06:41 Bakerloo, \(Self.platform3)"))
        #expect(card.tone == .good)
        #expect(trip.manualStep == .boarded(journey.legs[1]))
    }

    /// At the stop before it leaves: the countdown, "I'm on the Bakerloo", nothing else to say.
    @Test func waitingAtTheStop() {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        #expect(trip.legIndex == 1)
        #expect(trip.phase == .waiting)
        #expect(Self.headline(trip) == "3 min")
        #expect(trip.banner.detail == "Bakerloo leaves towards Elephant & Castle, \(Self.platform3)")
        #expect(trip.card == nil)
        #expect(trip.manualStep == .boarded(journey.legs[1]))
    }

    // MARK: The train leaves

    /// The 06:41 leaves and the phone sees nothing (underground, or standing still): Go neither
    /// says "get off" nor offers "I've got off", even once that train is due in. It asks whether
    /// you got on, with the next one as the plan if not.
    @Test func aTrainLeavingWithNoSignOfYouAsks() throws {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:43:00")
        #expect(trip.legIndex == 1 && trip.phase == .waiting)
        #expect(trip.gone?.departure == Self.at("06:41:00"))
        let card = try #require(trip.card)
        #expect(card.title == "Did you get on the 06:41?")
        #expect(card.detail == "If not, the 06:44 gets you there at 07:24.")
        #expect(card.actions == [.boarded(journey.legs[1]), .missed])
        // The card has the buttons: no second one under it.
        #expect(trip.manualStep == nil)
        #expect(trip.banner.headline == .countdown(to: Self.at("06:44:00")))
        #expect(trip.banner.detail == "Next Bakerloo leaves towards Elephant & Castle, \(Self.platform3)")

        // When the 06:41 would be at Baker Street: still at Paddington as far as Go knows.
        drive.tick("06:50:00")
        #expect(trip.legIndex == 1 && trip.phase == .waiting)
        #expect(Self.headline(trip)?.hasPrefix("Get off") != true)
        #expect(trip.manualStep == nil)
        // Still the 06:41 it asks about, not each train after it.
        #expect(trip.card?.title == "Did you get on the 06:41?")
        // The Lock Screen says the same.
        let state = trip.activityState()
        #expect(state.detail == "On the 06:41? Open Polaris to say")
        #expect(state.countdownLabel == "Next")
    }

    /// "I'm on it" on that card: the 06:41, from when it left. The trip is timed from it, and with
    /// it due in, Go moves on to the change.
    @Test func onItTimesTheTripFromTheTrainThatLeft() {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:50:00")
        drive.clock = Self.at("06:50:10")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.yourDeparture?.expected == Self.at("06:41:00"))
        drive.tick("06:50:20")
        #expect(trip.legIndex == 2)
        #expect(trip.phase == .changing)
        #expect(trip.eta == Self.at("07:20:00"))
    }

    /// Seen still on the platform after it left: missed, said once, with the next one and what it
    /// does to the arrival. "I'm on the Bakerloo" then means the next one.
    @Test func missedSeenAtTheStop() throws {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:43:00", at: T.paddington)
        #expect(trip.missedSeen && trip.missedRide)
        let card = try #require(trip.card)
        #expect(card.title == "Missed the 06:41 Bakerloo")
        #expect(card.detail == "Next at 06:44, \(Self.platform3): arrive 07:24, 4 min later.")
        #expect(card.tone == .warning && card.actions.isEmpty)
        #expect(trip.manualStep == .boarded(journey.legs[1]))
        #expect(trip.activityState().detail == "Missed the 06:41, next from \(Self.platform3)")
        drive.clock = Self.at("06:43:30")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.yourDeparture?.expected == Self.at("06:44:00"))
    }

    /// "I missed it", with no fix to see it by: the card says so, and with the 277 lost too
    /// (twenty minutes late) it's the event for a re-plan. One search, from Paddington, and the
    /// faster way is offered.
    @Test func saidMissedIsAnEventForAReplan() async throws {
        let journey = R.toIsland
        let elizabeth = Journey(departure: Self.at("06:46:00"), arrival: Self.at("07:20:00"), legs: [
            Leg(mode: .elizabeth, line: "Elizabeth", headsign: "Abbey Wood", fromName: "Paddington", toName: "Canary Wharf",
                departure: Self.at("06:46:00"), arrival: Self.at("07:03:00"), path: [T.paddington, T.canaryWharf]),
            Leg(mode: .walk, fromName: "Canary Wharf", toName: "Island", departure: Self.at("07:03:00"), arrival: Self.at("07:20:00"),
                path: [T.canaryWharf, R.island]),
        ], sources: [SourceTag(provider: .transitous, variant: "Fastest")])
        let planner = R.Planner([elizabeth])
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: R.boards(journey), fix: T.paddington, search: planner.search)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:43:00")
        await trip.replanTask?.value
        // Asking whether you got on: no search on a guess.
        #expect(trip.card?.title == "Did you get on the 06:41?")
        #expect(planner.queries.isEmpty)

        drive.clock = Self.at("06:43:10")
        trip.missedIt()
        #expect(trip.saidMissed && trip.missedRide)
        #expect(trip.card?.title == "Missed the 06:41 Bakerloo")
        await trip.replanTask?.value
        #expect(planner.queries.count == 1)
        #expect(planner.queries.first?.origin.name == "Paddington")
        let offer = try #require(trip.offer)
        #expect(offer.gain == 34 * 60)
        #expect(trip.offerMessage?.title == "Faster way from Paddington")
        // Ticks that change nothing don't ask again.
        drive.tick("06:43:30")
        await trip.replanTask?.value
        #expect(planner.queries.count == 1)
    }

    // MARK: Change here

    /// Off the Bakerloo at Baker Street: the walk to the Jubilee is inside the station, so it's
    /// "Change here for the Jubilee line", not street directions, here and on the Lock Screen.
    @Test func aChangeInsideAStationSaysSo() {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.clock = Self.at("06:40:30")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.phase == .riding)
        #expect(Self.headline(trip) == "Get off at Baker Street")
        #expect(trip.banner.then == "Then change for the Jubilee line")
        #expect(trip.manualStep == .gotOff(journey.legs[1]))

        drive.tick("06:49:30", at: T.bakerStreet)
        #expect(trip.legIndex == 2)
        #expect(trip.isChange(at: 2))
        #expect(trip.phase == .changing)
        #expect(Self.headline(trip) == "Change here for the Jubilee line")
        #expect(trip.banner.detail == "Leaves in 5 min")
        #expect(trip.banner.then == "Towards Stratford")
        #expect(trip.manualStep == .boarded(journey.legs[3]))
        #expect(trip.activityState().title == "Change for the Jubilee line")
        // A walk out to a street isn't a change.
        #expect(!trip.isChange(at: 0) && !trip.isChange(at: 4))
    }

    /// Late onto the change, the trip's timing and "will you make it" are one card: "Running
    /// late" folded into the connection, not a second card that seems to argue with it.
    @Test func lateAtAChangeIsOneCard() throws {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.clock = Self.at("06:44:10")
        trip.take(.boarded(journey.legs[1]))
        drive.tick("06:52:10", at: T.bakerStreet)
        #expect(trip.phase == .changing)
        #expect(trip.replanStatus?.title == "Running late: the 06:59 Jubilee")
        let card = try #require(trip.card)
        #expect(card.title.hasSuffix("to spare for the 06:59 Jubilee"))
        #expect(card.detail == "Running late. Arrive 07:24, 4 min later.")
    }

    // MARK: Arrived

    /// At One Canada Square: arrived, said once, with Done. Nothing more is alerted, and the Lock
    /// Screen says the same.
    @Test func arrivingEndsTheTrip() throws {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.clock = Self.at("06:40:30")
        trip.take(.boarded(journey.legs[1]))
        drive.tick("06:49:30", at: T.bakerStreet)
        drive.clock = Self.at("06:54:50")
        trip.take(.boarded(journey.legs[3]))
        drive.tick("07:15:10", at: T.canaryWharf)
        #expect(trip.legIndex == 4 && trip.phase == .walking)

        drive.tick("07:19:00", at: T.canadaSquare)
        #expect(trip.arrived && trip.phase == .arrived)
        #expect(trip.arrivedAt == Self.at("07:19:00"))
        #expect(Self.headline(trip) == "You've arrived")
        #expect(trip.headerTitle == "Arrived 07:19")
        let card = try #require(trip.card)
        #expect(card.title == "You're at One Canada Square")
        #expect(card.detail == "Arrived 07:19, 1 min early.")
        #expect(card.actions.isEmpty && card.tone == .done)
        #expect(trip.manualStep == nil)
        #expect(drive.alerts.pending.isEmpty)
        let state = trip.activityState()
        #expect(state.title == "Arrived at One Canada Square")
        #expect(state.countdownLabel == "Arrived")
        #expect(state.detail == "07:19, 1 min early")
        // Arrived is the end: later ticks change nothing.
        drive.tick("07:25:00", at: T.canaryWharf)
        #expect(trip.arrived && trip.legIndex == 4)
    }

    /// "I'm here" near the end of the last walk, where the fix won't settle on the pin; not
    /// further off, nor with no fix to go on.
    @Test func imHereArrives() {
        let journey = T.bakerloo
        let drive = T.Drive(journey, at: Self.at("07:16:00"), boards: T.bakerlooBoards(journey), fix: nil)
        let trip = drive.trip!
        drive.tick("07:16:00")
        #expect(trip.legIndex == 4)
        #expect(trip.manualStep == nil)
        // Some 300 m off.
        drive.tick("07:16:30", at: Coordinate(latitude: 51.5022, longitude: -0.0195))
        #expect(trip.manualStep == nil)
        // About 80 m short of the door.
        drive.tick("07:18:00", at: Coordinate(latitude: 51.5042, longitude: -0.0191))
        #expect(!trip.arrived)
        #expect(trip.manualStep == .here)
        trip.take(.here)
        #expect(trip.arrived && trip.card?.tone == .done)
    }

    // MARK: Set for later

    /// Go started the evening before: the day and time ("Tomorrow 06:41"), never "1,216 min",
    /// and when to leave on the card.
    @Test func aTripForTomorrowSaysTheDay() throws {
        let journey = T.bakerloo
        let evening = try #require(Time.iso("2026-11-15T21:30:00Z"))
        let drive = T.Drive(journey, at: evening, boards: [:], fix: T.start)
        let trip = drive.trip!
        #expect(trip.isUpcoming && trip.phase == .upcoming)
        #expect(Self.headline(trip) == "Tomorrow 06:41")
        #expect(trip.banner.detail == "Bakerloo leaves towards Elephant & Castle, \(Self.platform3)")
        #expect(trip.headerTitle == "Arrive tomorrow 07:20")
        #expect(trip.headerDetail == "One Canada Square · 46 min journey")
        let card = try #require(trip.card)
        #expect(card.title == "Leave tomorrow at 06:34")
        #expect(card.detail == "Walk 5 min to Paddington for the 06:41 Bakerloo.")
        #expect(trip.manualStep == nil && !trip.canFindFaster)
    }

    /// Set for later, Go waits to follow you: no location, no Lock Screen, until near.
    @Test func aTripForLaterWaitsToFollow() throws {
        let journey = T.bakerloo
        let evening = try #require(Time.iso("2026-11-15T21:30:00Z"))
        let activity = TripRestoreTests.RecordedActivity()
        let query = JourneyQuery(origin: Place(name: "Norfolk Square", coordinate: T.start),
                                 destination: Place(name: "One Canada Square", coordinate: T.canadaSquare), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            clock: { evening }, fix: { nil }, boards: { _ in nil }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: T.RecordedAlerts(), isOnline: { false }, activity: activity)
        trip.start()
        #expect(activity.starts.isEmpty && activity.updates == 0)
        trip.refresh()
        #expect(activity.starts.isEmpty && activity.updates == 0)
        trip.stop()
    }

    // MARK: Words

    @Test func daysAndServicesAreSaidAsPeopleSayThem() throws {
        let now = try #require(Time.iso("2026-11-16T09:00:00Z"))
        #expect(GoWords.day(now.addingTimeInterval(3600), now: now) == nil)
        #expect(GoWords.when(now.addingTimeInterval(3600), now: now) == "Today 10:00")
        #expect(GoWords.when(now.addingTimeInterval(86_400), now: now) == "Tomorrow 09:00")
        #expect(GoWords.inSentence(now.addingTimeInterval(86_400), now: now) == "tomorrow at 09:00")
        let jubilee = T.bakerloo.legs[3]
        #expect(GoWords.service(jubilee) == "the Jubilee line")
        #expect(GoWords.instruction("The destination is on your left", place: "Liverpool Street") == "Liverpool Street is on your left")
        #expect(GoWords.againstPlan(now, planned: now.addingTimeInterval(120)) == "2 min early")
        #expect(GoWords.againstPlan(now, planned: now) == "on time")
    }
}
