import CoreGraphics
import Foundation
import Testing
@testable import Polaris

/// The buses you could still catch, whichever you picked: which are on the map, what each says,
/// and that the departures, the page's line and Go all go by the same rule.
@MainActor
struct CatchableBusesTests {
    typealias Plan = PlannedTripTests

    private func bus(_ id: String, _ line: String = "244", due: Double?, waiting: Bool = false, at stop: BusReach.Stop? = nil) -> BusRenderState.Bus {
        BusRenderState.Bus(id: id, lineID: line.lowercased(), lineName: line, coordinate: Plan.stop, destination: "", dueAtStop: due.map(Plan.at),
                           waiting: waiting, stop: stop)
    }

    private static let own = BusReach.Stop(Plan.stop, platform: nil)
    /// A stop so many seconds' walk along the road from the ride's own.
    private static func stop(_ walk: TimeInterval, platform: String? = nil) -> BusReach.Stop {
        BusReach.Stop(Coordinate(latitude: Plan.stop.latitude + walk * Connection.walkingSpeed / Departure.alongStreets / 111_195, longitude: Plan.stop.longitude), platform: platform)
    }

    // MARK: Which

    /// Six minutes' walk, and the bus you didn't pick is due in three.
    @Test func aBusYouWouldRunForIsOnTheMapAndSaysSo() {
        let reach = BusReach(ready: Plan.at(6), run: PlannedTrip.run(6 * 60), now: Plan.t0)
        #expect(reach.canCatch(due: Plan.at(3)) && reach.needsRun(due: Plan.at(3)))
        #expect(!reach.canCatch(due: Plan.at(1)), "not even at a run")
        #expect(!reach.canCatch(due: Plan.at(2.4)), "a run is a run: no minute's grace on top")
        #expect(reach.canCatch(due: Plan.at(7)) && !reach.needsRun(due: Plan.at(7)))
        let all = [bus("gone", due: 1), bus("run", due: 3), bus("yours", due: 9)]
        #expect(BusRenderState.catchable(all, yours: "yours", selected: nil, reach: reach).map(\.id) == ["run", "yours"])
    }

    /// A walk of half an hour isn't a run of a quarter.
    @Test func nobodyRunsForLongerThanFiveMinutes() {
        #expect(PlannedTrip.run(4 * 60) == 2 * 60)
        #expect(PlannedTrip.run(30 * 60) == 5 * 60)
        #expect(PlannedTrip.run(-5) == 0)
        let reach = BusReach(ready: Plan.at(30), run: PlannedTrip.run(30 * 60), now: Plan.t0)
        #expect(!reach.canCatch(due: Plan.at(24)) && reach.canCatch(due: Plan.at(25)))
    }

    @Test func atTheStopThereIsNothingToRunFor() {
        let reach = BusReach(ready: Plan.at(0.3), now: Plan.t0, at: Self.own), along = Self.stop(120)
        #expect(reach.canCatch(due: Plan.t0) && !reach.needsRun(due: Plan.t0))
        // The other line's stop is two minutes along the road.
        #expect(!reach.canCatch(due: Plan.t0, at: along))
        #expect(reach.needsRun(due: Plan.at(1.5), at: along) && !reach.needsRun(due: Plan.at(3), at: along))
    }

    /// Every one you could get, soonest first, with yours and one you've tapped always there.
    @Test func theMapShowsEveryBusYouCouldCatchYoursAndTheOneYouTapped() {
        let all = [bus("a", due: 1), bus("b", due: 4, waiting: true), bus("c", due: 6), bus("d", due: 9), bus("e", due: 15), bus("past", due: nil)]
        #expect(BusRenderState.catchable(all, yours: "e", selected: nil, reach: nil).map(\.id) == ["a", "b", "c", "d", "e"])
        #expect(BusRenderState.catchable(all, yours: nil, selected: "past", reach: nil).map(\.id) == ["a", "b", "c", "d", "e", "past"])
        let reach = BusReach(ready: Plan.at(8), run: PlannedTrip.run(5 * 60), now: Plan.t0)
        #expect(BusRenderState.catchable(all, yours: "a", selected: nil, reach: reach).map(\.id) == ["a", "c", "d", "e"])
        let many = (1...12).map { bus("m\($0)", due: Double($0)) }
        #expect(BusRenderState.catchable(many, yours: "m12", selected: nil, reach: nil).map(\.id) == (1...8).map { "m\($0)" } + ["m12"], "not a map of buses")
    }

