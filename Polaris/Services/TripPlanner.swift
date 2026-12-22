import Foundation
import Observation

/// The route being looked at before Go: which departure each ride is going for, and when that gets
/// you there. The results, the route's page, its map, its departures, Share and Go all ask here, so
/// none of them can name a different bus from another.
@MainActor @Observable
final class TripPlanner {
    /// The departure each ride is going for: picked for you, or tapped.
    private(set) var picks: [UUID: DeparturePick] = [:]
    /// One you tapped that has gone or been cancelled since, until you tap another.
    private(set) var lost: [UUID: PlannedTrip.Lost] = [:]
    /// Walking still to do to a journey's first ride, once you're seen on the way to it.
    private(set) var walkLeft: [UUID: TimeInterval] = [:]

    @ObservationIgnored private let departures: DepartureStore
    @ObservationIgnored private let buses: LiveBusStore
    /// Your last fix, once the app may have one.
    @ObservationIgnored var whereYouAre: @MainActor () -> Coordinate? = { nil }
    @ObservationIgnored private let clock: @MainActor () -> Date
    @ObservationIgnored private let sleeper: @Sendable (TimeInterval) async -> Void

    init(departures: DepartureStore, buses: LiveBusStore,
         clock: @escaping @MainActor () -> Date = { .now },
         sleeper: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.departures = departures
        self.buses = buses
        self.clock = clock
        self.sleeper = sleeper
    }

    // MARK: Asking

    /// The route as it stands at `now`. Reads only: `settle` keeps what it picked.
    /// - Parameter comparing: with what its other departures would do, where they're on show.
    func plan(_ journey: Journey, leaving time: TimeMode, at now: Date, comparing: Bool = false) -> PlannedTrip {
        PlannedTrip.make(journey, leaving: time, held: picks, now: now, walkLeft: walkLeft[journey.id], comparing: comparing) { board($0, at: now) }
    }

    /// A ride's departures: TfL's live buses with the timetable after them, or the timetable.
    func board(_ ride: Leg, at now: Date) -> DepartureBoard? {
        let timetable = departures.board(ride)?.value
        guard Self.isSoon(ride, at: now) else { return timetable }
        var board = buses.board(for: ride, timetable: timetable, at: now) ?? timetable
        board?.followed = buses.snapshot(for: ride, at: now)?.followed(at: now) ?? []
        return board
    }

    /// The bus a ride is going for, on the road, where TfL is following it.
    func bus(_ service: Departure?, for ride: Leg, at now: Date) -> BusSnapshot.Approach? {
        guard let service, service.isTracked else { return nil }
        return buses.snapshot(for: ride, at: now)?.approach(service.id, at: now)
    }

    /// What TfL can say about a ride's buses, or nil where it isn't one TfL would be following now.
    func liveState(_ ride: Leg, at now: Date) -> RideTimes.State? {
        guard ride.mode == .bus, Self.isSoon(ride, at: now), let watch = BusWatch(leg: ride) else { return nil }
        // Outside London no line has a TfL route: nothing is missing, so nothing is said.
        return buses.rides.state(watch, at: now)
    }

    /// Leaving soon enough for the buses on the road now to be the ones you'd take. A route for this
    /// evening keeps its timetable, whatever is going past the stop at lunchtime.
    static func isSoon(_ ride: Leg, at now: Date) -> Bool { ride.departure < now.addingTimeInterval(RideTimes.ahead) }

    // MARK: In the list of routes

    /// A route on the list as its own page will say: when to leave and when it gets there by TfL's live
    /// buses, by any departures already had for it, and by the ones you chose. Nil with none of those,
    /// and the search's times stand.
    func live(_ journey: Journey, leaving time: TimeMode, at now: Date) -> Journey? {
        guard !journey.isBlocked, let first = journey.transitLegs.first,
              liveState(first, at: now) == .live || departures.board(first)?.value?.departures.isEmpty == false
                || journey.transitLegs.contains(where: { picks[$0.id]?.byYou == true }) else { return nil }
        let plan = plan(journey, leaving: time, at: now)
        guard !plan.needsAnother, plan.service(first) != nil else { return nil }
        var live = plan.journey
        for (index, ride) in live.legs.enumerated() where ride.mode.isTransit {
            guard let service = plan.service(ride) else { continue }
            live.legs[index] = ride.taking(service)
            if service.isRealtime { live.legs[index].isRealtime = true }
        }
        return live
    }

    /// A route's departures, every ride of it, where they haven't been asked for yet.
    func loadDepartures(_ journey: Journey) async {
        await withTaskGroup(of: Void.self) { group in
            for ride in journey.transitLegs where departures.board(ride) == nil { group.addTask { await self.departures.load(ride) } }
        }
    }

    /// Keeps the first buses of the routes on the list up to date, in one request each half minute.
    func followFirstBuses(_ journeys: [Journey], appKey: @escaping @MainActor () -> String?) async {
        await keepLive(appKey: appKey) { [self] in firstBuses(journeys, at: clock()) }
    }

    /// Every line you could take on the best route, as its page will ask for; on the others the
    /// planned line alone, as each new line takes two more requests to find its stops.
    func firstBuses(_ journeys: [Journey], at now: Date) -> [BusWatch] {
        var watches: [BusWatch] = []
        for (index, journey) in journeys.enumerated() {
            guard let ride = journey.transitLegs.first, Self.isSoon(ride, at: now), var watch = watch(ride) else { continue }
            if index > 0 { watch.alternatives = [] }
            if !watches.contains(where: { $0.samePrimary(as: watch) }) { watches.append(watch) }
        }
        return watches
    }

    // MARK: Picking

