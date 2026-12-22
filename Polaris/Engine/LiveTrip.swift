import CoreLocation
import Foundation
import Observation

/// A journey being travelled: which leg you're on, turn-by-turn on the walks,
/// whether you'll make the next departure, and the whole trip re-timed from what
/// you actually do (`timeline`).
@MainActor @Observable
final class LiveTrip {
    /// The plan, as found, or as switched to mid-trip (`acceptOffer`). What really happens is
    /// in `log` and `timeline`.
    private(set) var journey: Journey
    let query: JourneyQuery
    private(set) var legIndex: Int
    /// The walk you're on, routed from where you are.
    private(set) var walk: WalkRoute?
    private(set) var walkProgress: PathProgress?
    private(set) var now: Date
    /// What you've done: which departures you got on, and when you finished each leg.
    private(set) var log: TripLog
    /// The journey re-timed from `log` and the boards already held: which departure
    /// you're on or will catch, when you get off, and when you arrive. Every time on
    /// screen, on the Lock Screen and in the alerts comes from here.
    private(set) var timeline: TripTimeline

    /// A departure from the stop of the ride you're at.
    struct Waited: Codable, Equatable, Sendable {
        var leg: Int
        var departure: Date
        var serviceID: String?
        /// The departure itself: TfL's board drops a bus as it leaves, and "I'm on it" comes after.
        /// Optional, so a trip saved before it was kept still opens.
        var service: Departure? = nil

        init(leg: Int, departure: Date, service: Departure?) {
            self.leg = leg
            self.departure = departure
            self.serviceID = service?.id
            self.service = service
        }

        /// One of TfL's live buses, not the timetable's or the plan's own time.
        var isLive: Bool { serviceID?.hasPrefix(LiveTrip.liveBusPrefix) == true }

        /// The same departure, whatever has been learned since about when it gets in.
        static func == (a: Waited, b: Waited) -> Bool {
            a.leg == b.leg && a.departure == b.departure && a.serviceID == b.serviceID
        }
    }

    /// What a live bus's departure id starts with, before TfL's id for the vehicle.
    nonisolated static let liveBusPrefix = "tfl-"

    /// The departure you were at the stop for that left with no sign you're on it (no tap, not
    /// seen riding). Go asks whether you got on rather than guess either way: it never says "get
    /// off" to someone on the platform, nor drops a train you may well be on underground.
    private(set) var gone: Waited?
    /// The departure the timeline has you waiting for, to notice when it goes.
    private var waitingFor: Waited?
    /// The one you said you missed ("I missed it").
    private(set) var missedSaid: Waited?
    /// The one GPS saw you still at the stop for after it left, remembered so walking away later
    /// doesn't bring back the old "Did you get on?" question.
    private(set) var missedSeenFor: Waited?
    /// Fresh GPS showed you reach your alighting stop and carry on past it at vehicle speed.
    private(set) var overshotStop = false
    /// Ended silently after long inactivity well past ETA (distinct from confirmed arrival).
    private(set) var abandoned = false

    /// Reversible snapshot captured before a manual Go action or automatic early alighting.
    private struct UndoSnapshot {
        var label: String
        var at: Date
        var journey: Journey
        var legIndex: Int
        var log: TripLog
        var gone: Waited?
        var waitingFor: Waited?
        var missedSaid: Waited?
        var missedSeenFor: Waited?
        var replan: ReplanState
        var replanWatch: Replan.Watch
        var checkedWaits: Set<String>
        var overshotStop: Bool
        var splicedFrom: Int?
        var splicedProvider: ProviderID?
        var picks: [UUID: DeparturePick]
        var boardedAlternativeBus: Leg.AlternativeLine?
        var confirmedBusMatch: (lineName: String, destination: String)?
        var earlyAlightLeg: Int?
        var walkedTo: BusReach.Stop?
    }

    private var undoSnapshot: UndoSnapshot?
    private var undoExpiryTask: Task<Void, Never>?
    /// Undo window after a manual step or automatic early alighting.
    static let undoWindow: TimeInterval = 10

    /// The ride Go last took you to have got off early, kept past its Undo so a bus only crawling
    /// round a diversion can have it back (`pickRideBackUp`).
    private var earlyAlight: UndoSnapshot?
    static let earlyAlightWindow: TimeInterval = 5 * 60

    /// Label for the inline Undo pill while an action can still be reversed (checked against live
    /// clock so it expires promptly even after `arrive()` stops the tick loop).
    var undoLabel: String? {
        guard let snap = undoSnapshot, clock().timeIntervalSince(snap.at) <= Self.undoWindow else { return nil }
        return snap.label
    }

    /// Live progress along the ride you're currently on.
    struct RideProgress: Equatable, Sendable {
        var stopsLeft: Int?
        var nextStopName: String?
        var approaching: Bool
        /// True only when approaching is proven by live TfL stop count or fresh accurate GPS
        /// (never from a timetable clock estimate underground or on a delayed bus).
        var approachingIsLive: Bool
        /// True when stops remaining is interpolated from GPS/clock rather than exact TfL live stops.
        var isEstimated: Bool
    }
    /// Re-planning, as a satnav does: looking for a faster way, offering one, or saying why not.
    enum ReplanState: Equatable {
        case idle
        /// "Find a faster way", running.
        case looking(Replan.Origin)
        case offer(Replan.Offer, reason: Replan.Reason)
        /// Asked by hand: nothing beat the trip, or no signal to ask with.
        case said(Replan.Message)
    }

    private(set) var replan: ReplanState = .idle
    /// What this trip has asked (caps, spacing, reasons settled).
    private(set) var replanWatch = Replan.Watch()
    /// The search running, if any; tests wait on it.
    private(set) var replanTask: Task<Void, Never>?
    /// Long waits a search found nothing better for: their line says so.
    private var checkedWaits: Set<String> = []
    /// Go looks for a reason only when this changes: the rides ahead, the leg, a boarding or a leg ended.
    private var lastReplanEvent: [String]?
    /// TfL's word on its lines, asked for as things happen (`checkLines`); nil asks nothing.
    @ObservationIgnored var lineStatus: (@MainActor () async -> NetworkStatus?)?
    /// The question running, if any; tests wait on it.
    @ObservationIgnored private(set) var lineTask: Task<Void, Never>?
    /// What it was last asked for: getting on a ride, or setting off for the next.
    private var lastLineCheck: String?
    /// Rides TfL has shut since Go started. One shut when you chose the route isn't news.
    private(set) var shutOnTheWay: Set<UUID> = []
    /// The trip Go is following, for a notification's Switch and Keep buttons.
    static weak var current: LiveTrip?

    /// A location fix, when it was taken, and validated sensor metadata when available.
    struct Fix: Equatable, Sendable {
        var coordinate: Coordinate
        var at: Date
        var speed: Double? = nil
        var course: Double? = nil
        var accuracy: Double? = nil
        /// The phone hasn't moved since: where you are now, though nothing newer has come in.
        var isStill = false
    }

    private let location: LocationService
    private let departures: DepartureStore
    private let buses: LiveBusStore
    private let busAppKey: @MainActor () -> String?
    private let clock: @MainActor () -> Date
    private let fixSource: @MainActor () -> Fix?
    private let timetable: @MainActor (Leg) -> DepartureBoard?
    private let loadBoard: @MainActor (Leg) async -> Void
    private let routeWalk: @MainActor (Coordinate, Coordinate) async -> WalkRoute?
    private let alerts: any TripAlertScheduling
    private let search: ReplanSearch.Search?
    private let isOnline: @MainActor () -> Bool
    /// The alerts last handed over, so they're only rescheduled when they move.
    private var sentAlerts: [TripAlert]?
    /// Legs for which a live proximity "Get off next" alert was already fired.
    private var proximityAlerted: Set<Int> = []
    /// Legs for which an overshoot warning notification was already fired.
    private var overshotAlerted: Set<Int> = []
    /// Legs where the rider undid an automatic early alighting, so Go won't re-trigger it.
    private var suppressedEarlyAlightLegs: Set<Int> = []
    /// Last time Go asked to load a ride's board, so neither start() nor refresh() double-fires.
    private var lastBoardRequest: [UUID: Date] = [:]
    private var detector = BoardingDetector()
    private var alightingDetector = AlightingDetector()
    private var stillAboard = StillAboardDetector()
    private var dwellDetector = ArrivalDwellDetector()
    private var dwellConfirmed = false
    /// When Go last saw genuine progress or user activity, plus the ETA anchored at that moment,
    /// so a stationary final walk (whose rolling ETA shifts with `now`) still expires cleanly.
    private var lastActiveAt: Date
    private var activeAnchorETA: Date
    private var lastActivityPosition: Coordinate?
    /// Last time `refresh()` ran, to recognise long background suspension gaps.
    private var lastRefreshAt: Date?
    /// Legs from `splicedFrom` onward came from a mid-trip re-plan offered by `splicedProvider`.
    private(set) var splicedFrom: Int?
    private(set) var splicedProvider: ProviderID?
    /// The bus you're on, once picked out, so a passing one doesn't take its place.
    private var yourBusID: String?
    /// Confirmed live bus line for the current boarded bus leg (requires 2 consecutive ticks
    /// before switching lines on a bunched corridor so the banner never flickers).
    private var confirmedBusMatch: (lineName: String, destination: String)?
    private var pendingBusMatch: (lineName: String, destination: String, count: Int)?
    /// An acceptable alternative bus line you actually boarded (e.g. a board-discovered 380),
    /// kept in `busWatch` for the remainder of the leg even if later timetable refreshes omit it.
    private var boardedAlternativeBus: Leg.AlternativeLine?
    /// The departure each ride is going for: as the route's page had it when you pressed Go
    /// (`PlannedTrip`), so Go sets off for the same bus, then the live bus you're heading for, so
    /// two about as near the timetable's time don't take turns being it as TfL's times shift.
    private(set) var picks: [UUID: DeparturePick] = [:]
    /// When the live bus you're heading for is due, and TfL's answer that last had it coming.
    private var chosenBusSeen: (vehicle: String, due: Date, answer: Date?)?
    /// When the ride you're on gets in, held once a fix has shown it clearly behind the time it was due.
    private var behind: (ride: UUID, due: Date, arrival: Date)?
    /// TfL's buses seen at the next ride's stop: those still coming and those that have left in the
    /// last few minutes, which its board no longer has.
    private var liveBusesSeen: (ride: UUID, buses: [String: Departure])?
    private let activity: any TripActivityDriving
    /// Where the trip is kept for a relaunch; nil keeps it in memory only (tests).
    private let store: TripStore?
    /// What was last written there, so only a change writes again.
    private var lastSaved: SavedTrip?
    /// How many times the trip has been written; tests check it isn't every tick.
    private(set) var saveCount = 0
    /// Picked up after Polaris was closed (`init(resuming:)`), not started afresh.
    let isResumed: Bool
    /// Catching up on time passed while closed: nothing is published or asked until it's done.
    private var catchingUp = false
    /// Resumed with no fix yet: since when Go has waited for the first one, to catch up by it.
    private var awaitingFix: Date?
    /// Started on a leg past the first by the clock alone, with nothing said or seen yet: the first
    /// good fix may show you still back on the walk (`stepBackIfStillWalking`).
    private var startUnchecked = false
    private var lookedForFix = false
    /// Resumed: no re-plan is asked while the boards are still coming in (what they change is
    /// the restore's doing, not an event), for up to a minute.
    private var quietSince: Date?
    /// Resumed: the alerts handed over before Polaris closed are still pending with the system,
    /// so the first plan keeps any due within its lead rather than dropping it.
    private var alertsMayBePending = false
    /// Resumed: the rides whose boards the restore waits on before re-planning.
    private var quietLegs: Set<UUID> = []
    /// Resumed with a faster way that was on show: its reason, for a Keep or Switch tapped on
    /// its notification after the relaunch.
    private var savedOfferKey: String?
    private var tick: Task<Void, Never>?
    /// `start` has run: Go is on screen for this trip, not only worked out (tests).
    private var started = false
    /// End was tapped (`stop`): an answer still on its way (TfL's, Settings') changes nothing, so it
    /// can't set Go following you again.
    private var ended = false
    /// Location and the Live Activity are running (`follow`).
    private(set) var following = false
    private var routing: Task<Void, Never>?
    private var lastRoute: (at: Date, legIndex: Int, end: Coordinate)?

    /// Off the route by more than this and it re-routes.
    static let offRouteDistance: Double = 40
    /// Fixes older than this during a ride mean signal was lost (underground tunnel), so they stop
    /// pinning you to the departure platform and let estimated position / clock progression run.
    static let rideFixMaxAge: TimeInterval = 45
    /// Fixes older than this on foot are treated as unavailable rather than stale coordinates.
    static let walkFixMaxAge: TimeInterval = 90

    /// The clock, fixes, boards and alerts default to the real ones; tests pass their own.
    init(journey: Journey, query: JourneyQuery, location: LocationService, departures: DepartureStore,
         buses: LiveBusStore = LiveBusStore(),
         busAppKey: (@MainActor () -> String?)? = nil,
         clock: @escaping @MainActor () -> Date = { .now },
         fix: (@MainActor () -> Fix?)? = nil,
         boards: (@MainActor (Leg) -> DepartureBoard?)? = nil,
         loadBoard: (@MainActor (Leg) async -> Void)? = nil,
         routeWalk: (@MainActor (Coordinate, Coordinate) async -> WalkRoute?)? = nil,
         alerts: (any TripAlertScheduling)? = nil,
         search: ReplanSearch.Search? = nil,
         isOnline: (@MainActor () -> Bool)? = nil,
         activity: (any TripActivityDriving)? = nil,
         store: TripStore? = nil,
         picks: [UUID: DeparturePick] = [:],
         startingFrom timed: Journey? = nil,
         saved: SavedTrip? = nil) {
        self.picks = saved?.picks ?? picks
        self.journey = saved?.journey ?? journey
        self.query = saved?.query ?? query
        self.location = location
        self.departures = departures
        self.buses = buses
        self.busAppKey = busAppKey ?? { nil }
        self.clock = clock
        self.fixSource = fix ?? { [location] in
            location.live.map { loc in
                Fix(coordinate: Coordinate(loc.coordinate),
                    at: loc.timestamp,
                    speed: loc.speed >= 0 && (loc.speedAccuracy < 0 || loc.speedAccuracy <= 4) ? loc.speed : nil,
                    course: loc.course >= 0 && (loc.courseAccuracy < 0 || loc.courseAccuracy <= 45) ? loc.course : nil,
                    accuracy: loc.horizontalAccuracy >= 0 ? loc.horizontalAccuracy : nil,
                    isStill: location.isStill)
            }
        }
        self.timetable = boards ?? { [departures] in departures.board($0)?.value }
        self.loadBoard = loadBoard ?? { [departures] in await departures.load($0) }
        self.routeWalk = routeWalk ?? { try? await WalkRouter.route(from: $0, to: $1) }
        self.alerts = alerts ?? SystemTripAlerts()
        self.search = search
        self.isOnline = isOnline ?? { NetworkPath.shared.isOnline }
        self.activity = activity ?? TripActivity()
        self.store = store
        let now = clock()
        self.now = now
        self.lastActiveAt = now
        self.activeAnchorETA = (saved?.journey ?? journey).arrival
        if let saved {
            // As it was when last saved; `start` (or `catchUp`) brings it up to now.
            isResumed = true
            log = saved.log
            legIndex = min(max(0, saved.legIndex), saved.journey.legs.count - 1)
            replanWatch = saved.replanWatch
            checkedWaits = saved.checkedWaits
            lastSaved = saved
            quietSince = now
            alertsMayBePending = true
            quietLegs = Set(saved.journey.legs.dropFirst(saved.legIndex).filter(\.mode.isTransit).map(\.id))
            savedOfferKey = saved.offerKey
            proximityAlerted = saved.nudged ?? []
            gone = saved.gone
            missedSaid = saved.missedSaid
            missedSeenFor = saved.missedSeenFor
            shutOnTheWay = saved.shut ?? []
        } else {
            isResumed = false
            log = TripLog(began: now)
            // By the times on the page: with a later bus to go for, you're still to set off.
            legIndex = TripProgress.initialLeg(timed ?? journey, now: now)
        }
        timeline = .plan(saved?.journey ?? journey)
        startUnchecked = saved == nil && legIndex > 0
        retime()
        self.activeAnchorETA = eta
        // Started (or picked up) at a stop: watch the planned departure, or the next service if the
        // saved trip already marked the earlier departure as gone.
        if leg.mode.isTransit, log.boardings[legIndex] == nil {
            if gone?.leg == legIndex, let step = timeline.steps[safe: legIndex] {
                waitingFor = Waited(leg: legIndex, departure: step.departure, service: step.service)
            } else {
                waitingFor = Waited(leg: legIndex, departure: plannedRideDeparture, service: rawBoard(for: leg)?.planned)
            }
        }
    }

