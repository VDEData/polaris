import Foundation
import Testing
@testable import Polaris

/// What the routes page says about its search: while it asks, once it's over, and when it has nothing.
struct SearchWordsTests {
    static func summary(_ routes: Int, _ statuses: [ProviderID: ProviderStatus], checking: Bool = false, waiting: Bool = false) -> String {
        SearchWords.summary(routes: routes, statuses: statuses, checkingNetwork: checking, waiting: waiting)
    }

    @Test func whileAskingItSaysWhoIsStillAsked() {
        #expect(Self.summary(0, [.tfl: .loading, .transitous: .loading]) == "Asking TfL and Transitous")
        #expect(Self.summary(3, [.tfl: .done(3), .transitous: .loading]) == "3 routes so far · asking Transitous")
        #expect(Self.summary(1, [.tfl: .done(1), .transitous: .loading]) == "1 route so far · asking Transitous")
        #expect(Self.summary(3, [.tfl: .done(3)], waiting: true) == "Finding where you are…")
    }

    /// Every planner has answered and only TfL's line status is out: not finished yet, and said so.
    @Test func whileOnlyTheLineStatusIsOut() {
        #expect(Self.summary(7, [.tfl: .done(4), .transitous: .done(5)], checking: true) == "7 routes so far · checking line status")
        #expect(Self.summary(7, [.tfl: .done(4), .transitous: .done(5)]) == "7 routes from TfL and Transitous")
        #expect(Self.summary(0, [.tfl: .failed(.noRoutes)], checking: true) == "Checking line status")
    }

    @Test func whoAnsweredAndWhoDidnt() {
        #expect(Self.summary(4, [.tfl: .done(4), .transitous: .failed(.unreachable("Timed out"))]) == "4 routes from TfL · Transitous didn't answer")
        // It answered: it has none. That isn't "didn't answer".
        #expect(Self.summary(4, [.tfl: .done(4), .transitous: .failed(.noRoutes)]) == "4 routes from TfL")
        #expect(Self.summary(0, [.tfl: .failed(.noRoutes), .transitous: .failed(.unreachable("Timed out"))])
                == "TfL has no routes for this trip · Transitous didn't answer")
        #expect(Self.summary(0, [.tfl: .failed(.noRoutes), .transitous: .failed(.noRoutes)]) == "TfL and Transitous have no routes for this trip")
    }

    @Test func noSignalNoAnswerAndNoRoutesAreToldApart() {
        #expect(SearchWords.nothing([.google: .failed(.offline), .tfl: .failed(.offline), .transitous: .failed(.offline)]) == .offline)
        // Apple only estimates: what became of it says nothing about the planners.
        #expect(SearchWords.nothing([.google: .off("Add a key in Settings"), .tfl: .failed(.offline), .transitous: .failed(.offline), .apple: .done(1)]) == .offline)
        #expect(SearchWords.nothing([.tfl: .failed(.offline), .transitous: .failed(.unreachable("Timed out"))]) == .unreachable(["TfL", "Transitous"]))
        #expect(SearchWords.nothing([.tfl: .failed(.unreachable("HTTP 500")), .transitous: .off("Turned off")]) == .unreachable(["TfL"]))
        #expect(SearchWords.nothing([.tfl: .failed(.noRoutes), .transitous: .failed(.unreachable("Timed out"))]) == .noRoutes, "one was answered")
        #expect(SearchWords.nothing([.tfl: .off("Turned off"), .transitous: .off("Turned off"), .apple: .failed(.offline)]) == .noRoutes, "nobody was asked")
    }

    /// The mark beside Options: a planner that should have answered and didn't.
    @Test func theMarkIsForAPlannerThatDidntAnswer() {
        #expect(SearchWords.missed([.tfl: .done(4), .transitous: .failed(.unreachable("Timed out"))]) == ["Transitous"])
        #expect(SearchWords.missed([.tfl: .done(4), .transitous: .failed(.noRoutes), .apple: .failed(.offline)]).isEmpty)
        #expect(SearchWords.missed([.tfl: .loading, .google: .off("Turned off")]).isEmpty)
    }

    /// Transitous's names keep "Underground Station"; the card's boarding line doesn't.
    @MainActor @Test func theBoardingLineUsesTheShortName() {
        let nine = Time.iso("2026-11-24T09:13:00Z")!
        let leg = Leg(mode: .tube, line: "Northern", fromName: "King's Cross St. Pancras Underground Station", toName: "Bank Underground Station",
                      departure: nine, arrival: nine.addingTimeInterval(900), platform: "7")
        let journey = Journey(departure: nine, arrival: leg.arrival, legs: [leg], sources: [SourceTag(provider: .transitous, variant: "Fastest")])
        #expect(RouteRow.boarding(journey) == "\(nine.clock) · platform\u{00A0}7 · King's Cross St. Pancras")
        #expect(journey.legs[0].fromName.hasSuffix("Underground Station"), "the name itself is left as it came")
    }
}
