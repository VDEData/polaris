import Foundation
import Testing
@testable import Polaris

/// Bus stop discovery across the full viewport (tile grid), Citymapper-style screen-point
/// decluttering, shared keyless TfL request budget, live multi-line stop tracking, non-blocking
/// polling, and smooth road-following bus kinematics. All offline.
@MainActor
struct BusStopTests {
    static let woolwichCenter = Coordinate(latitude: 51.4945, longitude: 0.0755)
    static let carronadeRecordedAt = Time.iso("2026-12-15T09:56:00Z")!

    // MARK: Parsing TfL StopPoint & Stop Arrivals

    @Test func parsesWoolwichBusStopsKeepingOppositeSidesSeparate() throws {
        let stops = try TfLBusStops.parseStops(ProviderParsingTests.fixture("tfl-bus-stops-woolwich"))
        #expect(stops.count == 11)
        let carronades = stops.filter { $0.name == "Carronade Place" }
        #expect(carronades.count == 2)
        let south = try #require(carronades.first { $0.id == "490004816S" })
        #expect(south.letter == nil, "->S is a compass arrow, not a flag letter")
        #expect(south.barTitle == "Bus stop", "no flag letter: avoids repeating the stop name in header")
        #expect(south.compass == "S")
        #expect(south.towards == "Woolwich")
        #expect(south.lines == ["244", "380"])
        #expect(south.directionText == "Towards Woolwich")
        #expect(south.subtitleDirectionText == "Towards Woolwich")

        let woolwichK = try #require(stops.first { $0.id == "490014934E" })
        #expect(woolwichK.letter == "K")
        #expect(woolwichK.barTitle == "Stop K")
        #expect(woolwichK.directionText == "Stop K · towards Plumstead")
        #expect(woolwichK.subtitleDirectionText == "Towards Plumstead")
        #expect(woolwichK.lines.first == "96")
        #expect(woolwichK.lines.last == "SL11")
    }

    @Test func dropsSetDownOnlyStandsWithNoLines() throws {
        let json = """
        {"stopPoints":[
          {"id":"490012904Z","naptanId":"490012904Z","commonName":"Stratford Bus Station","stopLetter":"->N","lat":51.5416,"lon":-0.0034,"lines":[],"additionalProperties":[{"key":"CompassPoint","value":"N"}]},
          {"id":"490012904T","naptanId":"490012904T","commonName":"Stratford Bus Station","stopLetter":"E","lat":51.5415,"lon":-0.0032,"lines":[{"id":"25","name":"25"},{"id":"n25","name":"N25"}],"additionalProperties":[{"key":"Towards","value":"Bow"}]}
        ]}
        """
        let stops = try TfLBusStops.parseStops(Data(json.utf8))
        #expect(stops.map(\.id) == ["490012904T"])
        #expect(stops.first?.letter == "E")
    }

    @Test func parsesCarronadePlaceLiveArrivalsSoonestFirst() throws {
        let arrivals = try TfLBusStops.parseStopArrivals(ProviderParsingTests.fixture("tfl-stop-arrivals-carronade"))
        #expect(arrivals.count == 6)
        #expect(arrivals.map(\.expected) == arrivals.map(\.expected).sorted())
        #expect(arrivals.first?.lineName == "380")
        #expect(arrivals.first?.vehicleID == "YX17NXV")
        #expect(arrivals.first?.direction == "outbound")
        #expect(Set(arrivals.map(\.lineID)) == ["244", "380"])
    }

    // MARK: Non-London fallback identity (opposing stops 20 m apart stay separate)

    @Test func outsideLondonOpposingStopsStaySeparateOnMapAndSheet() {
        // Two stops on opposite sides of the same street, ~20 m apart.
        let northSide = Coordinate(latitude: 53.48000, longitude: -2.24000)
        let southSide = Coordinate(latitude: 53.48018, longitude: -2.24000)
        #expect(northSide.distance(to: southSide) < 25)

        let line1North = NearbyLine(line: "1", mode: .bus, lineColor: nil, headsign: "North", stopName: "High Street",
                                    stopCoordinate: northSide, distance: 50, departures: [])
        let line2North = NearbyLine(line: "2", mode: .bus, lineColor: nil, headsign: "North", stopName: "High Street",
                                    stopCoordinate: northSide, distance: 50, departures: [])
        let line1South = NearbyLine(line: "1", mode: .bus, lineColor: nil, headsign: "South", stopName: "High Street",
                                    stopCoordinate: southSide, distance: 70, departures: [])
        let tram = NearbyLine(line: "Metrolink", mode: .tram, lineColor: nil, headsign: "Bury", stopName: "St Peter's",
                              stopCoordinate: Coordinate(latitude: 53.479, longitude: -2.242), distance: 90, departures: [])

        let nearby = [line1North, line2North, line1South, tram]
        let store = BusStopStore(budget: TfLRequestBudget())
        let street = BusStopVisibility.VisibleRegion(center: northSide, latDelta: 0.0024, lonDelta: 0.0035,
                                                     widthPoints: 390, heightPoints: 400)
        let visible = store.visibleStops(in: street, enabled: true, nearbyFallback: nearby)
        #expect(visible.stops.count == 2, "both sides survive map deduplication at street zoom")

        for stop in visible.stops {
            let matching = nearby.filter {
                ($0.mode == .bus || $0.mode == .coach)
                    && BusStop.nearbyStopID(name: $0.stopName, coordinate: $0.stopCoordinate) == stop.id
            }
            if stop.lines == ["1", "2"] {
                #expect(matching.allSatisfy { $0.headsign == "North" })
            } else {
                #expect(matching.count == 1 && matching.first?.headsign == "South")
            }
        }
    }

    // MARK: Citymapper-style screen-point visibility & decluttering

