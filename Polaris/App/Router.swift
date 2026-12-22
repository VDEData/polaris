import MapKit
import Observation
import SwiftUI

/// Every screen is a page in the one sheet over the map.
enum Page: Hashable {
    case results(JourneyQuery)
    case journey(Journey, JourneyQuery)
    /// Every departure for one ride of a route.
    case board(Leg, of: Journey, leaving: TimeMode)
    case line(NearbyLine)
    case busStop(BusStop, initialLine: String? = nil)
}

/// Where the sheet is, how tall it is, and the trip being travelled.
@MainActor @Observable
final class Router {
    var path: [Page] = []
    /// Where the sheet rests. Opens at its low rest if that is where the person left it.
    var detent: PresentationDetent = UserDefaults.standard.bool(forKey: "wholeMap") ? Router.low : .medium
    /// The sheet put away to its low rest so the map has the screen: on the Duo's cover and wide
    /// open, the two windows with that rest. Kept between launches.
    private(set) var prefersWholeMap = UserDefaults.standard.bool(forKey: "wholeMap") {
        didSet { if prefersWholeMap != oldValue { UserDefaults.standard.set(prefersWholeMap, forKey: "wholeMap") } }
    }

    /// The person dragged the sheet to a rest. Where there is a low rest, whether they put it
    /// away is remembered; a rest a page asks for (`settle`) is not.
    func picked(_ rest: PresentationDetent) {
        guard rest != detent else { return }
        detent = rest
        if covers.isEmpty, detents.contains(Self.low) { prefersWholeMap = rest == Self.low }
        // Brought the pane back up wide open: folding then shows the sheet, not the bar it was.
        if foldX != nil, rest != Self.low, foldedDetent == Self.low { foldedDetent = .medium }
    }
    var trip: LiveTrip? {
        didSet { poseChanged() }
    }

    /// Where the fold runs across the window, turned tall on a Duo; nil everywhere else.
    var foldY: CGFloat? {
        didSet { if foldY != oldValue { poseChanged() } }
    }
    /// The hinge is partly open, as when the phone stands on a table.
    var hingeHalfOpen = false {
        didSet { if hingeHalfOpen != oldValue { poseChanged() } }
    }
    /// Go with the phone half-open on a table: the map on the upright half, the steps on the flat one.
    var inTablePose: Bool { hingeHalfOpen && foldY != nil && trip != nil }
    /// The flat half, up to the fold.
    var tableRest: PresentationDetent {
        .height(max(Self.compactHeight, windowSize.height - (foldY ?? 0) - safeArea.bottom - 4))
    }
    /// The tallest rest that leaves the map live and lit behind the sheet.
    var tallestOverMap: PresentationDetent {
        if foldX != nil { return Self.paneFull }
        return inTablePose ? tableRest : .medium
    }
    /// What the sheet rested at flat, to go back to when the phone is laid flat again.
    private var flatDetent: PresentationDetent?

    private func poseChanged() {
        if inTablePose {
            if flatDetent == nil { flatDetent = detent }
            detent = tableRest
        } else if let flat = flatDetent {
            flatDetent = nil
            detent = flat
        }
        normalise()
    }

