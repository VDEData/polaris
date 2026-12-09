import Foundation
import Testing
@testable import Polaris

/// One service found by two sources is one route, a card credits the sources the journey behind
/// it credits, and a trip from a place to itself asks nobody.
struct HonestSourcesTests {
    /// TfL's river bus from Tower Pier to Vauxhall, recorded on 9 December 2026 (the £9.90 boat):
    /// TfL names the line "Boat RB1", the other sources "RB1".
    @Test func tfLNamesARiverBusAsItsLine() throws {
        let journeys = try TfLProvider.parse(ProviderParsingTests.fixture("tfl-journeys-river-bus"), variant: "Fastest")
        let boat = try #require(journeys.first?.transitLegs.first)
        #expect(boat.mode == .ferry)
        #expect(boat.line == "RB1")
        #expect(journeys.first?.fare == "£9.90")
    }

    @Test func theSameBoatFromTwoSourcesIsOneRoute() throws {
        let tfl = try #require(try TfLProvider.parse(ProviderParsingTests.fixture("tfl-journeys-river-bus"), variant: "Fastest").first)
        let ride = try #require(tfl.transitLegs.first)
        // The same sailing as Transitous gives it: its own leg timing, its own name for the pier.
        let leaves = ride.departure.addingTimeInterval(60)
        let transitous = Journey(
            departure: tfl.departure, arrival: tfl.arrival,
            legs: [Leg(mode: .walk, fromName: "Start", toName: "Tower Millennium Pier", departure: tfl.departure, arrival: leaves),
                   Leg(mode: .ferry, line: "RB1", fromName: "Tower Millennium Pier", toName: "Vauxhall St George Wharf Pier",
                       departure: leaves, arrival: ride.arrival),
                   Leg(mode: .walk, fromName: "Vauxhall St George Wharf Pier", toName: "End", departure: ride.arrival, arrival: tfl.arrival)],
            sources: [SourceTag(provider: .transitous, variant: "Fastest")])
        let merged = JourneyMerger.merge([transitous, tfl])
        #expect(merged.count == 1)
        #expect(Set(merged.first?.providers ?? []) == [.tfl, .transitous])
        #expect(JourneyRanker.rank(merged, arriveBy: false).top.count == 1)
    }

    /// A card shows the departure that leads its group, so it credits that departure's sources,
    /// the ones the journey's page lists under "Found by".
    @Test func aCardCreditsTheSourcesOfTheDepartureItShows() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func ride(leaves: Double, from provider: ProviderID) -> Journey {
            let start = t0 + leaves * 60
            return Journey(departure: start, arrival: start + 30 * 60,
                           legs: [Leg(mode: .tube, line: "Jubilee", fromName: "A", toName: "B", departure: start, arrival: start + 30 * 60)],
                           sources: [SourceTag(provider: provider, variant: "Fastest")])
        }
        let google = ride(leaves: 5, from: .google)
        let transitous = ride(leaves: 12, from: .transitous)
        let card = try #require(JourneyRanker.rank([transitous, google], arriveBy: false).top.first)
        #expect(card.journey.id == google.id)
        #expect(card.providers == card.journey.providers)
        #expect(card.providers == [.google])
        #expect(card.otherDepartures == [transitous.departure])
    }

    @Test func fromAPlaceToItselfIsAlreadyThere() {
        let here = Place(name: "King's Cross", coordinate: .init(latitude: 51.5308, longitude: -0.1238))
        var next = here
        next.coordinate.latitude += 0.0005   // about 55 m
        var further = here
        further.coordinate.latitude += 0.004  // about 450 m
        #expect(SearchModel.isSamePlace(JourneyQuery(origin: here, destination: here, time: .leaveNow)))
        #expect(SearchModel.isSamePlace(JourneyQuery(origin: here, destination: next, time: .leaveNow)))
        #expect(!SearchModel.isSamePlace(JourneyQuery(origin: here, destination: further, time: .leaveNow)))
    }

    @MainActor @Test func aSearchFromAPlaceToItselfAsksNobody() {
        let here = Place(name: "King's Cross", coordinate: .init(latitude: 51.5308, longitude: -0.1238))
        let model = SearchModel()
        model.search(JourneyQuery(origin: here, destination: here, time: .leaveNow), settings: AppSettings())
        #expect(model.alreadyThere)
        #expect(!model.isSearching)
        #expect(model.journeys.isEmpty)
    }
}
