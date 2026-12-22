import Foundation
import Testing
@testable import Polaris

/// Offline tests for multi-bus corridor folding, DepartureBoard line discovery, batched TfL
/// multi-line live bus tracking, and Go live matching when catching an alternative bus.
@MainActor
struct MultiBusTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let home = Coordinate(latitude: 51.4900, longitude: 0.0600)
    static let stopA = Coordinate(latitude: 51.4910, longitude: 0.0650)
    static let stopANearby = Coordinate(latitude: 51.4914, longitude: 0.0660) // ~82 m away
    static let stopFar = Coordinate(latitude: 51.4960, longitude: 0.0700) // ~650 m away
    static let stopB = Coordinate(latitude: 51.4910, longitude: 0.0850)
    static let dest = Coordinate(latitude: 51.4915, longitude: 0.0860)

    private func busJourney(line: String, from: Coordinate = Self.stopA, fromName: String = "Woolwich Stop A",
                            to: Coordinate = Self.stopB, toName: String = "Abbey Wood",
                            walkMin: Double = 5, departOffsetMin: Double = 6, rideMin: Double = 12,
                            blocked: Bool = false, delayed: Bool = false, disrupted: Bool = false) -> Journey {
        let leave = Self.t0.addingTimeInterval((departOffsetMin - walkMin) * 60)
        let board = Self.t0.addingTimeInterval(departOffsetMin * 60)
        let alight = board.addingTimeInterval(rideMin * 60)
        let end = alight.addingTimeInterval(120)
        let walk1 = Leg(mode: .walk, fromName: "Home", toName: fromName, departure: leave, arrival: board,
                        distanceMeters: walkMin * 80, path: [Self.home, from])
        let bus = Leg(mode: .bus, line: line, lineColor: LineColors.color(line: line, mode: .bus),
                      headsign: toName, fromName: fromName, toName: toName,
                      departure: board, arrival: alight, stopCount: 5, path: [from, to])
        let walk2 = Leg(mode: .walk, fromName: toName, toName: "Dest", departure: alight, arrival: end,
                        distanceMeters: 150, path: [to, Self.dest])
        var notices: [ServiceNotice] = []
        if blocked {
            notices.append(ServiceNotice(title: "No service", detail: "Closed.", severity: .closed, source: .tfl, leg: bus.id))
        }
        if delayed {
            notices.append(ServiceNotice(title: "Severe delays", detail: "Heavy traffic.", severity: .delays, source: .tfl, leg: bus.id))
        }
        return Journey(departure: leave, arrival: end, legs: [walk1, bus, walk2],
                       sources: [SourceTag(provider: .tfl, variant: "Fastest")],
                       hasDisruption: disrupted, notices: notices)
    }

    /// Valid TfL Route/Sequence JSON using triple-nested MultiLineString coordinates (`[[[lon, lat], ...]]`)
    /// so `TfLBuses.parseRoutes` parses the actual road geometry (including any bend off the chord).
    private func routeJSON(_ line: String, bendLat: Double = 51.4910, midLat: Double = 51.4910,
                           stopALat: Double = 51.4910, stopALon: Double = 0.0650,
                           stopBLat: Double = 51.4910, stopBLon: Double = 0.0850,
                           stopALetter: String = "K") -> Data {
        Data("""
        {"lineId":"\(line)","direction":"outbound",
         "lineStrings":["[[[0.055,\(stopALat)],[\(stopALon),\(stopALat)],[0.070,\(bendLat)],[0.075,\(midLat)],[\(stopBLon),\(stopBLat)]]]"],
         "stopPointSequences":[{"direction":"outbound","stopPoint":[
           {"id":"\(line)-s0","name":"Prev Stop","lat":\(stopALat),"lon":0.0550},
           {"id":"\(line)-s1","name":"Woolwich Stop A","stopLetter":"\(stopALetter)","lat":\(stopALat),"lon":\(stopALon)},
           {"id":"\(line)-s2","name":"Mid Stop","lat":\(midLat),"lon":0.0750},
           {"id":"\(line)-s3","name":"Abbey Wood","lat":\(stopBLat),"lon":\(stopBLon)}
         ]}]}
        """.utf8)
    }

    // MARK: Corridor folding in JourneyRanker

    @Test func equivalentBusTripsFoldIntoOneCardWithAlternativeLines() {
        let j244 = busJourney(line: "244", from: Self.stopA, fromName: "Stop A", walkMin: 5, departOffsetMin: 6, rideMin: 12)
        let j380 = busJourney(line: "380", from: Self.stopANearby, fromName: "Stop B", walkMin: 6, departOffsetMin: 8, rideMin: 12)
        let j178 = busJourney(line: "178", from: Self.stopA, fromName: "Stop A", walkMin: 5, departOffsetMin: 10, rideMin: 13)

        let ranked = JourneyRanker.rank([j178, j380, j244], arriveBy: false)
        #expect(ranked.top.count == 1)
        #expect(ranked.more.isEmpty)
        let busLeg = ranked.top[0].journey.transitLegs[0]
        #expect(busLeg.line == "244")
        #expect(busLeg.allLines == ["244", "380", "178"])
        // Adjacent stop coordinate for 380 is preserved so TfL resolves 380's exact stop.
        #expect(busLeg.alternativeLines?.first(where: { $0.line == "380" })?.start == Self.stopANearby)
        #expect(ranked.top[0].otherDepartures.count == 1) // 178 leaves 4 min later; 380 leaves 1 min later (< 2 min)
    }

    @Test func multiLegBusThenTubeFoldsMatchingBusCorridor() {
        func trip(busLine: String, departMin: Double) -> Journey {
            let b0 = Self.t0.addingTimeInterval(departMin * 60)
            let b1 = b0.addingTimeInterval(600)
            let t0 = b1.addingTimeInterval(180)
            let t1 = t0.addingTimeInterval(900)
            let bus = Leg(mode: .bus, line: busLine, fromName: "Stop A", toName: "North Greenwich",
                          departure: b0, arrival: b1, path: [Self.stopA, Self.stopB])
            let tube = Leg(mode: .tube, line: "Jubilee", fromName: "North Greenwich", toName: "Canary Wharf",
                           departure: t0, arrival: t1, path: [Self.stopB, Self.dest])
            return Journey(departure: b0, arrival: t1, legs: [bus, tube],
                           sources: [SourceTag(provider: .tfl, variant: "Fastest")])
        }
        let ranked = JourneyRanker.rank([trip(busLine: "244", departMin: 5), trip(busLine: "380", departMin: 7)], arriveBy: false)
        #expect(ranked.top.count == 1)
        #expect(ranked.top[0].journey.legs[0].allLines == ["244", "380"])
        #expect(ranked.top[0].journey.legs[1].line == "Jubilee")
    }

    @Test func distantStopOrBlockedBusTripsDoNotFold() {
        let j244 = busJourney(line: "244", from: Self.stopA, walkMin: 5, departOffsetMin: 6)
        let jFar = busJourney(line: "472", from: Self.stopFar, walkMin: 8, departOffsetMin: 7)
        let jBlocked = busJourney(line: "380", from: Self.stopA, walkMin: 5, departOffsetMin: 6, blocked: true)

        let ranked = JourneyRanker.rank([j244, jFar, jBlocked], arriveBy: false)
        let all = ranked.top + ranked.more
        #expect(all.count == 3)
        #expect(ranked.top[0].journey.transitLegs[0].allLines == ["244"])
    }

    // MARK: TfL routeOptions parsing & JourneyMerger union

    @Test func tflProviderParsesMultipleRouteOptionsIntoAlternativeLines() throws {
        let json = Data("""
        {"journeys":[{"startDateTime":"2026-12-16T08:00:00","arrivalDateTime":"2026-12-16T08:15:00","legs":[
          {"departureTime":"2026-12-16T08:00:00","arrivalTime":"2026-12-16T08:15:00",
           "departurePoint":{"commonName":"Stop A","platformName":"K"},
           "arrivalPoint":{"commonName":"Stop B"},
           "mode":{"id":"bus"},
           "path":{"lineString":"[[51.491,0.065],[51.491,0.085]]"},
           "routeOptions":[
             {"name":"244","directions":["Abbey Wood"],"lineIdentifier":{"id":"244","name":"244"}},
             {"name":"380","directions":["Belmarsh"],"lineIdentifier":{"id":"380","name":"380"}},
             {"name":"178","directions":["Woolwich"],"lineIdentifier":{"id":"178","name":"178"}}
           ]}
        ]}]}
        """.utf8)
        let parsed = try TfLProvider.parse(json, variant: "Fastest")
        #expect(parsed.count == 1)
        #expect(parsed[0].legs[0].allLines == ["244", "380", "178"])

        // Merging TfL (with alternatives) and Google (without) preserves alternatives.
        var googleCopy = parsed[0]
        googleCopy.sources = [SourceTag(provider: .google, variant: "Fastest")]
        googleCopy.legs[0].alternativeLines = nil
        let merged = JourneyMerger.merge([googleCopy, parsed[0]])
        #expect(merged.count == 1)
        #expect(merged[0].legs[0].allLines == ["244", "380", "178"])
    }

    // MARK: DepartureBoard discovery & batched TfL live multi-bus tracking

    @Test func departureBoardDiscoversAlternativeBusLinesForLiveMap() {
        let leg = busJourney(line: "244").transitLegs[0]
        let board = DepartureBoard(stopName: "Stop A", departures: [
            Departure(id: "d1", line: "380", mode: .bus, lineColor: nil, headsign: "Belmarsh",
                      stopName: "Stop A", stopCoordinate: Self.stopA,
                      scheduled: Self.t0.addingTimeInterval(180), expected: Self.t0.addingTimeInterval(180),
                      isRealtime: true, isCancelled: false, arrivalThere: Self.t0.addingTimeInterval(900)),
            Departure(id: "d2", line: "244", mode: .bus, lineColor: nil, headsign: "Abbey Wood",
                      stopName: "Stop A", stopCoordinate: Self.stopA,
                      scheduled: Self.t0.addingTimeInterval(360), expected: Self.t0.addingTimeInterval(360),
                      isRealtime: true, isCancelled: false, arrivalThere: Self.t0.addingTimeInterval(1080)),
            Departure(id: "d3", line: "999", mode: .bus, lineColor: nil, headsign: "Cancelled",
                      stopName: "Stop A", stopCoordinate: Self.stopA,
                      scheduled: Self.t0.addingTimeInterval(420), expected: Self.t0.addingTimeInterval(420),
                      isRealtime: true, isCancelled: true, arrivalThere: Self.t0.addingTimeInterval(1140)),
        ], plannedID: "d2")

        let extras = board.alternativeBusLines(for: leg)
        #expect(extras.map(\.line) == ["380"])
    }

    @Test func batchedArrivalsRequestUsesSingleCommaSeparatedTfLPath() {
        let req = TfLBuses.arrivalsRequest(lineIDs: ["244", "380", "244", "N1"], appKey: nil)
        #expect(req.url?.path == "/Line/244,380,n1/Arrivals")
    }

    @Test func multiBusLiveTrackingShows380In3MinAlongside244In6MinAndTracksCaught380() async throws {
        let fakeClock = MultiBusClock(Self.t0)
        let counter = MultiBusRequestCounter()
        let s0 = Coordinate(latitude: 51.4910, longitude: 0.0550)
        let s1 = Self.stopA
        let s2 = Coordinate(latitude: 51.4910, longitude: 0.0750)
        let s3 = Self.stopB

        // 380 is 3 min away at Stop A (180 s), 244 is 6 min away (360 s) — returned together in ONE call!
        let arrivalsJSON = Data("""
        [
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s1","stationName":"Woolwich Stop A","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(180)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s2","stationName":"Mid Stop","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(540)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s3","stationName":"Abbey Wood","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(900)))"},
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s1","stationName":"Woolwich Stop A","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(360)))"},
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s3","stationName":"Abbey Wood","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(1080)))"}
        ]
        """.utf8)

        let route380 = routeJSON("380", bendLat: 51.4913)
        let route244 = routeJSON("244", bendLat: 51.4913)
        // Verify triple-nested GeoJSON lineStrings preserve the road bend off the stop-to-stop chord.
        let parsed380 = try TfLBuses.parseRoutes(route380)
        #expect(parsed380.first?.path.contains(where: { abs($0.latitude - 51.4913) < 0.00001 }) == true)

        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            if path.contains("/Arrivals") {
                await counter.record(path)
                return arrivalsJSON
            }
            if path.contains("/Line/380/") { return route380 }
            return route244
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })

        var journey = busJourney(line: "244", departOffsetMin: 6)
        journey.legs[1].alternativeLines = [
            Leg.AlternativeLine(line: "380", headsign: "Belmarsh", fromName: "Woolwich Stop A", start: s1, end: s3)
        ]
        let watch = try #require(BusWatch(leg: journey.legs[1]))
        #expect(watch.isMultiLine)
        #expect(watch.allLines.map(\.lineID) == ["244", "380"])

        await store.refreshForGo(watch, appKey: nil)
        // ONE single batched TfL arrivals request for both 244 and 380!
        let paths = await counter.paths
        #expect(paths.count == 1)
        #expect(paths[0] == "/Line/244,380/Arrivals")

        // Approaching list shows 380 (3 min) FIRST, then 244 (6 min), and BOTH are rendered live on the map!
        let approaching = store.approaching(at: Self.t0)
        #expect(approaching.map(\.lineName) == ["380", "244"])
        #expect(Set(store.render.buses.map(\.lineName)) == Set(["380", "244"]))

        // Combined Go board includes both 380 (3 min) and 244 (6 min), while keeping 244 as planned
        // for the 5-min walk unless the rider runs and catches the 380!
        let liveBoard = try #require(store.board(for: journey.legs[1], timetable: nil, at: Self.t0))
        #expect(liveBoard.departures.map(\.line) == ["380", "244"])
        #expect(liveBoard.planned?.line == "244")

        // Now simulate the rider running and catching the 380! At t0 + 240 s, Go refreshes live TfL
        // times (keeping the snapshot fresh) while BUS380 has passed Stop A toward Mid Stop.
        fakeClock.now = Self.t0.addingTimeInterval(240)
        await store.refreshForGo(watch, appKey: nil)
        let midPos = Coordinate(latitude: 51.4910, longitude: 0.0700)
        let matched = store.matchBus(for: watch, near: midPos, preferredID: nil, chosenID: nil, at: fakeClock.now)
        #expect(matched?.id == "BUS380")
        #expect(matched?.lineName == "380")
        #expect(store.arrival(of: try #require(matched)) == Self.t0.addingTimeInterval(900))
        let progress = store.rideProgress(for: try #require(matched))
        #expect(progress?.stopsLeft == 1) // nextStop is s2 (index 2), endIndex is s3 (index 3)
        #expect(progress?.nextStopName == "Mid Stop")

        // Verify LiveTrip switches activeLeg banner/Lock Screen to 380 when riding BUS380!
        let query = JourneyQuery(origin: Place(name: "Home", coordinate: Self.home),
                                 destination: Place(name: "Dest", coordinate: Self.dest), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            buses: store, clock: { fakeClock.now },
                            fix: { LiveTrip.Fix(coordinate: midPos, at: fakeClock.now, speed: 6.0, accuracy: 10) },
                            boards: { _ in nil }, loadBoard: { _ in }, routeWalk: { _, _ in nil },
                            alerts: SmartTripDetectionTests.RecordingAlerts(), isOnline: { true })
        trip.take(.boarded(journey.legs[1]))
        #expect(trip.activeLeg(at: 1).line == "380")
        #expect(trip.activityState().lineName == "380")
        _ = (s0, s2)
    }

    @Test func liveTripEnrichesBusWatchFromDepartureBoard() throws {
        let journey = busJourney(line: "244", departOffsetMin: 6)
        let busLeg = journey.legs[1]
        let board = DepartureBoard(stopName: "Woolwich Stop A", departures: [
            Departure(id: "t-380", line: "380", mode: .bus, lineColor: nil, headsign: "Belmarsh",
                      stopName: "Woolwich Stop A", stopCoordinate: Self.stopA,
                      scheduled: Self.t0.addingTimeInterval(180), expected: Self.t0.addingTimeInterval(180),
                      isRealtime: true, isCancelled: false, arrivalThere: Self.t0.addingTimeInterval(900)),
            Departure(id: "t-244", line: "244", mode: .bus, lineColor: nil, headsign: "Abbey Wood",
                      stopName: "Woolwich Stop A", stopCoordinate: Self.stopA,
                      scheduled: Self.t0.addingTimeInterval(360), expected: Self.t0.addingTimeInterval(360),
                      isRealtime: true, isCancelled: false, arrivalThere: Self.t0.addingTimeInterval(1080)),
        ], plannedID: "t-244")
        let query = JourneyQuery(origin: Place(name: "Home", coordinate: Self.home),
                                 destination: Place(name: "Dest", coordinate: Self.dest), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            clock: { Self.t0 }, fix: { LiveTrip.Fix(coordinate: Self.home, at: Self.t0) },
                            boards: { $0.id == busLeg.id ? board : nil }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: SmartTripDetectionTests.RecordingAlerts(), isOnline: { true })
        let watch = try #require(trip.busWatch)
        #expect(watch.allLines.map(\.lineID) == ["244", "380"])
    }

    // MARK: Review regression tests (Astra + Opus)

    @Test func staleResultsPromotesFolded380With244AsAlternativeAndKeepsCardAcrossSearches() {
        let j244 = busJourney(line: "244", walkMin: 5, departOffsetMin: 6, rideMin: 12) // leave +1 min
        let j380 = busJourney(line: "380", walkMin: 5, departOffsetMin: 8, rideMin: 12) // leave +3 min
        let journeys = [j244, j380]

        let ranked = JourneyRanker.rank(journeys, arriveBy: false)
        #expect(ranked.top.count == 1)
        let card = ranked.top[0]
        #expect(card.journey.transitLegs[0].line == "244")
        #expect(card.journey.transitLegs[0].allLines == ["244", "380"])
        #expect(card.otherDepartures == [j380.departure])

        // At +2m15s, the 244 (leave +1m, grace +2m) has gone while the 380 (leave +3m) is still catchable.
        let after244 = Self.t0.addingTimeInterval(135)
        let promoted = StaleResults.leading(card, in: journeys, now: after244)
        #expect(promoted.journey.transitLegs[0].line == "380")
        #expect(promoted.journey.transitLegs[0].allLines == ["380", "244"])
        #expect(!StaleResults.isGone(promoted.journey, now: after244))

        // On a subsequent search where 380 becomes lead, `keeping` 244's signature still recognises the card.
        let nextSearch = JourneyRanker.rank([j380, busJourney(line: "244", walkMin: 5, departOffsetMin: 10, rideMin: 12)],
                                            arriveBy: false, keeping: j244.routeSignature)
        #expect(nextSearch.top.count == 1)
        #expect(nextSearch.top[0].foldedSignatures.contains(j244.routeSignature))
    }

    @Test func disruptedOrDelayedBusDoesNotFoldSilentlyIntoCleanBus() {
        let clean244 = busJourney(line: "244", departOffsetMin: 6)
        let delayed380 = busJourney(line: "380", departOffsetMin: 8, delayed: true)
        let disrupted178 = busJourney(line: "178", departOffsetMin: 9, disrupted: true)

        let ranked = JourneyRanker.rank([clean244, delayed380, disrupted178], arriveBy: false)
        let all = ranked.top + ranked.more
        #expect(all.count == 3)
        #expect(ranked.top[0].journey.transitLegs[0].allLines == ["244"])
    }

    @Test func sixEquivalentBusLinesCapAtFourAlternativesAndPreserveSixthCard() throws {
        let lines = ["244", "380", "178", "96", "422", "161"]
        let journeys = lines.enumerated().map { idx, line in
            busJourney(line: line, departOffsetMin: 6 + Double(idx) * 0.5)
        }
        let ranked = JourneyRanker.rank(journeys, arriveBy: false)
        let allCards = ranked.top + ranked.more
        #expect(allCards.count == 2)
        let card1Leg = allCards[0].journey.transitLegs[0]
        let card2Leg = allCards[1].journey.transitLegs[0]
        #expect(card1Leg.allLines.count == 5)
        #expect(card2Leg.allLines == ["161"])

        // Every advertised line on every card is representable in BusWatch (no silently dropped lines).
        for card in allCards {
            let leg = card.journey.transitLegs[0]
            let watch = try #require(BusWatch(leg: leg))
            #expect(Set(watch.allLines.map(\.lineName)) == Set(leg.allLines))
        }
    }

    @Test func busWatchCanonicalSortPreventsTaskRestartsOnBoardReordering() throws {
        let leg = busJourney(line: "244").legs[1]
        let alt380 = Leg.AlternativeLine(line: "380", start: Self.stopA, end: Self.stopB)
        let alt178 = Leg.AlternativeLine(line: "178", start: Self.stopA, end: Self.stopB)

        let watchA = try #require(BusWatch(leg: leg, extraLines: [alt380, alt178]))
        let watchB = try #require(BusWatch(leg: leg, extraLines: [alt178, alt380]))
        #expect(watchA == watchB)
        #expect(watchA.alternatives.map(\.lineName) == ["178", "380"])
    }

    @Test func watchUpgradeRespects30SecondArrivalsThrottleAcrossGoAndMap() async throws {
        let fakeClock = MultiBusClock(Self.t0)
        let counter = MultiBusRequestCounter()
        let gate = MultiBusSleepGate()

        let route244 = routeJSON("244")
        let route380 = routeJSON("380")
        let arrivals244 = Data("""
        [
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s1","stationName":"Woolwich Stop A","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(360)))"},
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s3","stationName":"Abbey Wood","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(1080)))"}
        ]
        """.utf8)
        let arrivalsBoth = Data("""
        [
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s1","stationName":"Woolwich Stop A","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(360)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s1","stationName":"Woolwich Stop A","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(180)))"}
        ]
        """.utf8)

        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            if path.contains("/Arrivals") {
                await counter.record(path)
                return path.contains("380") ? arrivalsBoth : arrivals244
            }
            return path.contains("/Line/380/") ? route380 : route244
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now }, sleeper: { wait in
            await gate.sleep(wait)
        })

        let leg244 = busJourney(line: "244").legs[1]
        let watch244 = try #require(BusWatch(leg: leg244))
        let watch244And380 = try #require(BusWatch(leg: leg244, extraLines: [
            Leg.AlternativeLine(line: "380", headsign: "Belmarsh", start: Self.stopA, end: Self.stopB)
        ]))

        // t = 0: Go fetches 244.
        await store.refreshForGo(watch244, appKey: nil)
        #expect(await counter.paths == ["/Line/244/Arrivals"])
        #expect(store.render.buses.contains(where: { $0.lineName == "244" }))

        // t = 1: board discovers 380 -> Go upgrades watch; 244 marker stays visible & no 2nd request goes out!
        fakeClock.now = Self.t0.addingTimeInterval(1)
        await store.refreshForGo(watch244And380, appKey: nil)
        #expect(await counter.paths == ["/Line/244/Arrivals"])
        #expect(store.render.buses.contains(where: { $0.lineName == "244" }))

        // t = 2: switch to foreground map poller -> still throttled until t = 30, 244 marker preserved!
        fakeClock.now = Self.t0.addingTimeInterval(2)
        let mapTask = Task { await store.run(watch244And380, isGoMode: true, appKey: nil) }
        await gate.waitForPollSleep()
        #expect(await counter.paths == ["/Line/244/Arrivals"])
        #expect(store.render.buses.contains(where: { $0.lineName == "244" }))

        // t = 25: still inside 30-second window (wait = 5 s).
        fakeClock.now = Self.t0.addingTimeInterval(25)
        await gate.resumePoll()
        await gate.waitForPollSleep()
        #expect(await counter.paths == ["/Line/244/Arrivals"])

        // t = 30: now eligible -> sends batched /Line/244,380/Arrivals!
        fakeClock.now = Self.t0.addingTimeInterval(30)
        await gate.resumePoll()
        await gate.waitForPollSleep()
        #expect(await counter.paths == ["/Line/244/Arrivals", "/Line/244,380/Arrivals"])
        #expect(Set(store.render.buses.map(\.lineName)) == Set(["244", "380"]))

        mapTask.cancel()
        await gate.finishAll()
        await mapTask.value
    }

    @Test func transientRouteLookupFailureRetriesAndAdds380OnLaterPollCycle() async throws {
        let fakeClock = MultiBusClock(Self.t0)
        let counter = MultiBusRequestCounter()
        let gate = MultiBusSleepGate()
        let flag = MultiBusToggle(true)

        let route244 = routeJSON("244")
        let route380 = routeJSON("380")
        let arrivals = Data("""
        [
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s1","stationName":"Woolwich Stop A","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(360)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s1","stationName":"Woolwich Stop A","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(180)))"}
        ]
        """.utf8)

        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            if path.contains("/Arrivals") {
                await counter.record(path)
                return arrivals
            }
            if path.contains("/Line/380/") {
                if await flag.value { throw URLError(.timedOut) }
                return route380
            }
            return route244
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now }, sleeper: { wait in
            await gate.sleep(wait)
        })

        let leg244 = busJourney(line: "244").legs[1]
        let watch = try #require(BusWatch(leg: leg244, extraLines: [
            Leg.AlternativeLine(line: "380", headsign: "Belmarsh", start: Self.stopA, end: Self.stopB)
        ]))

        // First cycle: 380 route fails transiently, 244 still runs live.
        let task = Task { await store.run(watch, isGoMode: false, appKey: nil) }
        await gate.waitForPollSleep()
        #expect(await counter.paths == ["/Line/244/Arrivals"])

        // Restore transport and advance 30 s: 380 resolves and joins the next batch automatically.
        await flag.set(false)
        fakeClock.now = Self.t0.addingTimeInterval(30)
        await gate.resumePoll()
        await gate.waitForPollSleep()
        #expect(await counter.paths == ["/Line/244/Arrivals", "/Line/244,380/Arrivals"])
        #expect(Set(store.render.buses.map(\.lineName)) == Set(["244", "380"]))

        task.cancel()
        await gate.finishAll()
        await task.value
    }

    @Test func autoBoardsAlternative380RunningOnDifferentStreetWithoutTap() async throws {
        let fakeClock = MultiBusClock(Self.t0)
        // 244 runs along lat 51.4910; 380 curves onto a parallel road at lat 51.4925 (~167 m north,
        // well outside the 65 m on-line distance of 244's primary leg path).
        let route244 = routeJSON("244", bendLat: 51.4910, midLat: 51.4910)
        let route380 = routeJSON("380", bendLat: 51.4925, midLat: 51.4925)
        let arrivals = Data("""
        [
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s1","stationName":"Woolwich Stop A","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(-30)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s2","stationName":"Mid Stop","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(90)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s3","stationName":"Abbey Wood","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(300)))"}
        ]
        """.utf8)

        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            if path.contains("/Arrivals") { return arrivals }
            return path.contains("/Line/380/") ? route380 : route244
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })

        var journey = busJourney(line: "244", walkMin: 0, departOffsetMin: 0)
        journey.legs = [journey.legs[1], journey.legs[2]] // Start at the bus leg
        journey.legs[0].alternativeLines = [
            Leg.AlternativeLine(line: "380", headsign: "Belmarsh", start: Self.stopA, end: Self.stopB)
        ]
        let watch = try #require(BusWatch(leg: journey.legs[0]))
        await store.refreshForGo(watch, appKey: nil)

        // Verify 380's stop-to-stop road path diverges > 150 m from 244's path.
        let p1 = Coordinate(latitude: 51.4925, longitude: 0.0700)
        let p2 = Coordinate(latitude: 51.4925, longitude: 0.0725)
        #expect((PathProgress.locate(p1, on: journey.legs[0].path)?.distanceFromPath ?? 0) > 150)

        var currentFix = LiveTrip.Fix(coordinate: p1, at: Self.t0, speed: 7.0, accuracy: 10)
        let query = JourneyQuery(origin: Place(name: "Stop A", coordinate: Self.stopA),
                                 destination: Place(name: "Dest", coordinate: Self.dest), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            buses: store, clock: { fakeClock.now }, fix: { currentFix },
                            boards: { _ in nil }, loadBoard: { _ in }, routeWalk: { _, _ in nil },
                            alerts: SmartTripDetectionTests.RecordingAlerts(), isOnline: { true })

        trip.refresh()
        #expect(!trip.boarded)

        fakeClock.now = Self.t0.addingTimeInterval(20)
        currentFix = LiveTrip.Fix(coordinate: p2, at: fakeClock.now, speed: 7.0, accuracy: 10)
        trip.refresh()
        #expect(trip.boarded)
    }

    @Test func parallelStreet244DoesNotWinMatchOrCorroborationOverNearby380() async throws {
        let fakeClock = MultiBusClock(Self.t0)
        // 244 runs on Street A (lat 51.4910); 380 runs ~400 m north on parallel Street B (lat 51.4946).
        let route244 = routeJSON("244", bendLat: 51.4910, midLat: 51.4910, stopALat: 51.4910, stopBLat: 51.4910)
        let route380 = routeJSON("380", bendLat: 51.4946, midLat: 51.4946, stopALat: 51.4946, stopBLat: 51.4946)
        // Both BUS244 and BUS380 are halfway between Stop A (lon 0.065) and Mid Stop (lon 0.075),
        // at lon ~0.070 — identical projected along-route position, 400 m apart sideways.
        let arrivals = Data("""
        [
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s1","stationName":"Woolwich Stop A","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(-60)))"},
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s2","stationName":"Mid Stop","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(60)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s1","stationName":"Woolwich Stop A","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(-60)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s2","stationName":"Mid Stop","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(60)))"}
        ]
        """.utf8)

        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            if path.contains("/Arrivals") { return arrivals }
            return path.contains("/Line/380/") ? route380 : route244
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })

        let stop380Start = Coordinate(latitude: 51.4946, longitude: 0.0650)
        let stop380End = Coordinate(latitude: 51.4946, longitude: 0.0850)
        var leg244 = busJourney(line: "244").legs[1]
        leg244.alternativeLines = [Leg.AlternativeLine(line: "380", start: stop380Start, end: stop380End)]
        let watch = try #require(BusWatch(leg: leg244))
        await store.refreshForGo(watch, appKey: nil)

        // Rider is on Street B right beside BUS380 (400 m sideways from BUS244).
        let riderOn380 = Coordinate(latitude: 51.4946, longitude: 0.0700)
        // Even with BUS244 previously locked/chosen, both matching functions select BUS380!
        let matched = store.matchBus(for: watch, near: riderOn380, preferredID: "BUS244", chosenID: "BUS244", at: Self.t0)
        #expect(matched?.id == "BUS380")
        let corroborated = store.corroboratingBus(for: watch, near: riderOn380, chosenID: "BUS244", at: Self.t0)
        #expect(corroborated?.id == "BUS380")
    }

    /// One line's times kept up don't vouch for another's that stopped coming: its buses leave the map,
    /// and Go doesn't find you on one where it was two minutes ago.
    @Test func aLineTfLStoppedAnsweringForIsNotFreshBecauseAnotherIs() async throws {
        let fakeClock = MultiBusClock(Self.t0)
        let route244 = routeJSON("244"), route380 = routeJSON("380")
        func times(_ lines: String...) -> Data {
            let calls = lines.flatMap { line in [(line, 1, 400.0), (line, 2, 600.0)] }.map { line, stop, due in
                """
                {"vehicleId":"BUS\(line)","lineId":"\(line)","lineName":"\(line)","direction":"outbound","naptanId":"\(line)-s\(stop)",
                 "stationName":"Stop \(stop)","destinationName":"Abbey Wood","expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(due)))"}
                """
            }
            return Data("[\(calls.joined(separator: ","))]".utf8)
        }
        let times244 = times("244"), both = times("244", "380")
        let isDown = MultiBusToggle(false)
        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            guard path.contains("/Arrivals") else { return path.contains("/Line/380/") ? route380 : route244 }
            guard path.contains("380") else { return times244 }
            if await isDown.value { throw URLError(.timedOut) }
            return both
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })
        var leg = busJourney(line: "244").legs[1]
        leg.alternativeLines = [Leg.AlternativeLine(line: "380", start: Self.stopA, end: Self.stopB)]
        let watch = try #require(BusWatch(leg: leg))
        await store.refreshForGo(watch, appKey: nil)
        #expect(Set(store.buses(at: fakeClock.now).map(\.id)) == ["BUS244", "BUS380"])

        // The 244 is asked about for a card on the list too, so the 380 is left to be asked about alone.
        await isDown.set(true)
        fakeClock.now = Self.t0.addingTimeInterval(132)
        await store.rides.refresh([try #require(BusWatch(leg: busJourney(line: "244").legs[1]))], appKey: nil)
        await store.refreshForGo(watch, appKey: nil)
        #expect(store.isFresh(at: fakeClock.now))
        #expect(store.buses(at: fakeClock.now).map(\.id) == ["BUS244"])
        #expect(!store.render.buses.map(\.id).contains("BUS380"))
    }

    @Test func bunchedCorridorPrefersDeparted380AndResolvesReverseBoardedLogContradiction() async throws {
        let fakeClock = MultiBusClock(Self.t0)
        let route244 = routeJSON("244")
        let route380 = routeJSON("380")
        // Part A: BUS244 (chosen) is still APPROACHING Stop A (due in 20 s), while BUS380 already
        // DEPARTED Stop A and is approaching Mid Stop right beside the rider.
        let arrivalsDeparted380 = Data("""
        [
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s1","stationName":"Woolwich Stop A","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(20)))"},
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s2","stationName":"Mid Stop","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(240)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s1","stationName":"Woolwich Stop A","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(-40)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s2","stationName":"Mid Stop","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(120)))"}
        ]
        """.utf8)
        // Part B: BUS244 has departed and is right beside the rider (reverse case: boarding log guessed 380,
        // live TfL confirms 244!).
        let arrivalsConfirmed244 = Data("""
        [
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s1","stationName":"Woolwich Stop A","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(-60)))"},
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s2","stationName":"Mid Stop","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(120)))"},
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s3","stationName":"Abbey Wood","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(420)))"}
        ]
        """.utf8)

        let mode = MultiBusToggle(false)
        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            if path.contains("/Arrivals") {
                return await mode.value ? arrivalsConfirmed244 : arrivalsDeparted380
            }
            return path.contains("/Line/380/") ? route380 : route244
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })

        var journey = busJourney(line: "244", walkMin: 0, departOffsetMin: 0)
        journey.legs = [journey.legs[1], journey.legs[2]]
        journey.legs[0].alternativeLines = [
            Leg.AlternativeLine(line: "380", headsign: "Belmarsh", start: Self.stopA, end: Self.stopB)
        ]
        let watch = try #require(BusWatch(leg: journey.legs[0]))
        await store.refreshForGo(watch, appKey: nil)

        // Rider just passed Stop A on BUS380 while BUS244 is still approaching Stop A.
        let justPastStop = Coordinate(latitude: 51.4910, longitude: 0.0672)
        let picked = store.matchBus(for: watch, near: justPastStop, preferredID: nil, chosenID: "BUS244", at: Self.t0)
        #expect(picked?.id == "BUS380")

        // Part B: Reverse contradiction (plan is 244, boarding log records 380, live match confirms 244).
        await mode.set(true)
        fakeClock.now = Self.t0.addingTimeInterval(50)
        await store.refreshForGo(watch, appKey: nil)

        let boardOnly380 = DepartureBoard(stopName: "Woolwich Stop A", departures: [
            Departure(id: "dep-380", line: "380", mode: .bus, lineColor: nil, headsign: "Belmarsh",
                      stopName: "Woolwich Stop A", stopCoordinate: Self.stopA,
                      scheduled: fakeClock.now, expected: fakeClock.now,
                      isRealtime: true, isCancelled: false, arrivalThere: fakeClock.now.addingTimeInterval(600))
        ], plannedID: "dep-380")
        let query = JourneyQuery(origin: Place(name: "Stop A", coordinate: Self.stopA),
                                 destination: Place(name: "Dest", coordinate: Self.dest), time: .leaveNow)
        let midPos = Coordinate(latitude: 51.4910, longitude: 0.0680)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            buses: store, clock: { fakeClock.now },
                            fix: { LiveTrip.Fix(coordinate: midPos, at: fakeClock.now, speed: 6.0, accuracy: 10) },
                            boards: { _ in boardOnly380 }, loadBoard: { _ in }, routeWalk: { _, _ in nil },
                            alerts: SmartTripDetectionTests.RecordingAlerts(), isOnline: { true })
        trip.take(.boarded(journey.legs[0]))
        #expect(trip.yourDeparture?.line == "380")
        // Two ticks confirm live match 244 over the 380 boarding log in both activeLeg and Lock Screen!
        trip.refresh()
        fakeClock.now = fakeClock.now.addingTimeInterval(2)
        trip.refresh()
        #expect(trip.activeLeg(at: 0).line == "244")
        #expect(trip.activityState().lineName == "244")
    }

    @Test func boardDiscoveredAlternativeBusRemainsTrackedAfterTimetableRefreshDropsIt() async throws {
        let fakeClock = MultiBusClock(Self.t0)
        let route244 = routeJSON("244")
        let route380 = routeJSON("380")
        let arrivals = Data("""
        [
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s1","stationName":"Woolwich Stop A","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(-60)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s2","stationName":"Mid Stop","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(180)))"},
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s3","stationName":"Abbey Wood","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(540)))"}
        ]
        """.utf8)

        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            if path.contains("/Arrivals") { return arrivals }
            return path.contains("/Line/380/") ? route380 : route244
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })

        var journey = busJourney(line: "244", walkMin: 0, departOffsetMin: 0)
        journey.legs = [journey.legs[1], journey.legs[2]] // No planned alternativeLines on leg!
        let busLeg = journey.legs[0]

        let boardWith380 = DepartureBoard(stopName: "Woolwich Stop A", departures: [
            Departure(id: "b-380", line: "380", mode: .bus, lineColor: nil, headsign: "Belmarsh",
                      stopName: "Woolwich Stop A", stopCoordinate: Self.stopA,
                      scheduled: Self.t0, expected: Self.t0,
                      isRealtime: true, isCancelled: false, arrivalThere: Self.t0.addingTimeInterval(540)),
            Departure(id: "b-244", line: "244", mode: .bus, lineColor: nil, headsign: "Abbey Wood",
                      stopName: "Woolwich Stop A", stopCoordinate: Self.stopA,
                      scheduled: Self.t0.addingTimeInterval(360), expected: Self.t0.addingTimeInterval(360),
                      isRealtime: true, isCancelled: false, arrivalThere: Self.t0.addingTimeInterval(1080)),
        ], plannedID: "b-244")
        let boardOnly244 = DepartureBoard(stopName: "Woolwich Stop A", departures: [
            boardWith380.departures[1]
        ], plannedID: "b-244")

        var activeBoard = boardWith380
        let midPos = Coordinate(latitude: 51.4910, longitude: 0.0680)
        let query = JourneyQuery(origin: Place(name: "Stop A", coordinate: Self.stopA),
                                 destination: Place(name: "Dest", coordinate: Self.dest), time: .leaveNow)
        let trip = LiveTrip(journey: journey, query: query, location: LocationService(), departures: DepartureStore(),
                            buses: store, clock: { fakeClock.now },
                            fix: { LiveTrip.Fix(coordinate: midPos, at: fakeClock.now, speed: 6.0, accuracy: 10) },
                            boards: { $0.id == busLeg.id ? activeBoard : nil }, loadBoard: { _ in },
                            routeWalk: { _, _ in nil }, alerts: SmartTripDetectionTests.RecordingAlerts(), isOnline: { true })

        let initialWatch = try #require(trip.busWatch)
        #expect(initialWatch.allLines.map(\.lineID) == ["244", "380"])
        await store.refreshForGo(initialWatch, appKey: nil)

        trip.take(.boarded(busLeg))
        trip.refresh()
        fakeClock.now = Self.t0.addingTimeInterval(2)
        trip.refresh()
        #expect(trip.yourBus?.lineName == "380")

        // Timetable refreshes and drops 380: Go STILL keeps 380 in busWatch, yourBus, ETA, and stops-left!
        activeBoard = boardOnly244
        let afterRefreshWatch = try #require(trip.busWatch)
        #expect(afterRefreshWatch.allLines.map(\.lineID) == ["244", "380"])
        #expect(trip.yourBus?.id == "BUS380")
        #expect(trip.rideProgress?.stopsLeft == 1)
    }

    @Test func boardDoesNotSwitchPlannedBusToEarlierUnreachableAlternative() async throws {
        let fakeClock = MultiBusClock(Self.t0)
        let route244 = routeJSON("244")
        let route380 = routeJSON("380")
        // Planned 244 is at +6 min, actually running at +9 min; 380 is at +3 min (too soon for a 5-min walk).
        let arrivals = Data("""
        [
          {"vehicleId":"BUS380","lineId":"380","lineName":"380","direction":"outbound",
           "naptanId":"380-s1","stationName":"Woolwich Stop A","destinationName":"Belmarsh",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(180)))"},
          {"vehicleId":"BUS244","lineId":"244","lineName":"244","direction":"outbound",
           "naptanId":"244-s1","stationName":"Woolwich Stop A","destinationName":"Abbey Wood",
           "expectedArrival":"\(Time.isoString(Self.t0.addingTimeInterval(540)))"}
        ]
        """.utf8)

        let store = LiveBusStore(transport: { req in
            let path = req.url?.path ?? ""
            if path.contains("/Arrivals") { return arrivals }
            return path.contains("/Line/380/") ? route380 : route244
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })

        var leg244 = busJourney(line: "244", walkMin: 5, departOffsetMin: 6).legs[1]
        leg244.alternativeLines = [Leg.AlternativeLine(line: "380", start: Self.stopA, end: Self.stopB)]
        let watch = try #require(BusWatch(leg: leg244))
        await store.refreshForGo(watch, appKey: nil)

        let board = try #require(store.board(for: leg244, timetable: nil, at: Self.t0))
        #expect(board.departures.map(\.line) == ["380", "244"])
        // Keeps the catchable 244 (+9 min) as `planned`, never switching to the 380 (+3 min) you'd miss!
        #expect(board.planned?.line == "244")
    }
}