    /// The window, as `WindowShapeReader` last measured it, and what its safe area takes off.
    var windowSize = CGSize(width: 440, height: 956) {
        // Each shape has its own rests; a rest this one doesn't have becomes the nearest it does.
        didSet {
            if windowSize != oldValue { halfHeight = nil }
            normalise()
        }
    }
    var safeArea = EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)
    /// Where the Duo's fold runs down the window, wide open; nil everywhere else.
    var foldX: CGFloat? {
        didSet { if (foldX == nil) != (oldValue == nil) { foldChanged() } }
    }
    /// Wide open on a Duo with the sheet up: it is a pane on the leading half, beside the
    /// map rather than over it.
    var isPane: Bool { foldX != nil && detent != Self.low }
    /// What the sheet rested at before it became a pane, to go back to when the phone folds.
    private var foldedDetent: PresentationDetent?
    /// A ride's departures open as a page as the phone was opened out: the route's page, back in
    /// front, shows them on the map half instead.
    @ObservationIgnored var boardForPanel: Leg?
    /// On the map half, wide open: a board, filters or a time. One at a time.
    private(set) var panel: PaneItem?
    /// Pages laid over the pane, wide open, where a phone opens a second sheet: search,
    /// Settings, Alerts. Each sits over the one that opened it.
    private(set) var covers: [PaneItem] = []
    /// Where the sheet's top edge is in the window, as drawn: what floats over the map stays above it.
    var sheetTop: CGFloat? {
        didSet { if sheetTop != oldValue { measureHalf() } }
    }
    /// How tall the sheet stands at its half rest, as drawn: the system's half is more than half on
    /// a short window, and nothing says by how much. Nil until it has rested there in this shape.
    private(set) var halfHeight: CGFloat?
    @ObservationIgnored private var measuring: Task<Void, Never>?

    /// Once it has come to rest: a drag passes every height on its way.
    private func measureHalf() {
        measuring?.cancel()
        guard detent == .medium, let sheetTop else { return }
        let height = (windowSize.height - sheetTop).rounded()
        guard height > windowSize.height * 0.4, height < windowSize.height * 0.7, height != halfHeight else { return }
        measuring = Task {
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled, detent == .medium { halfHeight = height }
        }
    }
    /// The system has moved the bars into a column at the side (the Duo's cover, and wide open).
    /// Go's rest depends on it, and a fold can report it after the new window size.
    var hasSideBar = false {
        didSet { if hasSideBar != oldValue { normalise() } }
    }

    /// The bars are in a column beside a phone-width window (the Duo's cover), so a bar
    /// this app hides leaves that column empty.
    var barIsBeside: Bool { hasSideBar && foldX == nil && windowSize.width < 500 }
    /// Put away on the Duo's cover: the column beside the bar has room for its first button alone,
    /// so a page's others wait for a taller rest rather than show cut at the card's foot.
    var columnHoldsOneButton: Bool { barIsBeside && detent == Self.low }
    /// Too short to stack much above a list: under 700 pt (the Duo's cover and wide open).
    var isShort: Bool { windowSize.height < 700 }
    /// The sheet's half-height rest is shallow: on a short window, or turned tall on a Duo, where
    /// it stops at the fold with the map above. A page leads with less there.
    var sheetIsShallow: Bool { isShort || foldY != nil }
    /// Under 400 pt between the safe-area edges (about 382 on the Duo's cover, 390 on a 13 Pro):
    /// a row keeps its line and times whole and lets names give way.
    var isNarrow: Bool { windowSize.width - safeArea.leading - safeArea.trailing < 400 }
    /// Nothing of the system's above the content (the cover has no status bar), so what
    /// sits at the top needs its own margin.
    var hasNoTopInset: Bool { safeArea.top < 1 }

    /// The shortest stop of the sheet on most phones: enough for a search field or Go.
    static let compactHeight: CGFloat = 210
    static let compact = PresentationDetent.height(compactHeight)
    /// A lower rest on a short window, as Apple's Maps has: the top row alone, and the map above it.
    static let lowHeight: CGFloat = 88
    static let low = PresentationDetent.height(lowHeight)

    /// The pane's full height, wide open on a Duo. Not `.large`: the system dims what is
    /// behind a sheet at its largest rest, and the map beside the pane has to stay lit.
    static let paneFull = PresentationDetent.fraction(0.985)
    /// As tall as the sheet goes here.
    var fullRest: PresentationDetent { foldX != nil ? Self.paneFull : .large }

    /// Go's own rest, where arrival, the step's button, the next ride and "Find a faster way" show
    /// whole over the map: on a phone 330 pt, or 40% of a short phone (267 pt on an SE, where 330
    /// would sit on the half rest and leave two rests the same height); on the Duo's cover, where
    /// the bars take a column and the map needs what height is left, 210 pt; turned tall on a Duo
    /// about a third of the window.
    var goRest: PresentationDetent {
        if foldY != nil { return .height(goTallHeight) }
        return barIsBeside ? Self.compact : .height(goPhoneHeight)
    }
    var goPhoneHeight: CGFloat { min(Self.goPhoneMax, (windowSize.height * 0.4).rounded()) }
    private var goTallHeight: CGFloat { (windowSize.height / 3 - safeArea.bottom).rounded() }
    static let goPhoneMax: CGFloat = 330

    /// How tall the sheet stands over the map at a rest drawn to a height; nil for half and full.
    var restHeight: CGFloat? {
        switch detent {
        case Self.low: Self.lowHeight
        case Self.compact: Self.compactHeight
        case .height(goPhoneHeight): goPhoneHeight
        case goRest: goTallHeight
        default: nil
        }
    }

    /// Where the sheet can rest: few, each with a job.
    var detents: Set<PresentationDetent> {
        if foldX != nil {
            // Wide open the pane is up or put away: a shorter pane beside the map shows less of
            // the list and no more of the map. A page that holds little keeps its own height.
            var rests: Set<PresentationDetent> = [Self.low, Self.paneFull]
            if let pageWideRest { rests.insert(pageWideRest) }
            return rests
        }
        if inTablePose { return [Self.compact, tableRest, .large] }
        // During Go the shortest rest is Go's own, never the bar.
        if trip != nil { return [goRest, .medium, .large] }
        // On a short window the bar, half and full; the 210 pt rest repeated half there.
        return isShort ? [Self.low, .medium, .large] : [Self.compact, .medium, .large]
    }

    /// Back in Go on a trip Polaris was closed during: its journey page, at Go's rest.
    func resume(_ trip: LiveTrip) {
        self.trip = trip
        path = [.journey(trip.journey, trip.query)]
        settle(goRest)
    }

    func endTrip() {
        trip?.stop()
        trip = nil
        settle(.medium)
    }

    /// A page asking for its usual rest. Wide open the pane keeps its full height (the map
    /// is beside it, not behind), and the rest asked for is kept for when the phone folds.
    /// `wide` is the page's rest wide open on a Duo, when it is shorter than the full pane.
    func settle(_ rest: PresentationDetent, wide: PresentationDetent? = nil) {
        pageWideRest = wide
        if inTablePose {
            flatDetent = rest
        } else if foldX != nil {
            foldedDetent = rest
            detent = wide ?? Self.paneFull
        } else {
            detent = rest
        }
        normalise()
    }

    /// A page that doesn't ask for a rest on a phone (Home), coming on screen: wide open it
    /// gets the full pane back from a page that had a shorter one.
    func pageAppeared() {
        guard pageWideRest != nil else { return }
        pageWideRest = nil
        if foldX != nil, covers.isEmpty, detent != Self.low { detent = Self.paneFull }
    }

    /// The page on top asked for a shorter pane wide open, because it holds little.
    private var pageWideRest: PresentationDetent?

    private func foldChanged() {
        // The sheet put away stays put away through a fold, both ways.
        let putAway = detent == Self.low && covers.isEmpty
        if foldX != nil {
            if foldedDetent == nil { foldedDetent = detent }
            detent = putAway ? Self.low : pageWideRest ?? Self.paneFull
        } else if covers.isEmpty {
            if putAway, isShort, trip == nil {
                foldedDetent = nil
            } else {
                restoreFoldedRest()
            }
        } else {
            // With a page over the pane the sheet stays full height, folded, until that page closes.
            detent = .large
        }
        normalise()
    }

    private func restoreFoldedRest() {
        guard foldX == nil, let rest = foldedDetent else { return }
        detent = rest
        foldedDetent = nil
        normalise()
    }

    /// A rest this shape doesn't have, after a fold, a turn or Go starting or ending: the nearest
    /// one it does. A short rest during Go is Go's own; the bar becomes 210 pt where there is no
    /// bar, and back again where there is; a rest between becomes half, or wide open the full pane.
    private func normalise() {
        let rests = detents
        guard !rests.contains(detent) else { return }
        if trip != nil, rests.contains(goRest), detent != .medium, detent != .large, detent != Self.paneFull {
            detent = goRest
        } else if detent == Self.compact, prefersWholeMap, rests.contains(Self.low) {
            // Put away, turned tall (no bar there, so 210 pt) and back: put away again.
            detent = Self.low
        } else if detent == Self.low {
            detent = rests.contains(Self.compact) ? Self.compact : .medium
        } else if detent == .large || detent == Self.paneFull {
            detent = fullRest
        } else {
            detent = foldX != nil ? Self.paneFull : .medium
        }
    }

    func show(cover: PaneItem) {
        covers.removeAll { $0.id == cover.id }
        covers.append(cover)
        if detent != fullRest {
            if foldedDetent == nil { foldedDetent = detent }
            detent = fullRest
        }
    }

    /// Its page, and any opened from it.
    func hideCover(_ id: String) {
        guard let index = covers.firstIndex(where: { $0.id == id }) else { return }
        covers.removeSubrange(index...)
        if covers.isEmpty { restoreFoldedRest() }
    }

    /// One tap puts the pane away for the whole map, one brings it back.
    func toggleWholeMap() {
        guard foldX != nil else { return }
        picked(isPane ? Self.low : Self.paneFull)
    }

    func show(panel item: PaneItem) { panel = item }

    func hidePanel(_ id: String) {
        if panel?.id == id { panel = nil }
    }

    /// Closed from inside: its Done, Cancel or close button.
    func close(_ id: String) {
        if let closing = panel, closing.id == id {
            panel = nil
            closing.onClose()
        } else if let index = covers.firstIndex(where: { $0.id == id }) {
            let closing = covers[index...].reversed()
            covers.removeSubrange(index...)
            closing.forEach { $0.onClose() }
            if covers.isEmpty { restoreFoldedRest() }
        }
    }
}