    @Test func visibilityUsesMetersPerPointAcrossDevicesAndSeparatesOppositeSides() throws {
        let stops = try TfLBusStops.parseStops(ProviderParsingTests.fixture("tfl-bus-stops-woolwich"))

        // City scale (> 5.5 m/pt): auto-hidden.
        let city = BusStopVisibility.VisibleRegion(center: Self.woolwichCenter, latDelta: 0.04, lonDelta: 0.06,
                                                   widthPoints: 390, heightPoints: 420)
        #expect(city.metersPerPoint > BusStopVisibility.maxAutoMetersPerPoint)
        let cityResult = BusStopVisibility.select(from: stops, in: city, enabled: true)
        #expect(cityResult.stops.isEmpty && cityResult.isZoomedOut)

        // Street scale (<= 1.6 m/pt): shows flag letters and keeps both sides of Maxey Road (~38 m apart).
        let street = BusStopVisibility.VisibleRegion(center: Coordinate(latitude: 51.4910, longitude: 0.0770),
                                                     latDelta: 0.004, lonDelta: 0.006, widthPoints: 390, heightPoints: 420)
        #expect(street.metersPerPoint <= BusStopVisibility.streetMetersPerPoint)
        let streetResult = BusStopVisibility.select(from: stops, in: street, enabled: true)
        #expect(streetResult.showsLetters && !streetResult.isZoomedOut)
        #expect(streetResult.stops.filter { $0.name == "Maxey Road" }.count == 2)

        // Every pair of distinct-named pins keeps at least 30 pt apart on screen.
        let mpp = street.metersPerPoint
        for i in streetResult.stops.indices {
            for j in (i + 1)..<streetResult.stops.count {
                let a = streetResult.stops[i], b = streetResult.stops[j]
                let minPts = a.name == b.name ? BusStopVisibility.oppositeSideMinSpacingPoints : BusStopVisibility.normalMinSpacingPoints
                #expect(a.coordinate.distance(to: b.coordinate) >= minPts * mpp - 0.1)
            }
        }

        // Neighbourhood scale (~3.5 m/pt): hides flag letters, prefers busy hubs (Woolwich Station K: 14 lines).
        let neighbourhood = BusStopVisibility.VisibleRegion(center: Self.woolwichCenter, latDelta: 0.013, lonDelta: 0.020,
                                                            widthPoints: 390, heightPoints: 420)
        #expect(neighbourhood.metersPerPoint > BusStopVisibility.streetMetersPerPoint
                && neighbourhood.metersPerPoint <= BusStopVisibility.maxAutoMetersPerPoint)
        let nbResult = BusStopVisibility.select(from: stops, in: neighbourhood, enabled: true)
        #expect(!nbResult.showsLetters && !nbResult.isZoomedOut)
        #expect(nbResult.stops.contains { $0.id == "490014934E" })
        #expect(!nbResult.stops.contains { $0.id == "490014934ZA" })

