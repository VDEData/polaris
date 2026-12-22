import MapKit
import SwiftUI

/// The one map behind every page: nearby stops at home, the candidate routes
/// while comparing, one journey in detail, and you, moving, during Go.
struct MapCanvas: View {
    @Environment(MapScene.self) private var scene
    @Environment(Router.self) private var router
    @Environment(DepartureStore.self) private var departures
    @Environment(LocationService.self) private var location
    @Environment(LiveBusStore.self) private var buses
    @Environment(BusStopStore.self) private var busStops
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    @State private var mapSize = CGSize(width: 440, height: 800)
    /// How far down the map starts to show: under the status bar, or Go's banner.
    @State private var mapTop: CGFloat = 0
    @State private var buttonsRect = CGRect.zero
    /// How many times the sheet and the window have settled into a new shape.
    @State private var settled = 0
    /// The map is turned away from north, so the compass shows in place of 3D.
    @State private var isTurned = false
    /// Last settled visible map region (exact uncovered area via MapProxy), driving
    /// Citymapper-style bus stop discovery & decluttering.
    @State private var visibleRegion: BusStopVisibility.VisibleRegion?
    /// Raw MapKit region from the last camera callback, used as fallback before MapProxy mounts.
    @State private var rawMapRegion: MKCoordinateRegion?
    /// Bus stop IDs shown on the previous camera settle so panning doesn't flicker between neighbours.
    @State private var lastShownStopIDs: Set<String> = []
    /// In-flight lookup when the rider taps a Journey boarding/alighting bus stop pin.
    @State private var journeyLookupTask: Task<Void, Never>?
    @State private var resolvingJourneyStopKey: String?
    @State private var journeyStopNotice: String?
    /// The map's own buttons live outside it, in the lane under the clock.
    @Namespace private var mapScope

    /// Go's ride wins over whatever the page asked to show.
    private var busWatch: BusWatch? { router.trip?.busWatch ?? scene.busWatch }
    /// A pressed bus stop's multi-route watch, active whenever Go isn't overriding the map.
    private var busStopWatch: BusStopWatch? { router.trip == nil ? scene.busStopWatch : nil }
    /// Pages where viewport bus stops can show (kept clear while watching live buses on a pressed
    /// stop, during route comparison, or during Go guidance so moving bus badges stay unobstructed).
    private var allowsBusStopLayer: Bool {
        guard router.trip == nil, scene.pins.isEmpty else { return false }
        switch scene.content {
        case .home: return true
        case .journey: return busWatch == nil
        case .results, .busStop, .stop: return false
        }
    }