    /// Due before the stop you'd wait at is one thing; another line's own stop is further on.
    @Test func aBusFromAnotherStopNeedsTheWalkToIt() {
        let reach = BusReach(ready: Plan.at(4), now: Plan.t0, at: Self.own)
        let all = [bus("near", due: 4, at: Self.own), bus("far", "380", due: 4, at: Self.stop(180)), bus("later", "380", due: 8, at: Self.stop(180))]
        #expect(BusRenderState.catchable(all, yours: nil, selected: nil, reach: reach).map(\.id) == ["near", "later"])
    }

    /// The letter on the flag says which stop it is, on the map as in the departures. Without one,
    /// two sources can put one stop some way apart.
    @Test func theMapAndTheDeparturesAgreeWhichStopIsWhich() throws {
        func north(_ metres: Double) -> Coordinate { Coordinate(latitude: Plan.stop.latitude + metres / 111_320, longitude: Plan.stop.longitude) }
        for (own, other, metres, walks) in [("E", "Stop E", 90.0, false), ("Stop E", "F", 45, true), (nil, "F", 45, false), (nil, "F", 200, true)] as [(String?, String?, Double, Bool)] {
            var leg = Plan.bus().legs[1]
            leg.platform = own
            var departure = Plan.departure("tfl-a", at: 9)
            departure.stopCoordinate = north(metres)
            departure.platform = other
            var approach = BusSnapshot.Approach(bus: TfLBuses.Bus(id: "tfl-a", coordinate: Plan.stop, destination: "", nextStop: 0, due: [:]), due: Plan.at(9), stopsAway: 1, near: "")
            approach.stopCoordinate = departure.stopCoordinate
            approach.stopLetter = other
            let onTheMap = try #require(leg.stop).walk(to: try #require(approach.stop))
            #expect(onTheMap == departure.extraWalk(from: leg), "\(own ?? "none") to \(other ?? "none"), \(metres) m")
            #expect((departure.extraWalk(from: leg) > 0) == walks, "\(own ?? "none") to \(other ?? "none"), \(metres) m")
        }
    }

    /// Whatever the seconds: one that's offered can be taken, and says what it does.
    @Test func whatIsOfferedCanBeTaken() throws {
        for walk in [0.3, 1, 1.5, 6, 20] {
            for second in stride(from: 0.0, through: 58, by: 7) {
                let now = Plan.t0.addingTimeInterval(second), journey = Plan.bus(leaves: 30, walk: walk), ride = journey.legs[1]
                let departures = stride(from: 0.5, through: 34, by: 0.25).map { Plan.departure("tfl-\($0)", at: $0) }
                let board = { (leg: Leg) in leg.id == ride.id ? Plan.board(departures) : nil }
                let plan = PlannedTrip.make(journey, leaving: .leaveNow, now: now, comparing: true, board: board)
                let first = try #require(departures.first { !$0.isTooSoon(for: plan.reach(for: ride, at: now)) })
                let taken = PlannedTrip.make(journey, leaving: .leaveNow, held: [ride.id: DeparturePick(first, byYou: true)], now: now, board: board)
                #expect(taken.service(ride)?.id == first.id && taken.lost.isEmpty, "\(walk) min, \(second) s: \(first.id)")
                #expect(first.id == plan.service(ride)?.id || (plan.differences[ride.id]?[first.id]).map { $0 < 0 } == true, "\(walk) min, \(second) s: \(first.id)")
            }
        }
    }

    /// One you can't make at a run either isn't one to run for, though it's yours or you've tapped it.
    @Test func oneThatIsOutOfReachIsNotARun() {
        let reach = BusReach(ready: Plan.at(6), run: 104, now: Plan.t0)
        #expect(!reach.canCatch(due: Plan.at(1)) && !reach.needsRun(due: Plan.at(1)))
        let ride = Plan.bus().legs[1]
        let choices = DepartureChoices.make(Plan.board([Plan.departure("tfl-a", at: 1), Plan.departure("tfl-b", at: 9)], planned: "tfl-a"), for: ride,
                                            reach: reach, now: Plan.t0, room: 4).choices
        #expect(choices.map(\.isYours) == [true, false] && choices.map(\.needsRun) == [false, false])
    }