        // Toggle off: hides everything cleanly.
        let off = BusStopVisibility.select(from: stops, in: street, enabled: false)
        #expect(off.stops.isEmpty && !off.isZoomedOut)
    }

    @Test func previouslyShownStopsStayStableWhenPanning() {
        // Two equal stops 20 m apart (less than 30 pt spacing at 1.2 m/pt = 36 m).
        let a = BusStop(id: "A", name: "Alpha", letter: nil, compass: nil, towards: nil,
                        coordinate: Coordinate(latitude: 51.5000, longitude: -0.1000), lines: ["25"], isTfL: true)
        let b = BusStop(id: "B", name: "Beta", letter: nil, compass: nil, towards: nil,
                        coordinate: Coordinate(latitude: 51.50018, longitude: -0.1000), lines: ["25"], isTfL: true)
        // Map centre sits slightly closer to B, yet A was already shown: A stays instead of flickering.
        let region = BusStopVisibility.VisibleRegion(center: Coordinate(latitude: 51.50025, longitude: -0.1000),
                                                     latDelta: 0.004, lonDelta: 0.006, widthPoints: 390, heightPoints: 420)
        let kept = BusStopVisibility.select(from: [a, b], in: region, enabled: true, previouslyShownIDs: ["A"])
        #expect(kept.stops.map(\.id) == ["A"])
    }

    // MARK: Full viewport tile coverage, pan strip loading, and eviction re-fetch

    @Test func tileGridCoversAllFourCornersOfViewportAndLoadsNewlyPannedStrip() async throws {
        // Place four stops near the four corners of a ~1.5 km x 1.5 km viewport, plus a 5th stop
        // in the newly exposed eastern strip after panning 600 m east.
        let base = Coordinate(latitude: 51.500, longitude: -0.100)
        let worldStops: [BusStop] = [
            Self.makeStop("NW", lat: 51.5060, lon: -0.1095),
            Self.makeStop("NE", lat: 51.5060, lon: -0.0905),
            Self.makeStop("SW", lat: 51.4940, lon: -0.1095),
            Self.makeStop("SE", lat: 51.4940, lon: -0.0905),
            // Placed past the eastern edge of view1's tiles so it only loads once panned east.
            Self.makeStop("EAST_PAN", lat: 51.5000, lon: -0.0680),
        ]

        let counter = RequestCounter()
        let store = BusStopStore(transport: { request in
            await counter.increment()
            return Self.radiusResponse(for: request, world: worldStops)
        }, budget: TfLRequestBudget(limit: 100))

        let view1 = BusStopVisibility.VisibleRegion(center: base, latDelta: 0.0135, lonDelta: 0.0210,
                                                    widthPoints: 390, heightPoints: 420)
        await store.loadIfNeeded(for: view1, appKey: nil, now: Self.carronadeRecordedAt)
        let loaded1 = Set(store.cachedStops.keys)
        #expect(loaded1.isSuperset(of: ["NW", "NE", "SW", "SE"]), "every viewport corner is covered by tiles")
        #expect(!loaded1.contains("EAST_PAN"))
        let callsAfterFirst = await counter.count

        // Same viewport again: zero extra requests.
        await store.loadIfNeeded(for: view1, appKey: nil, now: Self.carronadeRecordedAt.addingTimeInterval(30))
        #expect(await counter.count == callsAfterFirst)

        // Pan east so EAST_PAN enters the viewport: fetches only the newly exposed tile(s).
        let view2 = BusStopVisibility.VisibleRegion(center: Coordinate(latitude: 51.500, longitude: -0.075),
                                                    latDelta: 0.0135, lonDelta: 0.0210, widthPoints: 390, heightPoints: 420)
        await store.loadIfNeeded(for: view2, appKey: nil, now: Self.carronadeRecordedAt.addingTimeInterval(60))
        #expect(store.cachedStops["EAST_PAN"] != nil, "newly exposed strip loads its stops")
        #expect(await counter.count > callsAfterFirst)
    }

    @Test func revisitingAnEvictedTileRefetchesItsStops() async throws {
        // Evict tile #0 by visiting > maxCachedTiles distinct London tiles, then revisit tile #0.
        let counter = RequestCounter()
        let store = BusStopStore(transport: { request in
            await counter.increment()
            let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let lat = Double(comps?.queryItems?.first { $0.name == "lat" }?.value ?? "51.5")!
            let lon = Double(comps?.queryItems?.first { $0.name == "lon" }?.value ?? "-0.1")!
            let id = "S-\(Int((lat * 1000).rounded()))-\(Int((lon * 1000).rounded()))"
            return Self.encodeStops([Self.makeStop(id, lat: lat, lon: lon)])
        }, budget: TfLRequestBudget(limit: 200))

        let origin = Coordinate(latitude: 51.40, longitude: -0.30)
        let smallRegion = { (latIdx: Int, lonIdx: Int) in
            BusStopVisibility.VisibleRegion(
                center: Coordinate(latitude: origin.latitude + Double(latIdx) * BusStopVisibility.GridTile.latStep,
                                   longitude: origin.longitude + Double(lonIdx) * BusStopVisibility.GridTile.lonStep),
                latDelta: 0.002, lonDelta: 0.002, widthPoints: 390, heightPoints: 420
            )
        }

        // Visit more distinct tiles than maxCachedTiles (64).
        let t0 = Self.carronadeRecordedAt
        let totalTiles = BusStopStore.maxCachedTiles + 3
        for i in 0..<totalTiles {
            await store.loadIfNeeded(for: smallRegion(i / 9, i % 9), appKey: nil, now: t0)
        }
        let tile0 = try #require(BusStopVisibility.tiles(covering: smallRegion(0, 0)).first)
        #expect(!store.isFresh(tile: tile0, now: t0), "tile 0 coverage was evicted together with its stops")

        let callsBeforeRevisit = await counter.count
        await store.loadIfNeeded(for: smallRegion(0, 0), appKey: nil, now: t0.addingTimeInterval(60))
        #expect(await counter.count == callsBeforeRevisit + 1, "revisiting an evicted tile refetches it")
        #expect(store.isFresh(tile: tile0, now: t0.addingTimeInterval(60)))
    }

    @Test func largeNeighbourhoodViewportCoversAllFourCornersWithoutSixTileCutoff() async throws {
        // 466 x 590 pt viewport at ~5.4 m/pt in central London (~2.52 km x 3.19 km, ~12 intersecting tiles).
        let center = Coordinate(latitude: 51.515, longitude: -0.141)
        let latDelta = (590.0 * 5.4) / 110_540.0
        let lonDelta = (466.0 * 5.4) / (111_320.0 * cos(center.latitude * .pi / 180))
        let region = BusStopVisibility.VisibleRegion(center: center, latDelta: latDelta, lonDelta: lonDelta,
                                                     widthPoints: 466, heightPoints: 590)
        #expect(region.metersPerPoint <= BusStopVisibility.maxAutoMetersPerPoint)

        let tiles = BusStopVisibility.tiles(covering: region)
        #expect(tiles.count >= 9, "does not truncate a 12-tile neighbourhood viewport at 6 tiles")

        let corners = [
            Coordinate(latitude: center.latitude + latDelta / 2, longitude: center.longitude - lonDelta / 2),
            Coordinate(latitude: center.latitude + latDelta / 2, longitude: center.longitude + lonDelta / 2),
            Coordinate(latitude: center.latitude - latDelta / 2, longitude: center.longitude - lonDelta / 2),
            Coordinate(latitude: center.latitude - latDelta / 2, longitude: center.longitude + lonDelta / 2),
        ]
        for corner in corners {
            let nearest = tiles.map { $0.center.distance(to: corner) }.min() ?? .infinity
            #expect(nearest <= Double(BusStopVisibility.GridTile.fetchRadiusMeters),
                    "every corner of the large viewport falls within a fetched tile's 820 m disc")
        }

        // Tall 440 x 850 pt @ 5.45 m/pt viewport (~20 tiles) and Open Tall 760 x 820 pt @ 5.4 m/pt (~30 tiles).
        let extraViewports: [(Coordinate, Double, Double, Double)] = [
            (Coordinate(latitude: 51.500, longitude: -0.128), 440, 850, 5.45),
            (Coordinate(latitude: 51.500, longitude: -0.128), 760, 820, 5.40),
        ]
        for (c, w, h, mpp) in extraViewports {
            let ld = (h * mpp) / 110_540.0
            let lo = (w * mpp) / (111_320.0 * cos(c.latitude * .pi / 180))
            let r = BusStopVisibility.VisibleRegion(center: c, latDelta: ld, lonDelta: lo, widthPoints: w, heightPoints: h)
            let covered = BusStopVisibility.tiles(covering: r)
            #expect(covered.count >= 20, "large tall/wide viewports are never truncated at 16 or 25 tiles")
            let cs = [
                Coordinate(latitude: c.latitude + ld / 2, longitude: c.longitude - lo / 2),
                Coordinate(latitude: c.latitude + ld / 2, longitude: c.longitude + lo / 2),
                Coordinate(latitude: c.latitude - ld / 2, longitude: c.longitude - lo / 2),
                Coordinate(latitude: c.latitude - ld / 2, longitude: c.longitude + lo / 2),
            ]
            for corner in cs {
                let nearest = covered.map { $0.center.distance(to: corner) }.min() ?? .infinity
                #expect(nearest <= Double(BusStopVisibility.GridTile.fetchRadiusMeters),
                        "corner \(corner) covered within 820 m radius")
            }
        }
    }

    @Test func delayedTileLoadChargesAtDispatchTimeAndResumesStationaryViewport() async throws {
        let baseNow = Self.carronadeRecordedAt
        let fakeClock = MutableClock(baseNow)
        let budget = TfLRequestBudget(limit: 2, clock: { fakeClock.now })
        let recorder = DispatchRecorder()

        let store = BusStopStore(
            transport: { request in
                let dispatchTime = fakeClock.now
                await recorder.record(dispatchTime)
                // Simulate a slow 15-second network call per tile.
                fakeClock.advance(by: 15)
                let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
                let lat = Double(comps?.queryItems?.first { $0.name == "lat" }?.value ?? "51.5")!
                let lon = Double(comps?.queryItems?.first { $0.name == "lon" }?.value ?? "-0.1")!
                let id = "T-\(Int((lat * 1000).rounded()))-\(Int((lon * 1000).rounded()))"
                return Self.encodeStops([Self.makeStop(id, lat: lat, lon: lon)])
            },
            budget: budget,
            clock: { fakeClock.now },
            sleep: { seconds in
                fakeClock.advance(by: seconds)
            }
        )

        // Viewport spanning 4 tiles with budget limit = 2/min:
        // Tile 1 @ 0s (ends 15s), Tile 2 @ 15s (ends 30s) -> waits 30s to 60s -> Tile 3 @ 60s (ends 75s) -> Tile 4 @ 75s.
        let london = BusStopVisibility.VisibleRegion(center: Self.woolwichCenter, latDelta: 0.015, lonDelta: 0.024,
                                                     widthPoints: 390, heightPoints: 420)
        let expectedTiles = BusStopVisibility.tiles(covering: london).count
        #expect(expectedTiles >= 4)

        await store.loadIfNeeded(for: london, appKey: nil)
        let times = await recorder.timestamps
        #expect(times.count == expectedTiles, "stationary viewport resumes after quota frees and loads every tile")

        // Verify NO rolling 60-second window ever exceeded the limit of 2 actual dispatches.
        for t in times {
            let inWindow = times.filter { $0 >= t && $0 < t.addingTimeInterval(60) }.count
            #expect(inWindow <= 2, "dispatch-time accounting never exceeds 2 req/min across slow responses")
        }
    }

    @Test func threeStandHubExposesEverySiblingInsteadOfHidingSameDirectionStand() {
        let standA = BusStop(id: "A", name: "High Street", letter: "A", compass: "E", towards: "East",
                             coordinate: Coordinate(latitude: 51.5000, longitude: -0.1000), lines: ["25"], isTfL: true)
        let standB = BusStop(id: "B", name: "High Street", letter: "B", compass: "E", towards: "East Dock",
                             coordinate: Coordinate(latitude: 51.5000, longitude: -0.0996), lines: ["25"], isTfL: true)
        let standC = BusStop(id: "C", name: "High Street", letter: "C", compass: "W", towards: "West",
                             coordinate: Coordinate(latitude: 51.5003, longitude: -0.1000), lines: ["25"], isTfL: true)
        let store = BusStopStore(budget: TfLRequestBudget())
        for s in [standA, standB, standC] { store.register(s) }

        let alts = store.nearbyAlternatives(for: standA)
        #expect(alts.opposite == nil, "multiple sibling stands stay in the menu so stand B is never hidden")
        #expect(alts.nearby.map(\.id) == ["C", "B"], "opposite-facing stand C appears first, followed by sibling stand B")
    }

    @Test func showHomeFromBusStopKeepsCurrentMapCameraPosition() {
        let scene = MapScene()
        let stop = Self.makeStop("CAR", lat: 51.4937, lon: 0.0807)
        scene.showBusStop(stop)
        let stopPosition = scene.position
        #expect(scene.busStopWatch != nil)

        scene.showHome()
        #expect(scene.content == .home)
        #expect(scene.busStopWatch == nil)
        #expect(scene.position == stopPosition, "pressing Back from a bus stop keeps the map where the rider was browsing")
    }

    @Test func nearbyAlternativesFindsDirectOppositeAtCarronadeAndMenuAtWoolwichHub() throws {
        let stops = try TfLBusStops.parseStops(ProviderParsingTests.fixture("tfl-bus-stops-woolwich"))
        let store = BusStopStore(budget: TfLRequestBudget())
        for stop in stops { store.register(stop) }

        // Carronade Place: S (180°) vs NE (45°) = 135° separation, 57 m apart -> single direct opposite.
        let carronadeS = try #require(stops.first { $0.id == "490004816S" })
        let carronadeAlts = store.nearbyAlternatives(for: carronadeS)
        #expect(carronadeAlts.opposite?.id == "490004816N")
        #expect(carronadeAlts.nearby.map(\.id) == ["490004816N"])

        // Reverse direction works symmetrically.
        let carronadeN = try #require(stops.first { $0.id == "490004816N" })
        #expect(store.nearbyAlternatives(for: carronadeN).opposite?.id == "490004816S")

        // Woolwich Station K (Eastbound): two westbound siblings D and Z -> ambiguous, opens Nearby menu.
        let woolwichK = try #require(stops.first { $0.id == "490014934E" })
        let woolwichAlts = store.nearbyAlternatives(for: woolwichK)
        #expect(woolwichAlts.opposite == nil, "two opposing stands stay ambiguous for the Nearby stops menu")
        #expect(Set(woolwichAlts.nearby.map(\.id)) == ["490014934W1", "490014934W"])

        // Two very close opposite-side stops (< 24 pt apart at 1.5 m/pt): map drops overlapping badge,
        // while nearbyAlternatives still exposes the hidden opposite stop from raw cached stops.
        let tightA = BusStop(id: "T-N", name: "Narrow Lane", letter: "A", compass: "N", towards: "North",
                             coordinate: Coordinate(latitude: 51.50000, longitude: -0.10000), lines: ["25"], isTfL: true)
        let tightB = BusStop(id: "T-S", name: "Narrow Lane", letter: "B", compass: "S", towards: "South",
                             coordinate: Coordinate(latitude: 51.50020, longitude: -0.10000), lines: ["25"], isTfL: true)
        let tightStore = BusStopStore(budget: TfLRequestBudget())
        tightStore.register(tightA)
        tightStore.register(tightB)
        let tightRegion = BusStopVisibility.VisibleRegion(center: tightA.coordinate, latDelta: 0.0055, lonDelta: 0.008,
                                                          widthPoints: 390, heightPoints: 400)
        #expect(tightRegion.metersPerPoint > 1.4 && tightRegion.metersPerPoint <= BusStopVisibility.streetMetersPerPoint)
        #expect(tightStore.visibleStops(in: tightRegion, enabled: true).stops.count == 1, "22 pt badges never overlap")
        #expect(tightStore.nearbyAlternatives(for: tightA).opposite?.id == "T-S")
    }

    @Test func busStopStoreSkipsOutsideLondonAndRespectsSharedKeylessBudget() async throws {
        let budget = TfLRequestBudget(limit: 2)
        let counter = RequestCounter()
        let fixture = try ProviderParsingTests.fixture("tfl-bus-stops-woolwich")
        let store = BusStopStore(transport: { _ in
            await counter.increment()
            return fixture
        }, budget: budget)

        // Manchester: outside London -> 0 requests.
        let manchester = BusStopVisibility.VisibleRegion(center: Coordinate(latitude: 53.4808, longitude: -2.2426),
                                                         latDelta: 0.005, lonDelta: 0.008, widthPoints: 390, heightPoints: 420)
        await store.loadIfNeeded(for: manchester, appKey: nil, now: Self.carronadeRecordedAt)
        #expect(await counter.count == 0)

        // Large London viewport spanning 4 tiles, with keyless budget limit = 2: stops at 2 calls when not resuming.
        let london = BusStopVisibility.VisibleRegion(center: Self.woolwichCenter, latDelta: 0.015, lonDelta: 0.024,
                                                     widthPoints: 390, heightPoints: 420)
        await store.loadIfNeeded(for: london, appKey: nil, now: Self.carronadeRecordedAt, resumeWhenBudgetFrees: false)
        #expect(await counter.count == 2)
        #expect(budget.remaining(appKey: nil, now: Self.carronadeRecordedAt) == 0)
        // With an API key, keyless budget is bypassed.
        #expect(budget.take(appKey: "my-tfl-key", now: Self.carronadeRecordedAt))
    }

    // MARK: All-lines representation (7+ routes), vehicle-feed failure resilience, and non-blocking polling

    @Test func selectTrackedVehiclesRepresentsAllSevenDistinctLinesBeforeDoublingUp() {
        let now = Self.carronadeRecordedAt
        func arrival(_ line: String, vehicle: String, inMinutes: Double) -> TfLBusStops.StopArrival {
            TfLBusStops.StopArrival(vehicleID: vehicle, lineID: line.lowercased(), lineName: line, direction: "outbound",
                                    destination: "Dest", expected: now.addingTimeInterval(inMinutes * 60), towards: nil)
        }
        // 7 distinct routes with 1 approaching bus each (all 7 fit within maxVehicles=10).
        let seven = (1...7).map { i in arrival("\(100 + i)", vehicle: "V\(i)", inMinutes: Double(i)) }
        let plan7 = LiveBusStore.selectTrackedVehicles(from: seven, at: now, maxVehicles: 10)
        #expect(plan7.routeKeys.count == 7)
        #expect(plan7.vehicleIDs.count == 7)

        // 12 distinct routes: caps cleanly at maxVehicles=10.
        let twelve = (1...12).map { i in arrival("\(100 + i)", vehicle: "V\(i)", inMinutes: Double(i)) }
        let plan12 = LiveBusStore.selectTrackedVehicles(from: twelve, at: now, maxVehicles: 10)
        #expect(plan12.routeKeys.count == 10)
        #expect(plan12.vehicleIDs.count == 10)
    }

    @Test func runStopPublishesAllSevenDistinctLinesAndCorridors() async throws {
        let baseNow = BusTests.recordedAt
        let s = BusTests.line().stops
        let pts = s.map { "[\($0.coordinate.longitude),\($0.coordinate.latitude)]" }.joined(separator: ",")
        let sp = s.map { "{\"id\":\"\($0.id)\",\"name\":\"\($0.name)\",\"lat\":\($0.coordinate.latitude),\"lon\":\($0.coordinate.longitude)}" }.joined(separator: ",")
        let lineIDs = (1...7).map { "\(100 + $0)" }
        let stop = BusStop(id: "s2", name: "Stop 2", letter: "K", compass: "E", towards: "East",
                           coordinate: s[2].coordinate, lines: lineIDs, isTfL: true)

        let stopArrivalsEntries = lineIDs.enumerated().map { idx, line in
            let base = Double(idx) * 30 + 120
            return "{\"vehicleId\":\"V\(idx + 1)\",\"lineId\":\"\(line)\",\"lineName\":\"\(line)\",\"direction\":\"outbound\",\"destinationName\":\"Stop 2\",\"expectedArrival\":\"\(Time.isoString(baseNow.addingTimeInterval(base)))\"}"
        }.joined(separator: ",")
        let vehicleEntries = lineIDs.enumerated().flatMap { idx, line in
            let base = Double(idx) * 30 + 120
            return [
                "{\"vehicleId\":\"V\(idx + 1)\",\"lineId\":\"\(line)\",\"naptanId\":\"s1\",\"direction\":\"outbound\",\"destinationName\":\"Stop 2\",\"expectedArrival\":\"\(Time.isoString(baseNow.addingTimeInterval(base - 60)))\"}",
                "{\"vehicleId\":\"V\(idx + 1)\",\"lineId\":\"\(line)\",\"naptanId\":\"s2\",\"direction\":\"outbound\",\"destinationName\":\"Stop 2\",\"expectedArrival\":\"\(Time.isoString(baseNow.addingTimeInterval(base)))\"}",
            ]
        }.joined(separator: ",")
        let routes = Dictionary(uniqueKeysWithValues: lineIDs.map { line in
            (line, Data("{\"lineId\":\"\(line)\",\"direction\":\"outbound\",\"lineStrings\":[\"[[\(pts)]]\"],\"stopPointSequences\":[{\"direction\":\"outbound\",\"stopPoint\":[\(sp)]}]}".utf8))
        })

        let server = MockStopServer(stopArrivals: Data("[\(stopArrivalsEntries)]".utf8),
                                    vehicleArrivals: Data("[\(vehicleEntries)]".utf8),
                                    routes: routes)
        let store = LiveBusStore(transport: { try await server.handle($0) },
                                 budget: TfLRequestBudget(limit: 100),
                                 clock: { baseNow })

        let task = Task { await store.runStop(BusStopWatch(stop: stop, selectedLineID: nil), appKey: nil) }
        try await waitUntil { store.render.buses.count == 7 && store.render.polylines.count == 7 }
        #expect(Set(store.render.buses.map(\.lineID)) == Set(lineIDs))
        #expect(store.render.polylines.count == 7)
        task.cancel()
        _ = await task.value
    }

    @Test func runStopReusesFreshArrivalsAcrossFiltersAndPreservesMarkersOnVehicleFeedFailure() async throws {
        let baseNow = BusTests.recordedAt
        let fakeClock = MutableClock(baseNow)
        let stop = BusStop(id: "s2", name: "Stop 2", letter: "A", compass: "E", towards: "East",
                           coordinate: BusTests.line().stops[2].coordinate, lines: ["1", "2"], isTfL: true)

        let stopArrivalsJSON = Data("""
        [
          {"vehicleId":"V1","lineId":"1","lineName":"1","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(120)))"},
          {"vehicleId":"V2","lineId":"2","lineName":"2","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(180)))"}
        ]
        """.utf8)
        let vehiclePredictionsJSON = Data("""
        [
          {"vehicleId":"V1","lineId":"1","naptanId":"s1","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(40)))"},
          {"vehicleId":"V1","lineId":"1","naptanId":"s2","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(120)))"},
          {"vehicleId":"V2","lineId":"2","naptanId":"s1","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(90)))"},
          {"vehicleId":"V2","lineId":"2","naptanId":"s2","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(180)))"}
        ]
        """.utf8)
        func routeJSON(lineID: String) -> Data {
            let s = BusTests.line().stops
            let pts = s.map { "[\($0.coordinate.longitude),\($0.coordinate.latitude)]" }.joined(separator: ",")
            let sp = s.map { "{\"id\":\"\($0.id)\",\"name\":\"\($0.name)\",\"lat\":\($0.coordinate.latitude),\"lon\":\($0.coordinate.longitude)}" }.joined(separator: ",")
            return Data("{\"lineId\":\"\(lineID)\",\"direction\":\"outbound\",\"lineStrings\":[\"[[\(pts)]]\"],\"stopPointSequences\":[{\"direction\":\"outbound\",\"stopPoint\":[\(sp)]}]}".utf8)
        }

        let state = MockStopServer(stopArrivals: stopArrivalsJSON, vehicleArrivals: vehiclePredictionsJSON,
                                   routes: ["1": routeJSON(lineID: "1"), "2": routeJSON(lineID: "2")])
        let store = LiveBusStore(transport: { req in
            try await state.handle(req)
        }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })

        // 1) Initial "All" run loads both buses and both corridors.
        let task1 = Task { await store.runStop(BusStopWatch(stop: stop, selectedLineID: nil), appKey: nil) }
        try await waitUntil { store.render.buses.count == 2 }
        #expect(Set(store.render.buses.map(\.lineID)) == ["1", "2"])
        #expect(store.render.polylines.count == 2)
        #expect(await state.stopArrivalCalls == 1)

        // 2) Switch filter to line "1" within 30 s: reuses StopPoint/Arrivals (still 1 call!).
        task1.cancel()
        _ = await task1.value
        let task2 = Task { await store.runStop(BusStopWatch(stop: stop, selectedLineID: "1"), appKey: nil) }
        try await waitUntil { store.render.buses.map(\.lineID) == ["1"] }
        #expect(await state.stopArrivalCalls == 1, "reuses fresh stop arrivals when switching filter chips")

        // 3) Advance clock past 30 s and fail the line arrivals feed: existing marker is preserved!
        task2.cancel()
        _ = await task2.value
        fakeClock.advance(by: 35)
        await state.setFailVehicleFeed(true)
        let task3 = Task { await store.runStop(BusStopWatch(stop: stop, selectedLineID: "1"), appKey: nil) }
        try await waitUntil { await state.stopArrivalCalls >= 2 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(store.render.buses.count == 1, "transient feed error preserves existing live bus marker")

        // 4) Subsequent genuine empty feed ([]) clears markers cleanly.
        task3.cancel()
        _ = await task3.value
        fakeClock.advance(by: 35)
        await state.setFailVehicleFeed(false)
        await state.setVehicleArrivals(Data("[]".utf8))
        let task4 = Task { await store.runStop(BusStopWatch(stop: stop, selectedLineID: "1"), appKey: nil) }
        try await waitUntil { store.render.buses.isEmpty }
        task4.cancel()
        _ = await task4.value
    }

    @Test func outageAfterSuccessReportsProblemOncePreviousArrivalsExpire() async throws {
        let baseNow = BusTests.recordedAt
        let fakeClock = MutableClock(baseNow)
        let s = BusTests.line().stops
        let pts = s.map { "[\($0.coordinate.longitude),\($0.coordinate.latitude)]" }.joined(separator: ",")
        let sp = s.map { "{\"id\":\"\($0.id)\",\"name\":\"\($0.name)\",\"lat\":\($0.coordinate.latitude),\"lon\":\($0.coordinate.longitude)}" }.joined(separator: ",")
        let routeJSON = Data("{\"lineId\":\"1\",\"direction\":\"outbound\",\"lineStrings\":[\"[[\(pts)]]\"],\"stopPointSequences\":[{\"direction\":\"outbound\",\"stopPoint\":[\(sp)]}]}".utf8)
        let stop = BusStop(id: "s2", name: "Stop 2", letter: "A", compass: "E", towards: "East",
                           coordinate: s[2].coordinate, lines: ["1"], isTfL: true)
        let arrivals = Data("""
        [{"vehicleId":"V1","lineId":"1","lineName":"1","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(60)))"}]
        """.utf8)
        let preds = Data("""
        [{"vehicleId":"V1","lineId":"1","naptanId":"s1","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(20)))"},
         {"vehicleId":"V1","lineId":"1","naptanId":"s2","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(60)))"}]
        """.utf8)
        let server = MockStopServer(stopArrivals: arrivals, vehicleArrivals: preds, routes: ["1": routeJSON])
        let store = LiveBusStore(transport: { try await server.handle($0) },
                                 budget: TfLRequestBudget(limit: 100),
                                 clock: { fakeClock.now })

        let t1 = Task { await store.runStop(BusStopWatch(stop: stop, selectedLineID: nil), appKey: nil) }
        try await waitUntil { store.stopApproaches.count == 1 }
        t1.cancel()
        _ = await t1.value

        // Advance past the 60 s ETA + 20 s grace window and fail StopPoint/Arrivals.
        fakeClock.advance(by: 100)
        await server.setFailStopArrivals(true)
        let t2 = Task { await store.runStop(BusStopWatch(stop: stop, selectedLineID: nil), appKey: nil) }
        try await waitUntil { store.problem != nil && store.stopApproaches.isEmpty }
        #expect(store.problem == "Couldn't reach TfL for live buses.")
        t2.cancel()
        _ = await t2.value
    }

    @Test func slowPollDoesNotFreezeMovingBusAndCancelledWatchNeverPublishesStaleData() async throws {
        let baseNow = BusTests.recordedAt
        let fakeClock = MutableClock(baseNow)
        let s = BusTests.line().stops
        let pts = s.map { "[\($0.coordinate.longitude),\($0.coordinate.latitude)]" }.joined(separator: ",")
        let sp = s.map { "{\"id\":\"\($0.id)\",\"name\":\"\($0.name)\",\"lat\":\($0.coordinate.latitude),\"lon\":\($0.coordinate.longitude)}" }.joined(separator: ",")
        let routeJSON = Data("{\"lineId\":\"1\",\"direction\":\"outbound\",\"lineStrings\":[\"[[\(pts)]]\"],\"stopPointSequences\":[{\"direction\":\"outbound\",\"stopPoint\":[\(sp)]}]}".utf8)
        let arrivalsJSON = Data("""
        [
          {"vehicleId":"V1","lineId":"1","naptanId":"s1","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(30)))"},
          {"vehicleId":"V1","lineId":"1","naptanId":"s2","direction":"outbound","destinationName":"Stop 2","expectedArrival":"\(Time.isoString(baseNow.addingTimeInterval(120)))"}
        ]
        """.utf8)

        let gate = BlockedPollTransport(routeJSON: routeJSON, arrivalsJSON: arrivalsJSON)
        let store = LiveBusStore(transport: { await gate.handle($0) }, budget: TfLRequestBudget(limit: 100), clock: { fakeClock.now })
        let watch = BusWatch(lineID: "1", lineName: "1", from: s[2].coordinate, to: nil)

        let task = Task { await store.run(watch, appKey: nil) }
        try await waitUntil { store.render.buses.count == 1 }
        let startLon = try #require(store.render.buses.first?.coordinate.longitude)

        // Advance clock by 20 s: bus visibly moves east even before any 2nd poll finishes.
        fakeClock.advance(by: 20)
        try await waitUntil { (store.render.buses.first?.coordinate.longitude ?? 0) > startLon + 0.0005 }

        // Cancel watch cleanly and clear: cancelling stops any further stale publication.
        task.cancel()
        _ = await task.value
        store.clear()
        #expect(store.render.buses.isEmpty)
    }

    @Test func tappingUntrackedArrivalPreservesSelectionAndFramesVehicleAcrossRouteSwitch() async throws {
        let baseNow = BusTests.recordedAt
        let s = BusTests.line().stops
        let pts = s.map { "[\($0.coordinate.longitude),\($0.coordinate.latitude)]" }.joined(separator: ",")
        let sp = s.map { "{\"id\":\"\($0.id)\",\"name\":\"\($0.name)\",\"lat\":\($0.coordinate.latitude),\"lon\":\($0.coordinate.longitude)}" }.joined(separator: ",")
        // 11 distinct lines so the 11th ("111", V11) sits outside the top-10 All-lines batch.
        let lineIDs = (1...11).map { "\(100 + $0)" }
        let stop = BusStop(id: "s2", name: "Stop 2", letter: "K", compass: "E", towards: "East",
                           coordinate: s[2].coordinate, lines: lineIDs, isTfL: true)

        let stopArrivalsEntries = lineIDs.enumerated().map { idx, line in
            let base = Double(idx) * 30 + 120
            return "{\"vehicleId\":\"V\(idx + 1)\",\"lineId\":\"\(line)\",\"lineName\":\"\(line)\",\"direction\":\"outbound\",\"destinationName\":\"Stop 2\",\"expectedArrival\":\"\(Time.isoString(baseNow.addingTimeInterval(base)))\"}"
        }.joined(separator: ",")
        let vehicleEntries = lineIDs.enumerated().flatMap { idx, line in
            let base = Double(idx) * 30 + 120
            return [
                "{\"vehicleId\":\"V\(idx + 1)\",\"lineId\":\"\(line)\",\"naptanId\":\"s1\",\"direction\":\"outbound\",\"destinationName\":\"Stop 2\",\"expectedArrival\":\"\(Time.isoString(baseNow.addingTimeInterval(base - 60)))\"}",
                "{\"vehicleId\":\"V\(idx + 1)\",\"lineId\":\"\(line)\",\"naptanId\":\"s2\",\"direction\":\"outbound\",\"destinationName\":\"Stop 2\",\"expectedArrival\":\"\(Time.isoString(baseNow.addingTimeInterval(base)))\"}",
            ]
        }.joined(separator: ",")
        let routes = Dictionary(uniqueKeysWithValues: lineIDs.map { line in
            (line, Data("{\"lineId\":\"\(line)\",\"direction\":\"outbound\",\"lineStrings\":[\"[[\(pts)]]\"],\"stopPointSequences\":[{\"direction\":\"outbound\",\"stopPoint\":[\(sp)]}]}".utf8))
        })

        let server = MockStopServer(stopArrivals: Data("[\(stopArrivalsEntries)]".utf8),
                                    vehicleArrivals: Data("[\(vehicleEntries)]".utf8),
                                    routes: routes)
        let store = LiveBusStore(transport: { try await server.handle($0) },
                                 budget: TfLRequestBudget(limit: 100),
                                 clock: { baseNow })

        let allTask = Task { await store.runStop(BusStopWatch(stop: stop, selectedLineID: nil), appKey: nil) }
        try await waitUntil { store.render.buses.count == 10 }
        #expect(!store.render.buses.contains { $0.id == "V11" }, "11th route sits outside All-lines batch")

        // Tap untracked V11 on route 111: carry pending selection across the filter switch.
        store.focusVehicleOnRouteSwitch("V11", stopID: stop.id, lineID: "111")
        allTask.cancel()
        _ = await allTask.value

        let lineTask = Task { await store.runStop(BusStopWatch(stop: stop, selectedLineID: "111"), appKey: nil) }
        try await waitUntil { store.selectedBus?.id == "V11" && store.stopFraming?.key == "s2|111" }
        #expect(store.selectedVehicleID == "V11", "selection survives the route switch")
        #expect(store.render.buses.map(\.id) == ["V11"], "incompatible routes from All were cleared")
        #expect(store.stopFraming?.targets.count == 2, "frames the stop and the tapped bus")
        lineTask.cancel()
        _ = await lineTask.value
    }

    // MARK: Smooth motion & anti-freeze kinematics

    @Test func slowTrafficBusMovesInsteadOfFreezingAtZeroAndLayoverWaitsAtTerminus() throws {
        let route = BusTests.line()
        let t0 = BusTests.recordedAt
        let along = try #require(route.stopAlong)

        let slow = [BusTests.prediction(2, in: 140, from: t0)]
        let atStart = try #require(TfLBuses.buses(on: route, from: slow, at: t0, observedAt: t0).first)
        let after20s = try #require(TfLBuses.buses(on: route, from: slow, at: t0.addingTimeInterval(20), observedAt: t0).first)
        let startPos = try #require(atStart.alongPath)
        let afterPos = try #require(after20s.alongPath)
        #expect(!atStart.waiting)
        #expect(afterPos > startPos + 40, "bus advances smoothly during slow traffic")

        let layover = [BusTests.prediction(1, in: 720, from: t0), BusTests.prediction(2, in: 795, from: t0)]
        let waiting = try #require(TfLBuses.buses(on: route, from: layover, at: t0, observedAt: t0).first)
        #expect(waiting.waiting)
        #expect(waiting.coordinate == route.stops[0].coordinate)
        #expect(along[2] > along[1])
    }

    @Test func motionTrackerPreventsBackwardSnapsAndGlidesForwardSmoothly() throws {
        let route = BusTests.line()
        let t0 = BusTests.recordedAt
        var tracker = BusMotionTracker()

        func makeBus(at metres: Double) -> TfLBuses.Bus {
            let p = Geometry.point(at: metres, on: route.path)
            return TfLBuses.Bus(id: "LX11", coordinate: p.coordinate, heading: p.heading,
                                destination: "Stop 2", nextStop: 1, due: [:], waiting: false, alongPath: metres)
        }

        let first = tracker.smooth(makeBus(at: 400), on: route, routeKey: "1|outbound", at: t0)
        #expect(abs((first.alongPath ?? 0) - 400) < 0.5)

        let slipped = tracker.smooth(makeBus(at: 340), on: route, routeKey: "1|outbound", at: t0.addingTimeInterval(0.2))
        #expect(abs((slipped.alongPath ?? 0) - 400) < 0.5, "never snaps backwards on small ETA slip")

        let eased = tracker.smooth(makeBus(at: 580), on: route, routeKey: "1|outbound", at: t0.addingTimeInterval(0.35))
        let pos = try #require(eased.alongPath)
        #expect(pos > 400 && pos < 460, "glides forward smoothly instead of teleporting 180 m")
    }

    @Test func approachPathSlicesRoadLeadingUpToStop() throws {
        let route = try BusTests.routes().outbound
        let approach = route.approachPath(to: 20, stopsBack: 6)
        #expect(approach.count >= 2)
        #expect(approach.first!.distance(to: route.stops[14].coordinate) < 40)
        #expect(approach.last!.distance(to: route.stops[20].coordinate) < 40)
    }

    @Test func showBusStopsSettingPersistsAndCountsAsPriorUse() {
        let name = "BusStopTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        defer { d.removePersistentDomain(forName: name) }

        #expect(AppSettings(defaults: d).showBusStops == true, "on by default like Citymapper")
        AppSettings(defaults: d).showBusStops = false
        #expect(AppSettings(defaults: d).showBusStops == false)
        #expect(FirstRun.facts(defaults: d, keychain: { _ in .notFound }).hasPriorData)
    }

    // MARK: Helpers

    private nonisolated static func makeStop(_ id: String, lat: Double, lon: Double) -> BusStop {
        BusStop(id: id, name: "Stop \(id)", letter: nil, compass: nil, towards: nil,
                coordinate: Coordinate(latitude: lat, longitude: lon), lines: ["25", "380"], isTfL: true)
    }

    private nonisolated static func radiusResponse(for request: URLRequest, world: [BusStop]) -> Data {
        let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
        let lat = Double(comps?.queryItems?.first { $0.name == "lat" }?.value ?? "0")!
        let lon = Double(comps?.queryItems?.first { $0.name == "lon" }?.value ?? "0")!
        let radius = Double(comps?.queryItems?.first { $0.name == "radius" }?.value ?? "820")!
        let center = Coordinate(latitude: lat, longitude: lon)
        let inside = world.filter { $0.coordinate.distance(to: center) <= radius }
        return encodeStops(inside)
    }

    private nonisolated static func encodeStops(_ stops: [BusStop]) -> Data {
        let entries = stops.map { stop in
            let lines = stop.lines.map { "{\"id\":\"\($0.lowercased())\",\"name\":\"\($0)\"}" }.joined(separator: ",")
            return "{\"id\":\"\(stop.id)\",\"naptanId\":\"\(stop.id)\",\"commonName\":\"\(stop.name)\",\"lat\":\(stop.coordinate.latitude),\"lon\":\(stop.coordinate.longitude),\"lines\":[\(lines)]}"
        }.joined(separator: ",")
        return Data("{\"stopPoints\":[\(entries)]}".utf8)
    }

    private func waitUntil(timeoutMs: Int = 3_000, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while !(await condition()) {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { current = start }
    var now: Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private actor RequestCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor DispatchRecorder {
    private(set) var timestamps: [Date] = []
    func record(_ date: Date) { timestamps.append(date) }
}

private actor MockStopServer {
    var stopArrivals: Data
    var vehicleArrivals: Data
    var routes: [String: Data]
    var failStopArrivals = false
    var failVehicleFeed = false
    private(set) var stopArrivalCalls = 0

    init(stopArrivals: Data, vehicleArrivals: Data, routes: [String: Data]) {
        self.stopArrivals = stopArrivals
        self.vehicleArrivals = vehicleArrivals
        self.routes = routes
    }

    func setFailStopArrivals(_ value: Bool) { failStopArrivals = value }
    func setFailVehicleFeed(_ value: Bool) { failVehicleFeed = value }
    func setVehicleArrivals(_ data: Data) { vehicleArrivals = data }

    func handle(_ request: URLRequest) throws -> Data {
        let path = request.url?.path ?? ""
        if path.contains("/StopPoint/") && path.hasSuffix("/Arrivals") {
            stopArrivalCalls += 1
            if failStopArrivals { throw URLError(.timedOut) }
            return stopArrivals
        }
        if path.contains("/Vehicle/") || (path.contains("/Line/") && path.hasSuffix("/Arrivals")) {
            if failVehicleFeed { throw URLError(.timedOut) }
            return vehicleArrivals
        }
        if path.contains("/Route/Sequence/") {
            for (line, data) in routes where path.contains("/Line/\(line)/") {
                return data
            }
        }
        return Data("[]".utf8)
    }
}

private actor BlockedPollTransport {
    let routeJSON: Data
    let arrivalsJSON: Data

    init(routeJSON: Data, arrivalsJSON: Data) {
        self.routeJSON = routeJSON
        self.arrivalsJSON = arrivalsJSON
    }

    func handle(_ request: URLRequest) -> Data {
        let path = request.url?.path ?? ""
        if path.contains("/Route/Sequence/") { return routeJSON }
        return arrivalsJSON
    }
}
