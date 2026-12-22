import Foundation
import Testing
@testable import Polaris

/// A line shut while you're on the way to it: Go asks TfL as things happen, never on a timer, says
/// so before you're at the station, and looks for another way.
@MainActor
struct GoLineStatusTests {
    typealias T = LiveTripTests
    typealias R = ReplanTests
    static func at(_ clock: String) -> Date { T.at(clock) }

    /// TfL's status by hand, and how often it was asked for.
    @MainActor final class Lines {
        var asked = 0
        var status: NetworkStatus?
        init(_ status: NetworkStatus?) { self.status = status }
        var source: @MainActor () async -> NetworkStatus? {
            { [self] in
                asked += 1
                return status
            }
        }
    }

    static let good = NetworkStatus(lines: [], stops: [])
    static let jubileeShut = NetworkStatus(lines: [.init(name: "Jubilee", key: "jubilee", severity: 2, summary: "Suspended",
                                                         reason: "Jubilee Line: No service while we fix a signal failure at Green Park. Tickets are being accepted on buses.",
                                                         isNationalRail: false, periods: [])], stops: [])

    /// From Baker Street without the Jubilee: slower than the plan, but it runs.
    static let byBus = R.candidate([(mode: .bus, line: "30", from: "Baker Street", to: "Canary Wharf", leaves: "06:55:00", arrives: "07:40:00")],
                                   start: "06:50:00", end: "07:45:00")

    static func drive(_ lines: Lines, on journey: Journey = GoFollowsYouTests.bakerloo, planner: R.Planner? = nil) -> T.Drive {
        let drive = T.Drive(journey, at: at("06:36:00"), boards: T.bakerlooBoards(journey), fix: T.start, search: planner?.search)
        drive.trip.lineStatus = lines.source
        drive.tick("06:36:00", at: T.start)
        return drive
    }

    static func board(_ drive: T.Drive, _ time: String = "06:41:10") async {
        drive.tick("06:39:00", at: T.paddington)
        drive.clock = at(time)
        drive.trip.take(.boarded(drive.trip.journey.legs[1]))
        await settle(drive)
    }

    static func settle(_ drive: T.Drive) async {
        await drive.trip.lineTask?.value
        await drive.trip.replanTask?.value
    }

    // MARK: When it's asked

    /// On getting on, and on the way to a change, while a line TfL reports on is still ahead. Not on
    /// the first walk (the search has just asked), not by the clock, and not on the last ride.
    @Test func linesAreAskedAboutAsThingsHappen() async {
        let lines = Lines(Self.good)
        let drive = Self.drive(lines)
        await Self.settle(drive)
        #expect(lines.asked == 0)
        await Self.board(drive)
        #expect(lines.asked == 1)
        for time in ["06:42:00", "06:44:00", "06:46:00"] {
            drive.tick(time)
            await Self.settle(drive)
        }
        #expect(lines.asked == 1)
        drive.tick("06:49:30")
        await Self.settle(drive)
        #expect(drive.trip.legIndex == 2 && lines.asked == 2)
        drive.clock = Self.at("06:55:10")
        drive.trip.take(.boarded(drive.trip.journey.legs[3]))
        await Self.settle(drive)
        #expect(lines.asked == 2)
        #expect(drive.trip.card == nil)
    }

    /// Underground there's no way to ask: it goes once there is one.
    @Test func withNoSignalItWaits() async {
        let lines = Lines(Self.good)
        let drive = Self.drive(lines)
        drive.online = false
        await Self.board(drive)
        #expect(lines.asked == 0)
        drive.online = true
        drive.tick("06:44:00")
        await Self.settle(drive)
        #expect(lines.asked == 1)
        // No answer isn't asked for again and again.
        let silent = Lines(nil)
        let other = Self.drive(silent)
        await Self.board(other)
        other.tick("06:42:00")
        await Self.settle(other)
        #expect(silent.asked == 1 && other.trip.card == nil)
    }

    // MARK: A line shut ahead

    /// Getting on the Bakerloo with the Jubilee just shut: Go says so, marks the ride, and offers
    /// the way that runs though it gets there later than the timetable the trip had.
    @Test func aLineShutAheadIsSaidAndAnotherWayOffered() async throws {
        let planner = R.Planner([Self.byBus])
        let drive = Self.drive(Lines(Self.jubileeShut), planner: planner)
        await Self.board(drive)
        let trip = drive.trip!
        #expect(trip.card?.title == "Jubilee: suspended")
        #expect(trip.card?.detail == "No service while we fix a signal failure at Green Park.")
        #expect(trip.journey.notices.map(\.leg) == [trip.journey.legs[3].id])
        #expect(planner.queries.count == 1)
        let offer = try #require(trip.offer)
        #expect(offer.gain < 0)
        #expect(trip.offerMessage?.title == "Another way from Baker Street")
        #expect(trip.offerMessage?.detail == "Jubilee: suspended. Take the 30 to Canary Wharf: arrive 07:45.")
        #expect(trip.offerMessage?.compact == "New way · 07:45")
        drive.tick("06:43:00")
        await Self.settle(drive)
        #expect(trip.offer != nil && planner.queries.count == 1)

        trip.acceptOffer()
        #expect(trip.journey.legs.last?.line == "30" && trip.eta == Self.at("07:40:00"))
        #expect(trip.card == nil)
    }