    /// Two to run for: the first is on the strip as it is on the map, not pushed off the front of it.
    @Test func theStripStartsFromTheFirstYoudRunFor() {
        let ride = Plan.bus().legs[1]
        let board = Plan.board([1, 4.5, 6, 8.5, 10, 12].map { Plan.departure("tfl-\($0)", at: $0) }, planned: "tfl-8.5")
        func shown(_ run: TimeInterval) -> [String] {
            DepartureChoices.make(board, for: ride, reach: BusReach(ready: Plan.at(8), run: run, now: Plan.t0), now: Plan.t0, room: 4).choices.map(\.id)
        }
        #expect(shown(4 * 60) == ["tfl-4.5", "tfl-6.0", "tfl-8.5", "tfl-10.0"])
        #expect(shown(0) == ["tfl-6.0", "tfl-8.5", "tfl-10.0", "tfl-12.0"], "the one just before the first you can make")
    }

    /// A twenty-minute walk isn't a ten-minute run: the bus you were going for is let go once five
    /// minutes' running wouldn't do it.
    @Test func goLetsGoOfABusNobodyCouldRunFor() {
        let journey = Plan.bus(leaves: 20, walk: 20), ride = journey.legs[1]
        func goingFor(_ due: Double) -> String? {
            TripTimeline.make(journey, log: TripLog(began: Plan.t0), current: 0, now: Plan.t0, walkLeft: 20 * 60, insisted: [ride.id], held: [ride.id]) {
                $0.id == ride.id ? Plan.board([Plan.departure("tfl-a", at: due), Plan.departure("tfl-b", at: 24)], planned: "tfl-a") : nil
            }.steps[1].service?.id
        }
        #expect(goingFor(15) == "tfl-a" && goingFor(14.2) == "tfl-a", "and a minute's grace on top")
        #expect(goingFor(11) == "tfl-b")
    }

    /// Which bus a route was for goes with it: a stop's own page has nobody walking to it.
    @Test func aStopsPageKnowsNothingOfTheRouteBeforeIt() {
        let journey = Plan.bus(), scene = MapScene()
        let place = Place(name: "Work", coordinate: Plan.home)
        let stop = BusStop(id: "490", name: "Stop A", coordinate: Plan.stop, lines: ["244"], isTfL: true)
        for leave in [{ scene.showHome() }, { scene.showBusStop(stop) }, { scene.showResults([journey]) }] {
            scene.showJourney(journey, to: place)
            scene.watch(BusWatch(leg: journey.legs[1]), yours: "tfl-a", reach: BusReach(ready: Plan.at(6), now: Plan.t0))
            #expect(scene.yourBus == "tfl-a" && scene.busReach != nil)
            leave()
            #expect(scene.yourBus == nil && scene.busReach == nil)
        }
    }

    /// The map takes in the couple before yours, never the ones behind it.
    @Test func theMapFramesTheOnesBeforeYours() {
        let render = BusRenderState()
        render.buses = [bus("a", due: 1), bus("b", due: 3), bus("c", due: 4), bus("yours", due: 6), bus("after", due: 8)]
        let yours = render.buses[3]
        #expect(render.sooner(than: yours, reach: nil).map(\.id) == ["a", "b"])
        let reach = BusReach(ready: Plan.at(4), run: 60, now: Plan.t0)
        #expect(render.sooner(than: yours, reach: reach).map(\.id) == ["b", "c"])
        #expect(render.sooner(than: nil, reach: reach).map(\.id) == ["b", "c"])
        render.isStale = true
        #expect(render.sooner(than: yours, reach: nil).isEmpty)
    }

    /// On the 73, the 73s behind it are nothing to you.
    @Test func onTheBusOnlyYoursIsOnTheMap() {
        let all = [bus("ahead", due: nil), bus("yours", due: nil), bus("behind", due: 3)]
        #expect(BusRenderState.aboard(all, yours: "yours", selected: nil).map(\.id) == ["yours"])
        #expect(BusRenderState.aboard(all, yours: "yours", selected: "behind").map(\.id) == ["yours", "behind"])
        #expect(BusRenderState.aboard(all, yours: nil, selected: nil).count == 3, "any of them may be yours")
        #expect(BusRenderState.aboard(all, yours: "unknown", selected: nil).count == 3)
        let points = Dictionary(uniqueKeysWithValues: zip(all.map(\.id), [CGPoint(x: 50, y: 50), CGPoint(x: 150, y: 50), CGPoint(x: 250, y: 50)]))
        #expect(BusRenderState.marks(all, at: points, yours: nil, selected: nil, saysDue: false).values.allSatisfy { $0 == .line })
    }

