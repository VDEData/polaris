import Foundation
import Observation

enum Loadable<Value: Sendable>: Sendable {
    case loading
    case loaded(Value)
    case failed(String)

    var value: Value? { if case .loaded(let v) = self { v } else { nil } }
    var isLoading: Bool { if case .loading = self { true } else { false } }
}

/// Departure boards for the journey on screen, and what's leaving near you.
/// Boards are kept for a minute, so moving between screens doesn't ask again.
@MainActor @Observable
final class DepartureStore {
    private let provider = DepartureProvider()
    private let clock: @MainActor () -> Date
    private let fetchBoard: (@MainActor (Leg) async throws -> DepartureBoard)?
    private let fetchNearby: (@MainActor (Coordinate) async throws -> [NearbyLine])?
    private(set) var boards: [UUID: Loadable<DepartureBoard>] = [:]
    private var fetched: [UUID: Date] = [:]
    /// Last attempt (succeeded or failed), enforcing the Transitous <= 1 req/min per board budget
    /// across Go's polling loop, failed retries, and pull-to-refresh.
    private var attempted: [UUID: Date] = [:]
    private var inFlight: Set<UUID> = []
    private(set) var nearby: Loadable<[NearbyLine]>?
    /// A request for what's near you is on its way.
    private(set) var isLoadingNearby = false
    /// When and where what's near you was last asked for, however that went: a server that failed
    /// is left its minute too. No signal doesn't count, as nothing was asked.
    private var nearbyAsked: (at: Date, around: Coordinate)?

    static let freshFor: TimeInterval = 60

    init(clock: @escaping @MainActor () -> Date = { .now },
         fetchBoard: (@MainActor (Leg) async throws -> DepartureBoard)? = nil,
         fetchNearby: (@MainActor (Coordinate) async throws -> [NearbyLine])? = nil) {
        self.clock = clock
        self.fetchBoard = fetchBoard
        #if DEBUG
        if fetchNearby == nil, ScreenDemo.nearby != nil {
            self.fetchNearby = { try await ScreenDemo.lines(near: $0) }
            return
        }
        #endif
        self.fetchNearby = fetchNearby
    }

    /// The ride's board as it reads now (`DepartureBoard.asOf`).
    func board(_ leg: Leg) -> Loadable<DepartureBoard>? {
        if case .loaded(let board)? = boards[leg.id] { return .loaded(board.asOf(clock())) }
        return boards[leg.id]
    }

    func load(_ leg: Leg, force: Bool = false) async {
        guard leg.mode.isTransit, leg.start != nil else { return }
        #if DEBUG
        if Demo.offline { return }
        #endif
        guard !inFlight.contains(leg.id) else { return }
        let now = clock()
        // Shared minimum interval across ordinary loads, failed retries, and pull-to-refresh.
        if let at = attempted[leg.id], now.timeIntervalSince(at) < Self.freshFor { return }
        if !force, let at = fetched[leg.id], now.timeIntervalSince(at) < Self.freshFor { return }
        inFlight.insert(leg.id)
        attempted[leg.id] = now
        defer { inFlight.remove(leg.id) }
        if boards[leg.id]?.value == nil { boards[leg.id] = .loading }
        #if DEBUG
        if Demo.disrupted {
            let network = SearchModel.networkForBoards()
            boards[leg.id] = (try? DepartureProvider.parseBoard(Demo.boardData(for: leg), for: leg, network: network?.status,
                                                                checked: network?.checked)).map { .loaded($0) } ?? .failed("No board")
            fetched[leg.id] = clock()
            return
        }
        #endif
        do {
            let board: DepartureBoard
            if let fetchBoard {
                board = try await fetchBoard(leg)
            } else {
                let network = SearchModel.networkForBoards()
                board = try await provider.board(for: leg, network: network?.status, checked: network?.checked)
            }
            boards[leg.id] = .loaded(board)
            fetched[leg.id] = clock()
        } catch {
            // Keep a board we already have rather than blanking it on a blip.
            if boards[leg.id]?.value == nil { boards[leg.id] = .failed(Self.describe(error)) }
            fetched[leg.id] = nil
        }
    }

    /// Whether asking for what's near `coordinate` would do anything: once a minute for a place.
    /// The buttons that ask are off until it would.
    func canLoadNearby(_ coordinate: Coordinate?) -> Bool {
        guard let last = nearbyAsked else { return true }
        if clock().timeIntervalSince(last.at) >= Self.freshFor { return true }
        return coordinate.map { last.around.distance(to: $0) >= 150 } ?? false
    }

    func loadNearby(_ coordinate: Coordinate) async {
        #if DEBUG
        if Demo.offline { return }
        #endif
        guard canLoadNearby(coordinate) else { return }
        nearbyAsked = (clock(), coordinate)
        isLoadingNearby = true
        defer { isLoadingNearby = false }
        if nearby?.value == nil { nearby = .loading }
        do {
            if let fetchNearby {
                nearby = .loaded(try await fetchNearby(coordinate))
            } else {
                let network = SearchModel.networkForBoards()
                nearby = .loaded(try await provider.nearby(coordinate, network: network?.status, checked: network?.checked))
            }
        } catch {
            if nearby?.value == nil { nearby = .failed(Self.describe(error)) }
            if (error as? URLError)?.meansOffline == true { nearbyAsked = nil }
        }
    }

    private static func describe(_ error: any Error) -> String {
        if (error as? URLError)?.meansOffline == true { return "You're offline" }
        if let error = error as? ProviderError { return error.errorDescription ?? "Couldn't load departures" }
        return "Couldn't load departures"
    }
}