    var body: some View {
        @Bindable var scene = scene
        MapReader { proxy in
        Map(position: $scene.position, scope: mapScope) {
            // Annotations don't inherit the environment; passing the objects (not their
            // values) keeps the compass and the map turning from redrawing everything.
            // Only once allowed: MapKit asks for location itself when it has a user annotation.
            if location.isAuthorized {
                UserAnnotation { LocationDot().environment(location).environment(scene) }
            }
            if let start = router.trip?.journey.legs.first?.start {
                Annotation("", coordinate: start.clLocation) { SetOutRing(start: start, location: location) }
            }
            if let trip = router.trip { TripEstimateLayer(trip: trip) }
            if case .home = scene.content, scene.pins.isEmpty { nearbyTransitStops }
            if allowsBusStopLayer { mapBusStops }
            ForEach(scene.pins) { place in
                Marker(place.name, coordinate: place.coordinate.clLocation).tint(Theme.tint)
            }
            if case .stop(let coordinate, let name, let color) = scene.content {
                Annotation(StopName.short(name), coordinate: coordinate.clLocation) { StopDot(color: color) }
            }
            if case .busStop(let stop) = scene.content {
                Annotation(stop.name, coordinate: stop.coordinate.clLocation) {
                    BusStopPin(stop: stop, showLetter: true, isSelected: true, quiet: false) {
                        scene.frame([stop.coordinate], margin: 180 * MKMapPointsPerMeterAtLatitude(stop.coordinate.latitude))
                    }
                }
                .annotationTitles(.visible)
            }
            if busWatch != nil || busStopWatch != nil {
                // The road your bus comes in by. With the whole route in view and no bus of yours on
                // the road yet it's a smudge beside the stop.
                if router.trip != nil || !scene.isJourney || scene.isAtStop || scene.yourBus != nil {
                    LiveBusRoutesLayer(render: buses.render)
                }
                TripBusMarkersLayer(
                    trip: router.trip,
                    render: buses.render,
                    selected: buses.selectedVehicleID,
                    allowAmbientPulse: router.trip == nil && busStopWatch != nil,
                    isRoute: router.trip != nil || scene.isJourney,
                    region: visibleRegion,
                    place: { proxy.convert($0.clLocation, to: .global) },
                    view: shownRect,
                    covered: [buttonsRect, creditRect],
                    location: location,
                    scene: scene,
                    onSelectBus: selectBus
                )
            }
            if case .results(let journeys) = scene.content {
                ForEach(Array(journeys.enumerated().reversed()), id: \.element.id) { index, journey in
                    JourneyLines(journey: journey, dimmed: index > 0, onImagery: onImagery)
                }
            }
            if case .journey(let shown, let destination) = scene.content {
                // During Go, the trip's own journey: after a switch, the new way.
                let journey = router.trip?.journey.id == shown.id ? router.trip!.journey : shown
                JourneyLines(journey: journey, dimmed: false, walkOverride: router.trip?.walk?.path,
                             activeLeg: router.trip.map { $0.leg.id } ?? scene.focusedLeg, onImagery: onImagery)
                JourneyStops(journey: journey, destination: destination, inTrip: router.trip != nil,
                             unnamed: scene.isAtStop || scene.yourBus == nil ? nil : busWatch?.from,
                             resolvingKey: resolvingJourneyStopKey, onTapBusStop: tapJourneyBusStop)
                // A faster way on offer, edged in blue over the current one, to see where it goes.
                if let offer = router.trip?.offer {
                    JourneyLines(journey: offer.journey, dimmed: false, casing: Theme.tint, onImagery: onImagery)
                }
            }
        }
        .mapStyle(mapStyle)
        .mapControls { MapScaleView() }
        // Frame routes in the part of the map the sheet leaves showing: above it, or,
        // wide open on a Duo, the half beside it.
        .safeAreaPadding(.bottom, bottomInset)
        .safeAreaPadding(.leading, leadingInset)
        .overlay(alignment: .topTrailing) {
            MapButtons(scope: mapScope, isTurned: isTurned, showsBusStopsToggle: allowsBusStopLayer,
                       busStopsZoomedOut: busStopsZoomedOut, onToggleBusStops: toggleBusStops,
                       onShowFullRoute: showTripOverview, onRefollowTrip: refollowTrip,
                       onFrame: { buttonsRect = $0 })
        }
        .overlay(alignment: .top) {
            if let notice = journeyStopNotice {
                Text(notice)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: .capsule)
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                    .padding(.leading, leadingInset)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .accessibilityAddTraits(.isStaticText)
            }
        }
        .animation(.snappy(duration: 0.2), value: journeyStopNotice)
        .onChange(of: scene.content) { _, _ in
            journeyLookupTask?.cancel()
            resolvingJourneyStopKey = nil
            journeyStopNotice = nil
        }
        .mapScope(mapScope)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { mapSize = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { mapTop = $0 }
        .onMapCameraChange(frequency: .continuous) { context in
            scene.cameraHeading = context.camera.heading
            // Only when it flips: the map's body doesn't follow the heading itself.
            let turned = Self.isTurned(context.camera.heading)
            if turned != isTurned { isTurned = turned }
            if visibleRegion == nil {
                rawMapRegion = context.region
                visibleRegion = uncoveredRegion(using: proxy, fallback: context.region)
            }
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            rawMapRegion = context.region
            let next = uncoveredRegion(using: proxy, fallback: context.region)
            if let current = visibleRegion {
                let kept = busStops.visibleStops(in: current, enabled: settings.showBusStops,
                                                 previouslyShownIDs: lastShownStopIDs,
                                                 nearbyFallback: departures.nearby?.value ?? []).stops
                lastShownStopIDs = Set(kept.map(\.id))
            }
            visibleRegion = next
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { location.startHeading() } else { location.stopHeading() }
        }
        // The sheet shrinking and the banner arriving as Go starts reach MapKit as
        // if you'd moved the map, which ends following; take it back while that settles.
        .onChange(of: scene.position.positionedByUser) { _, byUser in
            guard byUser else { return }
            scene.positionedByUser()
            if let trip = router.trip { scene.resumeFollowingIfJustAsked(near: trip.leg.start) }
        }
        // A fold, a turn, a new rest for the sheet or a panel on the map half: frame what was on
        // show again in the part of the map left showing, unless you've moved the map yourself,
        // once the sheet and its insets have settled. MapKit keeps its old centre otherwise, and
        // after a rest change the route could end up a town away.
        .onChange(of: visibleArea) {
            scene.windowChangedShape()
            if let raw = rawMapRegion { visibleRegion = uncoveredRegion(using: proxy, fallback: raw) }
        }
        .onChange(of: (mapSize.height - bottomInset).rounded(), initial: true) { _, height in
            // MapKit's logo and Legal link, along the bottom of what's showing, and a bus's minutes,
            // which hang under it.
            scene.setCreditLane(height > 120 ? 44 / height : 0)
        }
        .onChange(of: ButtonLane(width: mapWidth, isPane: router.isPane), initial: true) { _, lane in
            // On a phone, and on the cover, the map's buttons run down the trailing side, about
            // 56 pt, kept clear when framing. Wide open they're off the map's half.
            scene.setButtonLane(!lane.isPane && lane.width < 500 && lane.width > 0 ? 56 / lane.width : 0)
        }
        .task(id: visibleArea) {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            scene.reframeAfterShapeChange()
            settled += 1
        }
        // The region is read here, not in the task: MapKit answers from what SwiftUI has drawn, and
        // asked between updates, with the camera just moved, it can stop the app.
        .onChange(of: settled) {
            if let raw = rawMapRegion { visibleRegion = uncoveredRegion(using: proxy, fallback: raw) }
        }
        // Fetch TfL bus stops for whichever part of London the map settles on.
        .task(id: StopFetchTask(region: visibleRegion, enabled: settings.showBusStops && allowsBusStopLayer, active: scenePhase == .active)) {
            guard let region = visibleRegion, settings.showBusStops, allowsBusStopLayer, scenePhase == .active else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await busStops.loadIfNeeded(for: region, appKey: settings.tflKey)
        }
        // Live buses for whichever line or pressed bus stop is on show, while the app is open;
        // the task ends (and with it the 30-second refresh & smooth motion) when the map moves on.
        .task(id: BusTask(watch: busWatch, stopWatch: busStopWatch, drawsFullRoute: !scene.isJourney, isGoMode: router.trip != nil, active: scenePhase == .active)) {
            guard busWatch != nil || busStopWatch != nil else {
                buses.clear()
                return
            }
            guard scenePhase == .active else { return }
            if let busWatch {
                await buses.run(busWatch, drawsFullRoute: !scene.isJourney, isGoMode: router.trip != nil, appKey: settings.tflKey)
            } else if let busStopWatch {
                await buses.runStop(busStopWatch, appKey: settings.tflKey)
            }
        }
        .background { YourBusCamera(render: buses.render, scene: scene) }
        // Stood half-open on a table, the map has only the upright half: centre you in it again.
        .onChange(of: router.inTablePose) {
            if let trip = router.trip { updateCamera(for: trip) }
        }
        .background { TripCamera(trip: router.trip, render: buses.render, scene: scene, onYours: { buses.yours = $0 }) }
        }
    }