    // MARK: What each says

    private let view = CGRect(x: 0, y: 0, width: 400, height: 600)

    private func marks(_ places: [(String, CGFloat, CGFloat)], yours: String? = nil, selected: String? = nil, in view: CGRect? = nil,
                       covered: [CGRect] = [], stop: CGPoint? = nil, before: [String: BusRenderState.Mark] = [:]) -> [String: BusRenderState.Mark] {
        let buses = places.enumerated().map { bus($1.0, due: Double($0 + 2)) }
        let points = Dictionary(uniqueKeysWithValues: places.map { ($0.0, CGPoint(x: $0.1, y: $0.2)) })
        return BusRenderState.marks(buses, at: points, yours: yours, selected: selected, in: view, covered: covered, keepingOff: [stop].compactMap { $0 }, before: before)
    }

    /// Four on one street, all with room: each says when.
    @Test func everyBusSaysWhenItsDueWhereThereIsRoom() {
        let street = (0..<4).map { ("b\($0)", CGFloat(40 + 80 * $0), CGFloat(300)) }
        #expect(marks(street, yours: "b2", in: view) == ["b0": .due(isAbove: false), "b1": .due(isAbove: false), "b2": .due(isAbove: false), "b3": .due(isAbove: false)])
    }

    /// The room a mark takes on the screen.
    private func room(_ mark: BusRenderState.Mark, at point: CGPoint) -> [CGRect] {
        switch mark {
        case .due(let isAbove): [BusTag.pill("244", at: point), BusTag.minutes(at: point, isAbove: isAbove)]
        case .aside(let offset, _, let hasDot): [BusTag.aside("244", at: point, by: offset)] + (hasDot ? [BusTag.dot(at: point)] : [])
        case .line: [BusTag.pill("244", at: point)]
        case .dot: []
        }
    }

    /// None of them on another's words, or cut off by the edge of the map.
    private func isClear(_ marks: [String: BusRenderState.Mark], _ places: [(String, CGFloat, CGFloat)], in view: CGRect) -> Bool {
        let rooms = places.compactMap { place in marks[place.0].map { room($0, at: CGPoint(x: place.1, y: place.2)) } }
        for (index, mine) in rooms.enumerated() {
            for rect in mine where !view.contains(rect) || rooms[(index + 1)...].joined().contains(where: { $0.intersects(rect) }) { return false }
        }
        return true
    }

    private func isAside(_ mark: BusRenderState.Mark?) -> Bool { if case .aside = mark { true } else { false } }
    private func isDue(_ mark: BusRenderState.Mark?) -> Bool { if case .due = mark { true } else { false } }

    /// The whole route in view on the closed Duo: the bus you'd run for, the 476 and yours within
    /// twenty points of each other, by the stop and you. All three say when.
    @Test func withTheWholeRouteInViewTheOthersStillSayWhen() {
        let places: [(String, CGFloat, CGFloat)] = [("run", 118, 140), ("476", 110, 143), ("yours", 100, 145), ("next", 97, 147), ("last", 94, 149), ("sixth", 90, 150)]
        let map = CGRect(x: 0, y: 0, width: 382, height: 280)
        let shown = marks(places, yours: "yours", in: map, covered: [CGRect(x: 330, y: 12, width: 44, height: 90)], stop: CGPoint(x: 140, y: 131))
        #expect(isDue(shown["yours"]))
        #expect(isAside(shown["run"]) && isAside(shown["476"]), "\(shown)")
        #expect(shown.values.count { isAside($0) } <= BusRenderState.mostAside)
        #expect(isClear(shown, places, in: map), "\(shown)")
    }

