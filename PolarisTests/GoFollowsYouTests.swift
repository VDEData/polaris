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

    /// The sample Bakerloo trip, as a planner that walks you between platforms gives it (Transitous
    /// does, at Farringdon, Bank and London Bridge in its recorded answer). TfL gives an in-station
    /// change no walk at all, so a walk in a TfL journey is between two stations.
    static var bakerloo: Journey {
        var journey = T.bakerloo
        journey.sources = [SourceTag(provider: .transitous, variant: "Fastest")]
        return journey
    }

    /// A clock the test moves by hand, for a trip built without `LiveTripTests.Drive`.
    @MainActor final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    // MARK: Live times

    /// Started after the planned Bakerloo left, seen once on the platform, then nothing new from
    /// the phone (standing still, so no fresh fix). The trip is timed from a train you can still
    /// catch, never one that has gone: the arrival is one you can make.
    @Test func arrivalComesFromATrainYouCanStillCatch() {
        let journey = Self.bakerloo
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

    /// At the stop with no departure board (no signal underground, or none for that stop), after
    /// the planned train has gone. The next one is a guess: no sooner than the next whole minute,
    /// so the trip and the Lock Screen move at most once a minute, never with each two-second look,
    /// and the Lock Screen gives the arrival, not a countdown to a departure nobody knows. Ten
    /// minutes on it's still an arrival you could make, not one already past.
    @Test func aStalledRideWithNoBoardMovesAtMostOnceAMinute() async {
        let journey = Self.bakerloo
        let planner = R.Planner([])
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: [:], fix: T.paddington, search: planner.search)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:43:10")
        #expect(trip.phase == .waiting && trip.gone?.departure == Self.at("06:41:00"))
        let state = trip.activityState()
        let eta = trip.eta
        let header = trip.headerTitle
        let schedules = drive.alerts.schedules
        drive.tick("06:43:12")
        drive.tick("06:43:14")
        #expect(trip.activityState() == state)
        #expect(trip.eta == eta && trip.headerTitle == header)
        #expect(drive.alerts.schedules == schedules)
        #expect(Self.headline(trip) == "Next Bakerloo")
        #expect(state.countdownLabel == "Arrive" && state.countdownTo == state.arrival)

        drive.tick("06:53:10")
        #expect(trip.eta > drive.clock)
        #expect(trip.activityState().arrival > state.arrival)
        #expect(!trip.headerDetail.contains("Due now"))
        await trip.replanTask?.value
        #expect(planner.queries.isEmpty)
    }

    // MARK: Before boarding

    /// Walking to the first ride: one card (will you make it), the step is "I'm on the
    /// Bakerloo", never "I've got off".
    @Test func walkingToTheFirstRide() throws {
        let journey = Self.bakerloo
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
        let journey = Self.bakerloo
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
        let journey = Self.bakerloo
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
        let journey = Self.bakerloo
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
        let journey = Self.bakerloo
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

    /// On the 06:41 as it goes: a fix from the platform ten seconds after its time, then the tunnel.
    /// Inside its minute's grace that's no miss: Go asks, sends no search on the guess, and "I'm on
    /// it" is the 06:41.
    @Test func aFixInTheDepartingMinuteIsNotAMiss() async throws {
        let journey = R.toIsland
        let planner = R.Planner([])
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: R.boards(journey), fix: T.paddington, search: planner.search)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:41:10", at: T.paddington)
        drive.tick("06:43:00")
        await trip.replanTask?.value
        #expect(trip.gone?.departure == Self.at("06:41:00"))
        #expect(!trip.missedSeen && !trip.missedRide)
        #expect(trip.card?.title == "Did you get on the 06:41?")
        #expect(planner.queries.isEmpty)
        drive.clock = Self.at("06:50:00")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.yourDeparture?.expected == Self.at("06:41:00"))
    }

    /// Seen on the platform a minute and a half after the 06:41's time, so missed; then "I'm on it"
    /// ten seconds later. Only saying "I missed it" rules a train out: the tap takes the train nearest
    /// it, here the 06:41, held at the platform.
    @Test func onItAfterASeenMissTakesTheTrainNearestTheTap() {
        let journey = Self.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:42:30", at: T.paddington)
        #expect(trip.missedSeen && trip.card?.title == "Missed the 06:41 Bakerloo")
        drive.clock = Self.at("06:42:40")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.yourDeparture?.expected == Self.at("06:41:00"))
    }

    /// "I missed it", then "I'm on the Bakerloo" moments later: not the one you said you missed,
    /// though it's the nearest.
    @Test func onItAfterSayingMissedIsALaterTrain() {
        let journey = Self.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:42:02")
        #expect(trip.card?.title == "Did you get on the 06:41?")
        drive.clock = Self.at("06:42:05")
        trip.missedIt()
        drive.clock = Self.at("06:42:10")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.yourDeparture?.expected == Self.at("06:44:00"))
    }

    /// Missed one (seen), then the next leaves with nothing new from the phone: Go asks about that
    /// one, and the card, the step, the Lock Screen and the tap all agree on it.
    @Test func afterAMissTheNextOneIsAskedAboutTheSameWayEverywhere() throws {
        let journey = Self.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:43:00", at: T.paddington)
        #expect(trip.card?.title == "Missed the 06:41 Bakerloo")
        drive.tick("06:46:00")
        #expect(trip.gone?.departure == Self.at("06:44:00"))
        #expect(!trip.missedRide)
        let card = try #require(trip.card)
        #expect(card.title == "Did you get on the 06:44?")
        #expect(card.actions == [.boarded(journey.legs[1]), .missed])
        #expect(trip.manualStep == nil)
        #expect(trip.activityState().detail == "On the 06:44? Open Polaris to say")
        drive.clock = Self.at("06:46:10")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.yourDeparture?.expected == Self.at("06:44:00"))
    }

    /// No taps at all, and no fix underground: seen at Paddington, then next out at Canary Wharf,
    /// then at the door. Go follows from the fixes alone and arrives; it never offers "I've got
    /// off" to someone it hasn't seen get on.
    @Test func fixesAloneCarryTheTripThrough() {
        let journey = Self.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:30:00"), boards: T.bakerlooBoards(journey), fix: T.start)
        let trip = drive.trip!
        var steps: [LiveTrip.Step?] = []
        drive.tick("06:30:00", at: T.start)
        steps.append(trip.manualStep)
        drive.tick("06:39:00", at: T.paddington)
        #expect(trip.legIndex == 1)
        steps.append(trip.manualStep)
        drive.tick("06:43:00")
        steps.append(trip.manualStep)
        drive.tick("06:55:00")
        #expect(trip.legIndex == 1)
        steps.append(trip.manualStep)
        drive.tick("07:16:00", at: T.canaryWharf)
        #expect(trip.legIndex == 4 && trip.phase == .walking)
        steps.append(trip.manualStep)
        drive.tick("07:20:00", at: T.canadaSquare)
        #expect(trip.arrived)
        #expect(!steps.contains { if case .gotOff = $0 { true } else { false } })
    }

    /// A fix at a later station on the walk to the first one (a route that doubles back) isn't
    /// taken as having got there: that ride hasn't left yet.
    @Test func passingALaterStationEarlyIsNotGettingThere() {
        let journey = Self.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:30:00"), boards: T.bakerlooBoards(journey), fix: T.start)
        let trip = drive.trip!
        drive.tick("06:30:00", at: T.start)
        drive.tick("06:31:00", at: T.bakerStreet)
        #expect(trip.legIndex == 0)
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
        let journey = Self.bakerloo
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
        #expect(trip.activityState().title == "Change here for the Jubilee line")
        // A walk between two rides with different names, a kilometre apart, isn't a change.
        var apart = journey
        apart.legs[3].fromName = "Bond Street"
        apart.legs[3].path[0] = Coordinate(latitude: 51.5142, longitude: -0.1494)
        #expect(!T.Drive(apart, at: Self.at("06:38:00"), boards: [:], fix: nil).trip.isChange(at: 2))
    }

    /// Two stations of one name across a street, as TfL routed them for 10 December 2026: West
    /// Hampstead's Underground and Overground, 124 m apart, and Shadwell's DLR and Overground,
    /// 80 m apart, each a walk with street directions. TfL's parser drops "Underground Station"
    /// and "Rail Station", so the names match. TfL gives an in-station change no walk at all
    /// (Baker Street, Liverpool Street, Bank, Highbury & Islington), so a walk between two TfL
    /// rides is a walk: its directions, not "Change here".
    @Test func separateStationsOfOneNameAreAWalk() throws {
        let journeys = try TfLProvider.parse(ProviderParsingTests.fixture("tfl-journeys-separate-stations"), variant: "Fastest")
        #expect(journeys.map { $0.legs[1].fromName } == ["West Hampstead", "Shadwell"])
        for journey in journeys {
            #expect(journey.legs.map(\.mode.isTransit) == [true, false, true])
            #expect(journey.legs[0].toName == journey.legs[2].fromName)
            let drive = T.Drive(journey, at: journey.departure, boards: [:], fix: nil)
            #expect(!drive.trip.isChange(at: 1))
            drive.trip.select(1)
            #expect(drive.trip.phase == .walking)
            #expect(Self.headline(drive.trip) == "Walk to \(journey.legs[2].fromName)")
        }
    }

    /// Late onto the change, the trip's timing and "will you make it" are one card: "Running
    /// late" folded into the connection, not a second card that seems to argue with it.
    @Test func lateAtAChangeIsOneCard() throws {
        let journey = Self.bakerloo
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

    /// From a planner that walks you between platforms: two stations of one name a street apart
    /// aren't a change (TfL's brackets tell them apart, as do "Underground Station" and "Rail
    /// Station" where a name keeps them, however close); one station's lines by different names a
    /// short way apart are; nor is a bus.
    @Test func whatCountsAsAChangeInsideAStation() {
        let edgwareBakerloo = Coordinate(latitude: 51.5200, longitude: -0.1700)
        let edgwareCircle = Coordinate(latitude: 51.5203, longitude: -0.1724)
        let central = Coordinate(latitude: 51.5178, longitude: -0.0823)
        let elizabeth = Coordinate(latitude: 51.5185, longitude: -0.0805)
        let t = Self.at("08:00:00")
        func trip(_ legs: [Leg]) -> LiveTrip {
            T.Drive(Journey(departure: t, arrival: t.addingTimeInterval(3600), legs: legs, sources: [SourceTag(provider: .transitous, variant: "Fastest")]),
                    at: t, boards: [:], fix: nil).trip
        }
        let edgware = trip([
            Leg(mode: .tube, line: "Bakerloo", fromName: "Paddington", toName: "Edgware Road (Bakerloo) Underground Station",
                departure: t, arrival: t.addingTimeInterval(120), path: [T.paddington, edgwareBakerloo]),
            Leg(mode: .walk, fromName: "Edgware Road (Bakerloo) Underground Station", toName: "Edgware Road (Circle Line) Underground Station",
                departure: t.addingTimeInterval(120), arrival: t.addingTimeInterval(420), path: [edgwareBakerloo, edgwareCircle]),
            Leg(mode: .tube, line: "Circle", fromName: "Edgware Road (Circle Line) Underground Station", toName: "Baker Street",
                departure: t.addingTimeInterval(600), arrival: t.addingTimeInterval(900), path: [edgwareCircle, T.bakerStreet]),
        ])
        #expect(!edgware.isChange(at: 1))
        let liverpoolStreet = trip([
            Leg(mode: .elizabeth, line: "Elizabeth", fromName: "Paddington", toName: "Liverpool Street",
                departure: t, arrival: t.addingTimeInterval(600), path: [T.paddington, elizabeth]),
            Leg(mode: .walk, fromName: "Liverpool Street", toName: "Liverpool Street",
                departure: t.addingTimeInterval(600), arrival: t.addingTimeInterval(900), path: [elizabeth, central]),
            Leg(mode: .tube, line: "Central", fromName: "Liverpool Street Underground Station", toName: "Bank",
                departure: t.addingTimeInterval(1000), arrival: t.addingTimeInterval(1200), path: [central, T.bakerStreet]),
        ])
        #expect(liverpoolStreet.isChange(at: 1))
        // Shadwell's DLR and Overground stations, 80 m apart (TfL's stops), by their full names.
        let shadwellDLR = Coordinate(latitude: 51.5116728, longitude: -0.0558884)
        let shadwellRail = Coordinate(latitude: 51.5113083, longitude: -0.0568885)
        let shadwell = trip([
            Leg(mode: .dlr, line: "DLR", fromName: "Limehouse DLR Station", toName: "Shadwell DLR Station",
                departure: t, arrival: t.addingTimeInterval(180), path: [R.heronQuays, shadwellDLR]),
            Leg(mode: .walk, fromName: "Shadwell DLR Station", toName: "Shadwell Rail Station",
                departure: t.addingTimeInterval(180), arrival: t.addingTimeInterval(540), path: [shadwellDLR, shadwellRail]),
            Leg(mode: .overground, line: "Windrush", fromName: "Shadwell Rail Station", toName: "Wapping Rail Station",
                departure: t.addingTimeInterval(600), arrival: t.addingTimeInterval(660), path: [shadwellRail, T.canaryWharf]),
        ])
        #expect(!shadwell.isChange(at: 1))
        let toTheBus = trip([
            Leg(mode: .tube, line: "Jubilee", fromName: "Baker Street", toName: "Canary Wharf",
                departure: t, arrival: t.addingTimeInterval(600), path: [T.bakerStreet, T.canaryWharf]),
            Leg(mode: .walk, fromName: "Canary Wharf", toName: "Canary Wharf Station",
                departure: t.addingTimeInterval(600), arrival: t.addingTimeInterval(720), path: [T.canaryWharf, R.busStop]),
            Leg(mode: .bus, line: "277", fromName: "Canary Wharf Station", toName: "Crossharbour",
                departure: t.addingTimeInterval(900), arrival: t.addingTimeInterval(1500), path: [R.busStop, R.crossharbour]),
        ])
        #expect(!toTheBus.isChange(at: 1))
    }

    // MARK: Go pressed late

    /// The bus journey (walk to B by 10:05, the 25 at 10:07 as it's running, then every eight
    /// minutes) with Go pressed `seconds` after ten, before there's a fix.
    static func startedLate(_ seconds: TimeInterval) -> (T.Drive, Journey) {
        let journey = T.busJourney(startingAt: T.t0)
        let board = GoBusTests.board([GoBusTests.bus("tfl-X", at: 420), GoBusTests.bus("tfl-Y", at: 900)], planned: "tfl-X")
        let drive = T.Drive(journey, at: GoBusTests.after(seconds), boards: [journey.legs[1].id: board], fix: nil)
        GoBusTests.tick(drive, seconds)
        return (drive, journey)
    }

    /// Still at home a minute after the walk should have ended: the clock opens Go at the stop, and
    /// the first fix puts it back on the walk, saying whether you'll make the bus.
    @Test func pressedLateAtHomeGivesTheWalk() throws {
        let (drive, _) = Self.startedLate(330)
        let trip = drive.trip!
        #expect(trip.legIndex == 1, "by the clock alone, until there's a fix")
        GoBusTests.tick(drive, 334, at: T.a)
        #expect(trip.legIndex == 0 && trip.phase == .walking)
        #expect(Self.headline(trip) == "Walk to B")
        #expect(trip.card?.title.hasPrefix("Run for the \(GoBusTests.after(420).clock) 25") == true, "280 m in 86 seconds")
        GoBusTests.tick(drive, 364, at: T.a)
        #expect(trip.card?.title.hasPrefix("At this pace you'll miss the \(GoBusTests.after(420).clock) 25") == true)
        #expect(trip.gone == nil)
        // It goes, and the next is the one to walk for: no question about a bus you were never at.
        GoBusTests.tick(drive, 485, at: T.a)
        #expect(trip.legIndex == 0 && trip.gone == nil)
        #expect(trip.nextRideDeparture == GoBusTests.after(900))
    }

    /// Later still, the clock is on the last walk: from home, it's the first one.
    @Test func pressedVeryLateAtHomeGivesTheFirstWalk() {
        let (drive, _) = Self.startedLate(950)
        #expect(drive.trip.legIndex == 2)
        GoBusTests.tick(drive, 954, at: T.a)
        #expect(drive.trip.legIndex == 0)
    }

    /// Only from home: at the stop, along the bus's road, somewhere else altogether, or with a fix
    /// too rough to say, Go stays where the clock put it.
    @Test func pressedLateElsewhereStaysPut() {
        let elsewhere = Coordinate(latitude: T.a.latitude + 0.01, longitude: T.a.longitude)
        for place in [T.b, T.alongRide(600), elsewhere] {
            let (drive, _) = Self.startedLate(330)
            GoBusTests.tick(drive, 334, at: place)
            #expect(drive.trip.legIndex == 1)
            // The first good fix has had its say.
            GoBusTests.tick(drive, 340, at: T.a)
            #expect(drive.trip.legIndex == 1)
        }
        let (rough, _) = Self.startedLate(330)
        rough.clock = GoBusTests.after(334)
        rough.fix = LiveTrip.Fix(coordinate: T.a, at: rough.clock, accuracy: 90)
        rough.trip.refresh()
        #expect(rough.trip.legIndex == 1)
        GoBusTests.tick(rough, 338, at: T.a)
        #expect(rough.trip.legIndex == 0, "the first good one decides")
    }

    /// Nor once you've said where you are, or minutes later.
    @Test func whatYouSaidOutlastsTheFirstFix() {
        let (tapped, journey) = Self.startedLate(330)
        tapped.trip.take(.boarded(journey.legs[1]))
        GoBusTests.tick(tapped, 334, at: T.a)
        #expect(tapped.trip.legIndex == 1 && tapped.trip.boarded)
        let (chosen, _) = Self.startedLate(950)
        chosen.trip.select(1)
        GoBusTests.tick(chosen, 954, at: T.a)
        #expect(chosen.trip.legIndex == 1)
        let (later, _) = Self.startedLate(330)
        GoBusTests.tick(later, 460, at: T.a)
        #expect(later.trip.legIndex == 1)
    }

    // MARK: Walking directions

    /// The walk asked for with no signal (Go ended a Tube ride by the clock, still underground):
    /// the source's own line stands in, with no turns, and Go asks again every half minute until
    /// there are some, while there's a way to ask.
    @Test func directionsThatFailComeBack() async {
        let journey = T.busJourney(startingAt: T.t0)
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a), destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
        var clock = T.t0, online = false, asked = 0
        let turns = WalkRoute(path: [T.a, T.b], steps: [.init(instruction: "", distance: 40), .init(instruction: "Turn left onto Euston Road", distance: 237)],
                              distance: 277, expectedTime: 200)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            clock: { clock }, fix: { LiveTrip.Fix(coordinate: T.a, at: clock, accuracy: 10) }, boards: { _ in nil }, loadBoard: { _ in },
                            routeWalk: { _, _ in
                                asked += 1
                                return online ? turns : nil
                            }, alerts: T.RecordedAlerts(), isOnline: { online })
        func tick(_ seconds: TimeInterval) async {
            clock = GoBusTests.after(seconds)
            trip.refresh()
            for _ in 0..<20 { await Task.yield() }
        }
        await tick(0)
        #expect(asked == 1 && trip.guidance?.instruction == nil)
        // No signal: nothing to ask with.
        await tick(40)
        #expect(asked == 1)
        online = true
        await tick(42)
        #expect(asked == 2)
        #expect(trip.guidance?.instruction == "Turn left onto Euston Road")
        // Got them: not asked for again while you're on the way.
        await tick(80)
        await tick(120)
        #expect(asked == 2)
    }

    /// Where the walk can't be routed at all, it's asked for each half minute, not each look; and a
    /// change inside a station, which shows no directions, isn't asked about again.
    @Test func directionsAreNotAskedForTooOften() async {
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a), destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
        var clock = T.t0, asked = 0
        func trip(_ journey: Journey, at place: Coordinate) -> LiveTrip {
            LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                     clock: { clock }, fix: { LiveTrip.Fix(coordinate: place, at: clock, accuracy: 10) }, boards: { _ in nil }, loadBoard: { _ in },
                     routeWalk: { _, _ in
                         asked += 1
                         return nil
                     }, alerts: T.RecordedAlerts(), isOnline: { true })
        }
        func run(_ trip: LiveTrip, from start: Date) async {
            for second in stride(from: 0.0, through: 100, by: 2) {
                clock = start.addingTimeInterval(second)
                trip.refresh()
                for _ in 0..<10 { await Task.yield() }
            }
        }
        let street = trip(T.busJourney(startingAt: T.t0), at: T.a)
        await run(street, from: T.t0)
        #expect(asked == 4, "at 0, 32, 64 and 96 seconds")

        var change = Self.bakerloo
        change.sources = [SourceTag(provider: .transitous, variant: "Fastest")]
        clock = Self.at("06:49:10")
        asked = 0
        let platform = trip(change, at: T.bakerStreet)
        #expect(platform.isChange(at: platform.legIndex))
        await run(platform, from: Self.at("06:49:10"))
        #expect(asked <= 1)
    }

    // MARK: Station names

    /// The banner and the Lock Screen leave off what kind of station it is, which is there to match
    /// names by, not to read across the street.
    @Test func stationsGoByTheirShortNames() {
        var journey = Self.bakerloo
        journey.legs[1].fromName = "Paddington Underground Station"
        journey.legs[1].toName = "Baker Street Underground Station"
        let drive = T.Drive(journey, at: Self.at("06:30:00"), boards: T.bakerlooBoards(journey), fix: T.start)
        let trip = drive.trip!
        drive.tick("06:30:00", at: T.start)
        #expect(Self.headline(trip) == "Walk to Paddington")
        #expect(trip.activityState().title == "Walk to Paddington")
        drive.tick("06:38:00", at: T.paddington)
        #expect(trip.activityState().title == "Bakerloo from Paddington")
        drive.clock = Self.at("06:41:00")
        trip.take(.boarded(journey.legs[1]))
        #expect(Self.headline(trip) == "Get off at Baker Street")
        #expect(trip.activityState().title == "Bakerloo to Baker Street")
        #expect(trip.activityState().detail == "On the 06:41, get off at Baker Street")
    }

    // MARK: Arrived

    /// At One Canada Square: arrived, said once, with Done. Nothing more is alerted, and the Lock
    /// Screen says the same.
    @Test func arrivingEndsTheTrip() {
        let journey = Self.bakerloo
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
        #expect(trip.headerDetail == "One Canada Square · 1\u{00A0}min early")
        #expect(trip.card == nil)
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

    /// The sample trip ridden as planned, at One Canada Square at `time`. The drive is kept, as the
    /// trip's clock is its.
    static func arrived(at time: String) -> T.Drive {
        let journey = Self.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        drive.tick("06:38:00", at: T.paddington)
        drive.clock = Self.at("06:40:30")
        drive.trip.take(.boarded(journey.legs[1]))
        drive.tick("06:49:30", at: T.bakerStreet)
        drive.clock = Self.at("06:54:50")
        drive.trip.take(.boarded(journey.legs[3]))
        drive.tick("07:15:10", at: T.canaryWharf)
        drive.tick(time, at: T.canadaSquare)
        return drive
    }

    /// Early or late is said from the minutes on screen, the same in the header, the banner and on
    /// the Lock Screen: in at 07:20:40 for the 07:20 shows "07:20", so it's on time, not "1 min
    /// late"; in at 07:19:40 shows "07:19", a minute early.
    @Test func earlyOrLateIsSaidFromTheMinuteShown() {
        for (time, shown, words) in [("07:20:40", "07:20", "on time"), ("07:19:40", "07:19", "1 min early")] {
            let drive = Self.arrived(at: time)
            let trip = drive.trip!
            #expect(trip.arrived)
            #expect(trip.headerTitle == "Arrived \(shown)")
            #expect(trip.headerDetail == GoWords.keepingUnits("One Canada Square · \(words)"))
            #expect(trip.banner.then == "\(shown), \(words)")
            #expect(trip.activityState().detail == "\(shown), \(words)")
        }
    }

    /// "N min to go" from the clock and the arrival as they're shown, as early or late is: at
    /// 06:43:40 beside "Arrive 07:24" that's 41 (06:43 to 07:24), not the 40 min 20 s left. And
    /// either side of the next minute, where the guessed departure moves.
    @Test func minutesToGoAreSaidFromTheMinutesShown() throws {
        let journey = Self.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: [:], fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        for time in ["06:43:40", "06:43:59", "06:44:01"] {
            drive.tick(time)
            // On the minute, so the seconds left and the minutes shown part.
            #expect(trip.eta.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) == 0)
            let arrive = try #require(trip.headerTitle.split(separator: " ").last.map(String.init))
            #expect(trip.headerTitle == "Arrive \(arrive)")
            let minutes = Int(Self.at(arrive + ":00").timeIntervalSince(Self.at(time.prefix(5) + ":00")) / 60)
            #expect(trip.headerDetail == GoWords.keepingUnits("One Canada Square · \(minutes) min to go"), "\(time)")
        }
    }

    /// On board, "in 4 min, at 06:49" from the minutes shown too, at 40 seconds past.
    @Test func minutesToGetOffAreSaidFromTheMinutesShown() {
        let journey = Self.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:41:30")
        trip.take(.boarded(journey.legs[1]))
        drive.tick("06:44:40")
        #expect(trip.phase == .riding)
        let arrival = trip.rideArrival
        #expect(arrival.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) == 0)
        let minutes = Int(arrival.timeIntervalSince(Self.at("06:44:00")) / 60)
        #expect(trip.banner.detail.lowercased().hasSuffix("in \(minutes) min, at \(arrival.clock)"), "\(trip.banner.detail)")
    }

    /// "I'm here" near the end of the last walk, where the fix won't settle on the pin; not
    /// further off, nor with no fix to go on.
    @Test func imHereArrives() {
        let journey = Self.bakerloo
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
        #expect(trip.arrived && trip.phase == .arrived)
    }

    // MARK: Set for later

    /// Go started the evening before: the day and time ("Tomorrow 06:41"), never "1,216 min",
    /// and when to leave on the card.
    @Test func aTripForTomorrowSaysTheDay() throws {
        let journey = Self.bakerloo
        let evening = try #require(Time.iso("2026-11-15T21:30:00Z"))
        let drive = T.Drive(journey, at: evening, boards: [:], fix: T.start)
        let trip = drive.trip!
        #expect(trip.isUpcoming && trip.phase == .upcoming)
        #expect(Self.headline(trip) == "Tomorrow 06:41")
        #expect(trip.banner.detail == "Bakerloo leaves towards Elephant & Castle, \(Self.platform3)")
        #expect(trip.headerTitle == "Arrive tomorrow 07:20")
        #expect(trip.headerDetail == "One Canada Square · 46\u{00A0}min journey")
        let card = try #require(trip.card)
        #expect(card.title == "Leave tomorrow at 06:34")
        #expect(card.detail == "Walk 5 min to Paddington for the 06:41 Bakerloo.")
        #expect(trip.manualStep == nil && !trip.canFindFaster)
        // The Lock Screen: the day over the time, not a timer of hours.
        let state = trip.activityState()
        #expect(state.countdownLabel == "Tomorrow")
        #expect(state.countdownTo == Self.at("06:41:00"))
    }

    /// Go started the evening before doesn't follow you all night: no location and no Live Activity
    /// (the system ends one after eight hours, before the trip), only the alert to leave. An hour
    /// before the first ride it starts both.
    @Test func aTripForTomorrowWaitsToFollowYou() throws {
        let journey = Self.bakerloo
        let clock = Clock(try #require(Time.iso("2026-11-15T21:30:00Z")))
        let location = LocationService()
        let activity = TripRestoreTests.RecordedActivity()
        let alerts = T.RecordedAlerts()
        let query = JourneyQuery(origin: Place(name: "Norfolk Square", coordinate: T.start),
                                 destination: Place(name: "One Canada Square", coordinate: T.canadaSquare), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: location, departures: DepartureStore(),
                            clock: { clock.now }, fix: { LiveTrip.Fix(coordinate: T.start, at: clock.now) },
                            boards: { _ in nil }, loadBoard: { _ in }, routeWalk: { _, _ in nil }, alerts: alerts,
                            isOnline: { true }, activity: activity)
        trip.start()
        defer { trip.stop() }
        #expect(trip.isUpcoming)
        #expect(!location.isTracking)
        #expect(activity.starts.isEmpty && activity.updates == 0)
        #expect(alerts.time("leave") == Self.at("06:33:00"))
        clock.now = Self.at("05:30:00")
        trip.refresh()
        #expect(!location.isTracking && activity.starts.isEmpty)
        // An hour before the 06:41.
        clock.now = Self.at("05:41:30")
        trip.refresh()
        #expect(!trip.isUpcoming)
        #expect(location.isTracking)
        #expect(activity.starts == [false])
    }

    // MARK: Words

    @Test func daysAndServicesAreSaidAsPeopleSayThem() throws {
        let now = try #require(Time.iso("2026-11-16T09:00:00Z"))
        #expect(GoWords.day(now.addingTimeInterval(3600), now: now) == nil)
        #expect(GoWords.when(now.addingTimeInterval(3600), now: now) == "Today 10:00")
        #expect(GoWords.when(now.addingTimeInterval(86_400), now: now) == "Tomorrow 09:00")
        #expect(GoWords.inSentence(now.addingTimeInterval(86_400), now: now) == "tomorrow at 09:00")
        let jubilee = Self.bakerloo.legs[3]
        #expect(GoWords.service(jubilee) == "the Jubilee line")
        #expect(GoWords.instruction("The destination is on your left", place: "Liverpool Street") == "Liverpool Street is on your left")
        #expect(GoWords.keepingUnits("50 min to go · 170 m walk · 1.2 km") == "50\u{00A0}min to go · 170\u{00A0}m walk · 1.2\u{00A0}km")
        #expect(GoWords.againstPlan(now, planned: now.addingTimeInterval(120)) == "2 min early")
        #expect(GoWords.againstPlan(now, planned: now) == "on time")
    }
}