    private func updateCamera(for trip: LiveTrip) {
        scene.follow(trip: trip)
    }

    private func showTripOverview() {
        guard let trip = router.trip else { return }
        scene.frame(trip.journey.legs.flatMap(\.path), margin: 280)
    }

    private func refollowTrip() {
        guard let trip = router.trip else { return }
        updateCamera(for: trip)
    }

    private var busStopsZoomedOut: Bool {
        guard let region = visibleRegion else { return false }
        return region.metersPerPoint > BusStopVisibility.maxAutoMetersPerPoint
    }

    private func toggleBusStops() {
        // Already enabled, but hidden because the map is zoomed out to city scale: zoom in to
        // street scale right away instead of turning the invisible layer off.
        if settings.showBusStops, busStopsZoomedOut, let region = visibleRegion {
            scene.zoomToStreet(around: region.center)
            return
        }
        let turningOn = !settings.showBusStops
        settings.showBusStops = turningOn
        if turningOn, let region = visibleRegion, region.metersPerPoint > BusStopVisibility.maxAutoMetersPerPoint {
            scene.zoomToStreet(around: region.center)
        }
    }

    private func openBusStop(_ stop: BusStop, initialLine: String? = nil) {
        busStops.register(stop)
        if case .busStop = router.path.last {
            router.path[router.path.count - 1] = .busStop(stop, initialLine: initialLine)
        } else {
            router.path.append(.busStop(stop, initialLine: initialLine))
        }
    }

    private func tapJourneyBusStop(leg: Leg, coordinate: Coordinate, name: String, isBoarding: Bool) {
        guard router.trip == nil, case .journey(let shown, _) = scene.content else { return }
        let journeyID = shown.id
        let key = JourneyStops.stopKey(leg: leg, isBoarding: isBoarding)
        journeyLookupTask?.cancel()
        journeyStopNotice = nil
        resolvingJourneyStopKey = key
        let lineHint = isBoarding ? leg.line : nil
        journeyLookupTask = Task {
            let resolved = await busStops.resolveStop(near: coordinate, name: name, lineHint: leg.line, appKey: settings.tflKey)
            guard !Task.isCancelled else { return }
            if resolvingJourneyStopKey == key { resolvingJourneyStopKey = nil }
            guard router.trip == nil,
                  case .journey(let current, _) = scene.content,
                  current.id == journeyID else { return }
            if let resolved {
                openBusStop(resolved, initialLine: lineHint.flatMap(TfLBuses.lineID))
            } else if isBoarding {
                // Outside London or offline: still focus the journey's bus leg on the map.
                scene.focus(leg)
                router.settle(.medium)
            } else {
                journeyStopNotice = "Live buses aren't available for this stop"
                try? await Task.sleep(for: .seconds(2.5))
                if !Task.isCancelled { journeyStopNotice = nil }
            }
        }
    }

    private func selectBus(_ bus: BusRenderState.Bus) {
        buses.selectedVehicleID = bus.id
        // During Go, keep MapKit following the user rather than stealing the camera.
        guard router.trip == nil else { return }
        let anchor: Coordinate? = switch scene.content {
        case .busStop(let stop): stop.coordinate
        case .stop(let coordinate, _, _): coordinate
        case .journey: busWatch?.from
        default: nil
        }
        if let anchor {
            scene.frame([anchor, bus.coordinate], margin: 1_500)
        } else {
            scene.frame([bus.coordinate], margin: 1_500)
        }
    }

    /// Reads the exact geographic bounds and screen-point dimensions of the uncovered part of the
    /// map (clear of the leading Duo pane or bottom sheet) from MapKit's projection in `.global` space.
    private func uncoveredRegion(using proxy: MapProxy, fallback mk: MKCoordinateRegion) -> BusStopVisibility.VisibleRegion {
        let width = max(1, router.windowSize.width)
        let height = max(1, router.windowSize.height)
        let minX = min(max(0, leadingInset), width * 0.8)
        let maxX = max(minX + 1, width)
        let minY: CGFloat = 0
        let maxY = max(1, height - min(max(0, bottomInset), height * 0.8))
        let visibleWidthPt = Double(maxX - minX)
        let visibleHeightPt = Double(maxY - minY)
        let points = [
            CGPoint(x: minX, y: minY),
            CGPoint(x: maxX, y: minY),
            CGPoint(x: minX, y: maxY),
            CGPoint(x: maxX, y: maxY),
        ]
        let corners = points.compactMap { proxy.convert($0, from: .global) }
        let centerPoint = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
        if corners.count == 4, let center = proxy.convert(centerPoint, from: .global) {
            let lats = corners.map(\.latitude)
            let lons = corners.map(\.longitude)
            let latDelta = max(0.0005, (lats.max() ?? center.latitude) - (lats.min() ?? center.latitude))
            let lonDelta = max(0.0005, (lons.max() ?? center.longitude) - (lons.min() ?? center.longitude))
            return BusStopVisibility.VisibleRegion(center: Coordinate(center), latDelta: latDelta, lonDelta: lonDelta,
                                                   widthPoints: visibleWidthPt, heightPoints: visibleHeightPt)
        }
        return BusStopVisibility.VisibleRegion(
            center: Coordinate(mk.center),
            latDelta: mk.span.latitudeDelta,
            lonDelta: mk.span.longitudeDelta,
            widthPoints: visibleWidthPt,
            heightPoints: visibleHeightPt
        )
    }

    private var onImagery: Bool { settings.mapStyle == .satellite }