    /// Nose to tail there's no room on the road for the second's minutes: they go beside it.
    @Test func noTwoRunIntoEachOther() {
        let places: [(String, CGFloat, CGFloat)] = [("a", 200, 300), ("b", 205, 315), ("c", 230, 296), ("d", 200, 354)]
        let shown = marks(places, in: view)
        #expect(isDue(shown["a"]) && isAside(shown["b"]) && isAside(shown["c"]), "\(shown)")
        #expect(isClear(shown, places, in: view), "\(shown)")
        // As the buses creep on, a tag keeps its side of the road.
        let moved = places.map { ($0.0, $0.1 + 3, $0.2 - 1) }
        let after = marks(moved, in: view, before: shown)
        guard case .aside(let was, _, _) = shown["b"], case .aside(let now, _, _) = after["b"] else { Issue.record("no tag"); return }
        #expect(was == now)
        #expect(isClear(after, moved, in: view))
    }

    /// Yours is never the one that gives way, however late it is, and nothing touches it.
    @Test func nothingCoversYours() {
        let places: [(String, CGFloat, CGFloat)] = [("soon", 210, 300), ("beside", 232, 292), ("yours", 200, 300)]
        let shown = marks(places, yours: "yours", in: view)
        #expect(shown["yours"] == .due(isAbove: false))
        #expect(isClear(shown, places, in: view), "\(shown)")
        // From under yours, its line starts at the edge of it.
        guard case .aside(_, let start, let hasDot) = shown["soon"] else { Issue.record("no tag"); return }
        #expect(!hasDot && !BusTag.pill("244", at: CGPoint(x: 200, y: 300)).contains(CGPoint(x: 210 + start.width, y: 300 + start.height)))
        #expect(marks([("a", 200, 300), ("tapped", 300, 300)], selected: "tapped")["tapped"] == .due(isAbove: false))
    }

    /// Two nose to tail, and you tap the one that isn't yours: it goes off to the side, and neither
    /// covers the other. In a queue of tags it isn't the one left out.
    @Test func theOneYouTappedKeepsClearOfYours() {
        let places: [(String, CGFloat, CGFloat)] = [("yours", 200, 300), ("tapped", 206, 306)]
        let shown = marks(places, yours: "yours", selected: "tapped", in: view)
        #expect(shown["yours"] == .due(isAbove: false) && isAside(shown["tapped"]) && isClear(shown, places, in: view), "\(shown)")
        let queue = places + [("a", 212, 312), ("b", 194, 294), ("c", 218, 318), ("d", 188, 288)]
        let all = marks(queue, yours: "yours", selected: "tapped", in: view)
        #expect(isAside(all["tapped"]) && isClear(all, queue, in: view), "\(all)")
        #expect(all.values.count { isAside($0) } == BusRenderState.mostAside + 1)
    }

    /// The one you tapped has been to your stop, or you're aboard yours: with no minutes to say, it never covers yours.
    @Test func oneYouTappedWithNoTimeNeverCoversYours() {
        for (due, saysDue) in [(nil, true), (5, false)] as [(Double?, Bool)] {
            func tapped(_ x: CGFloat, _ y: CGFloat) -> BusRenderState.Mark? {
                BusRenderState.marks([bus("yours", due: 3), bus("tapped", due: due)], at: ["yours": CGPoint(x: 200, y: 300), "tapped": CGPoint(x: x, y: y)],
                                     yours: "yours", selected: "tapped", in: view, saysDue: saysDue)["tapped"]
            }
            #expect(tapped(200, 282) == nil)
            #expect(tapped(236, 318) == .dot)
            #expect(tapped(300, 300) == .due(isAbove: false))
        }
    }

    /// TfL goes quiet on the way to the stop: only yours stays, where it was. With none known to be
    /// yours, the ones that were on show do, never every bus on the road.
    @Test func withNoWordFromTfLOnlyYoursStays() {
        let all = [bus("a", due: nil), bus("yours", due: nil), bus("far", due: nil)]
        #expect(BusRenderState.lastSeen(all, yours: "yours", selected: nil, drawn: ["a", "yours"]).map(\.id) == ["yours"])
        #expect(BusRenderState.lastSeen(all, yours: "yours", selected: "a", drawn: []).map(\.id) == ["a", "yours"])
        #expect(BusRenderState.lastSeen(all, yours: nil, selected: nil, drawn: ["a", "yours"]).map(\.id) == ["a", "yours"])
        #expect(BusRenderState.lastSeen(all, yours: "gone", selected: nil, drawn: []).isEmpty)
        // The page goes on knowing which was yours, until it's another ride's or another page.
        let journey = Plan.bus(), scene = MapScene(), watch = BusWatch(leg: journey.legs[1])
        scene.showJourney(journey, to: Place(name: "Work", coordinate: Plan.home))
        scene.watch(watch, yours: "tfl-a", reach: nil)
        scene.watch(watch, yours: nil, reach: nil)
        #expect(scene.yourBus == nil && scene.lastBus == "tfl-a")
        scene.watch(nil, yours: nil, reach: nil)
        #expect(scene.lastBus == nil)
    }

