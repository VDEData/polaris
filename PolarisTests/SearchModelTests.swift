import Foundation
import Testing
@testable import Polaris

/// A search as its answers come in: nothing here asks the network.
@MainActor
struct SearchModelTests {
    /// Holds each answer back until the test lets it through.
    actor Gate {
        private var open: Set<String> = []
        private var waiting: [String: CheckedContinuation<Void, Never>] = [:]

        func pass(_ name: String) async {
            if open.contains(name) { return }
            await withCheckedContinuation { waiting[name] = $0 }
        }

        func release(_ name: String) {
            open.insert(name)
            waiting.removeValue(forKey: name)?.resume()
        }
    }

    /// A source asked several ways, each answered (or failed) when its gate opens.
    struct FakeProvider: JourneyProvider {
        struct Way: Sendable {
            var name: String
            var answer: Result<[Journey], any Error>
        }
        var id: ProviderID
        var ways: [Way]
        var gate: Gate

        func journeys(for query: JourneyQuery, deep: Bool, onAnswer: @escaping @Sendable ([Journey]) async -> Void) async throws -> [Journey] {
            try await fanOut(ways, onAnswer: onAnswer) { way in
                await gate.pass(way.name)
                return try way.answer.get()
            }
        }
    }

    static let nine = Time.iso("2026-11-24T09:00:00Z")!
    static let query = JourneyQuery(origin: Place(name: "Old Street", coordinate: .init(latitude: 51.5258, longitude: -0.0876)),
                                    destination: Place(name: "Waterloo", coordinate: .init(latitude: 51.5033, longitude: -0.1147)),
                                    time: .departAt(nine))

    /// A route on one line, `minutes` after nine.
    static func route(_ line: String, at minutes: Double = 0, lasting: Double = 20, from provider: ProviderID = .tfl, way: String = "Fastest") -> Journey {
        let start = nine.addingTimeInterval(minutes * 60), end = start.addingTimeInterval(lasting * 60)
        return Journey(departure: start, arrival: end,
                       legs: [Leg(mode: .tube, line: line, fromName: "Old Street", toName: "Waterloo", departure: start, arrival: end)],
                       sources: [SourceTag(provider: provider, variant: way)])
    }

    /// Settings of their own, with the sources a test names switched on.
    static func settings(_ on: Set<ProviderID>) -> AppSettings {
        let name = "SearchModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let settings = AppSettings(defaults: defaults, secrets: NoSecrets(), builtIn: { _ in nil })
        settings.disabledProviders = Set(ProviderID.allCases).subtracting(on)
        return settings
    }

    struct NoSecrets: SecretStore {
        func read(_ account: String) -> KeychainRead { .notFound }
        @discardableResult func write(_ value: String, for account: String) -> Bool { true }
    }

    static func model(_ providers: [any JourneyProvider], network: @escaping @MainActor () async -> NetworkStatus? = { nil },
                      settling: Duration = .zero) -> SearchModel {
        SearchModel(asking: .init(providers: { _, _, _ in providers }, network: { _ in await network() },
                                  apple: { _ in throw ProviderError.noRoutes }, settling: settling))
    }

    /// Waits for what a search does in its own tasks, a moment at most.
    static func until(_ met: @MainActor () -> Bool, _ comment: Comment = "timed out", sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<400 where !met() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(met(), comment, sourceLocation: sourceLocation)
    }

    @Test func eachWayShowsAsItAnswers() async {
        let gate = Gate()
        let tfl = FakeProvider(id: .tfl, ways: [.init(name: "fastest", answer: .success([Self.route("Northern")])),
                                                .init(name: "walking", answer: .success([Self.route("Jubilee", at: 10)]))], gate: gate)
        let model = Self.model([tfl])
        model.search(Self.query, settings: Self.settings([.tfl]))
        await gate.release("fastest")
        await Self.until({ model.journeys.count == 1 }, "the quick answer isn't held for the slow one")
        #expect(model.statuses[.tfl] == .loading, "TfL is still being asked")
        #expect(model.isSearching)
        await gate.release("walking")
        await Self.until { model.statuses[.tfl] == .done(2) }
        #expect(model.journeys.count == 2)
        await Self.until { !model.isSearching }
    }

    @Test func theListEndsTheSameWhateverAnswersFirst() async {
        let names = ["fastest", "changes", "walking", "open"]
        var ends: [[String]] = []
        for order in [names, names.reversed(), ["walking", "open", "fastest", "changes"]] {
            let gate = Gate()
            let tfl = FakeProvider(id: .tfl, ways: [
                .init(name: "fastest", answer: .success([Self.route("Northern"), Self.route("Jubilee", at: 12)])),
                .init(name: "changes", answer: .success([Self.route("Northern", at: 2, way: "Fewer changes")])),
                .init(name: "walking", answer: .success([Self.route("Northern", at: 5, way: "Less walking")])),
            ], gate: gate)
            let open = FakeProvider(id: .transitous, ways: [.init(name: "open", answer: .success([Self.route("Northern", at: 1, from: .transitous)]))], gate: gate)
            let model = Self.model([tfl, open])
            model.search(Self.query, settings: Self.settings([.tfl, .transitous]))
            for name in order {
                await gate.release(name)
                try? await Task.sleep(for: .milliseconds(20))
            }
            await Self.until { !model.isSearching }
            ends.append(model.journeys.map { "\($0.routeSignature) \($0.departure.timeIntervalSince(Self.nine) / 60) \($0.providers) \($0.sources.count)" })
        }
        #expect(ends[0].count == 3)
        #expect(ends[1] == ends[0])
        #expect(ends[2] == ends[0])
    }

