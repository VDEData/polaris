import Foundation
import Testing
@testable import Polaris

/// What TfL says about a ride in the journey reply itself: a bus has nothing else to say it.
struct ReportedWorkTests {
    /// One bus journey as TfL sends it, its ride disrupted with `disruptions`.
    static func bus(_ disruptions: String, mode: String = "bus", line: String = "73") throws -> Journey {
        let json = #"""
        {"journeys":[{"startDateTime":"2026-11-24T09:00:00","arrivalDateTime":"2026-11-24T09:25:00","legs":[
          {"departureTime":"2026-11-24T09:03:00","arrivalTime":"2026-11-24T09:25:00","mode":{"id":"\#(mode)"},
           "departurePoint":{"commonName":"King's Cross Station"},"arrivalPoint":{"commonName":"Newington Green"},
           "routeOptions":[{"name":"\#(line)","directions":["Stoke Newington"],"lineIdentifier":{"id":"\#(line)","name":"\#(line)"}}],
           "isDisrupted":true\#(disruptions)}]}]}
        """#
        return try #require(try TfLProvider.parse(Data(json.utf8), variant: "Fastest").first)
    }

    static let roadClosed = "STOKE NEWINGTON COMMON N16: Road closed for resurfacing works. ROUTES 73 and 476 will not serve stops J and K."
    static let work = #", "disruptions":[{"category":"PlannedWork","type":"lineInfo","description":"\#(roadClosed)"}]"#

    @Test func aBusSaysWhatIsWrong() throws {
        let journey = SearchModel.noticed(try Self.bus(Self.work), network: nil, linesChecked: true)
        let notice = try #require(journey.worstNotice)
        #expect(notice.title == "Planned work on the 73")
        #expect(notice.detail == Self.roadClosed)
        #expect(notice.source == .tfl)
        #expect(notice.leg == journey.legs[0].id, "the ride's own row on the journey page says it")
        // Worth knowing: it changes neither the order nor whether the route counts as running.
        #expect(notice.severity == .minor)
        #expect(!NoticeStyle.warns(notice))
        #expect(!journey.isBlocked)
        #expect(NoticeStyle.onCard(notice) == "Planned work on the 73")
    }

    @Test func aRecordedStationWorkNamesTheStation() throws {
        let parsed = try TfLProvider.parse(ProviderParsingTests.fixture("tfl-journeys"), variant: "Fastest")
        let journey = SearchModel.noticed(try #require(parsed.first { $0.hasDisruption }), network: try DisruptionTests.status(), linesChecked: true)
        let notice = try #require(journey.notices.first { $0.title == "Planned work at Bank" })
        #expect(notice.reason().hasPrefix("From Monday 20 October 2025"))
        #expect(journey.legs.contains { $0.id == notice.leg && $0.line == "Northern" })
    }

    /// Flagged, with nothing said: no notice, and still not folded in with other buses.
    @Test func noWordsNoNotice() throws {
        for nothing in ["", #", "disruptions":[]"#, #", "disruptions":[{"category":"PlannedWork","type":"lineInfo","description":" "}]"#] {
            let journey = SearchModel.noticed(try Self.bus(nothing), network: nil, linesChecked: true)
            #expect(journey.notices.isEmpty)
            #expect(journey.hasDisruption)
        }
    }

    @Test func otherKindsAreNamedForWhatTheyAre() throws {
        func title(_ category: String) throws -> String? {
            let words = #", "disruptions":[{"category":"\#(category)","type":"lineInfo","description":"Buses are on diversion."}]"#
            return SearchModel.noticed(try Self.bus(words), network: nil, linesChecked: true).notices.first?.title
        }
        #expect(try title("RealTime") == "Disruption on the 73")
        #expect(try title("Information") == "Notice for the 73")
    }

    /// TfL sends one message several times, once for each stop it touches.
    @Test func oneMessageOnce() throws {
        let entry = #"{"category":"PlannedWork","type":"lineInfo","description":"\#(Self.roadClosed)"}"#
        let journey = SearchModel.noticed(try Self.bus(#", "disruptions":[\#(entry),\#(entry)]"#), network: nil, linesChecked: true)
        #expect(journey.notices.count == 1)
    }

    /// The network's status knows which stretch of a tube line is hit. Its silence about this ride
    /// stands; without it, the journey's own words are all there is.
    @Test func theNetworkStatusSpeaksForTheTube() throws {
        let words = #", "disruptions":[{"category":"RealTime","type":"lineInfo","description":"Jubilee Line: Minor delays between Wembley Park and Stanmore."}]"#
        let tube = try Self.bus(words, mode: "tube", line: "Jubilee")
        #expect(SearchModel.noticed(tube, network: NetworkStatus(lines: [], stops: []), linesChecked: true).notices.isEmpty)
        #expect(SearchModel.noticed(tube, network: nil, linesChecked: false).notices.isEmpty, "still on its way")
        #expect(SearchModel.noticed(tube, network: nil, linesChecked: true).notices.map(\.title) == ["Disruption on the Jubilee"])
    }

    /// The card and the journey page say it; the banner is for the network.
    @Test func theBannerLeavesItToTheCard() throws {
        let journey = SearchModel.noticed(try Self.bus(Self.work), network: nil, linesChecked: true)
        let other = SearchModel.noticed(try Self.bus(Self.work, line: "476"), network: nil, linesChecked: true)
        #expect(Notices.shown(for: JourneyRanker.rank([journey, other], arriveBy: false)).isEmpty)
    }

    /// Two sources' copies of one ride: whichever leads, what TfL said about it stays.
    @Test func mergingKeepsTheWords() throws {
        var first = try Self.bus("")
        first.hasDisruption = false
        var second = try Self.bus(Self.work)
        second.sources = [SourceTag(provider: .tfl, variant: "Less walking")]
        let merged = JourneyMerger.merge([second, first])
        #expect(merged.count == 1)
        #expect(merged.first?.hasDisruption == true)
        #expect(merged.first?.legs.first?.reports?.map(\.detail) == [Self.roadClosed])
    }

    /// Trips saved before rides carried it still open.
    @Test func olderTripsOpen() throws {
        let journey = try Self.bus("")
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(journey)) as? [String: Any])
        var legs = try #require(json["legs"] as? [[String: Any]])
        legs[0].removeValue(forKey: "reports")
        json["legs"] = legs
        let opened = try JSONDecoder().decode(Journey.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(opened.legs.first?.reports == nil)
    }
}
