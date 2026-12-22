import Foundation
import Testing
@testable import Polaris

/// Parsers against real responses recorded for King's Cross → Canary Wharf.
struct ProviderParsingTests {
    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle(for: Marker.self).url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }

    @Test func transitous() throws {
        let journeys = try TransitousProvider.parse(Self.fixture("transitous-plan"), origin: "King's Cross", destination: "Canary Wharf")
        let first = try #require(journeys.first)
        #expect(first.legs.first?.fromName == "King's Cross")
        #expect(first.legs.last?.toName == "Canary Wharf")
        #expect(first.transitLegs.map(\.mode) == [.tube, .elizabeth])
        #expect(first.transitLegs.map(\.line) == ["Hammersmith & City", "Elizabeth line"])
        #expect(first.duration == 30 * 60)
        #expect(first.legs.allSatisfy { !$0.path.isEmpty })
        #expect(first.transitLegs.first?.platform == "2")
        #expect(first.transitLegs.last?.intermediateStops == ["Liverpool Street", "Whitechapel"])
        // Decoded at precision 6, the path stays in London.
        let point = try #require(first.transitLegs.first?.path.first)
        #expect((51.4...51.6).contains(point.latitude) && (-0.3...0.1).contains(point.longitude))
    }

    @Test func tfl() throws {
        let journeys = try TfLProvider.parse(Self.fixture("tfl-journeys"), variant: "Fastest")
        let first = try #require(journeys.first)
        #expect(first.transitLegs.map(\.mode) == [.tube, .dlr])
        #expect(first.transitLegs.first?.line == "Northern")
        #expect(first.transitLegs.first?.fromName == "King's Cross St. Pancras")
        // TfL lists the alighting stop last; only the ones in between are kept.
        #expect(first.transitLegs.first?.intermediateStops == ["Angel", "Old Street", "Moorgate"])
        #expect(first.duration == 39 * 60)
        // London wall-clock "11:58" in GMT season.
        #expect(first.departure == Time.iso("2026-10-28T11:58:00Z"))
        #expect(journeys.contains { $0.transitLegs.map(\.mode) == [.rail, .elizabeth] })
    }

    /// TfL's line for the 73 from King's Cross starts 48 m along the road from stop E: the map's stop, the
    /// walk's end and the bus's own stop have to be one place.
    @Test func aBusLineReachesItsStops() {
        func at(_ latitude: Double, _ longitude: Double) -> Coordinate { .init(latitude: latitude, longitude: longitude) }
        let stop = at(51.530497, -0.123072), off = at(51.549647, -0.087162)
        let line = [at(51.530746, -0.122471), at(51.5320, -0.1100), at(51.549624, -0.087024)]
        #expect(TfLProvider.reaching(line, from: stop, to: off) == [stop] + line)
        // It ends at the other stop near enough, passes this one, or is nowhere near: as TfL drew it.
        #expect(TfLProvider.reaching(line, from: at(51.5320, -0.1101), to: nil) == line)
        #expect(TfLProvider.reaching(line, from: at(51.5250, -0.1300), to: nil) == line)
        #expect(TfLProvider.reaching(line, from: nil, to: at(51.5500, -0.0865)) == line + [at(51.5500, -0.0865)])
        #expect(TfLProvider.reaching([], from: stop, to: off).isEmpty)
    }

    @Test func google() throws {
        let query = JourneyQuery(
            origin: Place(name: "King's Cross", coordinate: .init(latitude: 51.5308, longitude: -0.1238)),
            destination: Place(name: "Canary Wharf", coordinate: .init(latitude: 51.5035, longitude: -0.0187)), time: .leaveNow)
        let journeys = try GoogleRoutesProvider.parse(Self.fixture("google-routes"), query: query, variant: "Fastest")
        #expect(journeys.count == 6)
        let first = try #require(journeys.first)
        #expect(first.transitLegs.map(\.mode) == [.tube, .dlr])
        #expect(first.transitLegs.map(\.line) == ["Northern", "DLR"])
        #expect(first.fare == "£3.10")
        // Matches the route Transitous and TfL also find, so the cards can merge.
        let hc = try #require(journeys.first { $0.transitLegs.map(\.mode) == [.tube, .elizabeth] })
        #expect(hc.transitLegs.map(\.line) == ["Hammersmith & City", "Elizabeth line"])
        #expect(hc.legs.map(\.mode) == [.walk, .tube, .walk, .elizabeth, .walk])
        #expect(hc.legs[0].toName == "King's Cross St. Pancras")
        #expect(hc.legs.last?.toName == "Canary Wharf")
        #expect(hc.legs.allSatisfy { !$0.path.isEmpty })
        #expect(hc.departure == hc.legs[1].departure.addingTimeInterval(-180))
    }

    @Test func googleSynthetic() throws {
        let json = """
        {"routes":[{"duration":"1500s","localizedValues":{"transitFare":{"text":"£2.80"}},"legs":[{"steps":[
          {"travelMode":"WALK","staticDuration":"120s","distanceMeters":150},
          {"travelMode":"WALK","staticDuration":"60s","distanceMeters":50},
          {"travelMode":"TRANSIT","staticDuration":"600s","transitDetails":{"stopDetails":{
            "departureStop":{"name":"King's Cross St. Pancras"},"arrivalStop":{"name":"Farringdon"},
            "departureTime":"2026-10-28T12:05:00Z","arrivalTime":"2026-10-28T12:08:00Z"},
            "headsign":"Barking","stopCount":2,
            "transitLine":{"name":"Hammersmith & City","color":"#f3a9bb","vehicle":{"type":"SUBWAY"}}}},
          {"travelMode":"TRANSIT","transitDetails":{"stopDetails":{
            "departureStop":{"name":"Farringdon"},"arrivalStop":{"name":"Canary Wharf"},
            "departureTime":"2026-10-28T12:12:00Z","arrivalTime":"2026-10-28T12:22:00Z"},
            "transitLine":{"name":"Elizabeth line","vehicle":{"type":"HEAVY_RAIL"}}}},
          {"travelMode":"WALK","staticDuration":"300s","distanceMeters":400}
        ]}]}]}
        """
        let query = JourneyQuery(
            origin: Place(name: "A", coordinate: .init(latitude: 51.53, longitude: -0.12)),
            destination: Place(name: "B", coordinate: .init(latitude: 51.50, longitude: -0.02)), time: .leaveNow)
        let journey = try #require(GoogleRoutesProvider.parse(Data(json.utf8), query: query, variant: "Fastest").first)
        #expect(journey.legs.map(\.mode) == [.walk, .tube, .elizabeth, .walk])
        #expect(journey.departure == Time.iso("2026-10-28T12:02:00Z"))
        #expect(journey.arrival == Time.iso("2026-10-28T12:27:00Z"))
        #expect(journey.legs[0].toName == "King's Cross St. Pancras")
        #expect(journey.legs[3].toName == "B")
        #expect(journey.fare == "£2.80")
    }

    /// Same name and cases as in the Android engine's ProviderParsingTest; journey-expectations.json has more.
    @Test func coordinatePairsAreWrittenInPlainDecimals() {
        #expect(Coordinate(latitude: 51.5308, longitude: -0.1238).pair == "51.5308,-0.1238")
        #expect(Coordinate(latitude: 51.4779, longitude: 0.0005).pair == "51.4779,0.0005")
        #expect(Coordinate(latitude: 51.4779, longitude: -0.00002).pair == "51.4779,-0.00002")
        #expect(Coordinate(latitude: 51.0, longitude: 0.0).pair == "51.0,0.0")
        #expect("\(0.000001)" == "1e-06", "what Swift would have written")
        #expect(Coordinate(latitude: 51.5, longitude: 0.000001).pair == "51.5,0.000001")
    }

    @Test func polyline() {
        // Google's documented example.
        let points = Polyline.decode("_p~iF~ps|U_ulLnnqC_mqNvxq`@")
        #expect(points.count == 3)
        #expect(abs(points[0].latitude - 38.5) < 1e-6 && abs(points[0].longitude + 120.2) < 1e-6)
        #expect(abs(points[2].latitude - 43.252) < 1e-6 && abs(points[2].longitude + 126.453) < 1e-6)
    }
}

private final class Marker {}
