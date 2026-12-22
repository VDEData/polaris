import Foundation
import Testing
@testable import Polaris

/// Offline journey-replay and regression tests for smart trip detection:
/// fresh GPS overriding timetable clock, slow London buses, stale underground fixes,
/// early alighting, overshooting, arrival dwell, multi-line identity, undo, and alerts.
@MainActor
struct SmartTripDetectionTests {
    typealias T = LiveTripTests
    typealias R = ReplanTests
    static func at(_ clock: String) -> Date { T.at(clock) }

    /// Captures both scheduled alerts and immediate proximity notifications.
    @MainActor final class RecordingAlerts: TripAlertScheduling {
        var pending: [TripAlert] = []
        var immediate: [TripAlert] = []
        var offered: Replan.Message?
        func schedule(_ alerts: [TripAlert]) { pending = alerts }
        func cancel() { pending = [] }
        func offer(_ message: Replan.Message?) { offered = message }
        func notifyNow(_ alert: TripAlert) { immediate.append(alert) }
    }

    @MainActor final class RecordingActivity: TripActivityDriving {
        var started: TripActivityAttributes.ContentState?
        var updates: [TripActivityAttributes.ContentState] = []
        var finished: TripActivityAttributes.ContentState?
        var ended = false
        func start(destination: String, state: TripActivityAttributes.ContentState, adopt: Bool) { started = state }
        func update(_ state: TripActivityAttributes.ContentState) { updates.append(state) }
        func finish(_ state: TripActivityAttributes.ContentState) { finished = state }
        func end() { ended = true }
    }

    // MARK: C1 — Fresh GPS overrides timetable clock on delayed rides