    /// Home and a stop near you get the full-colour map with its places, as Maps opens; routes
    /// and Go get it muted to the transport, so the lines stand out. On satellite the imagery
    /// can't be muted, so the places are the part that thins: only transport with a route up.
    private var mapStyle: MapStyle {
        let showingRoutes: Bool = switch scene.content {
        case .results, .journey: true
        case .home, .stop, .busStop: false
        }
        switch (settings.mapStyle, showingRoutes) {
        case (.standard, true):
            return .standard(elevation: .realistic, emphasis: .muted, pointsOfInterest: .including([.publicTransport]), showsTraffic: false)
        case (.standard, false):
            return .standard(elevation: .realistic, showsTraffic: false)
        case (.satellite, true):
            return .hybrid(elevation: .realistic, pointsOfInterest: .including([.publicTransport]), showsTraffic: false)
        case (.satellite, false):
            return .hybrid(elevation: .realistic, showsTraffic: false)
        }
    }

    /// What shows of the map, on the screen: clear of the sheet, Go's banner and the Duo's column.
    private var shownRect: CGRect? {
        let window = router.windowSize
        let (left, right) = (max(leadingInset, router.safeArea.leading), window.width - router.safeArea.trailing)
        // The sheet's height is what it has over the home indicator, whose strip it covers too.
        let bottom = window.height - router.safeArea.bottom - bottomInset
        guard right - left > 80, bottom - mapTop > 80 else { return nil }
        return CGRect(x: left, y: mapTop, width: right - left, height: bottom - mapTop)
    }

    /// MapKit's logo and Legal link, at the foot of that on the leading side (measured on the simulator):
    /// nothing of ours goes over them.
    private var creditRect: CGRect {
        guard let shownRect else { return .zero }
        return CGRect(x: shownRect.minX + 8, y: shownRect.maxY - 28, width: 92, height: 22)
    }

    /// The window and the part of it the sheet, pane or panel leaves for the map.
    private struct VisibleArea: Equatable {
        var window: CGSize
        var bottom: CGFloat
        var leading: CGFloat
    }

    private var visibleArea: VisibleArea {
        VisibleArea(window: router.windowSize, bottom: bottomInset.rounded(), leading: leadingInset)
    }

    private var leadingInset: CGFloat { router.isPane ? router.foldX ?? 0 : 0 }

    /// Turned away from north by more than a hair.
    private static func isTurned(_ heading: Double) -> Bool {
        let heading = (heading.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        return min(heading, 360 - heading) > 1
    }

    private struct ButtonLane: Equatable {
        var width: CGFloat
        var isPane: Bool
    }

    private struct StopFetchTask: Equatable {
        var region: BusStopVisibility.VisibleRegion?
        var enabled: Bool
        var active: Bool
    }

    private struct BusTask: Equatable {
        var watch: BusWatch?
        var stopWatch: BusStopWatch?
        var drawsFullRoute: Bool
        var isGoMode: Bool
        var active: Bool
    }

    /// How wide the map is where routes are framed: the window inside its safe area, less the pane.
    private var mapWidth: CGFloat {
        router.windowSize.width - router.safeArea.leading - router.safeArea.trailing - (router.isPane ? router.foldX ?? 0 : 0)
    }

    private var bottomInset: CGFloat {
        // Half-open on a table during Go: the map has the upright half.
        if router.inTablePose, let foldY = router.foldY { return router.windowSize.height - foldY - router.safeArea.bottom }
        guard router.foldX != nil else { return sheetInset }
        // Wide open: clear of a panel docked on the map half, or of the sheet at its low rest.
        if router.isPane { return router.panel.flatMap { $0.reservesMap ? $0.height + 16 : nil } ?? 0 }
        return Router.lowHeight
    }

    /// The sheet's height, and enough over it that MapKit's logo and Legal link clear its rounded corner.
    private var sheetInset: CGFloat {
        (router.restHeight ?? router.halfHeight ?? mapSize.height * (router.isShort ? 0.58 : 0.49)) + 12
    }

    /// Viewport-driven, Citymapper-style bus stops across the visible map.
    @MapContentBuilder private var mapBusStops: some MapContent {
        if let region = visibleRegion {
            let selection = busStops.visibleStops(
                in: region,
                enabled: settings.showBusStops,
                previouslyShownIDs: lastShownStopIDs,
                nearbyFallback: departures.nearby?.value ?? []
            )
            // On a journey screen, keep surrounding bus stops quieter so the journey's own route
            // and boarding/alighting stops stay primary, hiding duplicates right on top of them.
            let journeyBusCoords: [Coordinate] = {
                if case .journey(let journey, _) = scene.content {
                    return journey.transitLegs.filter { $0.mode == .bus }.flatMap { [$0.start, $0.end].compactMap { $0 } }
                }
                return []
            }()
            let shown = selection.stops.filter { stop in
                !journeyBusCoords.contains { $0.distance(to: stop.coordinate) < 25 }
            }
            ForEach(shown) { stop in
                Annotation(stop.name, coordinate: stop.coordinate.clLocation) {
                    BusStopPin(
                        stop: stop,
                        showLetter: selection.showsLetters,
                        isSelected: false,
                        quiet: scene.isJourney
                    ) {
                        openBusStop(stop)
                    }
                }
                .annotationTitles(.hidden)
            }
        }
    }

    /// Nearby non-bus transit stations (Tube, DLR, Rail, Elizabeth line, Tram) on Home.
    @MapContentBuilder private var nearbyTransitStops: some MapContent {
        let lines = (departures.nearby?.value ?? []).filter { $0.mode != .bus && $0.mode != .coach }
        let stops = Dictionary(grouping: lines, by: \.stopName).compactMap { $0.value.first }
        ForEach(stops) { line in
            Annotation(StopName.short(line.stopName), coordinate: line.stopCoordinate.clLocation) {
                Button { router.path.append(.line(line)) } label: {
                    Image(systemName: line.mode.symbol)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Theme.tint, in: .circle)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                        .padding(8)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(line.stopName), \(line.line)")
            }
            .annotationTitles(.hidden)
        }
    }
}

/// A bus stop marker on the map: London bus red badge with a bus icon, revealing the TfL stop
/// flag letter ("K", "S", "ZA") at street zoom, and growing cleanly when selected.
private struct BusStopPin: View {
    var stop: BusStop
    var showLetter: Bool
    var isSelected: Bool
    var quiet: Bool
    var action: () -> Void

