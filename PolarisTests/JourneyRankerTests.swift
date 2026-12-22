import Foundation
import Testing
@testable import Polaris

struct JourneyRankerTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// Leaves `leaves` minutes after t0 and arrives at `arrives`, walking `walk`
    /// minutes first, then riding these lines in equal parts.
    func journey(_ lines: [String], leaves: Double = 0, arrives: Double, walk: Double = 0, mode: LegMode = .tube) -> Journey {
        let start = t0 + leaves * 60
        var legs = [Leg(mode: .walk, fromName: "", toName: "", departure: start, arrival: start + walk * 60)]
        let ride = (arrives - leaves - walk) * 60 / Double(lines.count)
        for (i, line) in lines.enumerated() {
            let departure = start + walk * 60 + Double(i) * ride
            legs.append(Leg(mode: mode, line: line, fromName: "", toName: "", departure: departure, arrival: departure + ride))
        }
        return Journey(departure: start, arrival: t0 + arrives * 60, legs: legs,
                       sources: [SourceTag(provider: .tfl, variant: "Fastest")])
    }

    func order(_ ranked: JourneyRanker.Ranked) -> [String] { ranked.top.map(\.journey.routeSignature) }

    @Test func shelvesRoutesBeatenOnEverything() {
        let fast = journey(["Hammersmith & City", "Elizabeth"], arrives: 30)
        let slow = journey(["Northern", "DLR"], arrives: 39)
        let direct = journey(["135"], arrives: 45, mode: .bus)
        let ranked = JourneyRanker.rank([slow, direct, fast], arriveBy: false)
        #expect(order(ranked) == [fast.routeSignature, direct.routeSignature])
        // Same changes as `fast`, arrives later.
        #expect(ranked.more.map(\.journey.routeSignature) == [slow.routeSignature])
    }

    @Test func aMinuteLessWalkingNeverBeatsAnHour() {
        let tube = journey(["Victoria"], arrives: 30, walk: 8)
        let bus = journey(["N73"], arrives: 90, walk: 6, mode: .bus)
        let ranked = JourneyRanker.rank([bus, tube], arriveBy: false, sort: .leastWalking)
        #expect(order(ranked) == [tube.routeSignature])
        #expect(ranked.more.map(\.journey.routeSignature) == [bus.routeSignature])
    }

    @Test func muchLessWalkingWinsWhenAskedFor() {
        let walky = journey(["Central"], arrives: 30, walk: 16)
        let easy = journey(["Jubilee"], arrives: 36, walk: 3)
        #expect(order(JourneyRanker.rank([walky, easy], arriveBy: false, sort: .fastest)) == [walky.routeSignature, easy.routeSignature])
        #expect(order(JourneyRanker.rank([walky, easy], arriveBy: false, sort: .leastWalking)) == [easy.routeSignature, walky.routeSignature])
    }

    @Test func changingTheOrderNeverHidesTheBalancedPicks() {
        let routes = [journey(["Central"], arrives: 30, walk: 16), journey(["Jubilee"], arrives: 36, walk: 3),
                      journey(["Northern", "DLR"], arrives: 29), journey(["135"], arrives: 41, mode: .bus)]
        let balanced = Set(order(JourneyRanker.rank(routes, arriveBy: false, sort: .best)))
        for sort in SortOrder.allCases {
            #expect(balanced.isSubset(of: Set(order(JourneyRanker.rank(routes, arriveBy: false, sort: sort)))))
        }
    }

    @Test func fewestChangesBringsUpADirectRoute() {
        let quick = journey(["Northern", "DLR"], arrives: 29)
        let direct = journey(["135"], arrives: 50, mode: .bus)
        #expect(order(JourneyRanker.rank([quick, direct], arriveBy: false, sort: .best)) == [quick.routeSignature])
        #expect(order(JourneyRanker.rank([quick, direct], arriveBy: false, sort: .fewestChanges))
                == [direct.routeSignature, quick.routeSignature])
    }

    @Test func otherDeparturesSkipTheSameMinute() {
        let runs = [0.0, 0.5, 7].map { journey(["Northern", "DLR"], leaves: $0, arrives: $0 + 29) }
        #expect(JourneyRanker.rank(runs, arriveBy: false).top.first?.otherDepartures == [t0 + 420])
    }

    /// TfL answers with trips that set off a few minutes before you asked. Their cards lead with the
    /// route's next one, so that's the time they have to be put in order by.
    @Test func aTripThatHadSetOffBeforeYouAskedDoesntLeadTheList() throws {
        let missed = journey(["Victoria", "Jubilee"], leaves: -4, arrives: 34, walk: 6)
        let next = journey(["Victoria", "Jubilee"], leaves: 27, arrives: 52, walk: 2)
        let northern = journey(["Northern", "Jubilee"], leaves: 15, arrives: 41, walk: 5)
        let ranked = JourneyRanker.rank([missed, next, northern], arriveBy: false, asOf: t0)
        #expect(order(ranked).first == northern.routeSignature)
        #expect(ranked.top.first?.minutesLater == 0, "against the soonest you can still make")
        let victoria = try #require((ranked.top + ranked.more).first { $0.journey.routeSignature == missed.routeSignature })
        #expect(victoria.journey.id == next.id)
        #expect(JourneyRanker.rank([missed, next, northern], arriveBy: false).top.first?.id == missed.id, "with no time to go by, as before")
    }

    @Test func aRouteWithOnlyAMissedTripGoesBelowTheRest() {
        let missed = journey(["Victoria"], leaves: -4, arrives: 24, walk: 2)
        let slower = journey(["Northern", "Jubilee"], leaves: 5, arrives: 31, walk: 5)
        let ranked = JourneyRanker.rank([missed, slower], arriveBy: false, keeping: missed.routeSignature, asOf: t0)
        #expect(order(ranked) == [slower.routeSignature, missed.routeSignature], "still there to open, and it hides nothing")
        // All of them gone: nothing to put them below.
        #expect(order(JourneyRanker.rank([missed, slower], arriveBy: false, asOf: t0 + 3600)).first == missed.routeSignature)
    }

    @Test func directRouteWinsWhenChangesMatter() {
        let change = journey(["Northern", "DLR"], arrives: 29)
        let direct = journey(["Jubilee"], arrives: 40)
        #expect(order(JourneyRanker.rank([change, direct], arriveBy: false, sort: .best)).first == change.routeSignature)
        #expect(order(JourneyRanker.rank([change, direct], arriveBy: false, sort: .fewestChanges)).first == direct.routeSignature)
    }

    @Test func laterDeparturesFoldIntoOneCard() {
        let runs = [0.0, 5, 10].map { journey(["Northern", "DLR"], leaves: $0, arrives: $0 + 29) }
        let ranked = JourneyRanker.rank(runs.reversed(), arriveBy: false)
        #expect(ranked.top.count == 1 && ranked.more.isEmpty)
        #expect(ranked.top[0].journey.departure == t0)
        #expect(ranked.top[0].otherDepartures == [t0 + 300, t0 + 600])
    }

    /// The badges match the journey page's "Found by": a later run another source found folds into
    /// the card's other departures without adding its badge.
    @Test func cardCreditsTheSourcesOfTheDepartureItShows() {
        var google = journey(["Northern", "DLR"], arrives: 29)
        google.sources = [SourceTag(provider: .google, variant: "Fastest")]
        var transitous = journey(["Northern", "DLR"], leaves: 8, arrives: 37)
        transitous.sources = [SourceTag(provider: .transitous, variant: "Fastest")]
        let card = JourneyRanker.rank([google, transitous], arriveBy: false).top.first
        #expect(card?.providers == [.google])
        #expect(card?.providers == card?.journey.providers)
    }

    @Test func farSlowerRoutesFoldAway() {
        let quick = journey(["Metropolitan", "Elizabeth"], arrives: 29, walk: 13)
        let slow = journey(["Hammersmith & City", "135"], arrives: 49, walk: 7)
        let ranked = JourneyRanker.rank([quick, slow], arriveBy: false)
        #expect(order(ranked) == [quick.routeSignature])
        #expect(ranked.more.count == 1)
    }

    @Test func filtersHideRoutesAndCountThem() {
        let tube = journey(["Northern", "DLR"], arrives: 29)
        let bus = journey(["135"], arrives: 45, mode: .bus)
        var filter = RouteFilter(avoided: [.bus])
        var ranked = JourneyRanker.rank([tube, bus], arriveBy: false, filter: filter)
        #expect(order(ranked) == [tube.routeSignature] && ranked.hidden == 1)

        filter = RouteFilter(maxChanges: 0)
        ranked = JourneyRanker.rank([tube, bus], arriveBy: false, filter: filter)
        #expect(order(ranked) == [bus.routeSignature] && ranked.hidden == 1)
    }

    @Test func arriveByPrefersLatestDeparture() {
        let early = journey(["25"], leaves: 0, arrives: 25, mode: .bus)
        let late = journey(["Central"], leaves: 10, arrives: 25)
        #expect(order(JourneyRanker.rank([early, late], arriveBy: true)).first == late.routeSignature)
    }
}