private final class MultiBusClock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private actor MultiBusRequestCounter {
    private(set) var paths: [String] = []
    func record(_ path: String) { paths.append(path) }
}

private actor MultiBusToggle {
    private(set) var value: Bool
    init(_ value: Bool) { self.value = value }
    func set(_ newValue: Bool) { value = newValue }
}

/// Deterministic sleep gate for testing `LiveBusStore.run` polling loops without real-time delays.
private actor MultiBusSleepGate {
    private var pollWaiter: CheckedContinuation<Void, Never>?
    private var pollArrived: CheckedContinuation<Void, Never>?
    private var pollIsSleeping = false
    private var finished = false

    func sleep(_ seconds: TimeInterval) async {
        guard !finished else { return }
        if seconds <= 2.0 {
            // Motion loop tick: yield gently until cancelled/finished.
            try? await Task.sleep(for: .milliseconds(25))
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if finished {
                cont.resume()
                return
            }
            pollWaiter = cont
            pollIsSleeping = true
            if let arrived = pollArrived {
                pollArrived = nil
                arrived.resume()
            }
        }
    }

    func waitForPollSleep() async {
        if pollIsSleeping { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if pollIsSleeping || finished {
                cont.resume()
            } else {
                pollArrived = cont
            }
        }
    }

    func resumePoll() {
        pollIsSleeping = false
        if let cont = pollWaiter {
            pollWaiter = nil
            cont.resume()
        }
    }

    func finishAll() {
        finished = true
        pollIsSleeping = false
        if let cont = pollWaiter {
            pollWaiter = nil
            cont.resume()
        }
        if let arrived = pollArrived {
            pollArrived = nil
            arrived.resume()
        }
    }
}