    @Test func delayedBusWithFreshGPSDoesNotEndByClock() {
        let journey = T.busJourney(startingAt: T.t0)
        // Fresh GPS places rider 900 m along the 1.8 km bus ride at/after planned arrival.
        let halfway = T.alongRide(900)
        #expect(TripProgress.advance(journey, from: 1, now: T.t0.addingTimeInterval(950),
                                     location: halfway, rideArrival: T.t0.addingTimeInterval(900),
                                     boarded: true, speed: 2.0, accuracy: 12) == 1)
        // Only once GPS is lost (underground) does the clock advance the ride.
        #expect(TripProgress.advance(journey, from: 1, now: T.t0.addingTimeInterval(950),
                                     location: nil, rideArrival: T.t0.addingTimeInterval(900),
                                     boarded: true) == 2)
    }

    @Test func cruisingPastStopAtHighSpeedDoesNotPrematurelyAlight() {
        let journey = T.busJourney(startingAt: T.t0)
        // Passing within 30 m of the stop at 10 m/s (bus hasn't slowed to stop).
        let nearEnd = T.alongRide(1780)
        #expect(TripProgress.advance(journey, from: 1, now: T.t0.addingTimeInterval(850),
                                     location: nearEnd, boarded: true, speed: 10.0, accuracy: 10) == 1)
        // Once the bus slows/stops at the stop, it completes the ride.
        #expect(TripProgress.advance(journey, from: 1, now: T.t0.addingTimeInterval(865),
                                     location: nearEnd, boarded: true, speed: 0.8, accuracy: 10) == 2)
    }

    @Test func shortOneStopBusRideStillAlightsCleanly() {
        // 100 m between boarding and alighting poles (less than 150 m).
        let start = T.b
        let end = T.alongRide(100)
        let shortBus = Leg(mode: .bus, line: "25", fromName: "Stop A", toName: "Stop B",
                           departure: T.t0, arrival: T.t0.addingTimeInterval(120), path: [start, end])
        #expect(TripProgress.atStartDistance(for: shortBus) < 50)
        #expect(TripProgress.finished(shortBus, now: T.t0.addingTimeInterval(90), location: end, boarded: true, speed: 0.5, accuracy: 8))
    }

    // MARK: H1 — Stale underground platform fix never pins the ride

    @Test func stalePlatformFixAfterBoardingDoesNotPinUndergroundTrain() {
        let journey = GoFollowsYouTests.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        // Final platform fix 10 s after 06:41 departure, then tunnel blackout.
        drive.tick("06:41:10", at: T.paddington)
        drive.tick("06:43:00")
        #expect(trip.gone?.departure == Self.at("06:41:00"))
        // At 06:45 (nearly 4 min since last fix) rider confirms boarding 06:41.
        drive.clock = Self.at("06:45:00")
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.boarded)
        // The 06:41:10 fix is > 45 s old, so it must NOT pin trustedPosition to Paddington.
        #expect(trip.trustedPosition == nil)
        #expect(trip.estimatedPosition != nil)
        // When due in at Baker Street (06:49), clock advances cleanly out of the Bakerloo.
        drive.tick("06:49:10")
        #expect(trip.legIndex == 2)
    }

    // MARK: H2 & H3 — Slow London bus, noisy GPS, dedup, and parallel corridor protection

    @Test func detectsSlowTrafficLondonBusWithoutFalsePositivesFromWalkersOrNoise() {
        let journey = T.busJourney(startingAt: T.t0)

        // 1. Crawling London bus at 2.4 m/s (8.6 km/h) over 110 s (264 m).
        var slowBus = BoardingDetector()
        var slowFound: Int?
        for second in stride(from: 0.0, through: 110, by: 5) {
            if let hit = slowBus.ride(journey, from: 0, coordinate: T.alongRide(80 + second * 2.4),
                                      at: T.t0.addingTimeInterval(second), speed: 2.4, course: 90, accuracy: 12) {
                slowFound = hit
                break
            }
        }
        #expect(slowFound == 1)

        // 2. Corroborated slow bus at 1.9 m/s with live TfL bus passing stop alongside.
        var corroborated = BoardingDetector()
        var corrFound: Int?
        for second in stride(from: 0.0, through: 60, by: 5) {
            if let hit = corroborated.ride(journey, from: 0, coordinate: T.alongRide(70 + second * 1.9),
                                           at: T.t0.addingTimeInterval(second), speed: 1.9, course: 90, accuracy: 12,
                                           corroboratedLeg: 1) {
                corrFound = hit
                break
            }
        }
        #expect(corrFound == 1)

        // 3. Noisy 80 m GPS jump does not trigger false boarding.
        var noisy = BoardingDetector()
        #expect(noisy.ride(journey, from: 0, coordinate: T.alongRide(120), at: T.t0, speed: 0.2, course: nil, accuracy: 80) == nil)
        #expect(noisy.ride(journey, from: 0, coordinate: T.alongRide(210), at: T.t0.addingTimeInterval(8), speed: 0.2, course: nil, accuracy: 80) == nil)

        // 4. Opposite direction movement (westbound, course 270° vs eastbound route 90°) is rejected.
        var wrongWay = BoardingDetector()
        for second in stride(from: 0.0, through: 16, by: 2) {
            #expect(wrongWay.ride(journey, from: 0, coordinate: T.alongRide(150 + second * 6),
                                  at: T.t0.addingTimeInterval(second), speed: 6.0, course: 270, accuracy: 10) == nil)
        }

        // 5. Repeated ticks with identical sensor timestamp are deduplicated.
        var dedup = BoardingDetector()
        #expect(dedup.ride(journey, from: 0, coordinate: T.alongRide(150), at: T.t0, speed: 6.0, course: 90, accuracy: 10) == nil)
        #expect(dedup.ride(journey, from: 0, coordinate: T.alongRide(260), at: T.t0, speed: 6.0, course: 90, accuracy: 10) == nil)
    }

    @Test func boardedMidRideDoesNotSkipOntoParallelLaterLeg() {
        // Two overlapping eastbound bus legs along the same corridor.
        let leg0 = Leg(mode: .walk, fromName: "A", toName: "B", departure: T.t0, arrival: T.t0.addingTimeInterval(60), path: [T.a, T.b])
        let bus1 = Leg(mode: .bus, line: "25", fromName: "B", toName: "C",
                       departure: T.t0.addingTimeInterval(60), arrival: T.t0.addingTimeInterval(660), path: [T.b, T.c])
        let bus2 = Leg(mode: .bus, line: "205", fromName: "B", toName: "C2",
                       departure: T.t0.addingTimeInterval(700), arrival: T.t0.addingTimeInterval(1200),
                       path: [T.b, T.alongRide(2500)])
        let journey = Journey(departure: T.t0, arrival: T.t0.addingTimeInterval(1200), legs: [leg0, bus1, bus2], sources: [])
        let drive = T.Drive(journey, at: T.t0.addingTimeInterval(65), boards: [:], fix: T.b)
        let trip = drive.trip!
        trip.take(.boarded(bus1))
        #expect(trip.legIndex == 1 && trip.boarded)

        // Riding bus1 steadily along the shared road (still > 1 km before bus1's end).
        for second in stride(from: 70.0, through: 110, by: 4) {
            drive.clock = T.t0.addingTimeInterval(second)
            drive.fix = LiveTrip.Fix(coordinate: T.alongRide(150 + (second - 70) * 8), at: drive.clock, speed: 8.0, course: 90, accuracy: 10)
            trip.refresh()
        }
        #expect(trip.legIndex == 1, "must not skip to parallel bus2 while mid-ride on bus1")
    }

    // MARK: Bus tight miss radius (traffic lights 90 m past stop)

    @Test func busWaitingAtLightsPastStopIsNotMarkedMissed() {
        let journey = T.busJourney(startingAt: T.t0)
        // 90 m down the road past stop B, 90 s after departure.
        let atLights = T.alongRide(90)
        #expect(!TripProgress.missed(journey.legs[1], now: T.t0.addingTimeInterval(390), location: atLights, speed: 0.5))
        // Standing right at the bus pole (15 m away) still counts as missed.
        let atPole = T.alongRide(15)
        #expect(TripProgress.missed(journey.legs[1], now: T.t0.addingTimeInterval(390), location: atPole, speed: 0.2))
    }

    // MARK: Early alighting & Overshoot detection

    @Test func earlyAlightingAdvancesToWalkAndCanBeUndone() {
        let journey = T.busJourney(startingAt: T.t0)
        let drive = T.Drive(journey, at: T.t0.addingTimeInterval(300), boards: [:], fix: T.b)
        let trip = drive.trip!
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.legIndex == 1 && trip.boarded)

        // Travel 400 m east along the bus route.
        drive.clock = T.t0.addingTimeInterval(360)
        drive.fix = LiveTrip.Fix(coordinate: T.alongRide(400), at: drive.clock, speed: 8.0, course: 90, accuracy: 10)
        trip.refresh()
        #expect(trip.legIndex == 1)

        // Step off early and walk ~140 m south off the bus corridor over 24 s.
        for step in 0...3 {
            drive.clock = T.t0.addingTimeInterval(400 + Double(step) * 8)
            let latOffset = -(115.0 + Double(step) * 10.0) / 110_540.0
            let coord = Coordinate(latitude: T.b.latitude + latOffset, longitude: T.alongRide(400).longitude)
            drive.fix = LiveTrip.Fix(coordinate: coord, at: drive.clock, speed: 1.3, course: 180, accuracy: 10)
            trip.refresh()
        }
        #expect(trip.legIndex == 2)
        #expect(trip.undoLabel != nil)
        // Undo puts rider cleanly back aboard the bus.
        trip.undo()
        #expect(trip.legIndex == 1 && trip.boarded)
    }

    @Test func overshootingStopSurfacesWarningCard() {
        let journey = T.busJourney(startingAt: T.t0)
        let drive = T.Drive(journey, at: T.t0.addingTimeInterval(300), boards: [:], fix: T.b)
        let trip = drive.trip!
        trip.take(.boarded(journey.legs[1]))

        // Pass right by stop C at cruising speed (10 m/s), then carry on 320 m past C.
        drive.clock = T.t0.addingTimeInterval(850)
        drive.fix = LiveTrip.Fix(coordinate: T.c, at: drive.clock, speed: 10.0, course: 90, accuracy: 10)
        trip.refresh()
        #expect(trip.legIndex == 1, "still cruising past stop, hasn't alighted")

        drive.clock = T.t0.addingTimeInterval(885)
        let pastEnd = Coordinate(latitude: T.c.latitude, longitude: T.c.longitude + 320 / (111_320 * cos(T.c.latitude * .pi / 180)))
        drive.fix = LiveTrip.Fix(coordinate: pastEnd, at: drive.clock, speed: 9.0, course: 90, accuracy: 10)
        trip.refresh()
        #expect(trip.overshotStop)
        #expect(trip.card?.title == "Passed C?")
        #expect(trip.card?.actions == [.gotOff(journey.legs[1]), .findWayFromHere])
    }

    // MARK: H8 — Final destination arrival dwell, speed/accuracy guards, & undo

    @Test func arrivalRequiresGoodFixAndSupportsBuildingEntranceDwell() {
        let journey = GoFollowsYouTests.bakerloo
        let drive = T.Drive(journey, at: Self.at("07:16:00"), boards: T.bakerlooBoards(journey), fix: T.canaryWharf)
        let trip = drive.trip!
        drive.tick("07:16:00", at: T.canaryWharf)
        #expect(trip.legIndex == 4 && !trip.arrived)

        // 1. Noisy 80 m fix right on top of destination does NOT prematurely end the trip.
        drive.clock = Self.at("07:16:30")
        drive.fix = LiveTrip.Fix(coordinate: T.canadaSquare, at: drive.clock, speed: 1.0, accuracy: 80)
        trip.refresh()
        #expect(!trip.arrived)

        // 2. Passing destination at 9 m/s in a vehicle does NOT falsely end the trip.
        drive.clock = Self.at("07:17:00")
        drive.fix = LiveTrip.Fix(coordinate: T.canadaSquare, at: drive.clock, speed: 9.0, accuracy: 10)
        trip.refresh()
        #expect(!trip.arrived)

        // 3. Standing still at a building entrance 65 m away for 35 s confirms arrival.
        let entrance = Coordinate(latitude: T.canadaSquare.latitude - 65 / 110_540, longitude: T.canadaSquare.longitude)
        for sec in stride(from: 0.0, through: 35, by: 7) {
            drive.clock = Self.at("07:18:00").addingTimeInterval(sec)
            drive.fix = LiveTrip.Fix(coordinate: entrance, at: drive.clock, speed: 0.2, accuracy: 12)
            trip.refresh()
        }
        #expect(trip.arrived && trip.phase == .arrived)
    }

    @Test func manualHereWorksIndoorsPastETAAndCanBeUndone() {
        let journey = GoFollowsYouTests.bakerloo
        let drive = T.Drive(journey, at: Self.at("07:20:00"), boards: T.bakerlooBoards(journey), fix: nil)
        let trip = drive.trip!
        drive.tick("07:20:00")
        #expect(trip.legIndex == 4)
        // Due to arrive with no GPS indoors: "I'm here" is offered.
        #expect(trip.manualStep == .here)
        trip.take(.here)
        #expect(trip.arrived)
        #expect(trip.undoLabel != nil)
        trip.undo()
        #expect(!trip.arrived && trip.legIndex == 4)
    }

    @Test func abandonedTripAutoEndsSilentlyLongPastArrival() {
        let journey = GoFollowsYouTests.bakerloo
        var clock = Self.at("07:16:00")
        let fix: LiveTrip.Fix? = LiveTrip.Fix(coordinate: T.canaryWharf, at: clock, speed: 0, accuracy: 10)
        let activity = RecordingActivity()
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.paddington),
                                 destination: Place(name: "One Canada Square", coordinate: T.canadaSquare), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            clock: { clock }, fix: { fix }, boards: { T.bakerlooBoards(journey)[$0.id] }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: RecordingAlerts(), isOnline: { true }, activity: activity)
        trip.refresh()
        #expect(trip.legIndex == 4 && !trip.arrived && !trip.abandoned)
        // Continuous 2-second ticks while stationary away from destination for 45 min auto-ends silently.
        for sec in stride(from: 2.0, through: 45 * 60, by: 2) {
            clock = Self.at("07:16:00").addingTimeInterval(sec)
            trip.refresh()
            if trip.abandoned { break }
        }
        #expect(trip.abandoned && !trip.arrived)
        #expect(activity.ended && activity.finished == nil)
        #expect(trip.headerTitle == "Journey ended")
    }

    // MARK: H6 & H7 — Explicit miss persistence, multi-line identity, and offer cleanup

    @Test func explicitMissSurvivesSaveAndIsRespectedByAutoBoarding() throws {
        let journey = GoFollowsYouTests.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        drive.tick("06:42:10")
        trip.missedIt()
        #expect(trip.saidMissed && trip.missedRide)
        // SavedTrip persists gone and missedSaid.
        let saved = trip.saved
        let roundTripped = try JSONDecoder().decode(SavedTrip.self, from: JSONEncoder().encode(saved))
        #expect(roundTripped.gone == trip.gone)
        #expect(roundTripped.missedSaid == trip.missedSaid)
        // Auto-boarding shortly after saying missed snaps to the 06:44, never the missed 06:41.
        for step in 0...4 {
            drive.clock = Self.at("06:42:20").addingTimeInterval(Double(step) * 3)
            drive.fix = LiveTrip.Fix(coordinate: T.alongBakerloo(130 + Double(step) * 28), at: drive.clock, speed: 9.0, accuracy: 10)
            trip.refresh()
        }
        #expect(trip.boarded)
        #expect(trip.yourDeparture?.scheduled == Self.at("06:44:00"))
    }

    @Test func multiLineBoardPropagatesAlternativeLineIdentity() {
        let metLeg = Leg(mode: .tube, line: "Metropolitan", lineColor: RGB(hex: "9B0058"), headsign: "Aldgate",
                         fromName: "King's Cross", toName: "Farringdon",
                         departure: Self.at("18:07:00"), arrival: Self.at("18:10:00"), stopCount: 1,
                         path: [T.paddington, T.bakerStreet], platform: "1")
        let walk = Leg(mode: .walk, fromName: "Farringdon", toName: "Office",
                       departure: Self.at("18:10:00"), arrival: Self.at("18:14:00"), path: [T.bakerStreet, T.canadaSquare])
        let journey = Journey(departure: metLeg.departure, arrival: walk.arrival, legs: [metLeg, walk], sources: [])
        let board = DepartureBoard(stopName: "King's Cross", departures: [
            Departure(id: "met-1807", line: "Metropolitan", mode: .tube, lineColor: RGB(hex: "9B0058"), headsign: "Aldgate",
                      stopName: "King's Cross", stopCoordinate: T.paddington,
                      scheduled: Self.at("18:07:00"), expected: Self.at("18:07:00"),
                      isRealtime: true, isCancelled: false, arrivalThere: Self.at("18:10:00")),
            Departure(id: "cir-1809", line: "Circle", mode: .tube, lineColor: RGB(hex: "FFD300"), headsign: "Hammersmith",
                      stopName: "King's Cross", stopCoordinate: T.paddington,
                      scheduled: Self.at("18:09:00"), expected: Self.at("18:09:00"),
                      isRealtime: true, isCancelled: false, arrivalThere: Self.at("18:12:00")),
        ], plannedID: "met-1807")

        let drive = T.Drive(journey, at: Self.at("18:08:30"), boards: [metLeg.id: board], fix: T.paddington)
        let trip = drive.trip!
        drive.tick("18:08:30", at: T.paddington)
        // Missed 18:07 Metropolitan -> next service is 18:09 Circle: banner and Live Activity say Circle.
        #expect(trip.banner.detail.contains("Circle"))
        #expect(trip.activityState().lineName == "Circle")
    }

    // MARK: C2 — Short rides get Time Sensitive alerts, final transit leg wording, & proximity nudge

    @Test func shortRidesReceiveTimeSensitiveAlertsWithAccurateClosingWording() {
        let shortRide = Leg(mode: .overground, line: "Windrush", fromName: "Shadwell", toName: "Wapping",
                            departure: Self.at("08:00:00"), arrival: Self.at("08:02:00"), stopCount: 1,
                            path: [T.paddington, T.bakerStreet])
        let journey = Journey(departure: shortRide.departure, arrival: shortRide.arrival, legs: [shortRide], sources: [])
        let timeline = TripTimeline.plan(journey)
        let planned = TripAlerts.plan(timeline, from: 0, log: TripLog(began: Self.at("07:59:00")),
                                      destination: "Wapping", now: Self.at("07:59:00"))
        #expect(planned.count == 1)
        #expect(planned[0].timeSensitive)
        #expect(planned[0].body == "You'll be at Wapping.")
    }

    @Test func proximityNudgeFiresOnceWhenApproachingStop() {
        let journey = T.busJourney(startingAt: T.t0)
        let alerts = RecordingAlerts()
        var clock = T.t0.addingTimeInterval(300)
        var fix: LiveTrip.Fix? = LiveTrip.Fix(coordinate: T.b, at: clock, speed: 0, accuracy: 10)
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a),
                                 destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            clock: { clock }, fix: { fix }, boards: { _ in nil }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: alerts, isOnline: { true })
        trip.take(.boarded(journey.legs[1]))

        // Move within 200 m of alighting stop C (well before the 90 s timer) -> immediate proximity nudge!
        clock = T.t0.addingTimeInterval(650)
        fix = LiveTrip.Fix(coordinate: T.alongRide(1620), at: clock, speed: 6.0, course: 90, accuracy: 10)
        trip.refresh()
        #expect(alerts.immediate.count == 1)
        #expect(alerts.immediate[0].title == "Get off at C next")
        #expect(alerts.immediate[0].timeSensitive)

        // Second tick still approaching does not double-alert.
        clock = T.t0.addingTimeInterval(655)
        fix = LiveTrip.Fix(coordinate: T.alongRide(1650), at: clock, speed: 5.5, course: 90, accuracy: 10)
        trip.refresh()
        #expect(alerts.immediate.count == 1)
    }

    // MARK: H5 & Usability — Stale bus snapshot fallback & expired nearby departures

    @Test func nearbyDeparturesDropExpiredServices() {
        #expect(NearbyRow.timesText([-180, -60, 180, 480], limit: 3) == "3, 8 min")
        #expect(NearbyRow.timesText([-180, -90], limit: 3) == "")
        #expect(NearbyRow.timesText([-30, 180], limit: 3) == "Now, 3 min")
    }

    // MARK: Final-review regression suite (Astra + Opus)

    @Test func catchUpDoesNotAdvanceBoardedBusOnStaleOrHighSpeedFix() {
        let journey = T.busJourney(startingAt: T.t0)
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a),
                                 destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
        var log = TripLog(began: T.t0)
        log.ended[0] = T.t0.addingTimeInterval(240)
        log.boardings[1] = TripLog.Boarding(at: T.t0.addingTimeInterval(300), departure: nil)
        let saved = SavedTrip(journey: journey, query: query, legIndex: 1, log: log,
                              replanWatch: Replan.Watch(), checkedWaits: [], arrival: journey.arrival)

        // (a) 70-second-old fix at stop C while boarded -> must NOT advance to walk.
        let now = T.t0.addingTimeInterval(700)
        let staleFix = LiveTrip.Fix(coordinate: T.c, at: now.addingTimeInterval(-70), speed: 0.5, accuracy: 10)
        let tripStale = LiveTrip(resuming: saved, location: LocationService(), departures: DepartureStore(),
                                 clock: { now }, fix: { staleFix }, boards: { _ in nil }, loadBoard: { _ in },
                                 routeWalk: { _, _ in nil }, alerts: RecordingAlerts(), isOnline: { true })
        tripStale.catchUp()
        #expect(tripStale.legIndex == 1 && tripStale.boarded)

        // (b) Fresh fix at stop C travelling at 10 m/s -> must NOT advance to walk.
        let fastFix = LiveTrip.Fix(coordinate: T.c, at: now, speed: 10.0, accuracy: 10)
        let tripFast = LiveTrip(resuming: saved, location: LocationService(), departures: DepartureStore(),
                                clock: { now }, fix: { fastFix }, boards: { _ in nil }, loadBoard: { _ in },
                                routeWalk: { _, _ in nil }, alerts: RecordingAlerts(), isOnline: { true })
        tripFast.catchUp()
        #expect(tripFast.legIndex == 1 && tripFast.boarded)
    }

    @Test func delayedBusPastScheduledArrivalDoesNotJumpToParallelBus() {
        let leg0 = Leg(mode: .walk, fromName: "Start", toName: "B", departure: T.t0, arrival: T.t0.addingTimeInterval(60), path: [T.a, T.b])
        let bus1 = Leg(mode: .bus, line: "25", fromName: "B", toName: "C",
                       departure: T.t0.addingTimeInterval(60), arrival: T.t0.addingTimeInterval(400), path: [T.b, T.c])
        let bus2 = Leg(mode: .bus, line: "205", fromName: "B2", toName: "C2",
                       departure: T.t0.addingTimeInterval(350), arrival: T.t0.addingTimeInterval(900), path: [T.b, T.c])
        let journey = Journey(departure: T.t0, arrival: T.t0.addingTimeInterval(900), legs: [leg0, bus1, bus2], sources: [])
        let drive = T.Drive(journey, at: T.t0.addingTimeInterval(65), boards: [:], fix: T.b)
        let trip = drive.trip!
        trip.take(.boarded(bus1))

        // Past bus1's scheduled arrival (400 s -> 460 s), still riding bus1 ~1 km short of C along shared road.
        for second in stride(from: 420.0, through: 460, by: 4) {
            drive.clock = T.t0.addingTimeInterval(second)
            drive.fix = LiveTrip.Fix(coordinate: T.alongRide(500 + (second - 420) * 6), at: drive.clock, speed: 6.0, course: 90, accuracy: 10)
            trip.refresh()
        }
        #expect(trip.legIndex == 1 && trip.boarded)
    }

    @Test func overshootRecoveryWorksOnMidLegFinalLegAndBudgetCap() async {
        // 1. Mid-leg overshoot: slower recovery route from current GPS is offered, accepted, and clears overshoot.
        let journey = T.busJourney(startingAt: T.t0)
        let alerts = RecordingAlerts()
        var clock = T.t0.addingTimeInterval(300)
        let pastEnd = Coordinate(latitude: T.c.latitude, longitude: T.c.longitude + 320 / (111_320 * cos(T.c.latitude * .pi / 180)))
        var fix: LiveTrip.Fix? = LiveTrip.Fix(coordinate: T.b, at: clock, speed: 0, accuracy: 10)
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a),
                                 destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
        let slowerRecovery = Journey(
            departure: T.t0.addingTimeInterval(900),
            arrival: journey.arrival.addingTimeInterval(600), // 10 min SLOWER than missed timetable!
            legs: [Leg(mode: .walk, fromName: "where you are", toName: "D",
                       departure: T.t0.addingTimeInterval(900), arrival: journey.arrival.addingTimeInterval(600),
                       path: [pastEnd, T.d])],
            sources: [SourceTag(provider: .tfl, variant: "Fastest")]
        )
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            clock: { clock }, fix: { fix }, boards: { _ in nil }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: alerts,
                            search: { _, _ in ReplanAnswer(journeys: [slowerRecovery], answered: true, usedGoogle: false, statusChecked: true) },
                            isOnline: { true })
        trip.take(.boarded(journey.legs[1]))

        clock = T.t0.addingTimeInterval(850)
        fix = LiveTrip.Fix(coordinate: T.c, at: clock, speed: 10.0, course: 90, accuracy: 10)
        trip.refresh()
        clock = T.t0.addingTimeInterval(885)
        fix = LiveTrip.Fix(coordinate: pastEnd, at: clock, speed: 9.0, course: 90, accuracy: 10)
        trip.refresh()
        #expect(trip.overshotStop)
        #expect(alerts.immediate.contains { $0.id == "overshot.1" && $0.timeSensitive })

        trip.findFasterFromHere()
        await trip.replanTask?.value
        #expect(trip.offer != nil, "slower recovery route must still be offered after overshoot")
        trip.acceptOffer()
        #expect(!trip.overshotStop)
        #expect(!trip.leg.mode.isTransit, "rider moved straight onto recovery walk leg")

        // 2. Final-leg bus overshoot: no fake "I've got off" -> Arrived, and recovery still works!
        let finalBus = journey.legs[1]
        let finalJourney = Journey(departure: finalBus.departure, arrival: finalBus.arrival, legs: [finalBus], sources: [])
        clock = T.t0.addingTimeInterval(300)
        fix = LiveTrip.Fix(coordinate: T.b, at: clock, speed: 0, accuracy: 10)
        let finalTrip = LiveTrip(journey: finalJourney, query: query, location: LocationService(), departures: DepartureStore(),
                                 clock: { clock }, fix: { fix }, boards: { _ in nil }, loadBoard: { _ in },
                                 routeWalk: { _, _ in nil }, alerts: RecordingAlerts(),
                                 search: { _, _ in ReplanAnswer(journeys: [slowerRecovery], answered: true, usedGoogle: false, statusChecked: true) },
                                 isOnline: { true })
        finalTrip.take(.boarded(finalBus))
        clock = T.t0.addingTimeInterval(850)
        fix = LiveTrip.Fix(coordinate: T.c, at: clock, speed: 10.0, course: 90, accuracy: 10)
        finalTrip.refresh()
        clock = T.t0.addingTimeInterval(885)
        fix = LiveTrip.Fix(coordinate: pastEnd, at: clock, speed: 9.0, course: 90, accuracy: 10)
        finalTrip.refresh()
        #expect(finalTrip.overshotStop)
        #expect(finalTrip.manualStep == nil, "must not offer I've got off -> Arrived on an overshot final leg")
        #expect(finalTrip.card?.actions == [GoCard.Action.findWayFromHere])
        finalTrip.findFasterFromHere()
        await finalTrip.replanTask?.value
        #expect(finalTrip.offer != nil)
        finalTrip.acceptOffer()
        #expect(!finalTrip.overshotStop && !finalTrip.arrived && !finalTrip.leg.mode.isTransit)

        // 3. Budget cap exhausted -> shows clear feedback instead of silent no-op.
        var cappedWatch = Replan.Watch()
        for i in 0..<Replan.searchesPerTrip {
            cappedWatch.asked(.asked, now: T.t0.addingTimeInterval(Double(i) * 300), usedGoogle: false, answered: true)
        }
        let cappedSaved = SavedTrip(journey: finalJourney, query: query, legIndex: 0,
                                    log: TripLog(began: T.t0), replanWatch: cappedWatch, checkedWaits: [], arrival: finalJourney.arrival)
        clock = T.t0.addingTimeInterval(1500)
        let cappedTrip = LiveTrip(resuming: cappedSaved, location: LocationService(), departures: DepartureStore(),
                                  clock: { clock }, fix: { fix }, boards: { _ in nil }, loadBoard: { _ in },
                                  routeWalk: { _, _ in nil }, alerts: RecordingAlerts(),
                                  search: { _, _ in ReplanAnswer(journeys: [slowerRecovery], answered: true, usedGoogle: false, statusChecked: true) },
                                  isOnline: { true })
        cappedTrip.findFasterFromHere()
        if case .said(let msg) = cappedTrip.replan {
            #expect(msg.title == "Can't search again yet")
        } else {
            Issue.record("expected feedback when replan budget is exhausted")
        }
    }

    @Test func delayedBusDoesNotAlertEarlyAndLateProximityNudgeStillFires() {
        let journey = T.busJourney(startingAt: T.t0)
        let alerts = RecordingAlerts()
        var clock = T.t0.addingTimeInterval(300)
        var fix: LiveTrip.Fix? = LiveTrip.Fix(coordinate: T.b, at: clock, speed: 0, accuracy: 10)
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.a),
                                 destination: Place(name: "D", coordinate: T.d), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            clock: { clock }, fix: { fix }, boards: { _ in nil }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: alerts, isOnline: { true })
        trip.take(.boarded(journey.legs[1]))

        // Still 1.5 km short a minute and forty before it's due: the timed alert (it was 810 s) waits
        // for the bus too, by the share of the ride still to go, and the banner with it.
        #expect(alerts.pending.first { $0.id == "getoff.1" }?.date == T.t0.addingTimeInterval(810))
        clock = T.t0.addingTimeInterval(800)
        fix = LiveTrip.Fix(coordinate: T.alongRide(300), at: clock, speed: 2.0, course: 90, accuracy: 10)
        trip.refresh()
        #expect(alerts.pending.first { $0.id == "getoff.1" }?.date == T.t0.addingTimeInterval(1320 - 90))
        #expect(trip.rideArrival == T.t0.addingTimeInterval(1320))
        #expect(trip.banner.detail == "In 9 min, at \(T.t0.addingTimeInterval(1320).clock)")

        // Bus is stuck in traffic 1.5 km from C while clock is inside the 90 s lead (850 s, due 900 s):
        // fresh GPS must suppress early "Get off next" nudge, card, and Lock Screen assertion.
        clock = T.t0.addingTimeInterval(850)
        fix = LiveTrip.Fix(coordinate: T.alongRide(300), at: clock, speed: 2.0, course: 90, accuracy: 10)
        trip.refresh()
        #expect(alerts.immediate.isEmpty)
        #expect(trip.card?.title != "Get off next at C")
        #expect(!trip.activityState().approachingStop)
        #expect(trip.rideProgress?.nextStopName == nil)
        #expect(trip.rideProgress?.isEstimated == true)

        // Later, 3 minutes PAST scheduled arrival (1080 s), bus actually reaches 150 m from C -> fires ONE nudge!
        clock = T.t0.addingTimeInterval(1080)
        fix = LiveTrip.Fix(coordinate: T.alongRide(1650), at: clock, speed: 5.0, course: 90, accuracy: 10)
        trip.refresh()
        #expect(alerts.immediate.count == 1)
        #expect(alerts.immediate[0].id == "getoff.now.1")
        #expect(trip.card?.title == "Get off next at C")
        #expect(trip.card?.urgent == true)
    }

    /// Only a bus clearly behind, and only near its time: one on time, or with no fix to go on, keeps
    /// its clock alert, and one stuck in traffic moves it by whole minutes, not with every look.
    @Test func theGetOffAlertMovesOnlyForABusClearlyBehind() {
        func ride() -> T.Drive {
            let drive = T.Drive(T.busJourney(startingAt: T.t0), at: T.t0.addingTimeInterval(300), boards: [:], fix: T.b)
            drive.trip.take(.boarded(drive.trip.journey.legs[1]))
            return drive
        }
        func tick(_ drive: T.Drive, _ seconds: TimeInterval, along metres: Double?) {
            drive.clock = T.t0.addingTimeInterval(seconds)
            drive.fix = metres.map { LiveTrip.Fix(coordinate: T.alongRide($0), at: drive.clock, speed: 3, course: 90, accuracy: 10) }
            drive.trip.refresh()
        }
        let due = T.t0.addingTimeInterval(900)
        // On time: a minute and forty to go, and about that much road.
        let onTime = ride()
        tick(onTime, 800, along: 1490)
        #expect(onTime.trip.rideArrival == due)
        // Behind, but with minutes in hand to make it up.
        let early = ride()
        tick(early, 600, along: 300)
        #expect(early.trip.rideArrival == due)
        // No fix: by the clock.
        let blind = ride()
        tick(blind, 800, along: nil)
        #expect(blind.trip.rideArrival == due)
        #expect(blind.alerts.time("getoff.1") == T.t0.addingTimeInterval(810))

        // Stuck for two minutes at the same lights.
        let stuck = ride()
        tick(stuck, 800, along: 900)
        let sent = stuck.alerts.schedules
        var arrivals: [Date] = []
        for second in stride(from: 802.0, through: 920, by: 2) {
            tick(stuck, second, along: 900)
            if arrivals.last != stuck.trip.rideArrival { arrivals.append(stuck.trip.rideArrival) }
        }
        #expect(arrivals.count <= 3 && arrivals == arrivals.sorted())
        #expect(stuck.alerts.schedules - sent <= 2)
        #expect(stuck.trip.legIndex == 1)
        // Moving again and nearly there, it comes back to what's left; the signal going keeps it.
        tick(stuck, 960, along: 1500)
        #expect(stuck.trip.rideArrival == T.t0.addingTimeInterval(1080))
        tick(stuck, 1010, along: nil)
        #expect(stuck.trip.rideArrival == T.t0.addingTimeInterval(1080) && stuck.trip.legIndex == 1)
    }

    @Test func undergroundLockScreenDoesNotAssertLiveNextStop() {
        let journey = GoFollowsYouTests.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:41:00"), boards: T.bakerlooBoards(journey), fix: nil)
        let trip = drive.trip!
        trip.take(.boarded(journey.legs[1]))
        drive.clock = Self.at("06:48:00") // 60 s before Baker Street due, no GPS underground
        trip.refresh()
        let state = trip.activityState()
        #expect(state.progressIsEstimated)
        #expect(state.stopsSummary != "Get off at the next stop")
    }

    @Test func divertedBusAndCurvedRailDoNotTriggerEarlyAlightingAndUndoSticks() {
        let journey = T.busJourney(startingAt: T.t0)
        let drive = T.Drive(journey, at: T.t0.addingTimeInterval(300), boards: [:], fix: T.b)
        let trip = drive.trip!
        trip.take(.boarded(journey.legs[1]))

        // Move 400 m along route first.
        drive.clock = T.t0.addingTimeInterval(360)
        drive.fix = LiveTrip.Fix(coordinate: T.alongRide(400), at: drive.clock, speed: 8.0, course: 90, accuracy: 10)
        trip.refresh()

        // (a) Stationary bus on a diversion 120 m off-route for 40 s -> must NOT advance.
        let diverted = Coordinate(latitude: T.b.latitude - 120.0 / 110_540.0, longitude: T.alongRide(400).longitude)
        for sec in stride(from: 0.0, through: 40, by: 8) {
            drive.clock = T.t0.addingTimeInterval(380 + sec)
            drive.fix = LiveTrip.Fix(coordinate: diverted, at: drive.clock, speed: 0.0, accuracy: 10)
            trip.refresh()
        }
        #expect(trip.legIndex == 1 && trip.boarded)

        // (b) Crawling parallel bus on diversion at 2.0 m/s (constant 120 m offset, not diverging) -> must NOT advance.
        for step in 0...4 {
            drive.clock = T.t0.addingTimeInterval(430 + Double(step) * 8)
            let parallel = Coordinate(latitude: T.b.latitude - 120.0 / 110_540.0, longitude: T.alongRide(400 + Double(step) * 16).longitude)
            drive.fix = LiveTrip.Fix(coordinate: parallel, at: drive.clock, speed: 2.0, accuracy: 10)
            trip.refresh()
        }
        #expect(trip.legIndex == 1 && trip.boarded)

        // (c) Curved rail leg 120 m off-route at 1.2 m/s -> must NOT trigger early alighting.
        let railLeg = Leg(mode: .overground, line: "Windrush", fromName: "B", toName: "C",
                          departure: T.t0.addingTimeInterval(300), arrival: T.t0.addingTimeInterval(900), path: [T.b, T.c])
        let railJourney = Journey(departure: railLeg.departure, arrival: T.t0.addingTimeInterval(1200),
                                  legs: [journey.legs[0], railLeg, journey.legs[2]], sources: [])
        let railDrive = T.Drive(railJourney, at: T.t0.addingTimeInterval(300), boards: [:], fix: T.b)
        let railTrip = railDrive.trip!
        railTrip.take(.boarded(railLeg))
        railDrive.clock = T.t0.addingTimeInterval(360)
        railDrive.fix = LiveTrip.Fix(coordinate: T.alongRide(400), at: railDrive.clock, speed: 12.0, accuracy: 10)
        railTrip.refresh()
        for step in 0...4 {
            railDrive.clock = T.t0.addingTimeInterval(400 + Double(step) * 8)
            let off = Coordinate(latitude: T.b.latitude - (110.0 + Double(step) * 12.0) / 110_540.0, longitude: T.alongRide(400).longitude)
            railDrive.fix = LiveTrip.Fix(coordinate: off, at: railDrive.clock, speed: 1.2, accuracy: 10)
            railTrip.refresh()
        }
        #expect(railTrip.legIndex == 1 && railTrip.boarded)

        // (d) Fresh bus trip: genuine walking away advances, Undo restores bus, and continuing off-route fixes do NOT re-trigger.
        let walkDrive = T.Drive(journey, at: T.t0.addingTimeInterval(300), boards: [:], fix: T.b)
        let walkTrip = walkDrive.trip!
        walkTrip.take(.boarded(journey.legs[1]))
        walkDrive.clock = T.t0.addingTimeInterval(360)
        walkDrive.fix = LiveTrip.Fix(coordinate: T.alongRide(400), at: walkDrive.clock, speed: 8.0, course: 90, accuracy: 10)
        walkTrip.refresh()
        for step in 0...3 {
            walkDrive.clock = T.t0.addingTimeInterval(400 + Double(step) * 8)
            let walkAway = Coordinate(latitude: T.b.latitude - (115.0 + Double(step) * 12.0) / 110_540.0, longitude: T.alongRide(400).longitude)
            walkDrive.fix = LiveTrip.Fix(coordinate: walkAway, at: walkDrive.clock, speed: 1.4, accuracy: 10)
            walkTrip.refresh()
        }
        #expect(walkTrip.legIndex == 2)
        walkTrip.undo()
        #expect(walkTrip.legIndex == 1 && walkTrip.boarded)
        for step in 0...4 {
            walkDrive.clock = T.t0.addingTimeInterval(440 + Double(step) * 8)
            let walkAway = Coordinate(latitude: T.b.latitude - (120.0 + Double(step) * 12.0) / 110_540.0, longitude: T.alongRide(400).longitude)
            walkDrive.fix = LiveTrip.Fix(coordinate: walkAway, at: walkDrive.clock, speed: 1.4, accuracy: 10)
            walkTrip.refresh()
        }
        #expect(walkTrip.legIndex == 1, "Undo of early alighting must stick for this leg")
    }

    /// A bus that turns off its road for roadworks and crawls looks like someone walking away from
    /// it, so Go moves on to the walk. Once it picks up speed nobody is on foot: the ride and its
    /// get-off alert come back by themselves.
    @Test func aDivertedBusPicksItsRideBackUp() {
        /// Off the road by `metres` to the south, 400 m along it.
        func off(_ metres: Double) -> Coordinate {
            Coordinate(latitude: T.b.latitude - metres / 110_540.0, longitude: T.alongRide(400).longitude)
        }
        func crawledOff() -> T.Drive {
            let drive = T.Drive(T.busJourney(startingAt: T.t0), at: T.t0.addingTimeInterval(300), boards: [:], fix: T.b)
            drive.trip.take(.boarded(drive.trip.journey.legs[1]))
            tick(drive, 360, T.alongRide(400), 8)
            for step in 0...3 { tick(drive, 380 + Double(step) * 8, off(100 + Double(step) * 14), 1.8) }
            return drive
        }
        func tick(_ drive: T.Drive, _ seconds: TimeInterval, _ place: Coordinate, _ speed: Double, accuracy: Double = 10) {
            drive.clock = T.t0.addingTimeInterval(seconds)
            drive.fix = LiveTrip.Fix(coordinate: place, at: drive.clock, speed: speed, accuracy: accuracy)
            drive.trip.refresh()
        }

        let bus = crawledOff()
        #expect(bus.trip.legIndex == 2, "taken for getting off early")
        #expect(bus.alerts.time("getoff.1") == nil)
        for step in 0...8 { tick(bus, 430 + Double(step) * 2, off(160 + Double(step) * 14), 7) }
        #expect(bus.trip.legIndex == 1 && bus.trip.boarded)
        #expect(bus.alerts.time("getoff.1") == T.t0.addingTimeInterval(810))
        #expect(bus.trip.undoLabel == nil)
        // It crawls again further on: that has been answered.
        for step in 0...4 { tick(bus, 460 + Double(step) * 8, off(290 + Double(step) * 14), 1.8) }
        #expect(bus.trip.legIndex == 1)

        // On foot, however long: still off the bus. One wild fix isn't a bus either.
        let walker = crawledOff()
        for step in 0...60 { tick(walker, 410 + Double(step) * 4, off(145 + Double(step) * 5.5), 1.4) }
        tick(walker, 652, off(700), 9, accuracy: 60)
        tick(walker, 654, off(480), 1.4)
        #expect(walker.trip.legIndex == 2)

        // Minutes later, moving fast is something else: another bus, a lift.
        let later = crawledOff()
        for step in 0...8 { tick(later, 720 + Double(step) * 2, off(160 + Double(step) * 14), 7) }
        #expect(later.trip.legIndex == 2)

        // You said where you are since: that stands.
        let said = crawledOff()
        said.trip.select(0)
        for step in 0...8 { tick(said, 430 + Double(step) * 2, off(160 + Double(step) * 14), 7) }
        #expect(said.trip.legIndex == 0)
    }

    /// The bus stop outside the door, 5 m of "walk" away: no fix is that good, so being about the
    /// stop is being at it. Planned from somewhere you aren't, or with no fix yet, you've still to walk.
    @Test func aWalkOfNothingIsOverOnceYoureAboutTheStop() {
        let bus = T.t0.addingTimeInterval(300)
        var journey = T.busJourney(startingAt: T.t0)
        journey.departure = bus
        journey.legs[0] = Leg(mode: .walk, fromName: "Door", toName: "B", departure: bus, arrival: bus, distanceMeters: 5, path: [T.alongRide(-5), T.b])
        #expect(TripProgress.advance(journey, from: 0, now: T.t0, location: T.alongRide(-35), accuracy: 12) == 1)
        #expect(TripProgress.advance(journey, from: 0, now: T.t0, location: T.a, accuracy: 12) == 0)
        #expect(TripProgress.advance(journey, from: 0, now: T.t0, location: nil) == 0)

        // Set for later it stays set for later; an hour before, Go has you waiting with no walk to do.
        let drive = T.Drive(journey, at: bus.addingTimeInterval(-7200), boards: [:], fix: T.alongRide(-20))
        let trip = drive.trip!
        trip.refresh()
        #expect(trip.isUpcoming && trip.legIndex == 0)
        drive.clock = T.t0
        drive.fix = LiveTrip.Fix(coordinate: T.alongRide(-20), at: T.t0, accuracy: 12)
        trip.refresh()
        #expect(trip.phase == .waiting && trip.legIndex == 1)

        // Off one bus where the next one stops: nothing to walk, seen or not.
        let next = Leg(mode: .bus, line: "73", fromName: "C", toName: "D", departure: T.t0.addingTimeInterval(1200), arrival: T.t0.addingTimeInterval(1500), path: [T.c, T.d])
        journey.legs[2] = Leg(mode: .walk, fromName: "C", toName: "C", departure: journey.legs[1].arrival, arrival: journey.legs[1].arrival, distanceMeters: 4,
                              path: [T.alongRide(1796), T.c])
        journey.legs.append(next)
        #expect(TripProgress.advance(journey, from: 1, now: T.t0.addingTimeInterval(950), location: nil) == 3)
        #expect(TripProgress.advance(journey, from: 1, now: T.t0.addingTimeInterval(850), location: T.alongRide(1760), speed: 0.5, accuracy: 12) == 3)
    }

    /// 30 m to the stop over the road: within a good fix's error of it will do. Between platforms
    /// it's still a third of the way.
    @Test func aFewStepsToABusStopCanEnd() {
        let walk = Leg(mode: .walk, fromName: "Door", toName: "B", departure: T.t0, arrival: T.t0.addingTimeInterval(60), distanceMeters: 45, path: [T.alongRide(-30), T.b])
        #expect(TripProgress.walkArrivedDistance(for: walk, to: .bus) == 20)
        #expect(TripProgress.walkArrivedDistance(for: walk, to: .tube) < 11)
    }

    @Test func coarseStationFixAndBigStationWalkAllowClockCompletion() {
        let tube = Leg(mode: .tube, line: "Victoria", fromName: "Oxford Circus", toName: "King's Cross",
                       departure: T.t0, arrival: T.t0.addingTimeInterval(600), path: [T.b, T.c])
        // (a) Coarse 120 m station Wi-Fi fix past due does NOT pin the ride.
        let nearMid = T.alongRide(900)
        #expect(TripProgress.finished(tube, now: T.t0.addingTimeInterval(660), location: nearMid, boarded: true, speed: 1.0, accuracy: 120))
        // (b) Accurate fix 220 m past station pin at walking pace finishes after 2-minute grace.
        let pastExit = Coordinate(latitude: T.c.latitude, longitude: T.c.longitude + 220 / (111_320 * cos(T.c.latitude * .pi / 180)))
        #expect(!TripProgress.finished(tube, now: T.t0.addingTimeInterval(630), location: pastExit, boarded: true, speed: 1.0, accuracy: 10))
        #expect(TripProgress.finished(tube, now: T.t0.addingTimeInterval(730), location: pastExit, boarded: true, speed: 1.0, accuracy: 10))
    }

    @Test func undergroundTubeHeldInTunnelDoesNotAutoEndAsAbandoned() {
        let journey = GoFollowsYouTests.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:41:00"), boards: T.bakerlooBoards(journey), fix: nil)
        let trip = drive.trip!
        trip.take(.boarded(journey.legs[1]))
        // 45 minutes past arrival with no GPS fix (underground signal hold): must NOT abandon.
        drive.clock = Self.at("08:15:00")
        trip.refresh()
        #expect(!trip.abandoned && !trip.arrived)
    }

    @Test func undoExpiresAfterTenSecondsEvenAfterArrivalWithoutRefresh() {
        let journey = GoFollowsYouTests.bakerloo
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.paddington),
                                 destination: Place(name: "One Canada Square", coordinate: T.canadaSquare), time: .leaveNow)

        // (a) Undo at 9 s succeeds without any intervening refresh.
        var clock1 = Self.at("07:20:00")
        let trip1 = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                             clock: { clock1 }, fix: { nil }, boards: { T.bakerlooBoards(journey)[$0.id] }, loadBoard: { _ in },
                             routeWalk: { _, _ in nil }, alerts: RecordingAlerts(), isOnline: { true })
        trip1.refresh()
        trip1.take(.here)
        #expect(trip1.arrived)
        clock1 = Self.at("07:20:09")
        #expect(trip1.undoLabel != nil)
        trip1.undo()
        #expect(!trip1.arrived)

        // (b) Undo at 11 s is expired and refused without any intervening refresh.
        var clock2 = Self.at("07:20:00")
        let trip2 = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                             clock: { clock2 }, fix: { nil }, boards: { T.bakerlooBoards(journey)[$0.id] }, loadBoard: { _ in },
                             routeWalk: { _, _ in nil }, alerts: RecordingAlerts(), isOnline: { true })
        trip2.refresh()
        trip2.take(.here)
        #expect(trip2.arrived)
        clock2 = Self.at("07:20:11")
        #expect(trip2.undoLabel == nil)
        trip2.undo()
        #expect(trip2.arrived, "Undo after 10 s must have no effect")
    }

    @Test func undoPreservesMonotonicReplanRequestAccounting() async throws {
        let journey = GoFollowsYouTests.bakerloo
        let query = JourneyQuery(origin: Place(name: "Start", coordinate: T.paddington),
                                 destination: Place(name: "One Canada Square", coordinate: T.canadaSquare), time: .leaveNow)
        var watch = Replan.Watch()
        watch.asked(.asked, now: Self.at("06:20:00"), usedGoogle: false, answered: true)
        watch.asked(.asked, now: Self.at("06:25:00"), usedGoogle: false, answered: true)
        let saved = SavedTrip(journey: journey, query: query, legIndex: 1, log: TripLog(began: Self.at("06:20:00")),
                              replanWatch: watch, checkedWaits: [], arrival: journey.arrival)
        var clock = Self.at("06:38:00")
        var searchCalls = 0
        let trip = LiveTrip(resuming: saved, location: LocationService(), departures: DepartureStore(),
                            clock: { clock }, fix: { LiveTrip.Fix(coordinate: T.paddington, at: clock) },
                            boards: { T.bakerlooBoards(journey)[$0.id] }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: RecordingAlerts(),
                            search: { _, _ in
                                searchCalls += 1
                                return ReplanAnswer(journeys: [], answered: true, usedGoogle: false, statusChecked: true)
                            },
                            isOnline: { true })
        // Manual step captures undo snapshot with sends == 2.
        trip.take(.boarded(journey.legs[1]))
        // 3rd search completes right after manual step.
        clock = Self.at("06:38:04")
        trip.findFaster()
        await trip.replanTask?.value
        #expect(searchCalls == 1 && trip.replanWatch.sends == 3)

        // Undoing the manual step must NOT refund the 3rd search.
        clock = Self.at("06:38:06")
        trip.undo()
        #expect(trip.replanWatch.sends == 3)
        clock = Self.at("06:45:00")
        trip.findFaster()
        await trip.replanTask?.value
        #expect(searchCalls == 1, "4th search must be refused after Undo")

        // Still refused after save/restore.
        let roundTripped = try JSONDecoder().decode(SavedTrip.self, from: JSONEncoder().encode(trip.saved))
        #expect(roundTripped.replanWatch.sends == 3)
    }

    @Test func gpsConfirmedMissSurvivesSaveAndRelaunchWithoutReAsking() throws {
        let journey = GoFollowsYouTests.bakerloo
        let drive = T.Drive(journey, at: Self.at("06:38:00"), boards: T.bakerlooBoards(journey), fix: T.paddington)
        let trip = drive.trip!
        drive.tick("06:38:00", at: T.paddington)
        // Seen still at Paddington after the 06:41 left + catchGrace.
        drive.tick("06:42:20", at: T.paddington)
        #expect(trip.missedRide && trip.missedSeenFor != nil)

        // Round-trip through SavedTrip and relaunch away from the stop: must NOT re-ask "Did you get on?".
        let roundTripped = try JSONDecoder().decode(SavedTrip.self, from: JSONEncoder().encode(trip.saved))
        let away = T.alongBakerloo(260)
        let resumedClock = Self.at("06:43:00")
        let resumed = LiveTrip(resuming: roundTripped, location: LocationService(), departures: DepartureStore(),
                               clock: { resumedClock }, fix: { LiveTrip.Fix(coordinate: away, at: resumedClock) },
                               boards: { T.bakerlooBoards(journey)[$0.id] }, loadBoard: { _ in },
                               routeWalk: { _, _ in nil }, alerts: RecordingAlerts(), isOnline: { true })
        resumed.catchUp()
        #expect(resumed.missedRide)
        #expect(resumed.card?.title != "Did you get on the 06:41?")
    }

    @Test func departureStoreEnforcesOneMinuteBudgetAcrossFailureAndForce() async {
        let leg = T.busJourney(startingAt: T.t0).legs[1]
        var clock = T.t0
        var calls = 0
        var shouldFail = true
        let store = DepartureStore(clock: { clock }) { _ in
            calls += 1
            if shouldFail { throw URLError(.notConnectedToInternet) }
            return DepartureBoard(stopName: "B", departures: [], plannedID: nil)
        }
        // t=0: fails.
        await store.load(leg)
        #expect(calls == 1)
        // t=30 s: ordinary retry blocked inside 60 s window.
        clock = T.t0.addingTimeInterval(30)
        await store.load(leg)
        #expect(calls == 1)
        // t=45 s: forced pull-to-refresh also blocked inside 60 s window.
        clock = T.t0.addingTimeInterval(45)
        await store.load(leg, force: true)
        #expect(calls == 1)
        // t=60 s: retry allowed and succeeds.
        shouldFail = false
        clock = T.t0.addingTimeInterval(60)
        await store.load(leg)
        #expect(calls == 2)
        #expect(store.board(leg)?.value != nil)
    }

    @Test func liveBusStoreSharesArrivalsThrottleAndPreservesBrowsingStop() async {
        let fakeClock = BusClock(T.t0)
        let counter = RequestCounter()
        let routeJSON = Data("""
        {"lineId":"25","direction":"outbound",
         "lineStrings":["[[-0.175,51.515],[-0.160,51.520]]"],
         "stopPointSequences":[{"direction":"outbound","stopPoint":[
           {"id":"S1","name":"Stop 1","lat":51.515,"lon":-0.175},
           {"id":"S2","name":"Stop 2","lat":51.520,"lon":-0.160}
         ]}]}
        """.utf8)
        let arrivalsJSON = Data("""
        [{"vehicleId":"V1","lineId":"25","lineName":"25","direction":"outbound",
          "naptanId":"S2","stationName":"Stop 2","destinationName":"Stop 2",
          "expectedArrival":"\(ISO8601DateFormatter().string(from: T.t0.addingTimeInterval(180)))","timeToStation":180}]
        """.utf8)
        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            if path.contains("/Arrivals") {
                await counter.inc()
                return arrivalsJSON
            }
            return routeJSON
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })

        let watch = BusWatch(lineID: "25", lineName: "25", from: Coordinate(latitude: 51.515, longitude: -0.175),
                             to: Coordinate(latitude: 51.520, longitude: -0.160), headsign: "Stop 2")
        // Go polls once at t=0 -> 1 arrivals request.
        await store.refreshForGo(watch, appKey: nil)
        #expect(await counter.count == 1)

        // Foreground map starts 1 second later -> must NOT send a 2nd arrivals request inside 30 s.
        fakeClock.now = T.t0.addingTimeInterval(1)
        let fgTask = Task { await store.run(watch, isGoMode: true, appKey: nil) }
        try? await Task.sleep(for: .milliseconds(80))
        fgTask.cancel()
        _ = await fgTask.value
        #expect(await counter.count == 1)

        // While browsing a pressed bus stop sheet, Go's background refresh must NOT wipe stopWatch.
        let stop = BusStop(id: "490000001A", name: "Test Stop", letter: "A", compass: nil, towards: nil,
                           coordinate: Coordinate(latitude: 51.515, longitude: -0.175), lines: ["25"], isTfL: true)
        fakeClock.now = T.t0.addingTimeInterval(120)
        let stopTask = Task { await store.runStop(BusStopWatch(stop: stop), appKey: nil) }
        try? await Task.sleep(for: .milliseconds(50))
        await store.refreshForGo(watch, appKey: nil)
        #expect(store.stopWatch?.stop.id == stop.id)
        stopTask.cancel()
        _ = await stopTask.value
    }
}

private final class BusClock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private actor RequestCounter {
    private(set) var count = 0
    func inc() { count += 1 }
}