    /// Of the buses still to start only the next is drawn, or they'd pile up at the first stop; the one
    /// you're going for is there however many are in front of it.
    @Test func yoursIsDrawnWhileItWaitsBehindAnother() {
        let first = TfLBuses.Route.Stop(id: "A", name: "First", letter: nil, coordinate: Plan.home)
        let yours = TfLBuses.Route.Stop(id: "B", name: "Yours", letter: nil, coordinate: Plan.stop)
        let route = TfLBuses.Route(lineID: "1", direction: "outbound", stops: [first, yours], path: [Plan.home, Plan.stop], stopAlong: nil)
        func waiting(_ id: String, _ minutes: Double) -> TfLBuses.Bus {
            TfLBuses.Bus(id: id, coordinate: Plan.home, destination: "", nextStop: 0, due: ["A": Plan.at(minutes), "B": Plan.at(minutes + 4)], waiting: true)
        }
        let all = [waiting("next", 4), waiting("yours", 12), waiting("later", 20)]
        #expect(LiveBusStore.filterDrawn(all, on: route, at: Plan.t0).map(\.id) == ["next"])
        #expect(LiveBusStore.filterDrawn(all, on: route, at: Plan.t0, kept: ["yours"]).map(\.id) == ["next", "yours"])
    }

    /// Two stops you might be at: whichever gets you to a bus sooner.
    @Test func aBusIsReachedFromTheNearerOfTwoStops() {
        let far = Self.stop(200)
        // Four minutes to your own, and past it another three to the far one, where you're going.
        let reach = BusReach(ready: Plan.at(4 + 200 / 60), run: 60, now: Plan.t0, at: far).or(BusReach(ready: Plan.at(4), run: 60, now: Plan.t0, at: Self.own))
        #expect(reach.canCatch(due: Plan.at(4), at: Self.own) && !reach.needsRun(due: Plan.at(4), at: Self.own))
        #expect(reach.canCatch(due: Plan.at(3), at: Self.own) && reach.needsRun(due: Plan.at(3), at: Self.own))
        #expect(!reach.canCatch(due: Plan.at(4), at: far) && reach.needsRun(due: Plan.at(6.5), at: far) && !reach.needsRun(due: Plan.at(7.5), at: far))
    }

    /// "May not run" and "run for it" don't go together.
    @Test func nobodyIsToldToRunForOneThatMayNotCome() {
        let reach = BusReach(ready: Plan.at(6), run: 180, now: Plan.t0)
        var departure = Plan.departure("t-3", at: 3.5)
        #expect(departure.needsRun(for: reach))
        departure.reportedClosed = Plan.t0
        #expect(!departure.needsRun(for: reach) && !departure.isTooSoon(for: reach))
    }

    /// Coming down to the stop from the north, its minutes go over it: the stop and you are under it.
    @Test func minutesKeepOffTheStop() {
        #expect(marks([("yours", 200, 300)], yours: "yours", stop: CGPoint(x: 200, y: 320)) == ["yours": .due(isAbove: true)])
        #expect(marks([("other", 200, 300)], stop: CGPoint(x: 205, y: 322)) == ["other": .due(isAbove: true)])
        #expect(marks([("yours", 200, 300)], yours: "yours", stop: CGPoint(x: 200, y: 400)) == ["yours": .due(isAbove: false)])
    }

