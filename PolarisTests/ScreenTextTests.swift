import Foundation
import MapKit
import SwiftUI
import Testing
@testable import Polaris

/// What the screens say in a line: the routes page's Options line, departures near you,
/// a journey's facts, and the symbol and colour a place gets in search.
@MainActor
struct ScreenTextTests {
    private let ten31 = Calendar.current.date(bySettingHour: 10, minute: 31, second: 0, of: .now)!

    // MARK: Options line

    @Test func optionsLineSaysTheTimeAlways() {
        #expect(RouteOptions.summary(time: .leaveNow, sort: .best, filters: 0) == "Leave now")
        #expect(RouteOptions.summary(time: .departAt(ten31), sort: .best, filters: 0) == "Depart \(ten31.clock)")
        #expect(RouteOptions.summary(time: .arriveBy(ten31), sort: .best, filters: 0) == "Arrive by \(ten31.clock)")
    }

    @Test func optionsLineAddsSortAndFiltersOnlyWhenNotUsual() {
        #expect(RouteOptions.summary(time: .leaveNow, sort: .fastest, filters: 0) == "Leave now · Fastest first")
        #expect(RouteOptions.summary(time: .leaveNow, sort: .best, filters: 1) == "Leave now · 1 filter")
        #expect(RouteOptions.summary(time: .arriveBy(ten31), sort: .leastWalking, filters: 2)
                == "Arrive by \(ten31.clock) · Least walking first · 2 filters")
    }

    @Test func optionsTimeKindRoundTrips() {
        for time in [TimeMode.leaveNow, .departAt(ten31), .arriveBy(ten31)] {
            #expect(RouteOptions.TimeKind(time).time(at: ten31) == time)
        }
        #expect(RouteOptions.TimeKind.now.time(at: ten31) == .leaveNow, "leave now keeps no time")
    }

    // MARK: Departures near you

    @Test func nearbyTimesSayEachMinuteOnce() {
        #expect(NearbyRow.timesText([10, 40, 300], limit: 3) == "Now, 5 min", "two leaving now read as one Now")
        #expect(NearbyRow.timesText([130, 500, 900, 1300], limit: 3) == "2, 8, 15 min")
        #expect(NearbyRow.timesText([130, 500, 900], limit: 2) == "2, 8 min", "a narrow window shows two")
        #expect(NearbyRow.timesText([5], limit: 3) == "Now")
        #expect(NearbyRow.timesText([], limit: 3) == "")
        #expect(NearbyRow.timesText([-30, 200], limit: 3) == "Now, 3 min", "one just due still reads Now")
    }

    // MARK: A journey's facts

    @Test func journeyMetricsWords() {
        #expect(JourneyMetrics.changesText(0) == "Direct")
        #expect(JourneyMetrics.changesText(1) == "1 change")
        #expect(JourneyMetrics.changesText(3) == "3 changes")
        #expect(JourneyMetrics.walkText(12 * 60 + 20) == "12 min walk")
        #expect(JourneyMetrics.walkText(0) == nil, "no walking, no walk")
        #expect(JourneyMetrics.walkText(20) == nil, "under half a minute rounds to none")
    }

    // MARK: Search and settings symbols

    @Test func placesGetTheirKindsSymbolAndColour() {
        #expect(PlaceSearchView.symbol(.publicTransport) == "tram.fill")
        #expect(PlaceSearchView.color(.publicTransport) == .blue)
        #expect(PlaceSearchView.symbol(.restaurant) == "fork.knife")
        #expect(PlaceSearchView.color(.restaurant) == .orange)
        #expect(PlaceSearchView.symbol(nil) == "mappin")
        #expect(PlaceSearchView.color(nil) == .red)
    }

    @Test func everySourceHasItsOwnSymbol() {
        let symbols = ProviderID.allCases.map(RouteSourcesView.symbol)
        #expect(Set(symbols).count == ProviderID.allCases.count)
        for symbol in symbols { #expect(UIImage(systemName: symbol) != nil, "\(symbol) is an SF Symbol") }
    }

    @Test func everySymbolTheScreensNameExists() {
        let named = ["arrow.triangle.swap", "figure.walk.departure", "slider.horizontal.3", "clock.badge",
                     "point.topleft.down.to.point.bottomright.curvepath", "antenna.radiowaves.left.and.right",
                     "arrow.triangle.branch", "bell.badge"]
            + [MKPointOfInterestCategory.store, .restaurant, .cafe, .nightlife, .pharmacy, .hospital, .museum,
               .theater, .park, .hotel, .fitnessCenter, .library, .publicTransport].map(PlaceSearchView.symbol)
        for symbol in named { #expect(UIImage(systemName: symbol) != nil, "\(symbol) is an SF Symbol") }
    }
}
