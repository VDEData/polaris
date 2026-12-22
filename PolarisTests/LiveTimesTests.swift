import Foundation
import Testing
@testable import Polaris

/// Asking TfL for buses: once however many screens want them, and never saying "no buses" when
/// the truth is that TfL couldn't be asked.
@MainActor
struct LiveTimesTests {
    typealias Plan = PlannedTripTests

    /// Stands in for TfL: counts what it's asked, and answers as told.
    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var _paths: [String] = []
        private var _failing: (@Sendable (String) -> (any Error)?)?
        private var _arrivals = TripPlannerTests.arrivals([("LTZ244", "244", 8), ("LTZ380", "380", 3)])
        /// Held until released, to see what others do meanwhile.
        private var _gate: CheckedContinuation<Void, Never>?
        private var _holds = false

        var paths: [String] { lock.withLock { _paths } }
        func count(_ part: String) -> Int { paths.filter { $0.contains(part) }.count }
        func fail(_ rule: (@Sendable (String) -> (any Error)?)?) { lock.withLock { _failing = rule } }
        func answer(_ data: Data) { lock.withLock { _arrivals = data } }
        func hold() { lock.withLock { _holds = true } }
        func release() {
            let gate = lock.withLock { defer { (_gate, _holds) = (nil, false) }; return _gate }
            gate?.resume()
        }