    /// A trip picked up after Polaris was closed, from what was saved (`TripStore`).
    convenience init(resuming saved: SavedTrip, location: LocationService, departures: DepartureStore,
                     buses: LiveBusStore = LiveBusStore(),
                     busAppKey: (@MainActor () -> String?)? = nil,
                     clock: @escaping @MainActor () -> Date = { .now },
                     fix: (@MainActor () -> Fix?)? = nil,
                     boards: (@MainActor (Leg) -> DepartureBoard?)? = nil,
                     loadBoard: (@MainActor (Leg) async -> Void)? = nil,
                     routeWalk: (@MainActor (Coordinate, Coordinate) async -> WalkRoute?)? = nil,
                     alerts: (any TripAlertScheduling)? = nil,
                     search: ReplanSearch.Search? = nil,
                     isOnline: (@MainActor () -> Bool)? = nil,
                     activity: (any TripActivityDriving)? = nil,
                     store: TripStore? = nil) {
        self.init(journey: saved.journey, query: saved.query, location: location, departures: departures, buses: buses,
                  busAppKey: busAppKey, clock: clock, fix: fix, boards: boards, loadBoard: loadBoard,
                  routeWalk: routeWalk, alerts: alerts, search: search, isOnline: isOnline, activity: activity,
                  store: store, saved: saved)
    }

    var leg: Leg { journey.legs[legIndex] }
    var isLastLeg: Bool { legIndex == journey.legs.count - 1 }
    /// Your latest fix, however old: the map's dot.
    var position: Coordinate? { fixSource()?.coordinate }
    /// You're on the ride you're at: seen moving along it, or you said so.
    var boarded: Bool { log.boardings[legIndex] != nil }

    /// When you'll get there, as the trip is going.
    var eta: Date { timeline.arrival }

    /// At the destination: the last leg is done.
    var arrived: Bool { log.ended[journey.legs.count - 1] != nil }

    /// You said you missed the one that left.
    var saidMissed: Bool { missedSaid != nil && missedSaid == gone }

    /// Your latest fix and when it was taken, however old.
    var latestFix: Fix? { fixSource() }

    /// Location permission was explicitly denied or restricted.
    var locationDenied: Bool { location.isDenied }
    /// Location is allowed but only roughly, so no fix is ever good enough to follow you by.
    var locationIsApproximate: Bool { location.isApproximate }
    /// Notifications are off for Polaris: nothing can tell you to get off with the phone locked.
    private(set) var alertsBlocked = false

    /// Looks at what Settings allow now: once alerts are handed over, and when you come back to
    /// Polaris. Turned on since, the alerts still to come are handed over again: they went nowhere.
    func checkPermissions() async {
        guard let allowed = await alerts.allowed(), !arrived, !abandoned, !ended, allowed != !alertsBlocked else { return }
        alertsBlocked = !allowed
        if allowed, let sentAlerts { alerts.schedule(sentAlerts) }
    }

    /// Fresh, trusted fix for the leg you're currently on. A fix from before you got on/off, or an
    /// ageing fix held after losing GPS underground (> 45 s on a ride, > 90 s on foot), is ignored
    /// so it never pins you to the departure platform or hides estimated underground progress.
    var trustedFix: Fix? {
        guard let fix = fixSource() else { return nil }
        let age = now.timeIntervalSince(fix.at)
        if leg.mode.isTransit {
            guard age <= Self.rideFixMaxAge else { return nil }
            guard let since = log.boardings[legIndex]?.at ?? (isWaiting ? nil : rideDeparture) else { return fix }
            return fix.at >= since ? fix : nil
        }
        guard age <= Self.walkFixMaxAge else { return nil }
        if legIndex > 0, let since = log.ended[legIndex - 1], fix.at < since.addingTimeInterval(-30) { return nil }
        return fix
    }

    /// Where you are as far as the leg you're on goes.
    var trustedPosition: Coordinate? { trustedFix?.coordinate }

    /// On a ride with no fix to go on (underground): where it has got to by the
    /// clock, for the map to draw as an estimate rather than a fix.
    var estimatedPosition: Coordinate? {
        guard leg.mode.isTransit, !isWaiting, leg.path.count > 1, trustedPosition == nil,
              let step = timeline.steps[safe: legIndex] else { return nil }
        let span = step.arrival.timeIntervalSince(step.departure)
        guard span > 0 else { return nil }
        let fraction = min(1, max(0, now.timeIntervalSince(step.departure) / span))
        return PathProgress.point(along: fraction * PathProgress.length(of: leg.path), on: leg.path)
    }

    /// The ride this walk leads to, if any.
    var nextRide: Leg? {
        guard !leg.mode.isTransit, legIndex + 1 < journey.legs.count else { return nil }
        let next = journey.legs[legIndex + 1]
        return next.mode.isTransit ? next : nil
    }

    var board: DepartureBoard? { nextRide.flatMap(board(for:)) }

    /// A ride's departures, with the one the timeline has you on (or catching) as its
    /// planned one, so what's said about missing it is about that one.
    func board(for ride: Leg) -> DepartureBoard? {
        guard var board = knownBoard(for: ride) else { return nil }
        if let index = journey.legs.firstIndex(where: { $0.id == ride.id }), index >= legIndex,
           let step = timeline.steps[safe: index] {
            board.plannedID = step.service?.id
        }
        return board
    }

    /// A ride's departures; with none to be had (picked up again offline), the one you were going for.
    private func rawBoard(for ride: Leg) -> DepartureBoard? {
        if let board = knownBoard(for: ride) { return board }
        guard var yours = picks[ride.id]?.departure, !yours.hasGone(at: now) else { return nil }
        yours.isRealtime = false
        return DepartureBoard(stopName: yours.stopName, departures: [yours], plannedID: yours.id, isOnlyYours: true)
    }

    /// TfL's live buses for the bus you're going for, otherwise the timetable's.
    private func knownBoard(for ride: Leg) -> DepartureBoard? {
        let timetable = timetable(ride)
        let pick = picks[ride.id]
        guard var board = buses.board(for: ride, timetable: timetable, pick: pick, at: now) ?? timetable?.going(for: pick) else { return nil }
        board.followed = buses.snapshot(for: ride, at: now)?.followed(at: now) ?? []
        // The one you chose stays through an answer that misses it out, as on the route's page.
        return pick.flatMap { board.keeping($0, at: now) } ?? board
    }

    /// When you can be at the stop of a ride still ahead, at the soonest: its own, or the one your walk
    /// goes to where the bus you're taking leaves from another.
    func ready(for ride: Leg) -> Date? { places(for: ride).first?.ready }

    /// When you can be at the soonest at the stop the departure you're taking leaves from.
    func standBy(for ride: Leg) -> Date? {
        let places = places(for: ride)
        guard let index = journey.legs.firstIndex(where: { $0.id == ride.id }), let stop = timeline.steps[safe: index]?.service?.stop else { return places.first?.ready }
        return places.map { $0.ready.addingTimeInterval($0.stop?.walk(to: stop) ?? 0) }.min()
    }

    /// Which departures of a ride still ahead you could be there for.
    func reach(for ride: Leg) -> BusReach? {
        let all = places(for: ride).map { BusReach(ready: $0.ready, run: $0.run, now: now, at: $0.stop) }
        return all.dropFirst().reduce(all.first) { $0?.or($1) }
    }

    /// A stop a ride could be caught from, when you could be there at a walk, and what a run would save.
    private struct Standing {
        var stop: BusReach.Stop?
        var ready: Date
        var run: TimeInterval = 0
    }

    /// The stop you're at or on your way to first; then the others its departures leave from.
    private func places(for ride: Leg) -> [Standing] {
        guard let index = journey.legs.firstIndex(where: { $0.id == ride.id }), index >= legIndex else { return [] }
        let planned = Reach.forRide(index, of: timeline.journey, leaving: query.time, underWay: true).earliest(at: now)
        let own = ride.stop
        if index == legIndex {
            guard let ways = timedWith.ways else { return [Standing(stop: own, ready: planned)] }
            return ways.to.map { Standing(stop: $0.stop, ready: planned.addingTimeInterval($0.left)) }.sorted { $0.ready < $1.ready }
        }
        let isOnFoot = index == legIndex + 1 && !leg.mode.isTransit
        // On the walk there: by the walking that's left, as you may have set off before the plan did.
        let left = isOnFoot ? timedWith.walkLeft : nil
        guard let own else {
            guard isOnFoot else { return [Standing(stop: nil, ready: planned)] }
            return [Standing(stop: nil, ready: min(max(now, planned), now.addingTimeInterval(left ?? leg.duration)), run: run(to: ride))]
        }
        if left != nil {
            return (timedWith.ways?.to ?? []).map { Standing(stop: $0.stop, ready: now.addingTimeInterval($0.left), run: Self.saved($0.left, over: $0.left * pace)) }
        }
        // The plan's walk to a first ride is timed to the stop its departure leaves from.
        guard let ways = journey.ways(to: index, for: rawBoard(for: ride)?.departures ?? []) else { return [Standing(stop: own, ready: planned)] }
        let isFirst = !journey.legs[..<index].contains(where: \.mode.isTransit)
        let aimed = isFirst ? timeline.steps[safe: index]?.service?.stop ?? own : own
        return ways.to.map { way in
            let there = max(now, planned.addingTimeInterval(way.left - ways.left(to: aimed)))
            guard isOnFoot else { return Standing(stop: way.stop, ready: there) }
            return Standing(stop: way.stop, ready: min(there, now.addingTimeInterval(way.left)), run: PlannedTrip.run(way.left))
        }
    }

    /// Within this of a bus stop, you're at it.
    private static let atStopDistance: Double = 60

    /// Waiting for a bus: the stops you may be at that aren't the ride's own. The one you walked to,
    /// and the one the bus you're taking leaves from.
    private var otherStops: [BusReach.Stop] {
        guard isWaiting, leg.mode == .bus else { return [] }
        let taking = timeline.steps[safe: legIndex]?.service.flatMap { $0.otherStop(from: leg) == nil ? nil : $0.stop }
        return [walkedTo, taking].compactMap { $0 }.uniqued()
    }

    /// How far each stop of the ride at hand is from you. On the way there with no fix yet, by the
    /// plan's walk. Waiting, only where you may be at another stop than its own: a fix can be that far out.
    private func ways(walkLeft: TimeInterval?) -> TripTimeline.Ways? {
        if leg.mode.isTransit {
            let others = otherStops
            guard let own = leg.stop, !others.isEmpty else { return nil }
            guard let here = trustedPosition else { return walkedTo.map { TripTimeline.Ways(to: [.init(stop: $0, left: 0)]) } }
            return TripTimeline.Ways(to: ([own] + others).map { stop in
                let metres = here.distance(to: stop.at)
                return .init(stop: stop, left: metres > Self.atStopDistance ? metres * Departure.alongStreets / pace : 0)
            })
        }
        guard let ride = nextRide, let own = ride.stop else { return nil }
        let departures = rawBoard(for: ride)?.departures ?? []
        guard let walkLeft else { return journey.ways(to: legIndex + 1, for: departures) }
        let aim = walkGoesTo?.stop ?? own
        let others = ([own] + departures.stops(besides: own)).filter { $0.walk(to: aim) > 0 }
        return TripTimeline.Ways(to: [.init(stop: aim, left: walkLeft)] + others.compactMap { stop in
            metres(to: stop).map { .init(stop: stop, left: $0 / pace) }
        })
    }

    /// Metres on foot to a stop the walk isn't drawn to: along it for as long as you're on it and the
    /// stop's ahead, never nearer than in a straight line.
    private func metres(to stop: BusReach.Stop) -> Double? {
        guard let here = lastSeen else { return nil }
        let straight = here.distance(to: stop.at)
        for path in [leg.path, walk?.path ?? []] where path.count > 1 {
            guard let from = PathProgress.locate(here, on: path), from.distanceFromPath <= Self.offWalkDistance,
                  let to = PathProgress.locate(stop.at, on: path), to.distanceAlong >= from.distanceAlong else { continue }
            return max(to.distanceAlong - from.distanceAlong + to.distanceFromPath * Departure.alongStreets, straight)
        }
        let all = leg.distanceMeters.map { $0 + (nextRide?.stop?.at.distance(to: stop.at) ?? 0) }
        return Self.offWalk(straight, all: all)
    }

    /// With no path to measure along: the walk's own length while that's likely, from how far off its end is.
    private static func offWalk(_ straight: Double, all: Double?) -> Double {
        min(max(all ?? .infinity, straight), straight * Departure.alongStreets)
    }

    /// Further than this from a walk, you aren't on it.
    private static let offWalkDistance: Double = 150

    /// Where you are, or were when the phone last knew: walking on with no fix, you're no nearer than
    /// that for certain.
    private var lastSeen: Coordinate? { trustedPosition ?? seenOnWalk }
    private var seenOnWalk: Coordinate?

    /// How far off the walk's end is in a straight line: the least there is left to do before a ride.
    /// Nil with no fix to go by.
    private var straightToEnd: Double? {
        guard nextRide != nil, let end = walkGoesTo?.stop.at ?? walk?.path.last ?? leg.end else { return nil }
        return lastSeen?.distance(to: end)
    }

    /// How far along the walk you are. Catching up, a fix far from it may be past it: jumping to that comes next.
    private func placeOnWalk() {
        guard !leg.mode.isTransit, let here = trustedPosition else { return }
        seenOnWalk = here
        guard let walk else { return }
        let progress = PathProgress.locate(here, on: walk.path)
        walkProgress = catchingUp && (progress?.distanceFromPath ?? 0) > Self.offWalkDistance ? nil : progress
    }

    /// The walk to the stop the departure you're taking leaves from, where that isn't the ride's own:
    /// off the plan's walk where that comes nearest, the last of it (`stretch`) in a straight line.
    private struct Aim: Equatable {
        var walk: Leg
        var stop: BusReach.Stop
        var stretch: Double
    }

