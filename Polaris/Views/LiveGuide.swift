import SwiftUI

extension LiveTrip {
    /// Where a ride leaves from: the platform of the train Go has you catching, once a board
    /// has it, otherwise the plan's.
    func platform(for ride: Leg) -> String? {
        guard let index = journey.legs.firstIndex(where: { $0.id == ride.id }) else { return ride.platform }
        return timeline.steps[index].service?.platform ?? ride.platform
    }
}

/// The instruction across the top of the map during Go: the next turn on a walk, the countdown
/// at a stop, when to get off on a ride, a change inside a station, and arriving. The words are
/// `LiveTrip.banner`'s, so the sheet and the Lock Screen say the same.
struct GuidanceBanner: View {
    var trip: LiveTrip
    @Environment(Router.self) private var router
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let banner = trip.banner
        HStack(alignment: .center, spacing: 14) {
            icon(banner.icon)
            VStack(alignment: .leading, spacing: 2) {
                headline(banner.headline)
                    .font(.title2.weight(.bold))
                    .monospacedDigit()
                    // Two lines, so a long station ("Get off at Farringdon Underground Station") is
                    // whole; more at the largest sizes.
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
                Text(banner.detail)
                    .font(.headline)
                    // The platform comes last: whole at the larger sizes too, however many
                    // lines that takes beside the cover's clock.
                    .lineLimit(typeSize.isAccessibilitySize ? nil : router.isNarrow ? 3 : 2)
                if trip.phase == .waiting, let sooner = banner.then {
                    // A bus to get on now comes before a faster way, which the sheet offers if it's faster still.
                    Text(GoWords.keepingUnits(sooner)).font(.subheadline.weight(.semibold)).lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                } else if let offer = trip.offerMessage {
                    // A faster way takes the last line, in blue: the whole line where it fits, the
                    // gain and the time where the banner is narrow (beside the cover's clock).
                    ViewThatFits(in: .horizontal) {
                        Label(offer.short, systemImage: "sparkle").fixedSize()
                        Label(offer.compact, systemImage: "sparkle").fixedSize()
                        Label(offer.compact, systemImage: "sparkle").fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.tint)
                } else if let then = banner.then {
                    // Two lines on a narrow window, so the platform at its end isn't cut.
                    Text(then).font(.subheadline).foregroundStyle(.white.opacity(0.75)).lineLimit(router.isNarrow && !typeSize.isAccessibilitySize ? 2 : 1)
                }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        // Dark glass in either appearance, as a sign over the map reads best: white text, and
        // the tint in its night shade.
        .glassEffect(.regular.tint(.black.opacity(0.55)), in: .rect(cornerRadius: 24))
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 10)
        // A sign over the map: past this size it would cover the map it describes, and push the
        // map's buttons under the sheet.
        .dynamicTypeSize(...(router.isShort || router.isNarrow ? DynamicTypeSize.accessibility1 : .accessibility2))
        // With no status bar above (the Duo's cover) the banner would touch the top edge.
        .padding(.top, router.hasNoTopInset ? 10 : 2)
        .accessibilityElement(children: .combine)
        .sensoryFeedback(.impact(weight: .medium), trigger: trip.legIndex)
        .sensoryFeedback(.selection, trigger: trip.guidance?.instruction)
        .sensoryFeedback(.warning, trigger: trip.rideProgress?.approachingIsLive ?? false) { _, approaching in approaching }
        .sensoryFeedback(.warning, trigger: trip.overshotStop) { _, overshot in overshot }
        .sensoryFeedback(.success, trigger: trip.arrived) { _, arrived in arrived }
        .animation(.snappy, value: trip.legIndex)
        .animation(.snappy, value: trip.phase)
    }

    @ViewBuilder private func icon(_ icon: GoBanner.Icon) -> some View {
        Group {
            switch icon {
            case .ride(let leg):
                Image(systemName: leg.mode.symbol)
                    .foregroundStyle((leg.lineColor?.luminance ?? 0) < 0.6 ? Color.white : Color.black)
                    .background(Circle().fill(leg.lineColor.map(Color.init) ?? .gray).frame(width: 50, height: 50))
                    .overlay(Circle().strokeBorder(.white.opacity(0.6), lineWidth: 1.5).frame(width: 50, height: 50))
            case .maneuver(let instruction):
                Image(systemName: Maneuver.symbol(instruction))
            case .arrived:
                // The star marks the destination, as it does on the map and the itinerary.
                FractalStar(size: 40)
            }
        }
        .font(.system(size: 26, weight: .semibold))
        .frame(width: 50, height: 50)
    }