    /// Takes the departure you tapped. Tapping the one it would have picked anyway hands the
    /// picking back.
    func take(_ departure: Departure, for ride: Leg, of journey: Journey, leaving time: TimeMode) {
        let now = clock()
        picks[ride.id] = nil
        lost[ride.id] = nil
        let own = plan(journey, leaving: time, at: now).service(ride)
        picks[ride.id] = DeparturePick(departure, byYou: own?.id != departure.id, seen: now)
    }

    /// Keeps what a plan picked, so the next one doesn't change its mind over a few seconds.
    func settle(_ plan: PlannedTrip) {
        for (ride, pick) in plan.picks where picks[ride]?.isSettled(as: pick) != true { picks[ride] = pick }
        for (ride, gone) in plan.lost where lost[ride] != gone {
            lost[ride] = gone
            if plan.picks[ride] == nil { picks[ride] = nil }
        }
    }

    // MARK: Keeping up

    /// Keeps a route's times right while its page is in front: every ride's departures as it opens,
    /// the next ride's again each minute, TfL's live buses each half minute, and how much of the
    /// walk to the stop is left.
    /// - Parameter showing: the ride whose departures are open, kept up instead of the next one's.
    func follow(_ journey: Journey, leaving time: TimeMode, showing ride: Leg? = nil, appKey: @escaping @MainActor () -> String?) async {
        async let boards: Void = keepBoards(journey, leaving: time, showing: ride)
        async let live: Void = keepLive(appKey: appKey) { [self] in watches(journey, at: clock()) }
        async let walk: Void = keepWalk(journey)
        _ = await (boards, live, walk)
    }

    /// Pulled down: whatever is due to be asked for again, now.
    func refresh(_ journey: Journey, appKey: String?) async {
        await withTaskGroup(of: Void.self) { group in
            for ride in journey.transitLegs { group.addTask { await self.departures.load(ride, force: true) } }
            group.addTask { await self.buses.rides.refresh(self.watches(journey, at: self.clock()), appKey: appKey) }
        }
    }

    private func keepBoards(_ journey: Journey, leaving time: TimeMode, showing ride: Leg?) async {
        await withTaskGroup(of: Void.self) { group in
            for ride in journey.transitLegs { group.addTask { await self.departures.load(ride) } }
        }
        while !Task.isCancelled {
            await sleeper(15)
            guard !Task.isCancelled else { return }
            // Any that didn't come: when you'd get there rests on every one of them.
            for ride in journey.transitLegs where departures.board(ride)?.value == nil { await departures.load(ride) }
            // Only the next ride's, and only once it's near: the store asks at most once a minute.
            let journey = plan(journey, leaving: time, at: clock()).journey
            guard let next = ride ?? journey.transitLegs.first,
                  next.departure.timeIntervalSince(clock()) < Self.nearBy else { continue }
            await departures.load(next)
        }
    }

    /// Within this of leaving, a ride's departures are asked for again each minute.
    static let nearBy: TimeInterval = 45 * 60

    private func keepLive(appKey: @escaping @MainActor () -> String?, watching: @MainActor () -> [BusWatch]) async {
        var asked: [BusWatch] = []
        var due = Date.distantPast
        while !Task.isCancelled {
            let watches = watching()
            // Again when TfL's answer is half a minute old, as the map does, so the page's minutes and
            // the bus's change together; or as soon as the departures name another line you could take.
            let now = clock()
            if !watches.isEmpty, watches != asked || now >= due {
                asked = watches
                await buses.rides.refresh(watches, appKey: appKey())
                due = buses.rides.due(watches, asked: now)
            }
            await sleeper(1.5)
        }
    }

    /// The bus rides leaving soon, with every line you could take for each.
    func watches(_ journey: Journey, at now: Date) -> [BusWatch] {
        journey.transitLegs.filter { Self.isSoon($0, at: now) }.compactMap { watch($0) }
    }

    func watch(_ ride: Leg) -> BusWatch? {
        BusWatch(leg: ride, extraLines: departures.board(ride)?.value?.alternativeBusLines(for: ride) ?? [])
    }

    private func keepWalk(_ journey: Journey) async {
        while !Task.isCancelled {
            let left = whereYouAre().flatMap { Self.walkLeft(journey, from: $0) }
            // Half a minute's walk is as fine as it matters.
            let rounded = left.map { ($0 / 30).rounded() * 30 }
            if walkLeft[journey.id] != rounded { walkLeft[journey.id] = rounded }
            await sleeper(10)
        }
    }

    /// How much of the walk to the first ride is left from `here`: the plan's walk, cut down by how
    /// much nearer the stop you are than where it starts. Nil when you aren't on that walk.
    static func walkLeft(_ journey: Journey, from here: Coordinate) -> TimeInterval? {
        guard let first = journey.legs.firstIndex(where: \.mode.isTransit), first > 0,
              let start = journey.legs[0].start, let stop = journey.legs[first].start else { return nil }
        let whole = start.distance(to: stop)
        let left = here.distance(to: stop)
        // Between the two, near enough: not somewhere else, looking at a trip from home.
        guard whole > 100, left < whole, here.distance(to: start) < whole + 100 else { return nil }
        return journey.legs[..<first].reduce(0) { $0 + $1.duration } * left / whole
    }
}

private extension DeparturePick {
    /// The same choice, its time not moved enough to write down again.
    func isSettled(as other: DeparturePick) -> Bool {
        id == other.id && byYou == other.byYou && abs(time.timeIntervalSince(other.time)) < 15
            && abs((seen ?? .distantPast).timeIntervalSince(other.seen ?? .distantPast)) < 15
    }
}