    /// With no way round it, the word still stands, and isn't searched for again.
    @Test func withNoOtherWayItIsStillSaid() async {
        let planner = R.Planner([])
        let drive = Self.drive(Lines(Self.jubileeShut), planner: planner)
        await Self.board(drive)
        drive.tick("06:49:30")
        await Self.settle(drive)
        let trip = drive.trip!
        #expect(trip.legIndex == 2)
        // Ahead of "4 min to spare" for a train that isn't coming.
        #expect(trip.card?.title == "Jubilee: suspended")
        #expect(trip.offer == nil && planner.queries.count == 1)
    }

    /// Shut when you chose the route: you've seen that, so it's no news and no reason to search.
    @Test func aLineYouKnewWasShutIsNoNews() async {
        var journey = GoFollowsYouTests.bakerloo
        journey.notices = Self.jubileeShut.notices(for: journey)
        #expect(journey.notices.count == 1)
        let planner = R.Planner([Self.byBus])
        let drive = Self.drive(Lines(Self.jubileeShut), on: journey, planner: planner)
        await Self.board(drive)
        #expect(drive.trip.card == nil)
        #expect(planner.queries.isEmpty)
        #expect(drive.trip.journey.notices.count == 1)
    }

    /// Running again by the time you change: the word goes, and the offer with it.
    @Test func aLineRunningAgainTakesItBack() async {
        let lines = Lines(Self.jubileeShut)
        let drive = Self.drive(lines, planner: R.Planner([Self.byBus]))
        await Self.board(drive)
        #expect(drive.trip.offer != nil)
        lines.status = Self.good
        drive.tick("06:49:30")
        await Self.settle(drive)
        #expect(drive.trip.legIndex == 2)
        #expect(drive.trip.offer == nil && drive.alerts.offered == nil)
        #expect(drive.trip.card?.title != "Jubilee: suspended" && drive.trip.journey.notices.isEmpty)
    }

    /// It outlasts an Undo of the step that asked, and Polaris being closed.
    @Test func itOutlastsUndoAndARelaunch() async throws {
        let drive = Self.drive(Lines(Self.jubileeShut))
        await Self.board(drive)
        let data = try JSONEncoder().encode(drive.trip.saved)
        let saved = try JSONDecoder().decode(SavedTrip.self, from: data)
        let again = LiveTrip(resuming: saved, location: LocationService(), departures: DepartureStore(), clock: { Self.at("06:42:00") },
                             fix: { nil }, boards: { _ in nil }, loadBoard: { _ in }, routeWalk: { _, _ in nil }, alerts: T.RecordedAlerts())
        #expect(again.card?.title == "Jubilee: suspended")
        drive.trip.undo()
        #expect(drive.trip.phase == .waiting && drive.trip.card?.title == "Jubilee: suspended")
        #expect(drive.trip.journey.notices.count == 1)
    }

    /// End tapped with TfL's answer, or Settings', still on its way: the trip stays ended. Nothing is
    /// followed, alerted or kept for the next launch.
    @Test func anAnswerAfterEndStartsNothingAgain() async {
        let journey = GoFollowsYouTests.bakerloo
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.start), destination: Place(name: "End", coordinate: T.canaryWharf), time: .leaveNow)
        let alerts = T.RecordedAlerts(), activity = TripRestoreTests.RecordedActivity()
        let url = FileManager.default.temporaryDirectory.appending(path: "go-ended-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var clock = Self.at("06:39:00")
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            clock: { clock }, fix: { nil }, boards: { _ in nil }, loadBoard: { _ in }, routeWalk: { _, _ in nil },
                            alerts: alerts, isOnline: { true }, activity: activity, store: TripStore(url: url))
        var answer: CheckedContinuation<NetworkStatus?, Never>?
        trip.lineStatus = { await withCheckedContinuation { answer = $0 } }
        trip.start()
        clock = Self.at("06:41:10")
        trip.take(.boarded(journey.legs[1]))
        while answer == nil { await Task.yield() }
        let task = trip.lineTask
        #expect(trip.following && FileManager.default.fileExists(atPath: url.path))

        trip.stop()
        let started = activity.starts
        answer?.resume(returning: Self.jubileeShut)
        await task?.value
        await trip.checkPermissions()
        #expect(!trip.following && activity.starts == started)
        #expect(alerts.pending.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(trip.shutOnTheWay.isEmpty)
    }

    // MARK: What it costs

    /// Two requests, within the budget for asking with no key; none where TfL is turned off.
    @Test func askingKeepsToTheBudget() async throws {
        let suite = "go-line-status-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, secrets: AlertStoreTests.Secrets(), builtIn: { _ in nil })
        var fetched = 0
        func source(_ budget: TfLRequestBudget) -> @MainActor () async -> NetworkStatus? {
            ReplanSearch.lineStatus(settings: settings, budget: budget, fetch: { _ in
                fetched += 1
                return Self.good
            })
        }
        let room = TfLRequestBudget(limit: 3)
        #expect(await source(room)() != nil)
        #expect(fetched == 1 && room.remaining(appKey: nil) == 1)
        // One left isn't enough for both halves.
        #expect(await source(room)() == nil)
        #expect(fetched == 1 && room.remaining(appKey: nil) == 1)
        settings.setEnabled(.tfl, false)
        #expect(await source(TfLRequestBudget(limit: 3))() == nil)
        #expect(fetched == 1)
    }
}