    @ViewBuilder private func headline(_ headline: GoBanner.Headline) -> some View {
        switch headline {
        case .text(let text):
            Text(text)
        case .countdown(let to):
            // The last two minutes count down in seconds.
            if to > trip.now {
                Text(timerInterval: trip.now...to, countsDown: true)
            } else {
                Text("Now")
            }
        }
    }
}

/// The sheet during Go: when you'll arrive, the step's one button, and one card with what
/// matters now (or a faster way, when there's one to decide on).
struct LiveGuide: View {
    var trip: LiveTrip
    var onSettings: () -> Void
    var onEnd: () -> Void
    @Environment(Router.self) private var router
    @Environment(MapScene.self) private var scene
    @Environment(LiveBusStore.self) private var buses
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var raisedForSetting = false

    /// True when the top map banner is faded out behind a full-height sheet on phone/cover.
    private var bannerHidden: Bool { router.foldX == nil && router.detent == .large }

    var body: some View {
        let card = trip.card
        let cardIsUrgent = card?.urgent == true || card?.asks == true
        VStack(alignment: .leading, spacing: 14) {
            // Held above the scrolling page otherwise.
            if typeSize.isAccessibilitySize { LiveGuideHeader(trip: trip, onSettings: onSettings, onEnd: onEnd) }

            // When the sheet is dragged to full height, the floating map banner hides behind it:
            // keep a compact one-row summary of the current instruction right under the header.
            if bannerHidden, !trip.arrived, !trip.abandoned {
                compactStepSummary
            }

            if let undo = trip.undoLabel {
                undoBar(undo)
            }

            // Urgent trip-state prompts ("Did you get on?", "Passed your stop?") always come first
            // so a speculative faster-way offer never buries them.
            if cardIsUrgent, let card {
                GoCardView(card: card, onBoarded: { trip.take(.boarded($0)) }, onMissed: trip.missedIt,
                           onGotOff: { trip.take(.gotOff($0)) }, onFindWay: trip.findFasterFromHere,
                           onOpenSettings: openAppSettings)
            }

            // A faster way leads above passive cards: it's the decision to make now.
            if let offer = trip.offer, let message = trip.offerMessage {
                ReplanCard(model: .offer(message, journey: offer.journey), compact: router.foldX == nil && router.detent == router.goRest,
                           onSwitch: trip.acceptOffer, onKeep: trip.keepRoute)
            }

            // On the way to a bus, which to go for is the thing to decide; at the stop, or where Go
            // can't see you, the step you tap comes first.
            let ahead = trip.departuresAhead
            let isOnTheWay = ahead != nil && trip.nextRide != nil && trip.trustedPosition != nil
            if isOnTheWay, let ahead { departures(ahead) }
            // Where the low sheet has room for one more thing, the step you tap comes first and
            // the card follows it.
            if stepLeads, !isOnTheWay { stepButton }
            if !isOnTheWay, let ahead { departures(ahead) }

            if !cardIsUrgent, trip.offerMessage == nil, let card {
                GoCardView(card: card, onBoarded: { trip.take(.boarded($0)) }, onMissed: trip.missedIt,
                           onGotOff: { trip.take(.gotOff($0)) }, onFindWay: trip.findFasterFromHere,
                           onOpenSettings: openAppSettings)
            }

            // Live riding progress: stops remaining and next stop while aboard.
            if trip.phase == .riding, !trip.abandoned, !trip.overshotStop, let progress = trip.rideProgress,
               let stopsLeft = progress.stopsLeft, !progress.approachingIsLive {
                rideProgressRow(stopsLeft: stopsLeft, progress: progress)
            }

            // No departures to choose from yet: what's coming, from TfL alone.
            if ahead == nil, let watch = trip.busWatch, trip.nextRide != nil || trip.isWaiting, !trip.isUpcoming {
                let walkMins: Int? = if trip.nextRide != nil, let remaining = trip.remainingWalk {
                    max(1, Int((remaining / Connection.walkingSpeed / 60).rounded()))
                } else {
                    nil
                }
                let reach = trip.busReach
                LiveBusSummary(watch: watch, reach: reach, walkMinutes: walkMins) { showBuses(on: watch, reach: reach) }
            }

            if !stepLeads || isOnTheWay { stepButton }

            replanRow

            // Street directions for a walk outside; a change inside a station has none worth giving.
            if !trip.leg.mode.isTransit, !trip.arrived, !trip.isUpcoming, !trip.isChange(at: trip.legIndex),
               let walk = trip.walkDirections, !walk.steps.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Walking directions").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    WalkSteps(state: .loaded(walk))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .surface()
            }
        }
        .animation(.snappy, value: card)
        .animation(.snappy, value: trip.undoLabel)
        // An offer, or a card with buttons on it (did you get on?), raises the sheet so the card
        // and its buttons are whole (wide open it already is).
        .onChange(of: trip.offer?.journey.id) { _, offered in
            if offered != nil { raise() }
        }
        .onChange(of: card?.asks == true) { _, asks in
            if asks { raise() }
        }
        // A setting to change raises it once: left off on purpose, it isn't news at every stop.
        .onChange(of: card?.actions == [.openSettings], initial: true) { _, isSetting in
            guard isSetting, !raisedForSetting else { return }
            raisedForSetting = true
            raise()
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from Settings, perhaps.
            if phase == .active { Task { await trip.checkPermissions() } }
        }
    }

    /// The times the route's page has, so another bus is one tap away while you're going for yours;
    /// under them where yours is, which shows the buses on the map.
    private func departures(_ ahead: (ride: Leg, board: DepartureBoard)) -> some View {
        let ride = ahead.ride
        return VStack(alignment: .leading, spacing: 0) {
            DeparturePicker(board: ahead.board, ride: ride, reach: trip.reach(for: ride) ?? BusReach(ready: trip.now, now: trip.now, at: ride.stop), now: trip.now,
                            differences: trip.differences(for: ride), isShared: !(ride.alternativeLines ?? []).isEmpty) {
                trip.pick($0, for: ride)
            } onAll: {
                router.path.append(.board(ride, of: trip.journey, leaving: trip.query.time))
            }
            if let watch = trip.busWatch, buses.isFresh(at: trip.now), let yours = buses.approaching.first(where: { $0.bus.id == trip.markedBusID }) {
                Button { showBuses(on: watch, reach: trip.busReach, with: yours) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        LiveDot()
                        Text(LiveBusSummary.stopsAway(yours)).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.footnote)
                    .foregroundStyle(Theme.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Shows the buses on the map")
            }
        }
    }

    /// The stop and the next couple you could catch, on the map, with `yours` where it was asked for by name.
    private func showBuses(on watch: BusWatch, reach: BusReach?, with yours: BusSnapshot.Approach? = nil) {
        let approaching = buses.approaching.filter { reach?.canCatch(due: $0.due, at: $0.stop) ?? true }
        guard let first = yours ?? approaching.first else { return }
        let nearby = approaching.prefix(2).filter { $0.bus.id != yours?.bus.id && $0.bus.coordinate.distance(to: watch.from) <= 2_500 }
        let shown = (yours.map { [$0] } ?? []) + nearby
        // At full height the sheet is over the map.
        if router.foldX == nil, !router.inTablePose, router.detent == .large { router.settle(.medium) }
        scene.frame([watch.from] + (shown.isEmpty ? [first] : shown).map(\.bus.coordinate), margin: 350)
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    private var compactStepSummary: some View {
        let banner = trip.banner
        return HStack(spacing: 10) {
            switch banner.icon {
            case .ride(let ride):
                LinePill(leg: ride, compact: true)
            case .maneuver(let instruction):
                Image(systemName: Maneuver.symbol(instruction))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.tint)
            case .arrived:
                FractalStar(size: 18)
            }
            VStack(alignment: .leading, spacing: 1) {
                switch banner.headline {
                case .text(let text):
                    Text(text).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                case .countdown(let to):
                    if to > trip.now {
                        Text(timerInterval: trip.now...to, countsDown: true)
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                    } else {
                        Text("Now").font(.subheadline.weight(.semibold))
                    }
                }
                Text(banner.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .surface()
    }

    private func undoBar(_ label: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .foregroundStyle(Theme.tint)
            Text(label)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button { trip.undo() } label: { Text("Undo").foregroundStyle(Theme.tintInk).tapRoom(horizontal: 12, vertical: 14) }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(Theme.tint)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .surface()
    }

    private func rideProgressRow(stopsLeft: Int, progress: LiveTrip.RideProgress) -> some View {
        let stop = StopName.short(trip.leg.toName)
        let title: String = if stopsLeft == 0 {
            progress.isEstimated ? "Due at \(stop) soon" : "Arriving at \(stop)"
        } else if progress.isEstimated {
            stopsLeft == 1 ? "About 1 stop left to \(stop)" : "About \(stopsLeft) stops left to \(stop)"
        } else {
            stopsLeft == 1 ? "1 stop left to \(stop)" : "\(stopsLeft) stops left to \(stop)"
        }
        var subtitleParts: [String] = []
        if !progress.isEstimated, let next = progress.nextStopName, !next.isEmpty, next != trip.leg.toName {
            subtitleParts.append("Next: \(StopName.short(next))")
        }
        if progress.isEstimated {
            subtitleParts.append(trip.trustedPosition == nil ? "Estimated by timetable" : "Estimated along route")
        }
        return HStack(spacing: 10) {
            if progress.isEstimated {
                Image(systemName: "clock")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else {
                LiveDot()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                if !subtitleParts.isEmpty {
                    Text(subtitleParts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .surface()
    }

    private func raise() {
        guard router.foldX == nil else { return }
        // At the largest text sizes half the screen doesn't hold the card and its buttons.
        if typeSize.isAccessibilitySize {
            if router.detent != .large { router.settle(.large) }
            return
        }
        if router.detent == Router.low || (router.detent == router.goRest && (router.restHeight ?? .infinity) < 300) {
            router.settle(.medium)
        }
    }

    /// "Find a faster way", or what it's doing or said, in the same place: a line, not a second card.
    @ViewBuilder private var replanRow: some View {
        switch trip.replan {
        case .looking(let origin):
            Label {
                Text(Replan.looking(from: origin)).font(.subheadline.weight(.semibold))
            } icon: {
                FractalStar(size: 20, lit: [true, false, true, false])
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        case .said(let message):
            HStack(spacing: 10) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.title).font(.subheadline.weight(.semibold))
                        Text(message.detail).font(.footnote).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: message.title == "No signal" ? "antenna.radiowaves.left.and.right.slash" : "checkmark.circle")
                        .foregroundStyle(Theme.tint)
                }
                Spacer(minLength: 4)
                if trip.canFindFaster {
                    Button { trip.findFaster() } label: { Text("Try again").foregroundStyle(Theme.tintInk).tapRoom(horizontal: 12, vertical: 14) }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .tint(Theme.tint)
                        .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        default:
            if trip.canFindFaster {
                Button { trip.findFaster() } label: {
                    Label("Find a faster way", systemImage: "arrow.triangle.branch").foregroundStyle(Theme.tintInk)
                }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(Theme.tint)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
        }
    }

    /// The step's button is Go's main action, so it comes straight under the header and stays
    /// whole at Go's low rest whatever the card below it says (a "tight" card runs to three
    /// lines). On a table the sheet rises to the fold, with room for the card first.
    private var stepLeads: Bool { !router.inTablePose }

    @ViewBuilder private var stepButton: some View {
        if let step = trip.manualStep {
            Button { trip.take(step) } label: {
                Label(trip.title(of: step), systemImage: symbol(step))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.tintInk)
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
            .tint(Theme.tint)
            // On a table the flat half is the control surface: a bigger target.
            .controlSize(router.inTablePose ? .large : .regular)
            .accessibilityHint(step == .here ? "Ends the journey" : "Moves Go on to the next step")
        }
    }

    private func symbol(_ step: LiveTrip.Step) -> String {
        switch step {
        case .boarded(let ride): ride.mode.symbol
        case .gotOff: "figure.walk"
        case .here: "mappin.and.ellipse"
        }
    }
}

/// Go's one card: a line or two on what matters now, and on a question its answers.
private struct GoCardView: View {
    var card: GoCard
    var onBoarded: (Leg) -> Void
    var onMissed: () -> Void
    var onGotOff: (Leg) -> Void
    var onFindWay: () -> Void
    var onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title).font(.subheadline.weight(.semibold))
                    if let detail = card.detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: card.symbol).foregroundStyle(tint)
            }
            if !card.actions.isEmpty {
                // Side by side where they fit, stacked at the largest text sizes.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { buttons }
                    VStack(spacing: 8) { buttons }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface()
    }

    @ViewBuilder private var buttons: some View {
        ForEach(Array(card.actions.enumerated()), id: \.offset) { _, action in
            switch action {
            case .boarded(let ride):
                let vehicle = [.bus, .coach].contains(ride.mode) ? "bus" : ride.mode == .ferry ? "boat" : "train"
                Button { onBoarded(ride) } label: {
                    Text("I'm on it").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.tint)
                .accessibilityHint("Go times the trip from the \(vehicle) that left")
            case .missed:
                Button(action: onMissed) {
                    Text("I missed it").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
                .tint(Theme.ink)
            case .gotOff(let ride):
                Button { onGotOff(ride) } label: {
                    Text("I've got off").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
                .tint(Theme.ink)
            case .findWayFromHere:
                Button(action: onFindWay) {
                    Text("Find a way from here").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.tint)
            case .openSettings:
                Button(action: onOpenSettings) {
                    Text("Open Settings").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.tint)
            }
        }
    }

    private var tint: Color {
        switch card.tone {
        case .calm: Theme.tint
        case .good: Theme.live
        case .warning: Theme.warning
        }
    }
}

/// Go's own top row, in place of the page's navigation bar (as Maps has it): when you'll arrive,
/// with Settings and End beside it (Done once you're there). It is the sheet's bar at its low
/// rest too.
struct LiveGuideHeader: View {
    var trip: LiveTrip
    var onSettings: () -> Void
    var onEnd: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirmEnd = false

    var body: some View {
        // At the largest sizes the buttons go under the title, which takes the whole width:
        // beside them, on the cover's narrower pane, "Arrive tomorrow 07:20" breaks mid-word.
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                             : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        VStack(alignment: .leading, spacing: 2) {
            layout {
                Text(trip.headerTitle)
                    .font(.title.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(stacked ? nil : 2)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.numericText())
                    .accessibilityAddTraits(.isHeader)
                if !stacked { Spacer(minLength: 0) }
                HStack(spacing: 10) { buttons }
            }
            Text(trip.headerDetail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(3)
                .minimumScaleFactor(0.85)
        }
        // Keyed to the title as shown: a walk moves the estimate by seconds every tick.
        .animation(.snappy, value: trip.headerTitle)
    }

    // The system's glass buttons, as Home's Settings is: a circle for the symbol, a capsule for
    // End, both at the large size for a 44 pt target.
    @ViewBuilder private var buttons: some View {
        Button("Settings", systemImage: "gearshape", action: onSettings)
            .labelStyle(.iconOnly)
            .fontWeight(.semibold)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .tint(Theme.ink)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        if trip.arrived || trip.abandoned {
            // There (or silently ended): nothing to stop, so not red. In End's place, so it's where you'd look.
            Button("Done", action: onEnd)
                .fontWeight(.semibold)
                .buttonStyle(.glassProminent)
                .tint(Theme.tint)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .accessibilityHint("Closes the journey")
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        } else {
            // Filled red with white text, as Maps' End. Confirmed so a stray tap never wipes a live trip.
            Button("End", role: .destructive) { confirmEnd = true }
                .fontWeight(.semibold)
                .foregroundStyle(.white)
                .buttonStyle(.glassProminent)
                .tint(.red)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .accessibilityHint("Asks before stopping the journey")
                // Bar buttons, as the system sizes them: "End" whole at every text size.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .confirmationDialog("End this journey?", isPresented: $confirmEnd, titleVisibility: .visible) {
                    Button("End Journey", role: .destructive, action: onEnd)
                    Button("Keep Going", role: .cancel) {}
                } message: {
                    Text(trip.endingStops)
                }
        }
    }
}

extension LiveTrip {
    /// The bus ride you're walking to or waiting for, with departures to choose from.
    var departuresAhead: (ride: Leg, board: DepartureBoard)? {
        guard busWatch != nil, !isUpcoming, !arrived, !abandoned, let ride = nextRide ?? (isWaiting ? leg : nil), ride.mode == .bus,
              let board = board(for: ride), !board.departures.isEmpty else { return nil }
        return (ride, board)
    }
}