    private var aim: Aim? {
        guard !leg.mode.isTransit, let ride = nextRide, let service = timeline.steps[safe: legIndex + 1]?.service,
              let further = service.otherStop(from: ride), let stop = service.stop else { return nil }
        var walk = leg
        guard leg.path.count > 1, let off = PathProgress.locate(stop.at, on: leg.path) else {
            walk.path.append(stop.at)
            walk.distanceMeters = leg.distanceMeters.map { $0 + further }
            return Aim(walk: walk, stop: stop, stretch: further)
        }
        let share = off.distanceAlong / max(1, off.distanceAlong + off.remaining)
        walk.path = PathProgress.path(leg.path, upTo: off.distanceAlong) + [stop.at]
        walk.distanceMeters = leg.distanceMeters.map { $0 * share + off.distanceFromPath }
        return Aim(walk: walk, stop: stop, stretch: off.distanceFromPath)
    }

    /// Where the walk you're on is drawn to, where that isn't the ride's own stop; and the one you
    /// walked to, where you still are once that bus has gone.
    private var walkGoesTo: Aim?
    private var walkedTo: BusReach.Stop?

    /// How much sooner than `ready` a run would have you at the stop you're walking to. Less when
    /// you're going at more than a walk already.
    func run(to ride: Leg) -> TimeInterval {
        guard let index = journey.legs.firstIndex(where: { $0.id == ride.id }), index == legIndex + 1, !leg.mode.isTransit else { return 0 }
        guard walkProgress != nil || lastSeen != nil, let metres = metresToWalk else { return PlannedTrip.run(leg.duration) }
        return Self.saved(timedWith.walkLeft ?? metres / pace, over: metres)
    }

    /// What running the rest of a walk would save on `left`, at twice an ordinary walk.
    private static func saved(_ left: TimeInterval, over metres: Double) -> TimeInterval {
        min(max(0, left - metres / (2 * Connection.walkingSpeed)), PlannedTrip.longestRun)
    }

    /// You'd miss the next ride at this pace but not at a run: a bus by what marks it above and on the
    /// map, a train by its platform too.
    var isARun: Bool {
        guard let ride = nextRide, let departure = nextRideDeparture, let connection, connection.verdict == .missing else { return false }
        let service = timeline.steps[safe: legIndex + 1]?.service
        // Nobody's told to run for one that may not be coming.
        guard service?.reportedClosed == nil else { return false }
        guard ride.mode == .bus else { return departure >= connection.ready.addingTimeInterval(-run(to: ride)) }
        return reach(for: ride)?.needsRun(due: departure, at: service?.stop ?? ride.stop) ?? false
    }

    /// What `differences(for:)` was worked out from.
    private struct Compared: Equatable {
        var timeline: TripTimeline
        var boards: [DepartureBoard?]
        var leg: Int
        var minute: Int
    }
    @ObservationIgnored private var compared: [UUID: (from: Compared, differences: [String: TimeInterval])] = [:]

    /// What taking each other departure of a ride still ahead would do to when you get there, through
    /// every change after it, as on the route's page before Go. By departure; one whose later rides
    /// are past what their boards cover is left out.
    func differences(for ride: Leg) -> [String: TimeInterval] {
        guard let index = journey.legs.firstIndex(where: { $0.id == ride.id }), index >= legIndex, !(index == legIndex && boarded),
              let yours = timeline.steps[safe: index]?.service?.id else { return [:] }
        // With no saying when yours gets there, there's no saying what another would change.
        guard !timeline.steps.contains(where: \.isEstimate) else { return [:] }
        let boards = journey.legs.map { $0.mode.isTransit ? rawBoard(for: $0) : nil }
        let from = Compared(timeline: timeline, boards: boards, leg: legIndex, minute: JourneyRanker.minute(now))
        if let known = compared[ride.id], known.from == from { return known.differences }
        let reach = reach(for: ride) ?? BusReach(ready: now, now: now, at: ride.stop)
        let open = boards[index]?.departures.filter { !$0.isCancelled && $0.id != yours && !$0.isTooSoon(for: reach) } ?? []
        let differences: [String: TimeInterval] = open.prefix(24).reduce(into: [:]) { found, departure in
            let other = timed(liveArrival: timedWith.liveArrival, walkLeft: timedWith.walkLeft, insisting: ride.id) { leg in
                guard let at = journey.legs.firstIndex(where: { $0.id == leg.id }) else { return nil }
                var board = boards[at]
                if at == index { board?.plannedID = departure.id }
                return board
            }
            guard !other.steps.contains(where: \.isEstimate) else { return }
            // Earlier, with a later ride's departures still to come in: what it could meet there isn't known.
            if departure.expected < timeline.steps[index].departure,
               journey.legs.indices.dropFirst(index + 1).contains(where: { journey.legs[$0].mode.isTransit && boards[$0] == nil }) { return }
            found[departure.id] = DepartureBoard.shown(other.arrival, after: timeline.arrival)
        }
        compared[ride.id] = (from, differences)
        return differences
    }

    /// Takes another departure for a ride still to come, as you do on the route's page before Go.
    func pick(_ departure: Departure, for ride: Leg) {
        guard journey.legs.contains(where: { $0.id == ride.id }), !(leg.id == ride.id && boarded) else { return }
        now = clock()
        picks[ride.id] = DeparturePick(departure, byYou: true, seen: now)
        // Waiting for that one now: the one before it leaving is nothing you missed, or might be on.
        if leg.id == ride.id {
            waitingFor = nil
            gone = nil
            missedSaid = nil
            missedSeenFor = nil
        }
        refresh()
    }

    /// When the ride you're walking to leaves: the departure the timeline has you catching.
    var nextRideDeparture: Date? {
        guard nextRide != nil else { return nil }
        return timeline.steps[safe: legIndex + 1]?.departure
    }

    /// When the ride you're at leaves: the one you got on, or the one you'll catch.
    var rideDeparture: Date { timeline.steps[safe: legIndex]?.departure ?? leg.departure }

    /// When the planned departure of the ride you're at leaves, live if the board has it.
    private var plannedRideDeparture: Date { rawBoard(for: leg)?.planned?.expected ?? leg.departure }

    /// At the stop, waiting for the ride: not on it yet. The timeline always has a departure you
    /// can still catch, so a train leaving without you doesn't make you "on board".
    var isWaiting: Bool { leg.mode.isTransit && !boarded && !arrived }

    /// The ride you're heading for: the one you're walking to, or this one until it leaves.
    private var upcomingRide: Int? {
        if nextRide != nil { return legIndex + 1 }
        return isWaiting ? legIndex : nil
    }

    /// The bus line(s) to show live on the map: the bus you're on or waiting for, or walking to,
    /// enriched with any other acceptable bus lines from the journey, the stop's departure board,
    /// and any caught alternative bus so timetable refreshes never drop the bus you're riding.
    var busWatch: BusWatch? {
        let ride: Leg? = leg.mode == .bus ? leg : nextRide
        guard let ride, ride.mode == .bus else { return nil }
        var extras = timetable(ride)?.alternativeBusLines(for: ride) ?? []
        if leg.mode == .bus, boarded, let caught = boardedAlternativeBus {
            extras.insert(caught, at: 0)
        }
        return BusWatch(leg: ride, extraLines: extras)
    }

    /// Which buses you could still catch, while you're on the way to one; nil once you're on it.
    var busReach: BusReach? {
        guard !isOnBus, let ride = leg.mode == .bus ? leg : nextRide, ride.mode == .bus else { return nil }
        return reach(for: ride)
    }

    /// Aboard a bus: the others on its road are no use to you now.
    var isOnBus: Bool { leg.mode == .bus && boarded }

    /// Active road path for the current transit leg: uses the matched live bus's own stop-to-stop
    /// TfL geometry when riding an alternative bus line, else the planned leg's path.
    private var activeRidePath: [Coordinate] {
        if leg.mode == .bus, boarded, let bus = yourBus, let livePath = buses.legPath(for: bus) {
            return livePath
        }
        return leg.path
    }

    /// The registration of the live bus a ride is going for.
    private func chosenBus(_ ride: Leg) -> String? { picks[ride.id].flatMap { BusSnapshot.vehicle($0.id) } }

    /// The bus you're on, from TfL's live positions: matched by route progress & proximity, and
    /// re-evaluated if a previously locked vehicle drifts far away from fresh GPS.
    var yourBus: TfLBuses.Bus? {
        guard boarded, leg.mode == .bus else { return nil }
        let key = BusMatchKey(ride: leg.id, now: now, near: trustedPosition ?? position, yours: yourBusID,
                              chosen: chosenBus(leg),
                              answer: buses.updatedAt, watched: buses.watch)
        if let busMatch, busMatch.key == key { return busMatch.bus }
        guard let watch = busWatch else { return nil }
        busMatches += 1
        let bus = buses.matchBus(for: watch, near: key.near, preferredID: key.yours, chosenID: key.chosen, at: now)
        busMatch = (key, bus)
        return bus
    }

    /// Everything the bus you're on is told by. One look asks for it many times over (the map, the
    /// banner, the timeline, the alerts), and each answer goes through every bus on the road.
    private struct BusMatchKey: Equatable {
        var ride: UUID
        var now: Date
        var near: Coordinate?
        var yours: String?
        var chosen: String?
        var answer: Date?
        var watched: BusWatch?
    }
    @ObservationIgnored private var busMatch: (key: BusMatchKey, bus: TfLBuses.Bus?)?
    /// How many times it has been worked out; tests check it isn't at every asking.
    @ObservationIgnored private(set) var busMatches = 0

    /// Live progress along the ride you're currently on: stops remaining, next stop, and whether
    /// you're approaching your stop off. When fresh accurate GPS or a live TfL bus match exists,
    /// approaching is decided solely from live position/stops — never prematurely from the timetable.
    var rideProgress: RideProgress? {
        guard phase == .riding, !abandoned else { return nil }
        let accurateFix = trustedFix.flatMap { ($0.accuracy ?? 0) <= 65 ? $0 : nil }
        let nearRadius: Double = [.bus, .coach, .tram].contains(leg.mode) ? 250 : 450
        let nearGPS = accurateFix.flatMap { fix in leg.end.map { fix.coordinate.distance(to: $0) < nearRadius } } ?? false

        if leg.mode == .bus, let bus = yourBus, let live = buses.rideProgress(for: bus) {
            let approaching = live.stopsLeft <= 1 || nearGPS
            return RideProgress(stopsLeft: live.stopsLeft, nextStopName: live.nextStopName,
                                approaching: approaching, approachingIsLive: approaching, isEstimated: false)
        }
        let step = timeline.steps[safe: legIndex]
        let fraction: Double
        let hasAccurateGPS: Bool
        if let fix = accurateFix, leg.path.count > 1, let progress = PathProgress.locate(fix.coordinate, on: leg.path) {
            let totalLen = progress.distanceAlong + progress.remaining
            fraction = totalLen > 0 ? min(1, max(0, progress.distanceAlong / totalLen)) : 0
            hasAccurateGPS = true
        } else if let step {
            let span = step.arrival.timeIntervalSince(step.departure)
            fraction = span > 0 ? min(1, max(0, now.timeIntervalSince(step.departure) / span)) : 0
            hasAccurateGPS = false
        } else {
            return nil
        }
        let totalStops = max(leg.stopCount ?? 0, leg.intermediateStops.isEmpty ? 0 : leg.intermediateStops.count + 1)
        let stopsLeft: Int?
        if totalStops > 0 {
            let passed = min(totalStops, max(0, Int((fraction * Double(totalStops)).rounded(.down))))
            stopsLeft = max(0, totalStops - passed)
        } else {
            stopsLeft = nil
        }
        if hasAccurateGPS {
            // Fresh accurate GPS: approaching comes ONLY from live proximity to the alighting stop,
            // never from the timetable clock (a late bus 1.5 km away must not say "Get off next").
            // Without per-stop coordinates, stopsLeft is an estimate and we don't guess a stop name.
            return RideProgress(stopsLeft: stopsLeft, nextStopName: nil,
                                approaching: nearGPS, approachingIsLive: nearGPS, isEstimated: true)
        }
        let nearTime = rideArrival.timeIntervalSince(now) <= TripAlerts.getOffLead(leg)
        return RideProgress(stopsLeft: stopsLeft, nextStopName: nil,
                            approaching: (stopsLeft == 0) || nearTime, approachingIsLive: false, isEstimated: true)
    }

    /// The leg as displayed when the timeline or live TfL bus matching picked an acceptable
    /// alternative line (e.g. Circle line 18:09 when planned was Metropolitan, or bus 380 when
    /// planned was 244), so the banner and Lock Screen always name what you're actually catching.
    func activeLeg(at index: Int) -> Leg {
        guard journey.legs.indices.contains(index) else { return leg }
        var shown = journey.legs[index]
        guard shown.mode.isTransit else { return shown }
        if index == legIndex, boarded, shown.mode == .bus {
            // Give a confirmed live match (or direct live match before any pending hysteresis switch)
            // precedence for EITHER the primary or an alternative line so banner, Lock Screen, ETA,
            // and stops-left never contradict each other.
            let liveMatch: (lineName: String, destination: String)? = if let confirmed = confirmedBusMatch {
                confirmed
            } else if pendingBusMatch == nil, let liveBus = yourBus, !liveBus.lineName.isEmpty {
                (liveBus.lineName, liveBus.destination)
            } else {
                nil
            }
            if let liveMatch {
                if let planned = shown.line, Journey.normalise(planned) != Journey.normalise(liveMatch.lineName) {
                    shown.line = liveMatch.lineName
                    shown.lineColor = LineColors.color(line: liveMatch.lineName, mode: .bus)
                    if !liveMatch.destination.isEmpty { shown.headsign = liveMatch.destination }
                }
                return shown
            }
        }
        guard let service = timeline.steps[safe: index]?.service, !service.line.isEmpty else {
            return shown
        }
        if let planned = shown.line, Journey.normalise(planned) != Journey.normalise(service.line) {
            shown.line = service.line
            shown.lineColor = service.lineColor ?? LineColors.color(line: service.line, mode: service.mode)
            if !service.headsign.isEmpty { shown.headsign = service.headsign }
        }
        // An acceptable bus can leave from another stop close by. Told apart by how far off it is,
        // as two sources spell one stop's name two ways.
        if shown.mode == .bus, !service.stopName.isEmpty, let start = shown.start,
           service.stopCoordinate.distance(to: start) > Self.otherStopDistance {
            shown.fromName = service.stopName
        }
        return shown
    }

    /// A bus leaving from further than this from the plan's stop leaves from another one.
    static let otherStopDistance: Double = 40

    /// The bus to pick out on the map: the one you're on, else the one the banner counts down to.
    var markedBusID: String? {
        if boarded { return yourBus?.id }
        guard let ride = upcomingRide, let id = timeline.steps[safe: ride]?.service?.id,
              id.hasPrefix(Self.liveBusPrefix) else { return nil }
        return String(id.dropFirst(Self.liveBusPrefix.count))
    }

    /// The bus you were last going for, which stays yours when its live times drop out.
    var heldBusID: String? { upcomingRide.flatMap { chosenBus(journey.legs[$0]) } }

    /// When the ride you're on gets you there: from the departure you got on (your
    /// bus's own time where TfL has it).
    var rideArrival: Date { timeline.steps[safe: legIndex]?.arrival ?? leg.arrival }

    /// The departure you're on, once Go knows which.
    var yourDeparture: Departure? { log.boardings[legIndex]?.departure }

    /// What missing that ride does to your arrival, through every later change.
    var ifMissed: IfMissed? {
        guard var missed = upcomingRide.flatMap({ IfMissed.make(timeline.journey, ride: $0) { board(for: $0) } }) else { return nil }
        // The change is timed by the service the timeline has you on, so it goes by that one's name.
        if let change = missed.connection, let index = journey.legs.firstIndex(where: { $0.id == change.id }) {
            missed.connection?.line = activeLeg(at: index).line
        }
        return missed
    }