    /// Half a number at the edge of the screen is worse than none.
    @Test func noneIsCutOffAtTheEdgeOrUnderTheMapsButtons() {
        for (x, y) in [(390, 300), (6, 300), (200, 590), (200, 12), (398, 4)] as [(CGFloat, CGFloat)] {
            let shown = marks([("a", x, y)], in: view)
            #expect(isDue(shown["a"]) || isAside(shown["a"]), "\(x), \(y): \(shown)")
            #expect(room(shown["a"] ?? .dot, at: CGPoint(x: x, y: y)).allSatisfy { view.insetBy(dx: -7, dy: -7).contains($0) }, "\(x), \(y): \(shown)")
        }
        #expect(marks([("a", 200, 590)], in: view)["a"] == .due(isAbove: true), "over it, where under it is past the edge")
        #expect(marks([("a", 600, 300)], in: view)["a"] == .due(isAbove: false), "off the map altogether")
        let buttons = CGRect(x: 340, y: 60, width: 50, height: 100)
        let beside = marks([("a", 350, 100)], in: view, covered: [buttons])
        #expect(isAside(beside["a"]) && !room(beside["a"] ?? .dot, at: CGPoint(x: 350, y: 100)).prefix(1).contains { $0.intersects(buttons) })
        #expect(isDue(marks([("yours", 390, 300)], yours: "yours", in: view)["yours"]), "yours says all the same")
    }

    @Test func beforeTheMapIsDrawnOnlyYoursIsPlaced() {
        #expect(BusRenderState.marks([bus("a", due: 2), bus("yours", due: 5)], at: [:], yours: "yours", selected: nil) == ["yours": .due(isAbove: false)])
    }

    // MARK: The page and Go say the same

    /// The three-minute bus on the page: the strip has it, says what it would save and that it's a run.
    @Test func theDeparturesOfferTheOneYoudRunFor() throws {
        let journey = Plan.bus(leaves: 6, walk: 6)
        let ride = journey.legs[1]
        let departures = [Plan.departure("gone", at: 1), Plan.departure("run", at: 3), Plan.departure("yours", at: 9), Plan.departure("next", at: 15)]
        let plan = PlannedTrip.make(journey, leaving: .leaveNow, now: Plan.t0, comparing: true) { $0.id == ride.id ? Plan.board(departures) : nil }
        #expect(plan.service(ride)?.id == "yours", "nobody is sent running by themselves")
        let saved = try #require(plan.runs[ride.id])
        #expect(abs(saved - 3 * 60) < 1, "half of the six minutes, not \(saved)")
        let reach = plan.reach(for: ride, at: Plan.t0)
        let shown = DepartureChoices.make(plan.board(ride), for: ride, reach: reach, now: Plan.t0,
                                          differences: plan.differences[ride.id] ?? [:], room: 4).choices
        let run = try #require(shown.first { $0.id == "run" })
        #expect(run.needsRun && !run.isTooSoon && run.caption == "−6 min")
        #expect(shown.filter(\.needsRun).map(\.id) == ["run"])
        #expect(DepartureChoices.spoken(run, ride: ride, now: Plan.t0).contains("gets you there 6 min sooner, if you run"))
        #expect(shown.first { $0.id == "gone" }.map(\.isTooSoon) ?? true)
        // The map goes by the same.
        for departure in departures {
            #expect(reach.canCatch(due: departure.expected) == !departure.isTooSoon(for: reach), "\(departure.id)")
            #expect(reach.needsRun(due: departure.expected) == departure.needsRun(for: reach), "\(departure.id)")
        }
        // Taken, it's yours, and the page says what it asks of you.
        let taken = PlannedTrip.make(journey, leaving: .leaveNow, held: [ride.id: DeparturePick(departures[1], byYou: true)], now: Plan.t0) {
            $0.id == ride.id ? Plan.board(departures) : nil
        }
        #expect(taken.service(ride)?.id == "run" && taken.lost.isEmpty)
        #expect(taken.journey.arrival == plan.journey.arrival - 6 * 60)
    }

    @Test func theLineUnderTheDeparturesSaysHurryRunOrNothing() {
        func status(_ due: Double, ready: Double) -> RideStatus? {
            RideStatus.make(Plan.departure("tfl-a", at: due), bus: nil, lost: nil, state: .live, ready: Plan.at(ready), now: Plan.t0, notRunningShown: false)
        }
        #expect(status(5.5, ready: 6) == .warning("Tight: you'd have to hurry"))
        #expect(status(3, ready: 6) == .warning("You'd have to run for this one"))
        #expect(status(7, ready: 6) == nil)
        #expect(status(0.1, ready: 0.4) == nil, "at the stop as it comes in")
    }
}