    /// The same route found again by a slower way is the same card, not a new one in its place.
    @Test func aCardKeepsItsPlaceWhenASlowerWayFindsItToo() async throws {
        let gate = Gate()
        let tfl = FakeProvider(id: .tfl, ways: [.init(name: "changes", answer: .success([Self.route("Northern", way: "Fewer changes")])),
                                                .init(name: "fastest", answer: .success([Self.route("Northern", way: "Fastest"), Self.route("Northern", at: 5)]))], gate: gate)
        let model = Self.model([tfl])
        model.search(Self.query, settings: Self.settings([.tfl]))
        await gate.release("changes")
        await Self.until { model.journeys.count == 1 }
        let card = try #require(model.journeys.first).id
        await gate.release("fastest")
        await Self.until { !model.isSearching }
        #expect(model.journeys.count == 2)
        #expect(model.journeys.first?.id == card)
        #expect(Set(model.journeys.map(\.id)).count == 2)
    }

    /// Answers close together change the list once, so it isn't reshuffled under a finger.
    @Test func laterAnswersFromTheSameSourceGather() async {
        let gate = Gate()
        let tfl = FakeProvider(id: .tfl, ways: [.init(name: "a", answer: .success([Self.route("Northern")])),
                                                .init(name: "b", answer: .success([Self.route("Jubilee", at: 10)])),
                                                .init(name: "c", answer: .success([Self.route("Bakerloo", at: 20)]))], gate: gate)
        let model = Self.model([tfl], settling: .seconds(60))
        model.search(Self.query, settings: Self.settings([.tfl]))
        await gate.release("a")
        await Self.until { model.journeys.count == 1 }
        await gate.release("b")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(model.journeys.count == 1, "waits for the rest")
        await gate.release("c")
        await Self.until({ model.journeys.count == 3 }, "the source's last answer shows them all at once")
    }

    @Test func aSourceFailsOnlyWhenEveryWayDoes() async {
        let gate = Gate()
        for name in ["a", "b", "c", "d"] { await gate.release(name) }
        let half = FakeProvider(id: .tfl, ways: [.init(name: "a", answer: .failure(URLError(.timedOut))),
                                                 .init(name: "b", answer: .success([Self.route("Northern")]))], gate: gate)
        let none = FakeProvider(id: .transitous, ways: [.init(name: "c", answer: .failure(URLError(.timedOut))),
                                                        .init(name: "d", answer: .failure(URLError(.timedOut)))], gate: gate)
        let model = Self.model([half, none])
        model.search(Self.query, settings: Self.settings([.tfl, .transitous]))
        await Self.until { !model.isSearching }
        #expect(model.statuses[.tfl] == .done(1))
        #expect(model.statuses[.transitous] == .failed(.unreachable("Timed out")))
    }

    /// One way timing out doesn't hide that another was answered: nobody serves the trip.
    @Test func anAnswerOfNoneCountsAsAnswered() async {
        let gate = Gate()
        await gate.release("a"); await gate.release("b")
        let tfl = FakeProvider(id: .tfl, ways: [.init(name: "a", answer: .failure(URLError(.timedOut))),
                                                .init(name: "b", answer: .failure(ProviderError.noRoutes))], gate: gate)
        let model = Self.model([tfl])
        model.search(Self.query, settings: Self.settings([.tfl]))
        await Self.until { !model.isSearching }
        #expect(model.statuses[.tfl] == .failed(.noRoutes))
    }

    /// A search replaced by another leaves nothing behind in the new one's list.
    @Test func aReplacedSearchAddsNothing() async {
        let gate = Gate()
        let first = FakeProvider(id: .tfl, ways: [.init(name: "old", answer: .success([Self.route("Northern")]))], gate: gate)
        let model = Self.model([first])
        model.search(Self.query, settings: Self.settings([.tfl]))
        model.search(Self.query, settings: Self.settings([]))
        await gate.release("old")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(model.journeys.isEmpty)
        #expect(model.statuses[.tfl] == .off("Turned off"))
    }

    // MARK: Why nothing came back

    @Test func whyASourceGaveNothing() {
        for code in [URLError.Code.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .cannotFindHost, .internationalRoamingOff] {
            #expect(SourceFailure(URLError(code)) == .offline)
        }
        #expect(SourceFailure(URLError(.timedOut)) == .unreachable("Timed out"))
        #expect(SourceFailure(ProviderError.noRoutes) == .noRoutes)
        #expect(SourceFailure(ProviderError.http(429)) == .unreachable("Rate limited"))
        #expect(SourceFailure(CocoaError(.fileNoSuchFile)) == .unreachable("Didn't answer"), "an error nobody expected isn't an answer of none")
    }

    /// TfL answers 404 where it has no journey between two points.
    @Test func tflWithNoJourneyIsAnAnswer() {
        #expect(SourceFailure(TfLProvider.answered(ProviderError.http(404))) == .noRoutes)
        #expect(SourceFailure(TfLProvider.answered(ProviderError.http(500))) == .unreachable("HTTP 500"))
        #expect(SourceFailure(TfLProvider.answered(URLError(.notConnectedToInternet))) == .offline)
    }
}