        @Sendable func handle(_ request: URLRequest) async throws -> Data {
            let path = request.url?.path ?? ""
            let (failing, arrivals, holds) = lock.withLock { _paths.append(path); return (_failing, _arrivals, _holds) }
            if holds { await withCheckedContinuation { gate in lock.withLock { _gate = gate } } }
            if let error = failing?(path) { throw error }
            if path.contains("/Arrivals") { return arrivals }
            guard path.contains("outbound") else { throw ProviderError.http(404) }
            return TripPlannerTests.route(path.contains("/380/") ? "380" : "244")
        }
    }

    private let clock = TripPlannerTests.Clock()
    private let server = Server()

    private func feed(limit: Int = 100) -> TfLBusFeed {
        TfLBusFeed(transport: server.handle, budget: TfLRequestBudget(limit: limit), clock: { [clock] in clock.now })
    }

    private func rides(_ feed: TfLBusFeed) -> RideTimes {
        RideTimes(feed: feed, clock: { [clock] in clock.now })
    }

    private var watch: BusWatch {
        get throws { try #require(BusWatch(leg: Plan.bus().legs[1])) }
    }

    // MARK: One request, however many ask

    @Test func screensAskingTogetherShareOneRequest() async throws {
        let feed = feed()
        async let map = feed.arrivals(["244"], appKey: nil)
        async let page = feed.arrivals(["244"], appKey: nil)
        async let there = feed.bothWays("244", appKey: nil)
        async let again = feed.bothWays("244", appKey: nil)
        let answers = try await (map, page)
        _ = await (there, again)
        #expect(answers.0.predictions.count == answers.1.predictions.count)
        #expect(!answers.0.predictions.isEmpty)
        #expect(server.count("/Arrivals") == 1)
        #expect(server.count("/Route/") == 2)
    }

    /// The page hears TfL's next times when the map does, not half a minute after it last looked.
    @Test func theNextAnswerIsDueByTheLastOneWhoeverAsked() async throws {
        let feed = feed(), rides = rides(feed), watch = try watch
        _ = try await feed.arrivals(["244"], appKey: nil)
        let heard = clock.now
        clock.now += 20
        await rides.refresh([watch], appKey: nil)
        #expect(rides.due([watch], asked: clock.now) == heard + 30)
        // An old answer says nothing about when to ask: half a minute after it was last tried.
        clock.now += 60
        #expect(rides.due([watch], asked: clock.now) == clock.now + 30)
    }

    @Test func aLineIsAskedAboutAtMostEveryHalfMinute() async throws {
        let feed = feed()
        _ = try await feed.arrivals(["244"], appKey: nil)
        clock.now += 29
        _ = try await feed.arrivals(["244"], appKey: nil)
        #expect(server.count("/Arrivals") == 1)
        // Another line joining asks for itself alone, not for both.
        _ = try await feed.arrivals(["244", "380"], appKey: nil)
        #expect(server.paths.filter { $0.contains("/Arrivals") }.last?.contains("244") == false)
        clock.now += 1
        _ = try await feed.arrivals(["244"], appKey: nil)
        #expect(server.count("/Arrivals") == 3)
    }

    /// Leaving the page doesn't throw the answer away: the next screen has it.
    @Test func aRequestOutlivesTheScreenThatAsked() async throws {
        let feed = feed()
        server.hold()
        let page = Task { try await feed.arrivals(["244"], appKey: nil) }
        while server.count("/Arrivals") == 0 { await Task.yield() }
        page.cancel()
        try await Task.sleep(for: .milliseconds(20))
        server.release()
        #expect(await feed.settled(["244"])?.predictions.isEmpty == false)
        #expect(server.count("/Arrivals") == 1)
    }

    // MARK: Not known is not none

    @Test func oneDirectionFailingIsNotAnAnswer() async {
        let feed = feed()
        server.fail { $0.contains("inbound") ? URLError(.timedOut) : nil }
        let first = await feed.bothWays("244", appKey: nil)
        #expect(!first.complete && !first.routes.isEmpty)
        #expect(!feed.knowsRoute("244"))
        // Asked again, and only for the one that failed.
        server.fail(nil)
        #expect(await feed.bothWays("244", appKey: nil).complete)
        #expect(server.count("outbound") == 1 && server.count("inbound") == 2)
    }

    @Test func noBusesAndNoAnswerAreToldApart() async throws {
        let (quiet, watch) = (rides(feed()), try watch)
        #expect(quiet.state(watch, at: clock.now) == .loading)
        server.answer(Data("[]".utf8))
        await quiet.refresh([watch], appKey: nil)
        #expect(quiet.state(watch, at: clock.now) == .noBuses)

        let cut = rides(feed())
        server.fail { _ in URLError(.notConnectedToInternet) }
        await cut.refresh([watch], appKey: nil)
        #expect(cut.state(watch, at: clock.now) == .unavailable)
    }

    @Test func aSpentAllowanceIsNotAnEmptyRoad() async throws {
        let (rides, watch) = (rides(feed(limit: 0)), try watch)
        await rides.refresh([watch], appKey: nil)
        #expect(rides.state(watch, at: clock.now) == .unavailable)
        #expect(server.paths.isEmpty)
    }

    @Test func aBusTfLDoesNotRunSaysSo() async throws {
        let (rides, watch) = (rides(feed()), try watch)
        server.fail { _ in ProviderError.http(404) }
        await rides.refresh([watch], appKey: nil)
        #expect(rides.state(watch, at: clock.now) == .notTfL)
    }

    /// TfL down isn't asked again by each screen in turn: one try a half minute, as with an answer.
    @Test func aFailureIsNotAskedForAgainStraightAway() async throws {
        let feed = feed()
        server.fail { _ in ProviderError.http(503) }
        await #expect(throws: ProviderError.self) { try await feed.arrivals(["244"], appKey: nil) }
        await #expect(throws: ProviderError.self) { try await feed.arrivals(["244"], appKey: nil) }
        #expect(server.count("/Arrivals") == 1)
        clock.now += 30
        server.fail(nil)
        #expect(try await feed.arrivals(["244"], appKey: nil).answered.keys.sorted() == ["244"])
    }

    /// TfL refuses a line it doesn't know: on its own that's an answer; among several, the others
    /// can still be asked for.
    @Test func aLineTfLDoesNotKnowHasNoBuses() async throws {
        let feed = feed()
        server.fail { $0.contains("n999") ? ProviderError.http(404) : nil }
        #expect(try await feed.arrivals(["n999"], appKey: nil).predictions.isEmpty)
        await #expect(throws: ProviderError.self) { try await feed.arrivals(["n998", "n9990"], appKey: nil) }
        #expect(try await feed.arrivals(["244"], appKey: nil).predictions.isEmpty == false)
    }

    /// One line answered for and the other not: each goes by its own answer.
    @Test func eachLineIsAsFreshAsItsOwnAnswer() async throws {
        var ride = Plan.bus().legs[1]
        ride.alternativeLines = [Leg.AlternativeLine(line: "380", headsign: "Abbey Wood", fromName: "Stop A", start: Plan.stop, end: Plan.off)]
        let (feed, watch) = (feed(), try #require(BusWatch(leg: ride)))
        let rides = rides(feed)
        await rides.refresh([watch], appKey: nil)
        var snapshot = try #require(rides.snapshot(watch))
        #expect(snapshot.followed(at: clock.now) == ["244", "380"])
        #expect(snapshot.approaching(at: clock.now).count == 2)
        // Three minutes on, only the 244 has been answered for again: the 380's times are too old to say anything.
        clock.now += 180
        snapshot.answered["244"] = clock.now
        #expect(snapshot.followed(at: clock.now) == ["244"])
        #expect(snapshot.approaching(at: clock.now).map(\.lineID) == ["244"])
    }

    /// None coming, then TfL can't be asked: that's no longer known.
    @Test func noneComingIsOnlySaidWhileTfLAnswers() async throws {
        let (rides, watch) = (rides(feed()), try watch)
        server.answer(Data("[]".utf8))
        await rides.refresh([watch], appKey: nil)
        #expect(rides.state(watch, at: clock.now) == .noBuses)
        server.fail { _ in ProviderError.http(503) }
        clock.now += 40
        await rides.refresh([watch], appKey: nil)
        #expect(rides.state(watch, at: clock.now) == .unavailable)
    }

    /// A blip keeps the last answer on show, until it's too old to go by.
    @Test func aBlipKeepsTheLastAnswer() async throws {
        let (rides, watch) = (rides(feed()), try watch)
        await rides.refresh([watch], appKey: nil)
        #expect(rides.state(watch, at: clock.now) == .live)
        server.fail { _ in ProviderError.http(503) }
        clock.now += 40
        await rides.refresh([watch], appKey: nil)
        #expect(rides.state(watch, at: clock.now) == .live)
        clock.now += 600
        #expect(rides.state(watch, at: clock.now) == .unavailable)
        server.fail(nil)
        server.answer(TripPlannerTests.arrivals([("LTZ244", "244", 14)]))
        await rides.refresh([watch], appKey: nil)
        #expect(rides.state(watch, at: clock.now) == .live)
    }
}
