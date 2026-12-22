import CoreGraphics
import Foundation
import Testing
@testable import Polaris

/// The buses you could still catch, whichever you picked: which are on the map, what each says,
/// and that the departures, the page's line and Go all go by the same rule.
@MainActor
struct CatchableBusesTests {
    typealias Plan = PlannedTripTests

    private func bus(_ id: String, _ line: String = "244", due: Double?, waiting: Bool = false, extraWalk: TimeInterval = 0) -> BusRenderState.Bus {
        BusRenderState.Bus(id: id, lineID: line.lowercased(), lineName: line, coordinate: Plan.stop, destination: "", dueAtStop: due.map(Plan.at),
                           waiting: waiting, extraWalk: extraWalk)
    }

    // MARK: Which

    /// Six minutes' walk, and the bus you didn't pick is due in three.
    @Test func aBusYouWouldRunForIsOnTheMapAndSaysSo() {
        let reach = BusReach(ready: Plan.at(6), run: PlannedTrip.run(6 * 60), now: Plan.t0)
        #expect(reach.canCatch(due: Plan.at(3)) && reach.needsRun(due: Plan.at(3)))
        #expect(!reach.canCatch(due: Plan.at(1)), "not even at a run")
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
        #expect(!reach.canCatch(due: Plan.at(20)) && reach.canCatch(due: Plan.at(24)))
    }

    @Test func atTheStopThereIsNothingToRunFor() {
        let reach = BusReach(ready: Plan.at(0.3), now: Plan.t0)
        #expect(reach.canCatch(due: Plan.t0) && !reach.needsRun(due: Plan.t0))
        // The other line's stop is two minutes along the road.
        #expect(!reach.canCatch(due: Plan.t0, extraWalk: 120))
        #expect(reach.needsRun(due: Plan.at(1.5), extraWalk: 120) && !reach.needsRun(due: Plan.at(3), extraWalk: 120))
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
        let reach = BusReach(ready: Plan.at(4), now: Plan.t0)
        let all = [bus("near", due: 4), bus("far", "380", due: 4, extraWalk: 180), bus("later", "380", due: 8, extraWalk: 180)]
        #expect(BusRenderState.catchable(all, yours: nil, selected: nil, reach: reach).map(\.id) == ["near", "later"])
        #expect(Departure.extraWalk(50) == 0, "one stop, by two sources")
        #expect(Departure.extraWalk(200) > 120)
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
                       covered: [CGRect] = [], stop: CGPoint? = nil) -> [String: BusRenderState.Mark] {
        let buses = places.enumerated().map { bus($1.0, due: Double($0 + 2)) }
        let points = Dictionary(uniqueKeysWithValues: places.map { ($0.0, CGPoint(x: $0.1, y: $0.2)) })
        return BusRenderState.marks(buses, at: points, yours: yours, selected: selected, in: view, covered: covered, stop: stop)
    }

    /// Four on one street, all with room: each says when.
    @Test func everyBusSaysWhenItsDueWhereThereIsRoom() {
        let street = (0..<4).map { ("b\($0)", CGFloat(40 + 80 * $0), CGFloat(300)) }
        #expect(marks(street, yours: "b2", in: view) == ["b0": .due(isAbove: false), "b1": .due(isAbove: false), "b2": .due(isAbove: false), "b3": .due(isAbove: false)])
    }

    /// Nose to tail, the one there's no room to name is a dot, and one that would cover words isn't drawn.
    @Test func noTwoRunIntoEachOther() {
        let down = marks([("a", 200, 300), ("b", 200, 354), ("c", 200, 390)])
        #expect(down == ["a": .due(isAbove: false), "b": .due(isAbove: false), "c": .dot], "\(down)")
        #expect(marks([("a", 200, 300), ("b", 230, 296)])["b"] == .dot)
        #expect(marks([("a", 200, 300), ("b", 205, 315)])["b"] == nil, "it would cover when the first is due")
    }

    /// Yours is never the one that gives way, however late it is, and nothing touches it.
    @Test func nothingCoversYours() {
        let shown = marks([("soon", 210, 300), ("beside", 232, 292), ("yours", 200, 300)], yours: "yours", in: view)
        #expect(shown["yours"] == .due(isAbove: false))
        #expect(shown["soon"] == nil)
        #expect(marks([("a", 200, 300), ("tapped", 300, 300)], selected: "tapped")["tapped"] == .due(isAbove: false))
    }

    /// Coming down to the stop from the north, its minutes go over it: the stop and you are under it.
    @Test func minutesKeepOffTheStop() {
        #expect(marks([("yours", 200, 300)], yours: "yours", stop: CGPoint(x: 200, y: 320)) == ["yours": .due(isAbove: true)])
        #expect(marks([("other", 200, 300)], stop: CGPoint(x: 205, y: 322)) == ["other": .due(isAbove: true)])
        #expect(marks([("yours", 200, 300)], yours: "yours", stop: CGPoint(x: 200, y: 400)) == ["yours": .due(isAbove: false)])
    }

    /// Half a number at the edge of the screen is worse than none.
    @Test func noneIsCutOffAtTheEdgeOrUnderTheMapsButtons() {
        #expect(marks([("a", 390, 300)], in: view)["a"] == .dot, "its name would be cut")
        #expect(marks([("a", 200, 590)], in: view)["a"] == .due(isAbove: true), "over it, where under it is past the edge")
        #expect(marks([("a", 200, 12)], in: view)["a"] == .dot)
        #expect(marks([("a", 600, 300)], in: view)["a"] == .due(isAbove: false), "off the map altogether")
        #expect(marks([("a", 350, 100)], in: view, covered: [CGRect(x: 340, y: 60, width: 50, height: 100)])["a"] == .dot)
        #expect(marks([("yours", 390, 300)], yours: "yours", in: view)["yours"] == .due(isAbove: false), "yours says all the same")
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
        let ready = try #require(plan.ready[ride.id])
        let shown = DepartureChoices.make(plan.board(ride), for: ride, ready: ready, run: plan.runs[ride.id] ?? 0, now: Plan.t0,
                                          differences: plan.differences[ride.id] ?? [:], room: 4).choices
        let run = try #require(shown.first { $0.id == "run" })
        #expect(run.needsRun && !run.isTooSoon && run.caption == "−6 min")
        #expect(shown.filter(\.needsRun).map(\.id) == ["run"])
        #expect(DepartureChoices.spoken(run, ride: ride, now: Plan.t0).contains("gets you there 6 min sooner, if you run"))
        #expect(shown.first { $0.id == "gone" }.map(\.isTooSoon) ?? true)
        // The map goes by the same.
        let reach = BusReach(ready: ready, run: plan.runs[ride.id] ?? 0, now: Plan.t0)
        for departure in departures {
            #expect(reach.canCatch(due: departure.expected) == !departure.isTooSoon(for: ride, ready: ready, run: plan.runs[ride.id] ?? 0), "\(departure.id)")
            #expect(reach.needsRun(due: departure.expected) == departure.needsRun(for: ride, ready: ready, now: Plan.t0), "\(departure.id)")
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