    private static let busRed = Theme.line(LineColors.color(line: nil, mode: .bus))

    var body: some View {
        let letter = (showLetter || isSelected) ? stop.letter : nil
        let size: CGFloat = isSelected ? 30 : quiet ? 18 : 22

        Button(action: action) {
            ZStack {
                if let letter, !quiet {
                    Text(letter)
                        .font(.system(size: isSelected ? 12 : 10, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, letter.count > 1 ? 5 : 0)
                        .frame(minWidth: size, minHeight: size)
                        .background(Self.busRed, in: .capsule)
                        .overlay(Capsule().strokeBorder(isSelected ? Theme.tint : .white, lineWidth: isSelected ? 2.5 : 1.5))
                        .shadow(color: .black.opacity(isSelected ? 0.35 : 0.22), radius: isSelected ? 3 : 1.5, y: 1)
                } else {
                    Image(systemName: "bus.fill")
                        .font(.system(size: isSelected ? 13 : quiet ? 9 : 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: size, height: size)
                        .background(Self.busRed.opacity(quiet ? 0.88 : 1), in: .circle)
                        .overlay(Circle().strokeBorder(isSelected ? Theme.tint : .white, lineWidth: isSelected ? 2.5 : 1.5))
                        .shadow(color: .black.opacity(isSelected ? 0.35 : 0.22), radius: isSelected ? 3 : 1.5, y: 1)
                }
            }
            .padding(isSelected ? 8 : 5)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Shows live buses coming to this stop")
    }

    private var accessibilityLabel: String {
        var parts = [stop.name]
        if let letter = stop.letter { parts.append("Stop \(letter)") }
        if !stop.lines.isEmpty { parts.append("buses \(stop.lines.prefix(4).joined(separator: ", "))") }
        return parts.joined(separator: ", ")
    }
}

/// You on the map: the blue dot, with a beam the way the phone points, as Apple
/// Maps draws it, so coming out of a station you can see which way to start walking.
/// Its own view, so the compass and the map turning redraw only this.
struct LocationDot: View {
    @Environment(LocationService.self) private var location
    @Environment(MapScene.self) private var scene

    var body: some View {
        ZStack {
            if let heading = location.heading {
                // A vaguer compass gets a wider beam.
                HeadingBeam(spread: min(max(heading.accuracy * 2, 40), 110))
                    .fill(RadialGradient(colors: [Theme.here.opacity(0.55), Theme.here.opacity(0)],
                                         center: .center, startRadius: 6, endRadius: 58))
                    .rotationEffect(.degrees(heading.degrees - scene.cameraHeading))
            }
            Circle().fill(.white).frame(width: 22, height: 22).shadow(color: .black.opacity(0.3), radius: 2.5, y: 1)
            Circle().fill(Theme.here).frame(width: 15, height: 15)
        }
        .frame(width: 120, height: 120)
        .allowsHitTesting(false)
        .accessibilityLabel(location.heading.map { "You, facing \(Self.compass($0.degrees))" } ?? "You")
    }

    static func compass(_ degrees: Double) -> String {
        let points = ["north", "north-east", "east", "south-east", "south", "south-west", "west", "north-west"]
        return points[Int(((degrees.truncatingRemainder(dividingBy: 360) + 360 + 22.5) / 45)) % 8]
    }
}

/// Where your ride has probably got to with no fix: a dashed ring, not the solid dot.
struct EstimatedDot: View {
    var body: some View {
        Circle()
            .fill(Theme.here.opacity(0.15))
            .strokeBorder(Theme.here, style: StrokeStyle(lineWidth: 3, dash: [4, 3]))
            .frame(width: 22, height: 22)
            .allowsHitTesting(false)
            .accessibilityLabel("Your ride, about here by the clock")
    }
}

/// Brings your bus into view on a route's page and its departures: when the map first knows where
/// it is, when you pick another, and when the view changes. Draws nothing: the buses move all the
/// time, which the map's own body needn't know.
struct YourBusCamera: View {
    var render: BusRenderState
    var scene: MapScene

    private struct Key: Equatable {
        var bus: String?
        var frames: Int
    }

    var body: some View {
        let bus = scene.isJourney ? render.buses.first { $0.id == scene.yourBus } : nil
        Color.clear
            .onChange(of: Key(bus: bus?.id, frames: scene.busFrames), initial: true) {
                guard let bus else { return }
                // Any you could get on before it come too: they may be on another road.
                let sooner = render.sooner(than: bus, reach: scene.busReach)
                scene.takeIn(bus: bus.coordinate, sooner: sooner.map(\.coordinate))
            }
            .accessibilityHidden(true)
    }
}

/// Underground the phone keeps the platform's fix: where the ride has got to by the clock, drawn
/// hollow so it reads as an estimate, not a fix. A layer of its own, as it moves with every tick
/// of Go, which the route's lines don't need to redraw for.
struct TripEstimateLayer: MapContent {
    var trip: LiveTrip

    var body: some MapContent {
        if let estimate = trip.estimatedPosition {
            Annotation("", coordinate: estimate.clLocation, anchor: .center) { EstimatedDot() }
                .annotationTitles(.hidden)
        }
    }
}

/// The live buses with yours picked out: in Go the one you're on or going for, on a route's page the
/// one it leaves with. Asking which it is depends on every fix, so it's asked here and not in the map's own body.
struct TripBusMarkersLayer: MapContent {
    var trip: LiveTrip?
    var render: BusRenderState
    var selected: String?
    var allowAmbientPulse: Bool
    var isRoute: Bool
    /// The map's part of the world: where things are on the screen changes with it.
    var region: BusStopVisibility.VisibleRegion?
    var place: (Coordinate) -> CGPoint?
    var view: CGRect?
    var covered: [CGRect]
    /// Looked at here, not by the map's own body, which would draw it all again with every fix.
    var location: LocationService
    var scene: MapScene
    var onSelectBus: (BusRenderState.Bus) -> Void

    /// With no word from TfL the board is the timetable's, which can't say which bus: the last it said.
    private var yours: String? {
        if let trip { return trip.markedBusID ?? (render.isStale ? trip.heldBusID : nil) }
        return scene.yourBus ?? (render.isStale ? scene.lastBus : nil)
    }

    var body: some MapContent {
        LiveBusMarkersLayer(render: render, yours: yours, selected: selected, isRoute: isRoute,
                            reach: trip.map(\.busReach) ?? scene.busReach, isAboard: trip?.isOnBus ?? false,
                            allowAmbientPulse: allowAmbientPulse, place: place, view: view, covered: covered,
                            stop: trip.map(\.busWatch?.from) ?? scene.busWatch?.from, you: location.last,
                            scene: scene, onSelectBus: onSelectBus)
    }
}

/// Keeps the camera with the trip during Go. Draws nothing: it looks at where you are, which
/// changes with every fix, so that the map's own body doesn't have to.
struct TripCamera: View {
    var trip: LiveTrip?
    var render: BusRenderState
    var scene: MapScene
    /// Told which bus you're going for, whenever that changes.
    var onYours: (String?) -> Void

    private struct Key: Equatable {
        var legIndex: Int?
        var phase: GoPhase?
        var underground: Bool
    }

    private var key: Key {
        Key(legIndex: trip?.legIndex, phase: trip?.phase,
            underground: trip.map { $0.phase == .riding && $0.trustedPosition == nil } ?? false)
    }

    /// The bus you're at the stop for, and any you could get on before it, and how near they've got.
    private struct Coming: Equatable {
        var buses: [String]
        var step: Int
    }

    private var coming: (key: Coming, at: [Coordinate])? {
        guard let trip, trip.phase == .waiting, let stop = trip.leg.start else { return nil }
        let yours = trip.markedBusID.flatMap { id in render.buses.first { $0.id == id } }
        let near = (render.sooner(than: yours, reach: trip.busReach) + [yours].compactMap { $0 }).compactMap { bus in
            MapScene.step(away: bus.coordinate.distance(to: stop)).map { (bus: bus, step: $0) }
        }
        guard let step = near.map(\.step).max() else { return nil }
        return (Coming(buses: near.map(\.bus.id), step: step), near.map(\.bus.coordinate))
    }

    var body: some View {
        let coming = coming
        Color.clear
            // Go starts before the first fix more often than not; pick you up when it comes.
            .onChange(of: trip?.position != nil) { _, located in
                if located, let trip { scene.follow(trip: trip) }
            }
            // Step, phase, or tunnel GPS changes during Go keep the camera tuned to what you're
            // doing now: walking follows heading, riding stays north-up (or frames your underground
            // estimate), and arriving frames the destination.
            .onChange(of: key) {
                if let trip { scene.follow(trip: trip) }
            }
            .onChange(of: trip.map { $0.markedBusID ?? $0.heldBusID } ?? (scene.yourBus ?? scene.lastBus), initial: true) { onYours($1) }
            .onChange(of: coming?.key, initial: true) {
                if let trip { scene.keepInView(comingBuses: coming?.at ?? [], for: trip) }
            }
            .accessibilityHidden(true)
    }
}

/// Where you set out from, during Go: a ring, as the filled dot is you, and only once you've left it.
private struct SetOutRing: View {
    var start: Coordinate
    var location: LocationService

    var body: some View {
        let isThere = location.last.map { $0.distance(to: start) < 40 } ?? false
        Circle().fill(.white).strokeBorder(Theme.here, lineWidth: 3).frame(width: 14, height: 14)
            .opacity(isThere ? 0 : 1)
            .accessibilityHidden(true)
    }
}

/// A wedge from the centre, pointing up, `spread` degrees wide.
struct HeadingBeam: Shape {
    var spread: Double

    func path(in rect: CGRect) -> Path {
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.move(to: centre)
        path.addArc(center: centre, radius: min(rect.width, rect.height) / 2,
                    startAngle: .degrees(-90 - spread / 2), endAngle: .degrees(-90 + spread / 2), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// A journey's legs: lines in their own colours over a casing, walks dotted.
struct JourneyLines: MapContent {
    var journey: Journey
    var dimmed: Bool
    /// A live walking route that replaces the source's path for the walk you're on.
    var walkOverride: [Coordinate]?
    var activeLeg: UUID?
    /// The edge under each line: the paper's colour, or gold for a faster way on offer.
    var casing: Color = Theme.casing
    /// Drawn over satellite imagery, which is dark whatever the appearance: walks get white
    /// dots ringed in black, as the ink-coloured dots sink into it in light mode.
    var onImagery = false

    var body: some MapContent {
        ForEach(journey.legs) { leg in
            let path = leg.id == activeLeg && !leg.mode.isTransit ? (walkOverride ?? leg.path) : leg.path
            if path.count > 1 {
                if leg.mode.isTransit {
                    MapPolyline(coordinates: path.map(\.clLocation))
                        .stroke(casing.opacity(dimmed ? 0.6 : 1), style: StrokeStyle(lineWidth: dimmed ? 6 : 9, lineCap: .round, lineJoin: .round))
                    MapPolyline(coordinates: path.map(\.clLocation))
                        .stroke(dimmed ? Theme.ink.opacity(0.28) : Theme.line(leg.lineColor),
                                style: StrokeStyle(lineWidth: dimmed ? 3 : 5.5, lineCap: .round, lineJoin: .round))
                } else {
                    let live = leg.id == activeLeg && walkOverride != nil
                    if live {
                        MapPolyline(coordinates: path.map(\.clLocation))
                            .stroke(Theme.here, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                    } else if onImagery {
                        // The same dash at both widths puts each white dot in the middle of a black one.
                        MapPolyline(coordinates: path.map(\.clLocation))
                            .stroke(Color.black.opacity(dimmed ? 0.3 : 0.6), style: Self.walkDots(width: 6))
                        MapPolyline(coordinates: path.map(\.clLocation))
                            .stroke(Color.white.opacity(dimmed ? 0.5 : 0.95), style: Self.walkDots(width: 3.5))
                    } else {
                        MapPolyline(coordinates: path.map(\.clLocation))
                            .stroke(Theme.ink.opacity(dimmed ? 0.3 : 0.65), style: Self.walkDots(width: 3.5))
                    }
                }
            }
        }
    }

    /// Round dots along a walk: a dash too short to see, capped round to a dot the line's width.
    private static func walkDots(width: CGFloat) -> StrokeStyle {
        StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: [0.5, 7])
    }
}

/// Where you board and get off, each a ring in its line's colour as on the page, labelled like an
/// atlas, and the destination's star. Outside Go a bus's stops are tappable, to open live buses there.
struct JourneyStops: MapContent {
    var journey: Journey
    var destination: Place
    var inTrip: Bool = false
    /// With the whole route in view, the stop your bus is coming to: its name would run under the
    /// bus's minutes, and the page has it.
    var unnamed: Coordinate?
    var resolvingKey: String? = nil
    var onTapBusStop: (Leg, Coordinate, String, Bool) -> Void = { _, _, _, _ in }

    static func stopKey(leg: Leg, isBoarding: Bool) -> String {
        "\(leg.id.uuidString)|\(isBoarding ? "start" : "end")"
    }

    var body: some MapContent {
        ForEach(journey.transitLegs) { leg in
            if let start = leg.start {
                let isUnnamed = unnamed.map { $0.distance(to: start) < 150 } ?? false
                stop(leg, at: start, name: leg.fromName, isBoarding: true, isNamed: !isUnnamed)
            }
            // Getting off at the destination itself, the star is there.
            if let end = leg.end, leg.id != journey.legs.last?.id { stop(leg, at: end, name: leg.toName, isBoarding: false) }
        }
        if !inTrip, let start = journey.legs.first?.start {
            Annotation("", coordinate: start.clLocation) {
                Circle().fill(Theme.here).stroke(.white, lineWidth: 2.5).frame(width: 14, height: 14)
            }
        }
        Annotation(destination.name, coordinate: (journey.legs.last?.end ?? destination.coordinate).clLocation) {
            FractalStar(size: 30)
                .background(Circle().fill(Theme.surface).frame(width: 22, height: 22))
        }
    }

    @MapContentBuilder private func stop(_ leg: Leg, at point: Coordinate, name: String, isBoarding: Bool, isNamed: Bool = true) -> some MapContent {
        Annotation(isNamed || inTrip ? StopName.short(name) : "", coordinate: point.clLocation) {
            if leg.mode == .bus, !inTrip {
                Button { onTapBusStop(leg, point, name, isBoarding) } label: {
                    StopDot(color: leg.lineColor)
                        .overlay {
                            if resolvingKey == Self.stopKey(leg: leg, isBoarding: isBoarding) {
                                Circle().stroke(Theme.tint, lineWidth: 2.5).frame(width: 19, height: 19)
                            }
                        }
                        .padding(15)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isBoarding ? "\(name), bus \(leg.line ?? "")" : "\(name), bus stop")
                .accessibilityHint(isBoarding ? "Shows live buses moving towards this stop" : "Shows live buses at this stop")
            } else {
                StopDot(color: leg.lineColor)
            }
        }
    }
}

private struct StopDot: View {
    var color: RGB?

    var body: some View {
        Circle()
            .fill(Theme.surface)
            .stroke(color == nil ? Theme.ink : Theme.line(color), lineWidth: 3)
            .frame(width: 13, height: 13)
    }
}

/// The map's floating buttons in one stack. Wide open it sits in the system's column under the
/// clock, on its axis, as Apple's Find My and Maps place theirs; on a phone and open tall, the top
/// trailing corner. On the cover it keeps to the map's top trailing corner, beside the column.
/// Locate, 3D (or compass), Map style, Whole map (wide open), and Bus stops last so the core
/// controls never shift under the thumb when Bus stops comes and goes.
struct MapButtons: View {
    let scope: Namespace.ID
    var isTurned: Bool
    var showsBusStopsToggle: Bool = true
    var busStopsZoomedOut: Bool = false
    var onToggleBusStops: () -> Void
    var onShowFullRoute: () -> Void = {}
    var onRefollowTrip: () -> Void = {}
    /// Where it sits over the map.
    var onFrame: (CGRect) -> Void = { _ in }
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings

    /// Where the stack begins, in the window: invariant across button count changes, so cover fit
    /// checks never create a layout feedback loop.
    @State private var stackTop: CGFloat?

    var body: some View {
        // One glass capsule: Locate, 3D/compass, Map style, Whole map (wide open), and Bus stops
        // last. On the cover, if all 4 won't fit above the sheet, Bus moves into Map style before
        // hiding the remaining controls.
        VStack(spacing: 0) {
            MapUserLocationButton(scope: scope)
            divider
            if fitsAll {
                if isTurned {
                    MapCompass(scope: scope)
                } else {
                    MapPitchToggle(scope: scope)
                }
                divider
            }
            mapStyleMenu
            if showsWholeMap {
                divider
                wholeMapButton
            }
            if showsBusInCapsule {
                divider
                busStopsButton
            }
        }
        .frame(width: 44)
        .glassEffect(.regular, in: .capsule)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { stackTop = $0 }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onFrame($0) }
        // Hidden rather than removed, so it keeps a frame to measure against the sheet.
        .opacity(fits ? 1 : 0)
        .allowsHitTesting(fits)
        .accessibilityHidden(!fits)
        .animation(.easeOut(duration: 0.15), value: fits)
        .padding(.top, top)
        .padding(.trailing, trailing)
        // On the cover the stack keeps to the map: below Go's banner (the top safe area) and
        // left of the system's column (the trailing one). Elsewhere it sits in the column's lane.
        .ignoresSafeArea(edges: onCover ? [] : inColumn ? [.top, .trailing] : [])
    }

    /// Shown on pages where the viewport bus stop layer can appear (Home and Journey before live
    /// buses); hidden during Go and inside a pressed stop so the capsule stays compact.
    private var showsBusStopsButton: Bool { router.trip == nil && showsBusStopsToggle }

    private var showsBusInCapsule: Bool { showsBusStopsButton && busFitsInCapsule }
    private var showsBusInMenu: Bool { showsBusStopsButton && !busFitsInCapsule }

    private var busStopsButton: some View {
        let on = settings.showBusStops
        let active = on && !busStopsZoomedOut
        let zoomedOutOn = on && busStopsZoomedOut
        let busRed = Theme.line(LineColors.color(line: nil, mode: .bus))
        return Button(action: onToggleBusStops) {
            Image(systemName: on ? "bus.fill" : "bus")
                .font(.system(size: active ? 14 : 16, weight: .semibold))
                .foregroundStyle(active ? Color.white : zoomedOutOn ? busRed : Color.secondary)
                .frame(width: 28, height: 28)
                .background(active ? busRed : zoomedOutOn ? busRed.opacity(0.16) : .clear, in: .circle)
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Bus stops")
        .accessibilityValue(active ? "On" : zoomedOutOn ? "On, zoom in to show" : "Off")
        .accessibilityHint(zoomedOutOn ? "Zooms in to show bus stops" : "Shows or hides bus stops on the map")
    }

    /// Standard or satellite, as Maps' map button offers its looks: the current one checked.
    /// When the cover's room above the sheet is too tight for a 4th capsule button, Bus stops
    /// moves in here so Locate and 3D stay reachable.
    private var mapStyleMenu: some View {
        @Bindable var settings = settings
        return Menu {
            Picker("Map", selection: $settings.mapStyle) {
                ForEach(MapLook.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
            }
            if showsBusInMenu {
                Divider()
                Button(action: onToggleBusStops) {
                    let label = settings.showBusStops && busStopsZoomedOut
                        ? "Zoom in for Bus stops"
                        : (settings.showBusStops ? "Hide Bus stops" : "Show Bus stops")
                    Label(label, systemImage: settings.showBusStops ? "bus.fill" : "bus")
                }
            }
            if router.trip != nil {
                Divider()
                Button("Full route overview", systemImage: "point.topleft.down.to.point.bottomright.curvepath", action: onShowFullRoute)
                Button("Re-centre on trip", systemImage: "location.north.fill", action: onRefollowTrip)
            }
        } label: {
            Image(systemName: "map")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .foregroundStyle(Theme.tint)
        .accessibilityLabel("Map style")
        .accessibilityValue(settings.mapStyle.label)
    }

    private var divider: some View {
        Rectangle().fill(Theme.hairline).frame(width: 26, height: 0.75)
    }

    /// The system's column is down the trailing side.
    private var inColumn: Bool { router.hasSideBar && (router.foldX != nil || router.barIsBeside) }
    /// The Duo's cover: the column runs the window's height, its status at the top.
    private var onCover: Bool { inColumn && router.foldX == nil }

    private var baseStackHeight: CGFloat {
        let count: CGFloat = showsWholeMap ? 4 : 3
        return count * 44 + (count - 1) * 0.75
    }

    /// On the cover, whether all buttons including Bus stops fit above the sheet.
    private var busFitsInCapsule: Bool {
        guard onCover, let sheetTop = router.sheetTop, let stackTop else { return true }
        return stackTop + baseStackHeight + 44.75 + 12 <= sheetTop
    }

    /// The stack needs map above the sheet, wherever the stack starts (under Go's banner it starts
    /// lower, much lower at the largest text sizes). When the sheet rises past the 3-button base 3D
    /// goes first, then all of them (at full height there is no map); on the cover Settings keeps its
    /// place in the column.
    private var fitsAll: Bool { fits(baseStackHeight) }
    private var fits: Bool { fits(2 * 44 + 0.75) }

    private func fits(_ height: CGFloat) -> Bool {
        guard router.foldX == nil, let sheetTop = router.sheetTop, let stackTop else { return true }
        return stackTop + height + 12 <= sheetTop
    }

    /// On the cover, near the top of the map just left of the column. The column's status has no
    /// size the app can read and differs between devices (about 163 pt on the device, 197 on the
    /// simulator), so the stack keeps out of the column rather than guessing where it ends.
    private static let coverTop: CGFloat = 12

    /// Wide open, under the clock and its status ring (measured on the simulator: the clock's
    /// axis sits 35 pt into the column, x 902).
    private var top: CGFloat {
        guard inColumn else { return 16 }
        return onCover ? Self.coverTop : 124
    }

    private var trailing: CGFloat {
        guard inColumn else { return 16 }
        return onCover ? 8 : router.safeArea.trailing - 35 - 22
    }

    /// Wide open with no panel docked on the map half and no page over the pane.
    private var showsWholeMap: Bool {
        router.foldX != nil && router.covers.isEmpty && !(router.isPane && router.panel != nil)
    }

    private var wholeMapButton: some View {
        Button {
            router.toggleWholeMap()
        } label: {
            Image(systemName: router.isPane ? "arrow.up.left.and.arrow.down.right" : "sidebar.leading")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.tint)
        .accessibilityLabel(router.isPane ? "Whole map" : "Show panel")
        .accessibilityHint(router.isPane ? "Puts the panel away so the map fills the screen" : "Brings the panel back beside the map")
    }
}
