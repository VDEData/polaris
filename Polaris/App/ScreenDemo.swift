#if DEBUG
import Foundation

/// Canned states of Home, a line's page and the routes page that are hard to reach by hand, for
/// checking them on screen. What they stand in for is never asked.
enum ScreenDemo {
    /// `-demoNearby board|gone|offline|failed`: "Leaving near you" with departures to come, with
    /// all of them gone (the next request has a new board), with no signal, or with no answer.
    static let nearby = value(of: "-demoNearby")
    /// `-demoFailing offline|unreachable|none|part|slow` (with `-demo`): no signal, planners that
    /// don't answer, planners with no routes, one planner out of two, or answers that come in one
    /// by one with TfL's line status last.
    static let failing = value(of: "-demoFailing")

    private static func value(of flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    // MARK: Near you

    @MainActor private static var hasGone = false

    @MainActor static func lines(near here: Coordinate) async throws -> [NearbyLine] {
        try? await Task.sleep(for: .seconds(1))
        switch nearby {
        case "offline": throw URLError(.notConnectedToInternet)
        case "failed": throw URLError(.timedOut)
        case "gone" where !hasGone:
            hasGone = true
            return lines(near: here, from: -45)
        default: return lines(near: here, from: 0)
        }
    }

    private static func lines(near here: Coordinate, from start: Double) -> [NearbyLine] {
        func line(_ name: String, _ mode: LegMode, to headsign: String, from stop: String, _ metres: Double, _ minutes: [Double]) -> NearbyLine {
            let color = LineColors.color(line: name, mode: mode)
            return NearbyLine(line: name, mode: mode, lineColor: color, headsign: headsign, stopName: stop, stopCoordinate: here, distance: metres,
                              departures: minutes.map { minute in
                                  let at = Date.now.addingTimeInterval((start + minute) * 60 + 20)
                                  return Departure(id: "\(name) \(minute)", line: name, mode: mode, lineColor: color, headsign: headsign, stopName: stop,
                                                   stopCoordinate: here, scheduled: at, expected: at, isRealtime: mode == .tube, isCancelled: false)
                              })
        }
        let kingsCross = "King's Cross St. Pancras Underground Station"
        return [
            line("Victoria", .tube, to: "Brixton Underground Station", from: kingsCross, 120, [0, 2, 5]),
            line("Hammersmith & City", .tube, to: "Hammersmith (H&C Line) Underground Station", from: kingsCross, 120, [4, 12, 21]),
            line("Northern", .tube, to: "Morden Underground Station", from: kingsCross, 130, [6, 11, 16]),
            line("Thameslink", .rail, to: "Brighton", from: "St Pancras International Rail Station", 260, [9, 24, 39]),
            line("Piccadilly", .tube, to: "Heathrow Terminal 4 Underground Station", from: kingsCross, 150, [3, 8, 13]),
        ]
    }

    // MARK: A search

    private struct Planner: JourneyProvider {
        var id: ProviderID
        /// After how long each way of asking is answered, and with what.
        var ways: [(seconds: Double, answer: Result<[Journey], any Error>)]

        func journeys(for query: JourneyQuery, deep: Bool, onAnswer: @escaping @Sendable ([Journey]) async -> Void) async throws -> [Journey] {
            try await fanOut(Array(ways.indices), onAnswer: onAnswer) { i in
                try await Task.sleep(for: .seconds(ways[i].seconds))
                return try ways[i].answer.get()
            }
        }
    }

    /// Who a search asks under `-demoFailing`; nil without it.
    @MainActor static var asking: SearchModel.Dependencies? {
        guard let failing else { return nil }
        let (tfl, open): (Planner, Planner) = switch failing {
        case "offline":
            (Planner(id: .tfl, ways: [(1, .failure(URLError(.notConnectedToInternet)))]),
             Planner(id: .transitous, ways: [(1, .failure(URLError(.notConnectedToInternet)))]))
        case "unreachable":
            (Planner(id: .tfl, ways: [(1, .failure(ProviderError.http(500)))]),
             Planner(id: .transitous, ways: [(2, .failure(URLError(.timedOut)))]))
        case "none":
            (Planner(id: .tfl, ways: [(1, .failure(ProviderError.noRoutes))]),
             Planner(id: .transitous, ways: [(1, .failure(ProviderError.noRoutes))]))
        case "part":
            (Planner(id: .tfl, ways: [(1, .success(tflRoutes))]),
             Planner(id: .transitous, ways: [(2, .failure(URLError(.timedOut)))]))
        default:
            (Planner(id: .tfl, ways: [(2, .success(Array(tflRoutes.prefix(1)))), (12, .success(Array(tflRoutes.dropFirst())))]),
             Planner(id: .transitous, ways: [(7, .success(openRoutes))]))
        }
        return SearchModel.Dependencies(
            providers: { _, _, _ in [tfl, open] },
            network: { _ in
                try? await Task.sleep(for: .seconds(failing == "slow" ? 25 : 1))
                return failing == "offline" ? nil : NetworkStatus(lines: [], stops: [])
            },
            apple: { _ in throw URLError(.notConnectedToInternet) },
            settling: .milliseconds(500))
    }

    private static func route(_ mode: LegMode, _ line: String, _ from: String, _ to: String, platform: String, in wait: Double, lasting minutes: Double,
                              walk: Double, _ provider: ProviderID, reports: [Leg.Report]? = nil) -> Journey {
        let start = Date.now.addingTimeInterval(wait * 60)
        let board = start + walk * 60, off = board + minutes * 60
        return Journey(departure: start, arrival: off + 120, legs: [
            Leg(mode: .walk, fromName: "King's Cross", toName: from, departure: start, arrival: board),
            Leg(mode: mode, line: line, lineColor: LineColors.color(line: line, mode: mode), fromName: from, toName: to, departure: board, arrival: off,
                platform: platform, reports: reports),
            Leg(mode: .walk, fromName: to, toName: "Canary Wharf", departure: off, arrival: off + 120),
        ], sources: [SourceTag(provider: provider, variant: "Fastest")], hasDisruption: reports != nil)
    }

    private static var tflRoutes: [Journey] {
        let work = "STOKE NEWINGTON COMMON N16: Road closed for resurfacing works. ROUTES 73 and 476 will not serve stops J and K."
        return [
            route(.bus, "73", "King's Cross Road", "Newington Green", platform: "N", in: 6, lasting: 22, walk: 3, .tfl,
                  reports: [.init(title: "Planned work on the 73", detail: work, isLine: true)]),
            route(.tube, "Northern", "King's Cross St. Pancras", "Bank", platform: "7", in: 5, lasting: 12, walk: 9, .tfl),
        ]
    }

    private static var openRoutes: [Journey] {
        [route(.tube, "Victoria", "King's Cross St. Pancras Underground Station", "Highbury & Islington Underground Station", platform: "3",
               in: 8, lasting: 9, walk: 5, .transitous)]
    }
}
#endif