/// What the map behind the sheet is showing, set by whichever page is on top.
@MainActor @Observable
final class MapScene {
    enum Content: Equatable {
        case home
        case results([Journey])
        case journey(Journey, destination: Place)
        /// A stop near you, for one line leaving it.
        case stop(Coordinate, name: String, color: RGB?)
        /// A bus stop pressed on the map, showing every live route approaching it.
        case busStop(BusStop)
    }

    /// Central London until the home page decides: a camera on the user's location makes
    /// MapKit ask for location by itself, which must wait for the first-run setup step.
    var position: MapCameraPosition = MapScene.overview
    static let overview = MapCameraPosition.region(MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 51.509, longitude: -0.118), span: MKCoordinateSpan(latitudeDelta: 0.12, longitudeDelta: 0.12)))
    /// False while the setup step is up: the map shows the overview and asks nothing.
    var mayUseLocation = true
    /// Which way the map is turned, so your heading beam can turn against it.
    var cameraHeading: Double = 0
    private(set) var content = Content.home
    /// The leg picked in the itinerary, drawn on top.
    private(set) var focusedLeg: UUID?
    /// The bus line drawn live, if any (Go's own ride wins over this).
    private(set) var busWatch: BusWatch?
    /// The bus a route is going for, by its registration: ringed among the others.
    private(set) var yourBus: String?
    /// The last of those TfL was following: still the one to show when its times drop out.
    private(set) var lastBus: String?
    /// Which of the watched ride's buses you could catch.
    private(set) var busReach: BusReach?
    /// How each bus was last drawn, so a tag beside the road stays put as they move.
    @ObservationIgnored var busMarks: [String: BusRenderState.Mark] = [:]
    /// The buses on show when TfL last answered: the ones to keep there while it doesn't.
    @ObservationIgnored var lastShown: Set<String> = []
    /// The bus stop pressed on the map, showing live buses across its routes.
    private(set) var busStopWatch: BusStopWatch?
    /// Places a search turned up, pinned while the search is a page beside the map.
    private(set) var pins: [Place] = []

    var isJourney: Bool { if case .journey = content { true } else { false } }

    /// The page that shows isn't a route's: which bus it was for, and which you could catch, go with it.
    private func leaveRoute() {
        yourBus = nil
        lastBus = nil
        busReach = nil
        busMarks = [:]
        lastShown = []
    }

    func showHome() {
        // Leaving a pressed bus stop keeps the map where the rider was browsing (like Citymapper)
        // instead of snapping back to their GPS location.
        let keepCamera: Bool = switch content {
        case .busStop, .stop: true
        case .home, .results, .journey: false
        }
        content = .home
        leaveRoute()
        focusedLeg = nil
        busWatch = nil
        busStopWatch = nil
        lastFrame = nil
        if !keepCamera {
            withAnimation(.smooth) { position = mayUseLocation ? .userLocation(fallback: .automatic) : Self.overview }
        }
    }

    func showResults(_ journeys: [Journey]) {
        let top = Array(journeys.prefix(4))
        leaveRoute()
        busWatch = nil
        busStopWatch = nil
        guard content != .results(top) else { return }
        content = .results(top)
        frame(top.flatMap { $0.legs.flatMap(\.path) })
    }

    func showJourney(_ journey: Journey, to destination: Place) {
        // Back from one of its own pages (its departures): the map stays as it was, buses and all.
        if case .journey(let shown, _) = content, shown.id == journey.id, busStopWatch == nil {
            if let routeFrame { frame(routeFrame, withBus: holdsBus) }
            return
        }
        content = .journey(journey, destination: destination)
        leaveRoute()
        focusedLeg = nil
        busWatch = nil
        busStopWatch = nil
        let route = journey.legs.flatMap(\.path)
        routeFrame = route
        holdsBus = true
        frame(route, withBus: true)
    }

    /// What a route's page last put in view: all of it, or the leg picked out.
    private var routeFrame: [Coordinate]?
    /// A stop's departures are open: close enough in for every bus to say when it's due.
    private(set) var isAtStop = false
    /// Whether that view has room for the bus you're waiting for: not when a train or a walk is picked out.
    private var holdsBus = false

    func focus(_ leg: Leg, extraBusLines: [Leg.AlternativeLine] = []) {
        focusedLeg = leg.id
        busStopWatch = nil
        // Picking out a walk or a train leaves the buses you're waiting for on the map.
        if let watch = BusWatch(leg: leg, extraLines: extraBusLines) { busWatch = watch }
        routeFrame = leg.path
        holdsBus = leg.mode == .bus
        frame(leg.path, withBus: holdsBus)
    }

    /// The bus ride a route's page is following, the bus it's going for, and which others you could
    /// catch. The camera stays put.
    func watch(_ watch: BusWatch?, yours: String?, reach: BusReach?) {
        guard isJourney, busStopWatch == nil else { return }
        if watch.map({ busWatch?.samePrimary(as: $0) != true }) ?? true { lastBus = nil }
        if busWatch != watch { busWatch = watch }
        if yourBus != yours { yourBus = yours }
        if let yours, lastBus != yours { lastBus = yours }
        if busReach != reach { busReach = reach }
    }

    /// Your bus is on the map: a route's page widens to take it in, unless you've moved the map or
    /// the bus is so far off that your own route would shrink to fit it. Those you could get on
    /// `sooner` come in on the same terms.
    func takeIn(bus: Coordinate, sooner: [Coordinate] = []) {
        guard isJourney, busStopWatch == nil, !movedByYou, let frame = busFrame else { return }
        let own = Self.rect(frame.coordinates)
        // A lone stop has no size of its own: a bus within a mile or so is worth the zoom.
        let limit = max(max(own.width, own.height) * 1.6, 2000 * MKMapPointsPerMeterAtLatitude(bus.latitude))
        let shown = ([bus] + sooner).reduce(into: frame.coordinates) { shown, bus in
            let both = Self.rect(shown + [bus])
            if max(both.width, both.height) <= limit { shown.append(bus) }
        }
        guard shown.count > frame.coordinates.count else { return }
        let atStop = isAtStop
        self.frame(shown, margin: frame.margin)
        (busFrame, isAtStop) = (frame, atStop)
    }

    /// What's framed on a route's page or its departures, before your bus is added to it.
    private var busFrame: (coordinates: [Coordinate], margin: Double)?
    /// Goes up when a view your bus belongs in is framed: time to add it again.
    private(set) var busFrames = 0

    private func frame(_ coordinates: [Coordinate], margin: Double = 250, withBus: Bool) {
        frame(coordinates, margin: margin)
        guard withBus else { return }
        busFrame = lastFrame
        busFrames += 1
    }

    /// A ride's boarding stop, with its buses coming in. Which buses is up to the page (`watch`).
    func showBoarding(_ leg: Leg) {
        busStopWatch = nil
        if leg.mode == .bus { focusedLeg = leg.id }
        guard let start = leg.start else { return }
        frame([start], margin: 300 * MKMapPointsPerMeterAtLatitude(start.latitude), withBus: leg.mode == .bus)
        isAtStop = true
    }

    /// A stop near you and one line leaving it, live where it's a London bus.
    func showStop(_ line: NearbyLine) {
        content = .stop(line.stopCoordinate, name: line.stopName, color: line.lineColor)
        leaveRoute()
        focusedLeg = nil
        busStopWatch = nil
        busWatch = BusWatch(nearby: line)
        frame([line.stopCoordinate], metres: busWatch == nil ? 300 : 550)
    }

    /// A bus stop pressed on the map: clears surrounding stops so the pressed stop, its approach
    /// corridors, and live moving buses stay unobstructed.
    func showBusStop(_ stop: BusStop, selectedLine: String? = nil) {
        content = .busStop(stop)
        leaveRoute()
        focusedLeg = nil
        busWatch = nil
        busStopWatch = BusStopWatch(stop: stop, selectedLineID: selectedLine)
        frame([stop.coordinate], metres: 180)
    }

    /// Filters the open bus stop to one line (or nil for all lines) without resetting the map framing.
    func selectBusStopLine(_ lineID: String?) {
        guard var current = busStopWatch else { return }
        current.selectedLineID = lineID
        busStopWatch = current
    }

    /// Gently zooms in to street scale (~900 m across) when the user turns bus stops on while
    /// zoomed far out, so surrounding stops appear immediately.
    func zoomToStreet(around center: Coordinate) {
        frame([center], metres: 450)
    }

    /// Follow you, turning with you while walking, or north-up while riding/waiting so a turning
    /// bus or train doesn't spin the map. Until there's a fix, sit close over `near`.
    func follow(near: Coordinate? = nil, followsHeading: Bool = true) {
        lastFrame = nil
        followAskedAt = .now
        followRetries = 0
        followUsesHeading = followsHeading
        movedByYou = false
        applyFollow(near: near)
    }

    /// Unified trip-aware camera policy used across Go start, resume, sheet reappear, and step/phase
    /// transitions: walking follows heading, riding/waiting stays north-up (or frames your estimated
    /// dot + alighting stop underground), waiting for a live bus keeps it in view, and arriving
    /// frames the destination.
    func follow(trip: LiveTrip) {
        if trip.abandoned || trip.phase == .arrived {
            frame([trip.leg.end ?? trip.query.destination.coordinate], margin: 220)
            return
        }
        switch trip.phase {
        case .arrived:
            frame([trip.leg.end ?? trip.query.destination.coordinate], margin: 220)
        case .riding:
            if let estimate = trip.estimatedPosition, trip.trustedPosition == nil {
                let targets = [estimate, trip.leg.end].compactMap { $0 }
                frame(targets, margin: 400)
            } else {
                follow(near: trip.leg.start, followsHeading: false)
            }
        case .waiting:
            if !comingBuses.isEmpty, let stop = trip.leg.start {
                frame([stop] + comingBuses, metres: 120)
            } else {
                follow(near: trip.leg.start, followsHeading: false)
            }
        case .changing, .upcoming:
            follow(near: trip.leg.start, followsHeading: false)
        case .walking:
            follow(near: trip.leg.start, followsHeading: true)
        }
    }

    /// Your bus on its way to the stop you're waiting at, and any before it, where they were when last framed.
    @ObservationIgnored private var comingBuses: [Coordinate] = []

    /// Waiting at a stop, the map holds you, the bus you're waiting for and any you could get on
    /// first, and closes in as they come; without one it goes back to you. Moved by you, it stays
    /// where you put it.
    func keepInView(comingBuses buses: [Coordinate], for trip: LiveTrip) {
        guard !buses.isEmpty || !comingBuses.isEmpty else { return }
        comingBuses = buses
        if trip.phase == .waiting, !movedByYou { follow(trip: trip) }
    }

    /// How far off a bus is, in steps that halve: the map closes in once a step, not with every
    /// move it makes. Nil too far off to be worth leaving your street for.
    nonisolated static func step(away metres: Double) -> Int? {
        guard metres <= 3_200 else { return nil }
        return Int(log2(max(metres, 200) / 200).rounded(.up))
    }

    /// Re-follows when the map dropped it within moments of being asked, which
    /// is layout settling rather than you panning.
    func resumeFollowingIfJustAsked(near: Coordinate?) {
        guard let asked = followAskedAt, Date.now.timeIntervalSince(asked) < 3, followRetries < 4 else { return }
        followRetries += 1
        movedByYou = false
        applyFollow(near: near)
    }

    private var followAskedAt: Date?
    private var followRetries = 0
    private var followUsesHeading = true

    private func applyFollow(near: Coordinate?) {
        // Setting a position equal to the current one does nothing, so a second
        // call (once the first fix arrives) would be lost; alternate the fallback.
        followNudge.toggle()
        let fallback: MapCameraPosition = near.map {
            .camera(MapCamera(centerCoordinate: $0.clLocation, distance: followNudge ? 900 : 901))
        } ?? .automatic
        withAnimation(.smooth) {
            position = .userLocation(followsHeading: Self.headingAvailable && followUsesHeading, fallback: fallback)
        }
    }

    private var followNudge = false

    /// The simulator has no compass, and asking to follow a heading there means
    /// not following at all.
    #if targetEnvironment(simulator)
    private static let headingAvailable = false
    #else
    private static let headingAvailable = true
    #endif

    func showPins(_ places: [Place]) {
        pins = places
        frame(places.map(\.coordinate), margin: 400)
    }

    func clearPins() { pins = [] }

    /// With this many metres round them: `margin` is in the map's own points, nearly eleven to a
    /// metre in London.
    func frame(_ coordinates: [Coordinate], metres: Double) {
        guard let first = coordinates.first else { return }
        frame(coordinates, margin: metres * MKMapPointsPerMeterAtLatitude(first.latitude))
    }

    func frame(_ coordinates: [Coordinate], margin: Double = 250) {
        guard !coordinates.isEmpty else { return }
        followAskedAt = nil
        isAtStop = false
        lastFrame = (coordinates, margin)
        busFrame = nil
        movedByYou = false
        applyFrame()
    }

    /// The share of the map's width its buttons take down the trailing side, where that is
    /// enough to hide the end of a route (a map under 400 pt wide). Set by the map.
    var buttonLane: Double = 0

    /// The share of what's showing of the map that its maker's logo and Legal link take along the bottom:
    /// a bus framed at the edge isn't drawn over them. Set by the map.
    private var creditLane: Double = 0

    func setCreditLane(_ share: Double) { creditLane = share }

    /// What was framed last, to frame again when the window changes shape.
    private var lastFrame: (coordinates: [Coordinate], margin: Double)?
    /// You have panned or zoomed since: a fold or a turn keeps your view then.
    private var movedByYou = false
    private var shapeChangedAt = Date.distantPast
    private var frameNudge = false

    /// A fold, a turn, a new rest for the sheet or a panel on the map: MapKit keeps the old centre
    /// and zoom, which can leave a route off the edge or under the sheet. Frame it again once
    /// the layout has settled; a move MapKit reports meanwhile is the layout, not you.
    func windowChangedShape() {
        shapeChangedAt = .now
    }

    func reframeAfterShapeChange() {
        guard lastFrame != nil, !movedByYou else { return }
        applyFrame()
    }

    func setButtonLane(_ share: Double) {
        guard abs(share - buttonLane) > 0.001 else { return }
        buttonLane = share
    }

    /// The map reports a move by you; a resize settling within moments of a fold reads the same.
    func positionedByUser() {
        if Date.now.timeIntervalSince(shapeChangedAt) > 1.5 { movedByYou = true }
    }

    private static func rect(_ coordinates: [Coordinate]) -> MKMapRect {
        coordinates.reduce(MKMapRect.null) { rect, c in
            rect.union(MKMapRect(origin: MKMapPoint(c.clLocation), size: MKMapSize(width: 1, height: 1)))
        }
    }

    private func applyFrame() {
        guard let (coordinates, margin) = lastFrame else { return }
        let rect = Self.rect(coordinates)
        // A margin round the route, and a floor so a short walk isn't street-level. Setting
        // the same position again does nothing, so a reframe changes it by a hair.
        frameNudge.toggle()
        let pad = (max(rect.width, rect.height) * 0.24 + margin) * (frameNudge ? 1 : 1.0001)
        var framed = rect.insetBy(dx: -pad, dy: -pad)
        // Keep the route out from under the map's buttons on a narrow map.
        if buttonLane > 0 { framed.size.width += framed.width * buttonLane / (1 - buttonLane) }
        if creditLane > 0 { framed.size.height += framed.height * creditLane / (1 - creditLane) }
        withAnimation(.smooth) { position = .rect(framed) }
    }
}