    var guidance: (instruction: String?, distance: Double)? {
        guard let walk, !leg.mode.isTransit else { return nil }
        return walk.guidance(at: walkProgress?.distanceAlong ?? 0)
    }

    /// On the way to a ride never less than it is in a straight line, and off the walk by how far that is.
    /// Off the last walk it's all of it.
    var remainingWalk: Double? {
        guard !leg.mode.isTransit else { return nil }
        let straight = straightToEnd
        if let walkProgress { return max(walkProgress.remaining, straight ?? 0) }
        let all = walk?.distance ?? (walkGoesTo?.walk ?? leg).distanceMeters
        return straight.map { Self.offWalk($0, all: all) } ?? all
    }

    /// The same as it takes to walk: on to a stop there's no path drawn to, it's further along the
    /// streets than the line there.
    private var metresToWalk: Double? {
        guard let left = remainingWalk else { return nil }
        let streets = left + min(left, walkGoesTo?.stretch ?? 0) * (Departure.alongStreets - 1)
        if walkProgress != nil { return streets }
        return min(streets, max(left, (straightToEnd ?? .infinity) * Departure.alongStreets))
    }

    /// Your pace on foot while moving, else an ordinary walk.
    private var speed: Double? { Connection.pace(trustedFix?.speed) ?? Connection.pace(location.live?.speed) }
    private var pace: Double { speed ?? Connection.walkingSpeed }

    var connection: Connection? {
        guard let ride = nextRide, let departure = nextRideDeparture, let remaining = metresToWalk,
              trustedPosition != nil else { return nil }
        var connection = Connection.make(remaining: remaining, speed: speed, now: now, departure: departure, mode: ride.mode)
        // The half minute at the pole is no reason to call it missed, or a run, where the map and the
        // departures don't.
        if connection.verdict == .missing, ride.mode == .bus, let reach = reach(for: ride) {
            let stop = timeline.steps[safe: legIndex + 1]?.service?.stop ?? ride.stop
            if reach.canCatch(due: departure, at: stop), !reach.needsRun(due: departure, at: stop) { connection.spare = 0 }
        }
        return connection
    }

    /// Missed the departure you were at the stop for (`gone`): seen still there after it left, or
    /// you said so. One answer for the card, the step, the Lock Screen and re-planning.
    var missedRide: Bool {
        guard !boarded, leg.mode.isTransit, let gone, gone.leg == legIndex else { return false }
        return saidMissed || missedSeenFor == gone || missedSeen
    }

    /// What the one-tap step button does now, if anything: tell Go you're on the ride
    /// (an earlier one, say, or underground where it can't see), that you're off (only once
    /// you're on), or that you're there.
    enum Step: Equatable {
        case boarded(Leg)
        case gotOff(Leg)
        /// On the last walk: you're at the destination.
        case here
    }

    var manualStep: Step? {
        guard !arrived, !abandoned, !isUpcoming else { return nil }
        if let ride = nextRide { return .boarded(ride) }
        if leg.mode.isTransit {
            if boarded {
                // On the last leg after overshooting, don't offer "I've got off" -> fake "Arrived":
                // the overshoot card's "Find a way from here" handles recovery instead.
                if overshotStop, isLastLeg { return nil }
                return .gotOff(leg)
            }
            // The one you were at has left: the card asks whether you got on it.
            if gone?.leg == legIndex, !missedRide { return nil }
            return .boarded(leg)
        }
        // Seen near the end of the last walk, where the fix won't settle on the pin — or once due
        // to arrive when GPS is unavailable (indoors / location denied) so the rider isn't forced to End.
        guard isLastLeg else { return nil }
        if let position = trustedPosition {
            let legEnd = leg.end.map { position.distance(to: $0) } ?? .infinity
            let destEnd = position.distance(to: query.destination.coordinate)
            return min(legEnd, destEnd) < 220 ? .here : nil
        }
        return (locationDenied || now >= timeline.arrival.addingTimeInterval(-60)) ? .here : nil
    }

    private func markActive() {
        lastActiveAt = now
        activeAnchorETA = eta
    }

    private func captureUndo(_ label: String, earlyAlightLeg: Int? = nil) {
        let capturedAt = now
        undoSnapshot = UndoSnapshot(
            label: label, at: capturedAt, journey: journey, legIndex: legIndex, log: log,
            gone: gone, waitingFor: waitingFor, missedSaid: missedSaid, missedSeenFor: missedSeenFor,
            replan: replan, replanWatch: replanWatch, checkedWaits: checkedWaits, overshotStop: overshotStop,
            splicedFrom: splicedFrom, splicedProvider: splicedProvider, picks: picks,
            boardedAlternativeBus: boardedAlternativeBus, confirmedBusMatch: confirmedBusMatch,
            earlyAlightLeg: earlyAlightLeg, walkedTo: walkedTo
        )
        undoExpiryTask?.cancel()
        undoExpiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.undoWindow + 0.1))
            guard !Task.isCancelled, let self else { return }
            if let snap = self.undoSnapshot, snap.at == capturedAt,
               self.clock().timeIntervalSince(snap.at) >= Self.undoWindow {
                self.undoSnapshot = nil
            }
        }
    }

    /// Reverses the last manual step, miss, route switch, or automatic early alighting.
    /// Enforces the 10-second deadline against `clock()` and keeps replan request accounting monotonic.
    func undo() {
        let currentNow = clock()
        guard let snap = undoSnapshot, currentNow.timeIntervalSince(snap.at) <= Self.undoWindow else {
            undoSnapshot = nil
            return
        }
        let wasArrived = arrived
        now = currentNow
        restore(snap)
        if wasArrived, started {
            follow()
            startTickLoop()
        }
        publish()
    }

    /// Puts the trip back as it was in `snap`. What has been asked of the planners since still counts.
    private func restore(_ snap: UndoSnapshot) {
        let currentWatch = replanWatch
        undoExpiryTask?.cancel()
        undoExpiryTask = nil
        undoSnapshot = nil
        earlyAlight = nil
        // What TfL has said since still holds.
        let heard = Set(journey.legs.map(\.id)), notices = journey.notices
        journey = snap.journey
        journey.notices = journey.notices.filter { !heard.contains($0.leg) } + notices.filter { notice in journey.legs.contains { $0.id == notice.leg } }
        legIndex = snap.legIndex
        log = snap.log
        gone = snap.gone
        waitingFor = snap.waitingFor
        missedSaid = snap.missedSaid
        missedSeenFor = snap.missedSeenFor
        replan = snap.replan
        replanWatch = snap.replanWatch
        replanWatch.preserveAccounting(from: currentWatch)
        checkedWaits = snap.checkedWaits
        overshotStop = snap.overshotStop
        splicedFrom = snap.splicedFrom
        splicedProvider = snap.splicedProvider
        picks = snap.picks
        boardedAlternativeBus = snap.boardedAlternativeBus
        confirmedBusMatch = snap.confirmedBusMatch
        pendingBusMatch = nil
        if let earlyLeg = snap.earlyAlightLeg {
            suppressedEarlyAlightLegs.insert(earlyLeg)
        }
        yourBusID = nil
        detector.reset()
        alightingDetector.reset()
        dwellDetector.reset()
        dwellConfirmed = false
        routing?.cancel()
        routing = nil
        walk = nil
        walkProgress = nil
        walkGoesTo = nil
        walkedTo = snap.walkedTo
        seenOnWalk = nil
        lastRoute = nil
        if !leg.mode.isTransit { walk = WalkRouter.fallback(for: leg) }
        placeOnWalk()
        retime()
        markActive()
    }

    /// Taken to have got off early, then moving faster than anyone walks: you're still on it, and the
    /// bus was only crawling round a diversion. The ride and its get-off alert come back.
    private func pickRideBackUp() {
        guard let snap = earlyAlight else { return }
        guard now.timeIntervalSince(snap.at) <= Self.earlyAlightWindow else {
            earlyAlight = nil
            return
        }
        guard let fix = trustedFix, stillAboard.update(coordinate: fix.coordinate, at: fix.at, speed: fix.speed,
                                                       accuracy: fix.accuracy) else { return }
        // Anything found or being looked for since was from the walk.
        replanTask?.cancel()
        replanTask = nil
        if case .offer = replan { alerts.offer(nil) }
        restore(snap)
        replan = .idle
    }

    func take(_ step: Step) {
        now = clock()
        startUnchecked = false
        earlyAlight = nil
        switch step {
        case .boarded(let ride):
            guard let index = journey.legs.firstIndex(where: { $0.id == ride.id }) else { return }
            let shown = activeLeg(at: index)
            captureUndo("On \(GoWords.service(shown))")
            let left = gone?.leg == index ? gone : nil
            let asked = left != nil && !missedRide, said = left != nil && saidMissed
            noteLiveBuses()
            if index != legIndex { moveTo(index, publish: false) }
            if let left, asked {
                // "Did you get on the 06:48?" Yes: that one, when it left.
                recordBoarding(index, at: left.departure, on: left.service)
            } else if let left, said {
                // Not the one you said you missed.
                recordBoarding(index, notBefore: left.departure.addingTimeInterval(TripTimeline.catchGrace), line: shown.line)
            } else {
                // Seen at the stop after it left (or nothing has): the one nearest the tap, which
                // may be that one, held at the platform.
                recordBoarding(index, line: shown.line)
            }
            // The one it turned out to be, which may be another line's that had just left.
            undoSnapshot?.label = "On \(GoWords.service(activeLeg(at: index)))"
            // Prefer matching the bus we were waiting for if we just tapped onto it.
            if leg.mode == .bus, let bus = yourBus {
                yourBusID = bus.id
                captureAlternativeBus(lineName: bus.lineName, destination: bus.destination)
            }
        case .gotOff(let ride):
            captureUndo("Got off \(GoWords.service(journey.legs.firstIndex { $0.id == ride.id }.map(activeLeg(at:)) ?? ride))")
            guard legIndex + 1 < journey.legs.count else {
                arrive()
                return
            }
            moveTo(legIndex + 1, publish: false)
        case .here:
            captureUndo("Marked arrived")
            arrive()
            return
        }
        retime()
        markActive()
        publish()
    }

    /// "I missed it": the one that left went without you. The next one is the timeline's
    /// already; saying so is an event for a re-plan (within Replan's caps and rules).
    func missedIt() {
        guard let gone, gone.leg == legIndex, !boarded else { return }
        now = clock()
        captureUndo("Missed the \(gone.departure.clock)")
        missedSaid = gone
        retime()
        markActive()
        publish()
    }

    /// Quietly ends an abandoned trip long past ETA without claiming "You've arrived" or playing
    /// the arrival haptic. Dismisses the Live Activity instead of showing a late arrival card.
    private func endAbandoned() {
        guard !arrived, !abandoned else { return }
        abandoned = true
        tick?.cancel()
        tick = nil
        undoExpiryTask?.cancel()
        undoExpiryTask = nil
        undoSnapshot = nil
        routing?.cancel()
        routing = nil
        replanTask?.cancel()
        replanTask = nil
        lineTask?.cancel()
        lineTask = nil
        replan = .idle
        overshotStop = false
        location.stopTracking()
        following = false
        alerts.cancel()
        alerts.offer(nil)
        sentAlerts = []
        activity.end()
        store?.clear()
        lastSaved = nil
    }

    /// At the destination: the trip is over. The Live Activity says so and goes; nothing more is
    /// followed, alerted or kept for a relaunch. `stop` (Done or End) tidies up the rest.
    private func arrive() {
        guard !arrived else { return }
        let last = journey.legs.count - 1
        if legIndex < last { moveTo(last, publish: false) }
        log.ended[last] = catchingUp ? min(now, timeline.steps.last?.arrival ?? now) : now
        tick?.cancel()
        tick = nil
        routing?.cancel()
        routing = nil
        replanTask?.cancel()
        replanTask = nil
        lineTask?.cancel()
        lineTask = nil
        replan = .idle
        overshotStop = false
        location.stopTracking()
        following = false
        alerts.cancel()
        alerts.offer(nil)
        sentAlerts = []
        retime()
        activity.finish(activityState())
        store?.clear()
        lastSaved = nil
    }

    /// The end of the last leg, by where you are (or, on a last ride underground, by the clock once
    /// you're on it). Guards against noisy GPS and cruising past at vehicle speed, and supports
    /// lingering near large buildings/entrances (`dwellConfirmed`).
    private var reachedEnd: Bool {
        guard isLastLeg else { return false }
        if leg.mode.isTransit {
            return TripProgress.finished(leg, now: now, location: trustedPosition, due: rideArrival,
                                         boarded: boarded, speed: trustedFix?.speed, accuracy: trustedFix?.accuracy)
        }
        if dwellConfirmed { return true }
        guard let fix = trustedFix else { return false }
        let usable = fix.accuracy.map { $0 <= 55 } ?? true
        let walkingPace = fix.speed.map { $0 < 4.5 } ?? true
        guard usable, walkingPace else { return false }
        let position = fix.coordinate
        if let end = leg.end, position.distance(to: end) < TripProgress.arrivedDistance { return true }
        if position.distance(to: query.destination.coordinate) < TripProgress.arrivedDistance { return true }
        // Where the route's end sits off the pin (a road's end), its last few metres count too.
        if let progress = walkProgress, progress.remaining < 25, progress.distanceFromPath < Self.offRouteDistance { return true }
        return false
    }

    /// Seen at the end of a leg further on with nothing seen in between (underground, no taps):
    /// you got that far. Not while you're on a ride (its own end decides), not from the stop of
    /// the ride you're at, not from a noisy fix, and not to a leg the plan hasn't reached yet (a
    /// walk that passes a later station on the way).
    private func jumpAhead() {
        guard !(leg.mode.isTransit && boarded), let fix = fixSource(), now.timeIntervalSince(fix.at) < 45 else { return }
        if let accuracy = fix.accuracy, accuracy > 55 { return }
        if leg.mode.isTransit, let start = leg.start, fix.coordinate.distance(to: start) < TripProgress.atStartDistance(for: leg) { return }
        let earlyAllowance: TimeInterval = legIndex > 0 ? 10 * 60 : 0
        guard let reached = journey.legs.indices.dropFirst(legIndex + 1).last(where: { index in
            let later = journey.legs[index]
            let near = later.mode.isTransit ? TripProgress.alightedDistance(for: later.mode) : TripProgress.arrivedDistance
            let started = min(later.departure, timeline.steps[index].departure).addingTimeInterval(-earlyAllowance) <= now
            guard started, let end = later.end else { return false }
            // Avoid circular-route false jumps when a later stop sits right next to where we started.
            if earlyAllowance > 0, let curStart = leg.start, curStart.distance(to: end) < 250 { return false }
            return fix.coordinate.distance(to: end) < near
        }) else { return }
        moveTo(min(reached + 1, journey.legs.count - 1), publish: false)
    }

    /// How long after Go starts a first fix can still move it back, and how near a walk's path or
    /// start says you're on that walk (a home's pin sits off its street).
    static let startCheckWindow: TimeInterval = 120
    static let onWalkDistance: Double = 100

    /// Go pressed a few minutes late, still at home: the clock alone put you at the stop, or further
    /// on. There's no fix yet when Go starts, so the first good one decides, once: near an earlier
    /// walk, and not at a later ride's stop or on its way, you're still on that walk. Anywhere else,
    /// or with no fix (underground), the clock's answer stands.
    private func stepBackIfStillWalking() {
        guard startUnchecked, !catchingUp else { return }
        guard log.boardings.isEmpty, now.timeIntervalSince(log.began) <= Self.startCheckWindow else {
            startUnchecked = false
            return
        }
        guard let fix = fixSource(), now.timeIntervalSince(fix.at) <= Self.rideFixMaxAge, (fix.accuracy ?? 0) <= 65 else { return }
        startUnchecked = false
        let here = fix.coordinate
        let isNear = { (leg: Leg, distance: Double) in
            (PathProgress.locate(here, on: leg.path)?.distanceFromPath ?? .infinity) <= distance
        }
        guard let walk = journey.legs.indices.prefix(legIndex).last(where: { index in
            let leg = journey.legs[index]
            return !leg.mode.isTransit && (isNear(leg, Self.onWalkDistance)
                || (leg.start.map { here.distance(to: $0) <= Self.onWalkDistance } ?? false))
        }) else { return }
        let further = journey.legs[(walk + 1)...legIndex].contains { leg in
            guard leg.mode.isTransit else { return isNear(leg, Self.onWalkDistance) }
            return isNear(leg, BoardingDetector.onLineDistance(for: leg.mode))
                || (leg.start.map { here.distance(to: $0) < TripProgress.atStartDistance(for: leg) } ?? false)
        }
        if !further { moveTo(walk, publish: false) }
    }

    /// Notices when the departure you were at the stop for leaves with no sign you're on it. The
    /// same train running late isn't gone (it keeps its service); the timeline moves on only a
    /// minute after a departure. Keeps tracking a TfL bus that drops off `approaching` right as it
    /// leaves your stop until `catchGrace` elapses. The timetable's bus and the one TfL has coming a
    /// few minutes later are one bus running late, not one gone and another in its place.
    private func watchDeparture() {
        guard leg.mode.isTransit, !boarded, !arrived, let step = timeline.steps[safe: legIndex] else {
            waitingFor = nil
            return
        }
        let current = Waited(leg: legIndex, departure: step.departure, service: step.service)
        if let was = waitingFor, was.leg == legIndex {
            let pastGrace = now > was.departure.addingTimeInterval(TripTimeline.catchGrace)
            let movedOn = current.departure > was.departure && (was.serviceID == nil || was.serviceID != current.serviceID)
            if movedOn, isLate(was, as: current) {
                waitingFor = current
                return
            }
            if !pastGrace, movedOn || (was.isLive && !current.isLive) {
                // Bus just passed the stop and vanished from TfL's approaching list before grace ended,
                // or TfL's times have dropped out and the board is the timetable's again: hold `was`
                // until grace passes so we still notice it left.
                return
            }
            if pastGrace, movedOn, gone != was, gone?.leg != legIndex || missedRide {
                gone = was
                missedSeenFor = nil
            }
        }
        waitingFor = current
    }

    /// A live bus this much later than the timetable's is still that bus, as the live board has it.
    static let lateBusWindow: TimeInterval = 6 * 60

    /// `now` is the departure you were waiting for, known by another name: the timetable's bus once
    /// TfL has it, or the plan's own time once a board has come in with that departure on it.
    private func isLate(_ was: Waited, as now: Waited) -> Bool {
        guard !was.isLive, let service = now.service else { return false }
        if let line = was.service?.line ?? journey.legs[was.leg].line, !service.line.isEmpty,
           Journey.normalise(line) != Journey.normalise(service.line) { return false }
        if now.isLive { return now.departure.timeIntervalSince(was.departure) <= Self.lateBusWindow }
        return was.serviceID == nil && service.id == rawBoard(for: leg)?.plannedID
    }

    /// Keeps hold of the bus you're going for while it's still coming. Its time passing isn't it
    /// leaving (held at the lights, say): the one behind takes its place only once TfL has answered
    /// again without it, or its minute's grace is up.
    private func holdChosenBus() {
        guard let ride = nextRide ?? (isWaiting ? leg : nil), ride.mode == .bus,
              let planned = knownBoard(for: ride)?.planned, planned.id.hasPrefix(Self.liveBusPrefix) else { return }
        // Not one Go has found you can't be there for: with nothing picked, it's the timeline that picks.
        if picks[ride.id] == nil, let index = journey.legs.firstIndex(where: { $0.id == ride.id }),
           timeline.steps[safe: index]?.service?.id != planned.id { return }
        let vehicle = String(planned.id.dropFirst(Self.liveBusPrefix.count))
        let chosen = chosenBus(ride)
        if let chosen, chosen != vehicle, let seen = chosenBusSeen, seen.vehicle == chosen, seen.answer == buses.updatedAt,
           now <= seen.due.addingTimeInterval(TripTimeline.catchGrace) { return }
        // One you tapped stays yours as TfL's times move; whatever takes its place was picked for you.
        // Kept through an answer that missed it out, it isn't live and was last seen when it was.
        picks[ride.id] = DeparturePick(planned, byYou: picks[ride.id]?.byYou == true && (chosen == nil || chosen == vehicle),
                                       seen: planned.isRealtime ? now : picks[ride.id]?.seen)
        chosenBusSeen = (vehicle, planned.expected, buses.updatedAt)
    }

    /// Remembers TfL's buses at the next ride's stop for a few minutes after they leave, for a tap
    /// that comes after one has gone. One TfL stops reporting before its time isn't coming.
    private func noteLiveBuses() {
        guard let ride = nextRide ?? (isWaiting ? leg : nil), ride.mode == .bus else { return }
        var seen = (liveBusesSeen?.ride == ride.id ? liveBusesSeen?.buses : nil) ?? [:]
        seen = seen.filter { $0.value.expected <= now && now.timeIntervalSince($0.value.expected) <= TripLog.snapWindow }
        for bus in knownBoard(for: ride)?.departures ?? [] where bus.id.hasPrefix(Self.liveBusPrefix) && !bus.isCancelled {
            seen[bus.id] = bus
        }
        liveBusesSeen = (ride.id, seen)
    }

    /// A ride's board with the live buses that have just left it put back, to say which you got on.
    private func boardWithBusesJustLeft(for ride: Leg) -> DepartureBoard? {
        let board = rawBoard(for: ride)
        guard let seen = liveBusesSeen, seen.ride == ride.id else { return board }
        let shown = Set(board?.departures.map(\.id) ?? [])
        let left = seen.buses.values.filter { !shown.contains($0.id) && $0.expected <= now }.sorted { $0.expected < $1.expected }
        guard !left.isEmpty else { return board }
        return DepartureBoard(stopName: board?.stopName ?? ride.fromName, departures: left + (board?.departures ?? []),
                              plannedID: board?.plannedID, alerts: board?.alerts ?? [])
    }

    func start() {
        guard tick == nil else { return }
        Self.current = self
        started = true
        ended = false
        now = clock()
        if isResumed { catchUp() }
        retime()
        if arrived {
            // Got there while Polaris was closed: the Lock Screen says so, and that's the trip.
            activity.start(destination: query.destination.name, state: activityState(), adopt: isResumed)
            activity.finish(activityState())
            alerts.cancel()
            store?.clear()
            return
        }
        // A faster way on show when Polaris closed wasn't kept: its notification's Switch would do nothing.
        if isResumed { alerts.offer(nil) }
        // Starts following you (`follow`), unless the trip is set for later.
        publish()
        // Later changes' boards say what missing a ride costs and re-time the trip.
        // The journey page has usually loaded them; fetch any it hasn't, once (only
        // the next ride's refreshes).
        let later = journey.legs.dropFirst(legIndex).filter { $0.mode.isTransit && timetable($0) == nil }
        for ride in later { lastBoardRequest[ride.id] = now }
        Task { [loadBoard] in for ride in later { await loadBoard(ride) } }
        startTickLoop()
        #if DEBUG
        // `-demoStage`: after the demo's own start has finished (it gets on the Bakerloo).
        if Demo.offline, ReplanDemo.stage != nil {
            Task { [weak self] in if let self { ReplanDemo.apply(to: self) } }
        }
        #endif
    }

    private func startTickLoop() {
        guard tick == nil else { return }
        tick = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    #if DEBUG
    /// Debug only (`-demoStage`): Go as it would be at `index`, with these rides got on (when),
    /// for checking each state's screens without walking the trip.
    func stage(leg index: Int, boarded rides: [Int: Date] = [:], saidMissed: Bool = false, arrived: Bool = false) {
        replanTask?.cancel()
        replanTask = nil
        replan = .idle
        replanWatch = Replan.Watch()
        lastReplanEvent = nil
        now = clock()
        log = TripLog(began: now)
        for passed in 0..<index { log.ended[passed] = journey.legs[passed].arrival }
        legIndex = index
        gone = nil
        missedSaid = nil
        missedSeenFor = nil
        overshotStop = false
        undoSnapshot = nil
        yourBusID = nil
        confirmedBusMatch = nil
        pendingBusMatch = nil
        boardedAlternativeBus = nil
        walk = nil
        walkProgress = nil
        walkGoesTo = nil
        walkedTo = nil
        seenOnWalk = nil
        lastRoute = nil
        detector.reset()
        alightingDetector.reset()
        dwellDetector.reset()
        dwellConfirmed = false
        if !leg.mode.isTransit { walk = WalkRouter.fallback(for: leg) }
        for (ride, at) in rides.sorted(by: { $0.key < $1.key }) { recordBoarding(ride, at: at) }
        retime()
        waitingFor = leg.mode.isTransit && !boarded
            ? Waited(leg: index, departure: plannedRideDeparture, service: rawBoard(for: leg)?.planned) : nil
        watchDeparture()
        if saidMissed { missedSaid = gone }
        if arrived { arrive() } else { publish() }
    }
    #endif

    func stop() {
        ended = true
        started = false
        lineTask?.cancel()
        lineTask = nil
        tick?.cancel()
        tick = nil
        undoExpiryTask?.cancel()
        undoExpiryTask = nil
        routing?.cancel()
        location.stopTracking()
        activity.end()
        following = false
        alerts.cancel()
        alerts.offer(nil)
        sentAlerts = nil
        replanTask?.cancel()
        replanTask = nil
        // Ended: nothing to pick up next launch.
        store?.clear()
        lastSaved = nil
        if Self.current === self { Self.current = nil }
    }

    /// Picked up after Polaris was closed: one look at the clock and where you are, as a tick
    /// takes, for the time it was closed. A ride the clock finished ends when it got in, not
    /// now, so later times don't slip; and nothing that happened while closed sets off a
    /// re-plan (a restore never searches). `start` does this; tests call it alone.
    func catchUp() {
        catchingUp = true
        // By the clock first: a ride due in has ended, when it was due.
        refresh()
        let hadFix = !arrived && jumpToFix()
        catchingUp = false
        // With a fix off the walk counted again, now that it's known not to be past it.
        if !arrived { retime() }
        lastReplanEvent = replanEvent
        // Tracking has only just started, so there's usually no fix yet: the first one gets
        // the same look, if it comes within two minutes.
        if !hadFix, awaitingFix == nil, !lookedForFix { awaitingFix = now }
        lookedForFix = true
    }

    /// A fresh fix at the end of a leg further on says you got that far while Polaris was
    /// closed (off the train and on to the next platform, or there): walks end only where
    /// you're seen, and no tick saw you. Respects normal ride freshness (45 s when boarded) and
    /// pass-through speed so reopening mid-ride never kicks a moving rider off their bus or train.
    private func jumpToFix() -> Bool {
        let maxAge = (leg.mode.isTransit && boarded) ? Self.rideFixMaxAge : Self.walkFixMaxAge
        guard let fix = fixSource(), now.timeIntervalSince(fix.at) <= maxAge else { return false }
        if let accuracy = fix.accuracy, accuracy > 65 { return false }
        if let reached = journey.legs.indices.dropFirst(legIndex).last(where: { index in
               let later = journey.legs[index]
               if later.mode.isTransit, let speed = fix.speed, speed > TripProgress.cruisingSpeed(for: later.mode) {
                   return false
               }
               let near = later.mode.isTransit ? TripProgress.alightedDistance(for: later.mode) : TripProgress.arrivedDistance
               guard let end = later.end, fix.coordinate.distance(to: end) < near else { return false }
               let plausible = min(later.departure, timeline.steps[index].departure).addingTimeInterval(-10 * 60) <= now
               guard plausible else { return false }
               // Avoid jumping across a circular route right after reopening near the origin.
               if index > legIndex, let curStart = leg.start, curStart.distance(to: end) < 250, now < later.arrival { return false }
               return true
           }), min(reached + 1, journey.legs.count - 1) > legIndex {
            walkProgress = nil
            seenOnWalk = nil
            retime()
            // At the end itself: on the last leg, there.
            moveTo(min(reached + 1, journey.legs.count - 1), publish: false)
            refresh()
        }
        return true
    }

    /// Jump to a leg by hand; automatic progress carries on from there.
    func select(_ index: Int) {
        guard !arrived, !abandoned, journey.legs.indices.contains(index), index != legIndex else { return }
        now = clock()
        startUnchecked = false
        let target = journey.legs[index]
        let label = target.mode.isTransit ? "Jumped to \(GoWords.service(activeLeg(at: index)))" : "Jumped to walk"
        captureUndo(label)
        moveTo(index)
        markActive()
    }

    /// One look at the clock and where you are. Go does this every two seconds.
    func refresh() {
        guard !arrived, !abandoned else { return }
        let previousRefresh = lastRefreshAt
        now = clock()
        lastRefreshAt = now

        // Track genuine movement so we know whether the trip is still actively used.
        if let fix = trustedFix {
            if let prev = lastActivityPosition {
                if prev.distance(to: fix.coordinate) >= 30 {
                    markActive()
                    lastActivityPosition = fix.coordinate
                }
            } else {
                lastActivityPosition = fix.coordinate
            }
        }

        // Resumed before any fix: the first fresh one catches the trip up as the launch would have.
        if let since = awaitingFix, !catchingUp {
            if now.timeIntervalSince(since) > 120 {
                awaitingFix = nil
            } else if let fix = fixSource(), now.timeIntervalSince(fix.at) < 120 {
                awaitingFix = nil
                catchUp()
                publish()
                return
            }
        }

        // Auto-end abandoned trips silently well past their last active ETA (never while a boarded
        // underground ride has no GPS, e.g. a Tube held in a tunnel).
        let undergroundRide = boarded && leg.mode.isTransit && trustedFix == nil
        if !catchingUp, !isUpcoming, !undergroundRide,
           now > activeAnchorETA.addingTimeInterval(SavedTrip.staleAfter),
           now.timeIntervalSince(lastActiveAt) > 15 * 60 {
            endAbandoned()
            return
        }

        // Long background suspension gap (> 90 s): preserve scheduled end times for rides that
        // finished while suspended, just like a relaunch catch-up.
        let resumingGap = !catchingUp && (previousRefresh.map { now.timeIntervalSince($0) > 90 } ?? false)

        stepBackIfStillWalking()
        pickRideBackUp()

        // Already aboard (an earlier bus, crawling London bus, or Go started on it): catch up to that ride.
        // While confidently boarded mid-ride with accurate GPS, only scan ahead once near the alighting
        // stop or clearly off this ride's path (a delayed bus past its scheduled ETA on a shared road
        // must never be mistaken for a later parallel bus).
        let accurateFix = trustedFix.flatMap { ($0.accuracy ?? 0) <= 65 ? $0 : nil }
        let ridePath = activeRidePath
        let canScanAhead: Bool = if !boarded {
            true
        } else if let fix = accurateFix {
            (leg.end.map { fix.coordinate.distance(to: $0) < 250 } ?? false)
                || (ridePath.count > 1 && (PathProgress.locate(fix.coordinate, on: ridePath)?.distanceFromPath ?? 0) > 150)
        } else {
            now >= rideArrival.addingTimeInterval(-60)
        }
        if canScanAhead, let fix = fixSource(), now.timeIntervalSince(fix.at) <= Self.rideFixMaxAge {
            let scanFrom = boarded ? legIndex + 1 : legIndex
            let busIndex = busWatch != nil ? (leg.mode == .bus ? legIndex : (nextRide?.mode == .bus ? legIndex + 1 : nil)) : nil
            let corroborated: Int? = if let watch = busWatch, let busIndex, busIndex >= scanFrom {
                buses.corroboratingBus(for: watch, near: fix.coordinate,
                                       chosenID: chosenBus(journey.legs[busIndex]),
                                       at: now) != nil ? busIndex : nil
            } else {
                nil
            }
            var altPaths: [Int: [(id: String, path: [Coordinate])]] = [:]
            if let watch = busWatch, let busIndex, busIndex >= scanFrom {
                let paths = buses.alternateLegPaths(for: watch)
                if !paths.isEmpty { altPaths[busIndex] = paths }
            }
            if let ride = detector.ride(journey, from: scanFrom, through: nil, coordinate: fix.coordinate,
                                        at: fix.at, speed: fix.speed, course: fix.course,
                                        accuracy: fix.accuracy, corroboratedLeg: corroborated,
                                        alternatePaths: altPaths, boardingAt: otherStopAhead) {
                let refusedDeparture = (ride == legIndex && missedSaid?.leg == legIndex)
                    ? missedSaid?.departure.addingTimeInterval(TripTimeline.catchGrace) : nil
                if ride != legIndex { moveTo(ride, publish: false) }
                recordBoarding(ride, at: boardedBefore(ride), notBefore: refusedDeparture)
                markActive()
            }
        }

        if boarded {
            if let bus = yourBus {
                yourBusID = bus.id
                syncBusMatch(bus)
            }
            // Watch for early alighting or overshooting the alighting stop on surface rides.
            if let fix = trustedFix, let event = alightingDetector.update(leg: leg, coordinate: fix.coordinate,
                                                                          at: fix.at, speed: fix.speed,
                                                                          accuracy: fix.accuracy,
                                                                          path: activeRidePath) {
                switch event {
                case .alightedEarly:
                    if !suppressedEarlyAlightLegs.contains(legIndex), legIndex + 1 < journey.legs.count {
                        let exitedLeg = legIndex
                        captureUndo("Got off \(GoWords.service(activeLeg(at: exitedLeg))) early", earlyAlightLeg: exitedLeg)
                        let onTheRide = undoSnapshot
                        moveTo(legIndex + 1, publish: false)
                        earlyAlight = onTheRide
                        stillAboard.reset()
                        markActive()
                    }
                case .overshot:
                    overshotStop = true
                    if !overshotAlerted.contains(legIndex) {
                        overshotAlerted.insert(legIndex)
                        alerts.notifyNow(TripAlert(
                            id: "overshot.\(legIndex)", date: now,
                            title: "Passed \(StopName.short(leg.toName))?",
                            body: "Get off at the next stop and open Polaris to find a way from here.",
                            timeSensitive: true))
                    }
                }
            }
        }

        // By where you are now, not where you were at the last look, which may be a while ago.
        placeOnWalk()
        holdChosenBus()
        noteLiveBuses()
        retime()
        watchDeparture()
        if missedSeen, let gone, gone.leg == legIndex { missedSeenFor = gone }

        // Set for later, being at the stop already isn't setting off.
        var advanced = isUpcoming ? legIndex
            : TripProgress.advance(onFoot, from: legIndex, now: now, location: trustedPosition,
                                   rideArrival: leg.mode.isTransit ? rideArrival : nil,
                                   arrivals: timeline.steps.map(\.arrival), boarded: boarded,
                                   speed: trustedFix?.speed, accuracy: trustedFix?.accuracy)
        // Picked up on a ride you weren't seen getting on, before its board (or the bus's live
        // times) is in: the timetable can't say it's over, as it may be running late. It waits
        // for the board, for the restore's quiet minute at most.
        if advanced > legIndex, holdsUnseenRide { advanced = legIndex }
        if advanced != legIndex {
            moveTo(advanced, publish: false, preserveScheduledEnd: catchingUp || (resumingGap && trustedPosition == nil))
            markActive()
        }
        jumpAhead()

        if !leg.mode.isTransit {
            placeOnWalk()
            if needsRoute { reroute() }
            if isLastLeg, let fix = trustedFix {
                let target: Coordinate = if let end = leg.end {
                    fix.coordinate.distance(to: end) <= fix.coordinate.distance(to: query.destination.coordinate)
                        ? end : query.destination.coordinate
                } else {
                    query.destination.coordinate
                }
                if dwellDetector.update(coordinate: fix.coordinate, to: target, at: fix.at,
                                        speed: fix.speed, accuracy: fix.accuracy) {
                    dwellConfirmed = true
                }
            }
        }
        if reachedEnd {
            arrive()
            return
        }
        // Keep the next ride's board live until it has gone, AND keep the ride you're on refreshed
        // (matching Android) so held/delayed trains update live arrival times while riding.
        if !catchingUp, let ride = nextRide ?? (leg.mode.isTransit ? leg : nil),
           let index = journey.legs.firstIndex(where: { $0.id == ride.id }) {
            let leaves = timeline.steps[index].departure
            let arrives = timeline.steps[index].arrival
            let window = boarded && index == legIndex
                ? now < arrives.addingTimeInterval(15 * 60)
                : (leaves.timeIntervalSince(now) < 45 * 60 && now < leaves.addingTimeInterval(5 * 60))
            let dueToPoll = lastBoardRequest[ride.id].map { now.timeIntervalSince($0) >= DepartureStore.freshFor } ?? true
            if window, dueToPoll {
                lastBoardRequest[ride.id] = now
                Task { [loadBoard] in await loadBoard(ride) }
            }
        }
        // Keep TfL live bus ETAs fresh when backgrounded (throttled to 45 s inside LiveBusStore).
        if let watch = busWatch, !isUpcoming, !catchingUp, started {
            let key = busAppKey()
            Task { [buses] in await buses.refreshForGo(watch, appKey: key) }
        }
        retime()
        watchDeparture()
        if missedSeen, let gone, gone.leg == legIndex { missedSeenFor = gone }
        publish()
    }

    private var holdsUnseenRide: Bool {
        quietSince != nil && leg.mode.isTransit && !boarded && knownBoard(for: leg) == nil
    }

    /// Works the timeline out again from what's happened, where you are and the boards.
    private func retime() {
        // With a fix, the walk left at your pace, as the will-you-make-it check counts it. Catching up, a
        // fix off the walk may be past it, so it keeps its planned time, as with no fix.
        let isSeen = !leg.mode.isTransit && (walkProgress != nil || (!catchingUp && lastSeen != nil))
        let walkLeft = isSeen ? metresToWalk.map { $0 / pace } : nil
        let live = boarded ? yourBus.flatMap(buses.arrival(of:)) : nil
        // The train you're on, held or late since you got on: when its board now has it getting in.
        if let yours = log.boardings[legIndex]?.departure, log.ended[legIndex] == nil,
           let gets = knownBoard(for: leg)?.departures.first(where: { $0.id == yours.id })?.arrivalThere, gets != yours.arrivalThere {
            log.boardings[legIndex]?.departure?.arrivalThere = gets
        }
        timedWith = (live, walkLeft, ways(walkLeft: walkLeft))
        timeline = timed(liveArrival: live, walkLeft: walkLeft) { rawBoard(for: $0) }
        if live == nil, let late = arrivalWhenBehind() {
            timedWith.liveArrival = late
            timeline = timed(liveArrival: late, walkLeft: walkLeft) { rawBoard(for: $0) }
        }
    }

    /// The operator's (or our own) arrival for the ride you're on, the walking left and how far each
    /// stop of the ride at hand is, as last timed.
    @ObservationIgnored private var timedWith: (liveArrival: Date?, walkLeft: TimeInterval?, ways: TripTimeline.Ways?) = (nil, nil, nil)

    private func timed(liveArrival: Date?, walkLeft: TimeInterval?, insisting ride: UUID? = nil,
                       board: (Leg) -> DepartureBoard?) -> TripTimeline {
        var insisted = Set(picks.filter(\.value.byYou).keys)
        if let ride { insisted.insert(ride) }
        /// With the walk timed to `aim`, or to the ride's own stop.
        func make(_ journey: Journey, to aim: BusReach.Stop?, board: (Leg) -> DepartureBoard?) -> TripTimeline {
            let end = aim ?? nextRide?.stop
            let left = walkLeft.map { left in end.flatMap { timedWith.ways?.left(to: $0) } ?? left }
            return TripTimeline.make(journey, log: log, current: legIndex, now: now,
                                     liveArrival: liveArrival, walkLeft: left, ways: timedWith.ways, aim: aim,
                                     insisted: insisted, held: Set(picks.keys), board: board)
        }
        let first = journey.legs.firstIndex(where: \.mode.isTransit) ?? -1
        let timeline = make(journey, to: legIndex > first && walkLeft != nil ? walkGoesTo?.stop : nil, board: board)
        // Not at the first ride yet: the walk there is for the departure you're going for, which may not
        // be the plan's, nor leave from its stop. When to leave, and the alert that says so, go by it.
        guard legIndex < first, let service = timeline.steps[first].service else { return timeline }
        let on = service.stop.map { journey.walkOn(to: $0, for: first) } ?? 0
        let leaving = journey.leaving(for: service, at: first, walk: nil, on: on, notBefore: max(log.began, query.time.leaveAt ?? log.began))
        return make(leaving, to: service.stop) { leg in
            // It's the one the walk is for now, whichever the board had.
            var known = board(leg)
            if leg.id == journey.legs[first].id { known?.plannedID = service.id }
            return known
        }
    }

    /// Past this much later than it was due, a ride is clearly behind.
    static let clearlyBehind: TimeInterval = 60
    /// An arrival held for a ride that's behind comes back only once it looks this much too late.
    static let behindSlack: TimeInterval = 90

    /// Nearly due off a ride whose time nobody gives live, with a fix showing more of it left than
    /// that: when it gets in by the share still to go, so "Get off next" waits for your stop. Only
    /// ever later than it was due, by whole minutes (each move is an update to the Lock Screen), and
    /// held once the fix goes. With no fix at all it's by the clock.
    private func arrivalWhenBehind() -> Date? {
        guard boarded, log.ended[legIndex] == nil, let step = timeline.steps[safe: legIndex] else { return nil }
        var held = behind.flatMap { $0.ride == leg.id && $0.due == step.arrival ? $0.arrival : nil }
        let path = activeRidePath
        if step.arrival.timeIntervalSince(now) <= TripAlerts.getOffLead(leg) + 60, path.count > 1,
           let fix = trustedFix, (fix.accuracy ?? 0) <= 65,
           let progress = PathProgress.locate(fix.coordinate, on: path),
           progress.distanceFromPath <= TripProgress.corridor(for: leg.mode) {
            let length = progress.distanceAlong + progress.remaining
            let left = length > 0 ? progress.remaining / length * step.arrival.timeIntervalSince(step.departure) : 0
            let estimate = now.addingTimeInterval(left)
            let isBehind = estimate > step.arrival.addingTimeInterval(Self.clearlyBehind)
            if let current = held {
                if TripTimeline.nextMinute(estimate) > current || estimate < current.addingTimeInterval(-Self.behindSlack) {
                    held = isBehind ? TripTimeline.nextMinute(estimate) : nil
                }
            } else if isBehind {
                held = TripTimeline.nextMinute(estimate)
            }
        }
        behind = held.map { (leg.id, step.arrival, $0) }
        return held
    }

    /// Location and the Live Activity, once Go has started and the trip isn't set for later: not
    /// all night for a trip in the morning (the system ends a Live Activity after eight hours, and
    /// GPS drains the battery), but from an hour before its first ride. Only the alert to leave
    /// goes before then. Picked up again, the Live Activity on the Lock Screen is this trip's, so
    /// it carries on with that one.
    private func follow() {
        guard started, !following, !arrived, !isUpcoming else { return }
        following = true
        location.startTracking()
        activity.start(destination: query.destination.name, state: activityState(), adopt: isResumed)
    }

    /// The Live Activity, while there is one.
    private func updateActivity() {
        if following { activity.update(activityState()) }
    }

    /// The Live Activity and the alerts follow the timeline, and Go looks for a reason to re-plan.
    private func publish() {
        guard !catchingUp, !arrived, !abandoned, !ended else { return }
        checkLines()
        considerReplan()
        follow()
        updateActivity()
        // Live GPS / TfL bus proximity nudge when actually approaching your alighting stop
        // (including on delayed rides already past timetable arrival). Uses a dedicated ID so
        // subsequent `alerts.schedule` calls never delete the just-delivered nudge.
        if phase == .riding, let progress = rideProgress, progress.approachingIsLive,
           !proximityAlerted.contains(legIndex) {
            proximityAlerted.insert(legIndex)
            let body = TripAlerts.followUpText(for: journey, timeline: timeline, after: legIndex, destination: query.destination.name)
            alerts.notifyNow(TripAlert(id: "getoff.now.\(legIndex)", date: now, title: "Get off at \(StopName.short(leg.toName)) next",
                                       body: body, timeSensitive: true))
        }
        var pending = Set((sentAlerts ?? []).map(\.id))
        if alertsMayBePending {
            alertsMayBePending = false
            pending = Set(["leave"] + journey.legs.indices.map { "getoff.\($0)" })
        }
        let planned = TripAlerts.plan(timeline, from: legIndex, log: log, destination: query.destination.name, now: now,
                                      pending: pending)
            .filter { !(proximityAlerted.contains(legIndex) && $0.id == "getoff.\(legIndex)") }
        if sentAlerts.map({ TripAlerts.differ($0, planned) }) ?? true {
            sentAlerts = planned
            alerts.schedule(planned)
            Task { [weak self] in await self?.checkPermissions() }
        }
        persist()
    }

    /// The trip as it would be saved now.
    var saved: SavedTrip {
        var key: String?
        if case .offer(_, let reason) = replan { key = reason.key }
        return SavedTrip(journey: journey, query: query, legIndex: legIndex, log: log, replanWatch: replanWatch,
                         checkedWaits: checkedWaits, arrival: eta, offerKey: key ?? savedOfferKey,
                         gone: gone, missedSaid: missedSaid, missedSeenFor: missedSeenFor,
                         shut: shutOnTheWay.isEmpty ? nil : shutOnTheWay, picks: picksToKeep,
                         nudged: proximityAlerted.isEmpty ? nil : proximityAlerted)
    }

    /// The departures to go by should Polaris be picked up again with no signal. One cancelled since it was
    /// picked (or planned) gives way to the one Go moved to, or stays as cancelled where there's none:
    /// nothing else would say so then.
    private var picksToKeep: [UUID: DeparturePick]? {
        var kept = picks
        for (index, ride) in journey.legs.enumerated().dropFirst(legIndex) where ride.mode.isTransit && log.boardings[index] == nil {
            guard let planned = knownBoard(for: ride)?.planned, planned.isCancelled else { continue }
            kept[ride.id] = DeparturePick(timeline.steps[safe: index]?.service ?? planned)
        }
        return kept.isEmpty ? nil : kept
    }

    /// Keeps the trip for a relaunch, when something worth keeping has changed: a step, a
    /// boarding, a leg ended, a Switch, a search or a declined offer (not a walk's seconds).
    private func persist() {
        guard let store, !catchingUp, !arrived else { return }
        let snapshot = saved
        if let lastSaved, lastSaved.sameAs(snapshot) { return }
        lastSaved = snapshot
        saveCount += 1
        store.save(snapshot)
    }

    /// Stamps which departure you got on, once: at `moment`, or now (a tap). `notBefore`: none
    /// that left before then (the one you said you missed). `on`: the very departure you said you
    /// got on, which needs no working out. `line`: the one on the button you tapped, else the plan's.
    private func recordBoarding(_ index: Int, at moment: Date? = nil, on known: Departure? = nil, notBefore: Date? = nil,
                                line: String? = nil) {
        guard log.boardings[index] == nil, journey.legs.indices.contains(index) else { return }
        earlyAlight = nil
        let at = moment ?? now
        let ride = journey.legs[index]
        let board = boardWithBusesJustLeft(for: ride)
        let departure = (known ?? yourPick(for: ride, at: at, notBefore: notBefore)).map { known in board?.departures.first { $0.id == known.id } ?? known }
            ?? TripLog.departure(boardedAt: at, on: board, notBefore: notBefore, preferredLine: line ?? ride.line)
        log.boardings[index] = TripLog.Boarding(at: at, departure: departure)
        if index == legIndex, ride.mode == .bus, let dep = departure {
            captureAlternativeBus(lineName: dep.line, destination: dep.headsign, stopName: dep.stopName, stopCoordinate: dep.stopCoordinate)
        }
        retime()
    }

    /// The departure you chose yourself, where you got on about when it left: that one, whatever else
    /// was at the stop.
    private func yourPick(for ride: Leg, at: Date, notBefore: Date?) -> Departure? {
        guard let pick = picks[ride.id], pick.byYou else { return nil }
        let yours = pick.find(in: rawBoard(for: ride) ?? DepartureBoard(stopName: "", departures: [])) ?? pick.departure
        guard !yours.isCancelled, notBefore.map({ yours.expected >= $0 }) ?? true,
              at >= yours.expected.addingTimeInterval(-Self.boardsBefore), at <= yours.expected.addingTimeInterval(TripLog.snapWindow) else { return nil }
        return yours
    }

    /// On before it goes, by this much at most: at the stop while people get on, or ahead of its time.
    static let boardsBefore: TimeInterval = 2 * 60

    /// Stabilises live bus line switches over two consecutive ticks on bunched corridors and
    /// retains any confirmed alternative bus line for the rest of the leg.
    private func syncBusMatch(_ bus: TfLBuses.Bus) {
        guard !bus.lineName.isEmpty else { return }
        let key = Journey.normalise(bus.lineName)
        if let current = confirmedBusMatch {
            if Journey.normalise(current.lineName) == key {
                confirmedBusMatch = (bus.lineName, bus.destination.isEmpty ? current.destination : bus.destination)
                pendingBusMatch = nil
            } else if let pending = pendingBusMatch, Journey.normalise(pending.lineName) == key {
                if pending.count + 1 >= 2 {
                    confirmedBusMatch = (bus.lineName, bus.destination)
                    pendingBusMatch = nil
                } else {
                    pendingBusMatch = (bus.lineName, bus.destination, pending.count + 1)
                }
            } else {
                pendingBusMatch = (bus.lineName, bus.destination, 1)
            }
        } else {
            let referenceLine = yourDeparture?.line ?? leg.line
            if let referenceLine, !referenceLine.isEmpty, Journey.normalise(referenceLine) != key {
                if let pending = pendingBusMatch, Journey.normalise(pending.lineName) == key {
                    confirmedBusMatch = (bus.lineName, bus.destination)
                    pendingBusMatch = nil
                } else {
                    pendingBusMatch = (bus.lineName, bus.destination, 1)
                }
            } else {
                confirmedBusMatch = (bus.lineName, bus.destination)
                pendingBusMatch = nil
            }
        }
        if let confirmed = confirmedBusMatch {
            captureAlternativeBus(lineName: confirmed.lineName, destination: confirmed.destination)
        }
    }

    /// Remembers a boarded alternative bus line (e.g. a board-only 380) so subsequent timetable
    /// refreshes that omit 380 never drop it from `busWatch` while you're riding it.
    private func captureAlternativeBus(lineName: String, destination: String,
                                       stopName: String? = nil, stopCoordinate: Coordinate? = nil) {
        guard leg.mode == .bus, !lineName.isEmpty,
              let planned = leg.line, Journey.normalise(planned) != Journey.normalise(lineName) else { return }
        let key = Journey.normalise(lineName)
        if let existing = boardedAlternativeBus, Journey.normalise(existing.line) == key { return }
        let watchLine = busWatch?.allLines.first { Journey.normalise($0.lineName) == key }
        boardedAlternativeBus = Leg.AlternativeLine(
            line: lineName,
            lineColor: watchLine?.color ?? LineColors.color(line: lineName, mode: .bus),
            headsign: destination.isEmpty ? watchLine?.headsign : destination,
            fromName: stopName,
            start: watchLine?.from ?? stopCoordinate ?? leg.start,
            end: watchLine?.to ?? leg.end
        )
    }

    /// Go sees you riding some way along: you got on about that much of the ride ago,
    /// not when it noticed (Go started mid-ride, or the train came up into the open).
    private func boardedBefore(_ index: Int) -> Date {
        let ride = journey.legs[index]
        guard let position else { return now }
        var candidates: [[Coordinate]] = []
        if ride.path.count > 1 { candidates.append(ride.path) }
        if index == legIndex, ride.mode == .bus, let watch = busWatch {
            candidates.append(contentsOf: buses.alternateLegPaths(for: watch).map(\.path))
        }
        guard let best = candidates.compactMap({ path -> (progress: PathProgress, length: Double)? in
            let len = PathProgress.length(of: path)
            guard len > 0, let progress = PathProgress.locate(position, on: path) else { return nil }
            return (progress, len)
        }).min(by: { $0.progress.distanceFromPath < $1.progress.distanceFromPath }) else { return now }
        return now.addingTimeInterval(-min(1, best.progress.distanceAlong / best.length) * ride.duration)
    }

    /// The journey with the walk you're on ending where you're really going: the departure you're
    /// taking may leave from the next stop along, or from one you pass.
    private var onFoot: Journey {
        guard let aim else { return journey }
        var journey = journey
        journey.legs[legIndex] = aim.walk
        return journey
    }

    /// The ride you're taking from another stop than its own, and where that is: on foot along its
    /// road until then, however fast.
    private var otherStopAhead: (ride: Int, stop: Coordinate)? {
        guard let ride = upcomingRide, let service = timeline.steps[safe: ride]?.service, service.otherStop(from: journey.legs[ride]) != nil else { return nil }
        return (ride, service.stopCoordinate)
    }

    private var needsRoute: Bool {
        guard routing == nil, let end = onFoot.legs[legIndex].end else { return false }
        guard let last = lastRoute, last.legIndex == legIndex else { return true }
        // A departure from another stop: that's where to walk.
        if walkGoesTo?.stop != aim?.stop || last.end.distance(to: end) > Self.otherStopDistance { return true }
        let since = now.timeIntervalSince(last.at)
        // Re-route once you've strayed.
        if since > 15, let progress = walkProgress, progress.distanceFromPath > Self.offRouteDistance { return true }
        // The last try got no turns (no signal, say): the plan's own line stands in, and Go asks
        // again now and then. A change inside a station shows no directions to ask for.
        guard walk?.steps.isEmpty ?? true, !isChange(at: legIndex) else { return false }
        return since > 30 && isOnline()
    }

    private func reroute() {
        let aim = aim
        guard let end = onFoot.legs[legIndex].end else { return }
        let from = trustedPosition ?? leg.start ?? end
        let index = legIndex
        lastRoute = (now, index, end)
        routing = Task { [weak self, routeWalk] in
            let route = await routeWalk(from, end)
            guard let self, !Task.isCancelled, self.legIndex == index else { return }
            if let route {
                self.walk = route
                self.walkGoesTo = aim
                self.walkGoesTo?.stretch = 0
            } else if self.walk == nil || self.walkGoesTo?.stop != aim?.stop {
                self.walk = WalkRouter.fallback(for: aim?.walk ?? self.leg)
                self.walkGoesTo = aim
                self.walkProgress = nil
            }
            self.routing = nil
            guard !self.arrived, !self.abandoned, !self.ended else { return }
            self.placeOnWalk()
            self.retime()
        }
    }

    private func moveTo(_ index: Int, publish shouldPublish: Bool = true, preserveScheduledEnd: Bool = false) {
        let keepScheduled = catchingUp || preserveScheduledEnd
        if index > legIndex {
            // Moving on finishes the legs between, now (or when the timeline had them end during catch-up).
            for passed in legIndex..<index where log.ended[passed] == nil {
                log.ended[passed] = keepScheduled ? min(now, timeline.steps[safe: passed]?.arrival ?? now) : now
            }
        } else {
            log.rewind(to: index)
            proximityAlerted = proximityAlerted.filter { $0 < index }
        }
        routing?.cancel()
        routing = nil
        walkedTo = index == legIndex + 1 ? walkGoesTo?.stop : nil
        walkGoesTo = nil
        seenOnWalk = nil
        legIndex = index
        gone = nil
        waitingFor = nil
        missedSaid = nil
        missedSeenFor = nil
        overshotStop = false
        if case .said = replan { replan = .idle }
        earlyAlight = nil
        yourBusID = nil
        confirmedBusMatch = nil
        pendingBusMatch = nil
        boardedAlternativeBus = nil
        detector.reset()
        alightingDetector.reset()
        dwellDetector.reset()
        dwellConfirmed = false
        walk = nil
        walkProgress = nil
        lastRoute = nil
        if !leg.mode.isTransit { walk = WalkRouter.fallback(for: leg) }
        retime()
        if shouldPublish { publish() }
    }

    // MARK: Re-planning

    /// The boards as loaded, whose planned departure is the plan's (not the timeline's pick).
    func loadedBoard(_ leg: Leg) -> DepartureBoard? { timetable(leg) }

    /// What the timeline has already done that's worth a line: an earlier or later ride on the
    /// same line, or a long wait (with "nothing quicker" once a search has said so).
    var replanStatus: Replan.Message? {
        guard let status = Replan.status(plan: journey, timeline: timeline, log: log, current: legIndex, board: loadedBoard) else { return nil }
        var checked = false
        if case .longWait(let leg, _) = status { checked = checkedWaits.contains("wait.\(leg)") }
        return Replan.message(status, timeline: timeline, checked: checked)
    }

    /// The offer on screen, in words. Not while a bus coming to your stop does as well by the last
    /// ride there is: that's the way to go, and let go, the offer is back.
    var offerMessage: Replan.Message? {
        guard case .offer(let offer, let reason) = replan else { return nil }
        if let bus = soonerBus, !journey.legs.dropFirst(legIndex + 1).contains(where: \.mode.isTransit),
           eta.addingTimeInterval(TimeInterval(-60 * bus.sooner)) <= offer.journey.arrival.addingTimeInterval(60) { return nil }
        return Replan.message(offer, reason: reason, timeline: timeline)
    }

    var offer: Replan.Offer? { if case .offer(let offer, _) = replan { offer } else { nil } }

    /// "Find a faster way" can go now: a stop ahead to ask from, nothing running or offered,
    /// and the trip's cap and spacing allow it.
    var canFindFaster: Bool {
        guard search != nil, replanTask == nil, offer == nil, !arrived, !isUpcoming else { return false }
        return Replan.origin(timeline, current: legIndex, boarded: boarded, now: now) != nil && replanWatch.mayAsk(.asked, now: now)
    }

    /// "Find a faster way", tapped.
    func findFaster() {
        now = clock()
        ask(.asked)
    }

    /// Re-plans directly from your live GPS when you overshot your stop and want a way back or ahead.
    /// Replaces the current overshot leg (`resumeAt: legIndex`) so recovery works on both mid-journey
    /// and final legs, accepts viable recovery routes even if slower than the missed timetable, and
    /// always shows feedback when blocked by rate limits or an in-flight search.
    func findFasterFromHere() {
        now = clock()
        guard let search else { return }
        if replanTask != nil {
            if case .looking = replan { return }
            replan = .said(Replan.Message(title: "Already checking", detail: "Wait a moment for the current search to finish.",
                                          short: "Already checking", compact: "Checking"))
            return
        }
        let reason = Replan.Reason.overshot(leg: legIndex)
        guard replanWatch.mayAsk(reason, now: now) else {
            let detail: String = if replanWatch.sends >= Replan.searchesPerTrip {
                "Polaris has already checked \(Replan.searchesPerTrip) times on this trip. End Go and plan a fresh route from here."
            } else {
                "Wait a few minutes before checking for another route, or end Go to search afresh."
            }
            replan = .said(Replan.Message(title: "Can't search again yet", detail: detail,
                                          short: "Search limit reached", compact: "Limit reached"))
            return
        }
        guard let here = trustedPosition ?? position else {
            findFaster()
            return
        }
        let origin = Replan.Origin(resumeAt: legIndex, name: "where you are", coordinate: here, time: now)
        guard isOnline() else {
            replan = .said(Replan.Message(title: "No signal", detail: Replan.noSignal(at: origin), short: "No signal", compact: "No signal"))
            return
        }
        replan = .looking(origin)
        let query = origin.query(to: self.query.destination)
        let watch = replanWatch
        replanTask = Task { [weak self] in
            let answer = await search(query, watch)
            guard !Task.isCancelled else { return }
            self?.finish(reason, from: origin, answer: answer)
        }
    }

    /// Only on an event, never on the clock: the rides ahead changed, you boarded, or a leg ended.
    private func considerReplan() {
        withdrawStaleOffer()
        // Set for later: nothing is happening yet to re-plan for.
        guard !isUpcoming else { return }
        let event = replanEvent
        if let since = quietSince {
            // What the restored boards change is the restore's doing, not an event.
            let boardsIn = journey.legs.filter { quietLegs.contains($0.id) }.allSatisfy { timetable($0) != nil }
            if boardsIn || now.timeIntervalSince(since) <= 60 {
                if boardsIn { quietSince = nil }
                lastReplanEvent = event
                return
            }
            // A board never came: the quiet is over, and this event is looked at as any other.
            quietSince = nil
        }
        guard event != lastReplanEvent else { return }
        lastReplanEvent = event
        // Asking whether you got on the one that left: the answer is the event, not the guess.
        if gone?.leg == legIndex, !boarded, !missedRide { return }
        guard search != nil, replanTask == nil, offer == nil,
              let reason = Replan.reason(plan: journey, timeline: timeline, log: log, current: legIndex,
                                         missedRide: missedRide, shut: shutOnTheWay, board: loadedBoard) else { return }
        ask(reason)
    }

    private var replanEvent: [String] {
        // Missing the ride you were at (seen or said) is an event too.
        Replan.fingerprint(timeline, from: legIndex) + ["leg \(legIndex)", "on \(log.boardings.count)", "off \(log.ended.count)",
                                                        "missed \(missedRide)", "shut \(shutOnTheWay.count)"]
    }

    /// Asks TfL about its lines as you get on a ride, and as you set off for the next one, while a
    /// line it reports on is still ahead: there's time to go another way. Once each, never by the
    /// clock; with no signal it waits for some.
    private func checkLines() {
        guard let lineStatus, lineTask == nil, !isUpcoming else { return }
        let reported: Set<LegMode> = [.tube, .dlr, .elizabeth, .overground, .tram, .rail]
        guard boarded || (legIndex > 0 && nextRide != nil),
              journey.legs.dropFirst(legIndex + 1).contains(where: { reported.contains($0.mode) }) else { return }
        let event = "\(boarded ? "on" : "to") \(leg.id)"
        guard event != lastLineCheck, isOnline() else { return }
        lastLineCheck = event
        lineTask = Task { [weak self] in
            let status = await lineStatus()
            guard !Task.isCancelled, let self else { return }
            self.lineTask = nil
            if let status { self.heard(status) }
        }
    }

    /// Puts TfL's word on the rides still ahead, and notes any it has shut on the way.
    private func heard(_ status: NetworkStatus) {
        guard !arrived, !abandoned, !ended else { return }
        now = clock()
        for index in journey.legs.indices.dropFirst(boarded ? legIndex + 1 : legIndex) where journey.legs[index].mode.isTransit {
            let ride = journey.legs[index].id
            // By when it leaves now: a closure can start or end between.
            let notices = status.notices(for: timeline.journey.legs[index])
            let wasShut = journey.notices.contains { $0.leg == ride && $0.severity == .closed }
            if !notices.contains(where: { $0.severity == .closed }) {
                shutOnTheWay.remove(ride)
            } else if !wasShut {
                shutOnTheWay.insert(ride)
            }
            journey.notices.removeAll { $0.leg == ride }
            journey.notices += notices
        }
        retime()
        publish()
    }

    private func ask(_ reason: Replan.Reason) {
        guard let search, replanTask == nil,
              let origin = Replan.origin(timeline, current: legIndex, boarded: boarded, now: now),
              replanWatch.mayAsk(reason, now: now) else { return }
        // No way to the internet (underground): send nothing; the next stop is the next event.
        guard isOnline() else {
            if reason == .asked {
                replan = .said(Replan.Message(title: "No signal", detail: Replan.noSignal(at: origin), short: "No signal", compact: "No signal"))
            }
            return
        }
        if reason == .asked { replan = .looking(origin) }
        let query = origin.query(to: self.query.destination)
        let watch = replanWatch
        replanTask = Task { [weak self] in
            let answer = await search(query, watch)
            guard !Task.isCancelled else { return }
            self?.finish(reason, from: origin, answer: answer)
        }
    }

    private func finish(_ reason: Replan.Reason, from origin: Replan.Origin, answer: ReplanAnswer) {
        replanTask = nil
        // What was asked counts against the trip's cap after a relaunch too.
        defer { persist() }
        now = clock()
        replanWatch.asked(reason, now: now, usedGoogle: answer.usedGoogle, answered: answer.answered)
        guard answer.answered else {
            replan = reason.isManual
                ? .said(Replan.Message(title: "No signal", detail: Replan.noSignal(at: origin), short: "No signal", compact: "No signal"))
                : .idle
            return
        }
        // The trip as it was can't be kept to, so the way that gets there first is the one, later or not.
        let isWayRound = switch reason {
        case .overshot: true
        case .shut: log.boardings[origin.resumeAt] == nil
        default: false
        }
        if isWayRound {
            if legIndex <= origin.resumeAt,
               var offer = Replan.recoveryOffer(timeline, from: origin, candidates: answer.journeys) {
                offer.statusChecked = answer.statusChecked
                replan = .offer(offer, reason: reason)
                savedOfferKey = nil
                alerts.offer(Replan.message(offer, reason: reason, timeline: timeline))
            } else if case .shut = reason {
                // The card already says it's shut.
                replan = .idle
            } else {
                replan = .said(Replan.Message(title: "No route found from here",
                                              detail: "Get off at the next stop and end Go to plan a fresh route.",
                                              short: "No route found", compact: "No route found"))
            }
            updateActivity()
            return
        }
        // Judged against the trip as it is now, from that stop, if it's still ahead and you
        // haven't got on the ride there since (an offer never replaces the ride you're on).
        if legIndex <= origin.resumeAt, log.boardings[origin.resumeAt] == nil,
           var offer = Replan.offer(timeline, from: origin, candidates: answer.journeys) {
            offer.statusChecked = answer.statusChecked
            replan = .offer(offer, reason: reason)
            savedOfferKey = nil
            alerts.offer(Replan.message(offer, reason: reason, timeline: timeline))
        } else {
            if case .longWait = reason { checkedWaits.insert(reason.key) }
            replan = reason == .asked ? .said(Replan.nothingBetter(timeline, from: origin)) : .idle
        }
        updateActivity()
    }

    /// Still takeable: you haven't passed its stop or got on the ride it would replace (except for
    /// overshoot recovery, which deliberately replaces the current overshot leg), its first ride
    /// hasn't left, you can still reach its interchange in time, and (for faster-way offers) it still
    /// beats the current ETA.
    private func stillGood(_ offer: Replan.Offer, reason: Replan.Reason) -> Bool {
        let first = offer.journey.transitLegs.first?.departure ?? offer.journey.departure
        if case .overshot = reason {
            return legIndex <= offer.origin.resumeAt && now <= first.addingTimeInterval(30)
        }
        guard legIndex <= offer.origin.resumeAt, log.boardings[offer.origin.resumeAt] == nil,
              now <= first.addingTimeInterval(30) else { return false }
        if offer.origin.resumeAt > 0, offer.origin.resumeAt > legIndex,
           let arriveAtOrigin = timeline.steps[safe: offer.origin.resumeAt - 1]?.arrival,
           arriveAtOrigin > first.addingTimeInterval(30) {
            return false
        }
        if case .shut(let index) = reason { return journey.legs[safe: index].map { shutOnTheWay.contains($0.id) } ?? false }
        return offer.journey.arrival < timeline.arrival
    }

    /// An offer goes once it's no longer takeable.
    private func withdrawStaleOffer() {
        guard case .offer(let offer, let reason) = replan, !stillGood(offer, reason: reason) else { return }
        replan = .idle
        alerts.offer(nil)
    }

    /// Switch: carry on by the new way from its stop. The legs done stay, with the log; the
    /// alerts, the Live Activity and the timeline follow the new journey.
    func acceptOffer() {
        guard case .offer(let offer, let reason) = replan else {
            // Tapped on the notification of an offer from before Polaris closed: it wasn't kept.
            if savedOfferKey != nil {
                savedOfferKey = nil
                replan = .said(.offerGone)
                updateActivity()
                persist()
            }
            return
        }
        // Tapped on a notification, the app may have been asleep since the offer: look again.
        now = clock()
        guard stillGood(offer, reason: reason) else {
            alerts.offer(nil)
            replan = .said(.offerGone)
            updateActivity()
            return
        }
        captureUndo("Switched route")
        earlyAlight = nil
        let replacedCurrent = offer.origin.resumeAt <= legIndex
        splicedFrom = offer.origin.resumeAt
        splicedProvider = offer.journey.sources.first?.provider
        if replacedCurrent {
            log.boardings = log.boardings.filter { $0.key < offer.origin.resumeAt }
            log.ended = log.ended.filter { $0.key < offer.origin.resumeAt }
            gone = nil
            waitingFor = nil
            missedSaid = nil
            missedSeenFor = nil
            overshotStop = false
            overshotAlerted.removeAll()
            proximityAlerted.removeAll()
            suppressedEarlyAlightLegs.removeAll()
            yourBusID = nil
            confirmedBusMatch = nil
            pendingBusMatch = nil
            boardedAlternativeBus = nil
        }
        journey = Replan.splice(timeline, plan: journey, offer: offer)
        replanWatch.forget(from: offer.origin.resumeAt)
        replan = .idle
        alerts.offer(nil)
        checkedWaits = []
        picks = picks.filter { pick in journey.legs.contains { $0.id == pick.key } }
        detector.reset()
        alightingDetector.reset()
        dwellDetector.reset()
        dwellConfirmed = false
        legIndex = min(replacedCurrent ? offer.origin.resumeAt : legIndex, journey.legs.count - 1)
        if !leg.mode.isTransit {
            walk = WalkRouter.fallback(for: leg)
            walkProgress = nil
            walkGoesTo = nil
            lastRoute = nil
            placeOnWalk()
        } else if replacedCurrent {
            walk = nil
            walkProgress = nil
            walkGoesTo = nil
            walkedTo = nil
            lastRoute = nil
        }
        // The new rides' boards, once each (only the next ride's refreshes after).
        let later = journey.legs.dropFirst(offer.origin.resumeAt).filter { $0.mode.isTransit && timetable($0) == nil }
        Task { [loadBoard] in for ride in later { await loadBoard(ride) } }
        retime()
        if replacedCurrent { watchDeparture() }
        markActive()
        publish()
    }

    /// Keep my route: the offer goes, and that reason isn't asked again this trip.
    func keepRoute() {
        guard case .offer(_, let reason) = replan else {
            // Tapped on the notification of an offer from before Polaris closed: decline its reason.
            if let key = savedOfferKey {
                savedOfferKey = nil
                replanWatch.declined(key: key)
                persist()
            }
            return
        }
        replanWatch.declined(reason)
        replan = .idle
        alerts.offer(nil)
        updateActivity()
        persist()
    }

    // MARK: Live Activity

    func activityState() -> TripActivityAttributes.ContentState {
        let leg = leg
        let pill = { (leg: Leg) in LinePill.shortName(leg.line ?? leg.mode.label) }
        let clock = TripActivityAttributes.ContentState.clock
        // To the minute (as the app's clock shows it), so a walk's moving estimate doesn't
        // push an update every tick.
        let minute = { (date: Date) in Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60) }
        let arrival = minute(eta)
        var state = TripActivityAttributes.ContentState(
            symbol: leg.mode.symbol, title: "", detail: "", lineName: nil, lineColor: nil,
            countdownLabel: "Arrive", countdownTo: arrival, arrival: arrival,
            step: legIndex + 1, stepCount: journey.legs.count)
        let standing = { (ride: Leg) in self.platform(for: ride).map { ride.standing(at: $0) } }
        switch phase {
        case .arrived:
            // As the sheet's card says it, and nothing left to count down to.
            let at = minute(arrivedAt ?? eta)
            state.symbol = "mappin.and.ellipse"
            state.title = "Arrived at \(query.destination.name)"
            state.detail = "\(clock(at)), \(GoWords.againstPlan(at, planned: journey.arrival))"
            state.countdownLabel = "Arrived"
            state.countdownTo = at
            state.arrival = at
            state.step = journey.legs.count
            return state
        case .waiting, .upcoming where leg.mode.isTransit:
            let active = activeLeg(at: legIndex)
            state.lineName = pill(active)
            state.lineColor = active.lineColor.map(\.hex)
            state.title = "\(pill(active)) from \(StopName.short(active.fromName))"
            state.detail = [active.headsign.map { "towards \(StopName.short($0))" }, standing(leg)].compactMap { $0 }.joined(separator: " · ")
            state.countdownLabel = "Leaves"
            state.countdownTo = rideDeparture
            if let (bus, sooner) = soonerBus {
                state.detail = soonerText(bus, when: "at \(clock(bus.expected))", sooner: sooner)
            }
            if let gone, gone.leg == legIndex {
                // The one you were at has left: as the card has it, missed or asking.
                let left = clock(gone.departure) + (namesLine(of: gone) ? " \(lineName(of: gone))" : "")
                state.detail = missedRide ? "Missed the \(left)" + (standing(leg).map { ", next from \($0)" } ?? "")
                                          : "On the \(left)? Open Polaris to say"
                state.countdownLabel = "Next"
            }
            if timeline.steps[legIndex].isEstimate { Self.noCountdown(arrival, to: &state) }
            Self.addMissIt(ifMissed, ride: active, to: &state)
        case .riding:
            let active = activeLeg(at: legIndex)
            state.lineName = pill(active)
            state.lineColor = active.lineColor.map(\.hex)
            let stop = StopName.short(leg.toName)
            state.title = "\(pill(active)) to \(stop)"
            if let yours = yourDeparture {
                state.detail = "On the \(clock(yours.expected)), get off at \(stop)"
            } else {
                state.detail = leg.stopCount.map { "\($0) stop\($0 == 1 ? "" : "s"), get off at \(stop)" } ?? "Get off at \(stop)"
            }
            state.countdownLabel = "Get off"
            state.countdownTo = rideArrival
            if let progress = rideProgress {
                state.stopsLeft = progress.stopsLeft
                state.nextStop = progress.nextStopName.map(StopName.short)
                state.approachingStop = progress.approaching
                state.progressIsEstimated = progress.isEstimated || !progress.approachingIsLive
            }
        case .walking, .changing, .upcoming:
            if let ride = nextRide {
                let active = activeLeg(at: legIndex + 1)
                // A change inside a station says so, not "walk to" the station you're in.
                state.title = phase == .changing ? "Change here for \(GoWords.service(active))" : "Walk to \(StopName.short(active.fromName))"
                state.detail = "\(pill(active))" + (standing(ride).map { " from \($0)" } ?? " towards \(StopName.short(active.headsign ?? ride.toName))")
                state.lineName = pill(active)
                state.lineColor = active.lineColor.map(\.hex)
                state.countdownLabel = "Leaves"
                state.countdownTo = nextRideDeparture ?? ride.departure
                if timeline.steps[safe: legIndex + 1]?.isEstimate == true { Self.noCountdown(arrival, to: &state) }
                Self.addMissIt(ifMissed, ride: active, to: &state)
            } else {
                state.title = "Walk to \(query.destination.name)"
                state.detail = remainingWalk.map { Self.distanceText($0) } ?? leg.duration.minutesText
            }
        }
        // Set for later: the day over the time ("Tomorrow", "06:41"), not a timer of hours.
        if phase == .upcoming, let day = GoWords.day(state.countdownTo, now: now) { state.countdownLabel = day }
        // A faster way, or a long wait for the next ride, says so in place of the detail.
        if let offer = offerMessage {
            state.detail = offer.short
        } else if let status = Replan.status(plan: journey, timeline: timeline, log: log, current: legIndex, board: loadedBoard),
                  case .longWait(let index, _) = status, index == upcomingRide, let words = replanStatus {
            state.detail = words.short
        }
        return state
    }

    /// The ride's departure is a guess (no board says when the next one goes): no countdown to it,
    /// but the arrival, which the Lock Screen shows as a time ("Arrive", "07:24") beside a line.
    static func noCountdown(_ arrival: Date, to state: inout TripActivityAttributes.ContentState) {
        state.countdownLabel = "Arrive"
        state.countdownTo = arrival
    }

    /// What to catch if you miss the ride, and what that does to your arrival.
    static func addMissIt(_ ifMissed: IfMissed?, ride: Leg, to state: inout TripActivityAttributes.ContentState) {
        guard let ifMissed else { return }
        let line = LinePill.shortName(ifMissed.next.line)
        state.nextDeparture = ifMissed.next.expected
        state.nextLine = line.lowercased() == LinePill.shortName(ride.line ?? "").lowercased() ? nil : line
        state.missCost = ifMissed.cost
        state.missCostIsFloor = ifMissed.costIsFloor
        state.connection = ifMissed.connection.map {
            "\(TripActivityAttributes.ContentState.clock($0.departure)) \(LinePill.shortName($0.line ?? $0.mode.label))"
        }
        state.losesConnection = ifMissed.losesConnection
    }

    static func distanceText(_ metres: Double) -> String {
        metres < 1000 ? "\(Int((metres / 10).rounded()) * 10) m" : String(format: "%.1f km", metres / 1000)
    }
}

extension RGB {
    var hex: String {
        String(format: "%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }
}
