import Foundation
import Testing
@testable import Polaris

/// Times that stay honest: a list that says when it has gone out of date (and only searches on a
/// tap), a time set for later that keeps its hour and says its day, a past time that never runs
/// silently, Share with the live arrival, and a timeline that only says "Now" while you travel.
@MainActor
struct HonestTimesTests {
    private let calendar = Calendar.current

    /// Thursday 10 December 2026 at this time, in the test's own calendar.
    private func thu(_ hour: Int, _ minute: Int, second: Int = 0, plusDays days: Int = 0) -> Date {
        let day = calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: hour, minute: minute, second: second))!
        return calendar.date(byAdding: .day, value: days, to: day)!
    }

    private var now: Date { thu(14, 8) }

    private func settings() -> AppSettings {
        let name = "HonestTimesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return AppSettings(defaults: defaults)
    }

    private func trip(_ time: TimeMode = .leaveNow, here: Bool = false) -> JourneyQuery {
        let origin = here ? Place.currentLocation(.init(latitude: 51.5, longitude: -0.1))
            : Place(name: "A", coordinate: .init(latitude: 51.5, longitude: -0.1))
        return JourneyQuery(origin: origin, destination: Place(name: "B", coordinate: .init(latitude: 51.51, longitude: -0.02)), time: time)
    }

    /// A walk to a train, the train, and a walk off: sets off at `leaves`.
    private func journey(leaves: Date, ride minutes: Double = 20, line: String = "Jubilee") -> Journey {
        let board = leaves.addingTimeInterval(4 * 60)
        let off = board.addingTimeInterval(minutes * 60)
        let legs = [
            Leg(mode: .walk, fromName: "A", toName: "Station", departure: leaves, arrival: board),
            Leg(mode: .tube, line: line, fromName: "Station", toName: "Canary Wharf", departure: board, arrival: off),
            Leg(mode: .walk, fromName: "Canary Wharf", toName: "B", departure: off, arrival: off.addingTimeInterval(3 * 60)),
        ]
        return Journey(departure: leaves, arrival: legs[2].arrival, legs: legs, sources: [])
    }

    // MARK: Days and times

    @Test func aTypedHourEarlierTodayIsInTheTimesRange() {
        // Critic: "Arrive by 09:00" typed at 14:08 became 14:00. The range started an hour before
        // now, so the hour was refused and the minutes kept.
        let nine = thu(9, 0)
        #expect(RouteOptions.earliest(now: now, calendar: calendar) <= nine)
        #expect(RouteOptions.earliest(now: now, calendar: calendar) == calendar.startOfDay(for: now), "no earlier day offered")
    }

    @Test func aPastArriveByMovesToTomorrowAndSaysSo() {
        let model = RouteOptionsModel(settings: settings())
        var query = trip()
        model.show(current: query.time)
        model.pick(.arrive, now: now)
        model.setDate(thu(9, 0))
        #expect(model.rollNote(now: now, calendar: calendar)?.contains("tomorrow") == true, "the sheet says so while it's set")
        #expect(model.dismissed(pageStays: true, applyingTo: &query, now: now))
        #expect(query.time == .arriveBy(thu(9, 0, plusDays: 1)))
        // The critic's case: an arrival eight minutes ago can't be planned today either.
        #expect(RouteOptions.settled(.arriveBy(thu(14, 0)), now: now, calendar: calendar) == .arriveBy(thu(14, 0, plusDays: 1)))
        #expect(RouteOptions.settled(.arriveBy(thu(14, 30)), now: now, calendar: calendar) == .arriveBy(thu(14, 30)))
    }

    @Test func aDepartTimeJustGoneRunsAsSetAnOlderOneMovesToTomorrow() {
        #expect(RouteOptions.settled(.departAt(thu(14, 5)), now: now, calendar: calendar) == .departAt(thu(14, 5)),
                "three minutes ago is as good as now")
        #expect(RouteOptions.passedNote(.departAt(thu(14, 5)), now: now, calendar: calendar) == nil)
        #expect(RouteOptions.settled(.departAt(thu(13, 30)), now: now, calendar: calendar) == .departAt(thu(13, 30, plusDays: 1)))
        #expect(RouteOptions.passedNote(.departAt(thu(13, 30)), now: now, calendar: calendar)?.contains("tomorrow") == true)
        #expect(RouteOptions.settled(.leaveNow, now: now, calendar: calendar) == .leaveNow)
    }

    @Test func switchingToArriveByStartsAheadAndRunsTodayUntouched() {
        let model = RouteOptionsModel(settings: settings())
        var query = trip()
        model.show(current: query.time)
        model.pick(.arrive, now: now)
        #expect(model.time.date > now, "an arrival now is already past")
        #expect(RouteOptions.passedNote(model.time, now: now, calendar: calendar) == nil)
        #expect(model.dismissed(pageStays: true, applyingTo: &query, now: now.addingTimeInterval(30)))
        #expect(calendar.isDate(query.time.date, inSameDayAs: now), "touched nothing: still today")
    }

    @Test func reopeningAPassedTimeAndClosingSearchesNothing() {
        // Set at 13:50 for 14:00; Options opened and closed again at 14:30 with nothing changed.
        let model = RouteOptionsModel(settings: settings())
        var query = trip(.departAt(thu(14, 0)))
        model.show(current: query.time)
        #expect(model.rollNote(now: thu(14, 30), calendar: calendar) == nil, "it isn't moved, so nothing says it will be")
        #expect(!model.dismissed(pageStays: true, applyingTo: &query, now: thu(14, 30)))
        #expect(query.time == .departAt(thu(14, 0)))
    }

    @Test func closingOptionsKeepsATapOnTheBar() {
        // Wide open, the Options panel stays up beside the list. Its time (14:00, passed) is left
        // alone while the bar is tapped, which plans the trip from now; then the panel closes.
        let model = RouteOptionsModel(settings: settings())
        var query = trip(.departAt(thu(14, 0)))
        model.show(current: query.time)
        query = StaleResults.refreshed(query, for: .timePassed).query
        #expect(query.time == .leaveNow)
        #expect(!model.dismissed(pageStays: true, applyingTo: &query, now: thu(14, 30)), "nothing more to search")
        #expect(query.time == .leaveNow, "the passed time isn't written back over the tap")
        // A pull to refresh does the same; a time changed in Options still applies over it.
        model.show(current: query.time)
        model.pick(.depart, now: thu(14, 30))
        model.setDate(thu(16, 0))
        query.time = .leaveNow
        #expect(model.dismissed(pageStays: true, applyingTo: &query, now: thu(14, 31)))
        #expect(query.time == .departAt(thu(16, 0)))
    }

    @Test func optionsLineSaysTheDayWhenItIsntToday() {
        #expect(RouteOptions.summary(time: .arriveBy(thu(9, 0, plusDays: 1)), sort: .best, filters: 0, now: now, calendar: calendar)
                == "Arrive by 09:00 tomorrow")
        let saturday = thu(9, 0, plusDays: 2)
        let day = RouteOptions.day(saturday, now: now, calendar: calendar)
        #expect(day?.hasPrefix("Sat") == true && day?.contains("12") == true)
        #expect(RouteOptions.summary(time: .departAt(saturday), sort: .fastest, filters: 0, now: now, calendar: calendar)
                == "Depart 09:00 \(day ?? "") · Fastest first")
        #expect(RouteOptions.summary(time: .departAt(thu(18, 0)), sort: .best, filters: 0, now: now, calendar: calendar) == "Depart 18:00")
        #expect(RouteOptions.day(thu(23, 59), now: now, calendar: calendar) == nil)
    }

    @Test func theRoutesHeaderSaysTheDayWhenItIsntToday() {
        #expect(RouteOptions.dayHeading(thu(18, 0), now: now, calendar: calendar) == nil, "today needs no day")
        let tomorrow = RouteOptions.dayHeading(thu(9, 0, plusDays: 1), now: now, calendar: calendar)
        #expect(tomorrow == "Tomorrow, \(RouteOptions.dateWords(thu(9, 0, plusDays: 1)))")
        #expect(RouteOptions.dayHeading(thu(9, 0, plusDays: 2), now: now, calendar: calendar)?.hasPrefix("Sat") == true)
    }

    @Test func theJourneySaysItsDay() {
        let tomorrow = journey(leaves: thu(9, 45, plusDays: 1))
        #expect(JourneySheet.leaveText(tomorrow, now: now, calendar: calendar) == "Leave tomorrow at 09:45")
        let later = journey(leaves: thu(18, 0))
        #expect(JourneySheet.leaveText(later, now: now, calendar: calendar) == "Leave at 18:00")
        let saturday = journey(leaves: thu(9, 45, plusDays: 2))
        #expect(JourneySheet.leaveText(saturday, now: now, calendar: calendar)
                == "Leave \(RouteOptions.day(saturday.departure, now: now, calendar: calendar) ?? "") at 09:45")
    }

    // MARK: Gone and out of date

    @Test func goneMeansItsTimeToSetOffHasPassed() {
        let route = journey(leaves: thu(14, 10))
        #expect(!StaleResults.isGone(route, now: thu(14, 10, second: 59)), "a minute's grace, as Go and the journey page give")
        #expect(StaleResults.isGone(route, now: thu(14, 11, second: 1)))
        let walk = Journey(departure: thu(14, 0), arrival: thu(14, 30),
                           legs: [Leg(mode: .walk, fromName: "A", toName: "B", departure: thu(14, 0), arrival: thu(14, 30))], sources: [])
        #expect(!StaleResults.isGone(walk, now: thu(15, 0)), "a walk leaves whenever you do")
    }

    @Test func laterTimesThatHaveGoneDropOffTheCard() {
        let times = [thu(14, 0), thu(14, 7, second: 30), thu(14, 12), thu(14, 20)]
        #expect(StaleResults.stillToCome(times, now: now) == [thu(14, 7, second: 30), thu(14, 12), thu(14, 20)],
                "14:00 has gone; 14:07 is inside its minute's grace")
        #expect(StaleResults.stillToCome(times, now: thu(14, 30)).isEmpty)
    }

    /// The card for the Jubilee leaving 14:00, with the same route at 14:12 and 14:20 folded in,
    /// and the journeys it was folded from (plus a Central route leaving at 14:12 too).
    private func foldedCard() -> (option: RouteOption, journeys: [Journey]) {
        let lead = journey(leaves: thu(14, 0)), at12 = journey(leaves: thu(14, 12)), at20 = journey(leaves: thu(14, 20))
        let other = journey(leaves: thu(14, 12), ride: 15, line: "Central")
        let option = RouteOption(journey: lead, otherDepartures: [at12.departure, at20.departure], providers: [.tfl],
                                 minutesLater: 4, reasons: [])
        return (option, [other, lead, at20, at12])
    }

    @Test func aCardLeadsWithTheNextDepartureItsRouteCanStillCatch() {
        let (option, journeys) = foldedCard()
        #expect(StaleResults.leading(option, in: journeys, now: thu(13, 59)) == option, "its own departure while it holds")
        let next = StaleResults.leading(option, in: journeys, now: thu(14, 3))
        #expect(next.journey.departure == thu(14, 12))
        #expect(next.journey.routeSignature == option.journey.routeSignature, "not the Central leaving then")
        #expect(next.otherDepartures == [thu(14, 20)], "Or leave at: the one after")
        #expect(next.minutesLater == 0, "+4 min was against the 14:00's arrival")
        #expect(!StaleResults.isGone(next.journey, now: thu(14, 3)), "not greyed")
        // All gone: greyed, saying the last one it could have caught.
        let last = StaleResults.leading(option, in: journeys, now: thu(14, 25))
        #expect(last.journey.departure == thu(14, 20))
        #expect(StaleResults.isGone(last.journey, now: thu(14, 25)))
        // A later train that isn't running is passed over for the one after.
        var closed = journeys
        closed[3].notices = [ServiceNotice(title: "Jubilee closed", detail: "", severity: .closed, source: .tfl, leg: closed[3].legs[1].id)]
        #expect(StaleResults.leading(option, in: closed, now: thu(14, 3)).journey.departure == thu(14, 20))
    }

    @Test func aCardMovedOnByTheClockKeepsABoardWithoutFetching() {
        let (option, journeys) = foldedCard()
        let rides = StaleResults.folded(option, in: journeys).compactMap { $0.transitLegs.first }
        #expect(rides.map(\.departure) == [option.journey.legs[1].departure, journeys[3].legs[1].departure, journeys[2].legs[1].departure])
        func departure(_ id: String, at time: Date) -> Departure {
            Departure(id: id, line: "Jubilee", mode: .tube, headsign: "Stratford", stopName: "Station",
                      stopCoordinate: .init(latitude: 51.5, longitude: -0.1), scheduled: time, expected: time,
                      isRealtime: true, isCancelled: false)
        }
        let board = DepartureBoard(stopName: "Station", departures: rides.enumerated().map { departure("d\($0.offset)", at: $0.element.departure) },
                                   plannedID: "d1")
        // Loaded for the 14:12 when the card appeared; the clock then moves it on to the 14:20.
        let loaded: (Leg) -> Loadable<DepartureBoard>? = { $0.id == rides[1].id ? .loaded(board) : nil }
        #expect(StaleResults.boardState(for: rides[2], among: rides, lookup: loaded)?.value?.plannedID == "d2")
        #expect(StaleResults.boardState(for: rides[1], among: rides, lookup: loaded)?.value?.plannedID == "d1", "its own")
        // One that is still loading or failed gives way to a loaded one; with none, it says so.
        let loading: (Leg) -> Loadable<DepartureBoard>? = { $0.id == rides[2].id ? .failed("No board") : loaded($0) }
        #expect(StaleResults.boardState(for: rides[2], among: rides, lookup: loading)?.value?.plannedID == "d2")
        let none: (Leg) -> Loadable<DepartureBoard>? = { $0.id == rides[2].id ? .loading : nil }
        if case .loading? = StaleResults.boardState(for: rides[2], among: rides, lookup: none) {} else { Issue.record("not loading") }
    }

    @Test func theBarFollowsTheLeadCardsDepartures() {
        let (option, journeys) = foldedCard()
        let reason = { (now: Date) in
            StaleResults.reason(time: .leaveNow, lead: StaleResults.leading(option, in: journeys, now: now).journey,
                                searchedAt: thu(13, 58), startsHere: false, searchedFrom: nil, here: nil, now: now)
        }
        #expect(reason(thu(14, 3)) == nil, "the 14:12 can still be caught")
        #expect(reason(thu(14, 25)) == .leadGone(at: thu(14, 20)))
    }

    @Test func aPromotedCardsBoardIsTheOneLoadedPointedAtItsTrain() {
        let (option, journeys) = foldedCard()
        let ride = option.journey.legs[1]
        func departure(_ id: String, at time: Date) -> Departure {
            Departure(id: id, line: "Jubilee", mode: .tube, headsign: "Stratford", stopName: "Station",
                      stopCoordinate: .init(latitude: 51.5, longitude: -0.1), scheduled: time, expected: time,
                      isRealtime: true, isCancelled: false)
        }
        let loaded = DepartureBoard(stopName: "Station", departures: [departure("a", at: ride.departure),
                                                                     departure("b", at: ride.departure.addingTimeInterval(12 * 60))],
                                    plannedID: "a")
        let promoted = StaleResults.leading(option, in: journeys, now: thu(14, 3)).journey.legs[1]
        #expect(StaleResults.board(loaded, pointedAt: promoted).plannedID == "b")
        #expect(StaleResults.board(loaded, pointedAt: ride).plannedID == "a")
        let beyond = journeys[2].legs[1]   // the 14:20's train, past what the board holds
        #expect(StaleResults.board(loaded, pointedAt: beyond).plannedID == nil)
    }

    @Test func theBarShowsOnceTheBestRouteHasLeftSinceTheSearch() {
        let lead = journey(leaves: thu(14, 10))
        let reason = { (now: Date) in
            StaleResults.reason(time: .leaveNow, lead: lead, searchedAt: thu(14, 5), startsHere: false,
                                searchedFrom: nil, here: nil, now: now)
        }
        #expect(reason(thu(14, 10, second: 30)) == nil)
        #expect(reason(thu(14, 12)) == .leadGone(at: thu(14, 10)))
    }

    @Test func theBarStaysAwayRightAfterASearch() {
        // A fresh answer whose best route had already left: searching again would give it back.
        let lead = journey(leaves: thu(14, 4))
        for at in [thu(14, 6), thu(14, 9)] {
            #expect(StaleResults.reason(time: .leaveNow, lead: lead, searchedAt: thu(14, 6), startsHere: false,
                                        searchedFrom: nil, here: nil, now: at) == nil)
        }
        // No fix for the search (it used the saved place) while the dot is elsewhere: what counts is
        // where you were when it searched, not the place it searched from.
        let here = Coordinate(latitude: 51.53, longitude: -0.12)
        #expect(StaleResults.reason(time: .leaveNow, lead: journey(leaves: thu(14, 20)), searchedAt: thu(14, 6), startsHere: true,
                                    searchedFrom: here, here: here, now: thu(14, 7)) == nil)
        #expect(StaleResults.reason(time: .leaveNow, lead: journey(leaves: thu(14, 20)), searchedAt: thu(14, 6), startsHere: true,
                                    searchedFrom: nil, here: here, now: thu(14, 7)) == nil, "no fix then: nothing to compare")
    }

    @Test func aLeaveNowListGoesOldAfterTenMinutes() {
        let lead = journey(leaves: thu(14, 40))
        let reason = { (time: TimeMode, now: Date) in
            StaleResults.reason(time: time, lead: lead, searchedAt: thu(14, 0), startsHere: false, searchedFrom: nil, here: nil, now: now)
        }
        #expect(reason(.leaveNow, thu(14, 9)) == nil)
        #expect(reason(.leaveNow, thu(14, 11)) == .old(minutes: 11))
        #expect(reason(.departAt(thu(9, 0, plusDays: 1)), thu(14, 30)) == nil, "tomorrow's list doesn't age by the hour")
    }

    @Test func movingWellAwayFromAStartHereShowsTheBar() {
        let from = Coordinate(latitude: 51.5, longitude: -0.1)
        let farther = Coordinate(latitude: 51.5045, longitude: -0.1)   // about 500 m north
        let nearer = Coordinate(latitude: 51.5027, longitude: -0.1)    // about 300 m north
        let reason = { (startsHere: Bool, here: Coordinate) in
            StaleResults.reason(time: .leaveNow, lead: journey(leaves: thu(14, 30)), searchedAt: thu(14, 6), startsHere: startsHere,
                                searchedFrom: from, here: here, now: thu(14, 8))
        }
        #expect(reason(true, farther) == .moved)
        #expect(reason(true, nearer) == nil)
        #expect(reason(false, farther) == nil, "a start you typed doesn't move with you")
    }

    @Test func aTripTimeThatHasPassedAsksToSearchFromNow() {
        let query = trip(.departAt(thu(13, 55)))
        #expect(StaleResults.reason(time: query.time, lead: journey(leaves: thu(14, 0)), searchedAt: thu(13, 50), startsHere: false,
                                    searchedFrom: nil, here: nil, now: thu(14, 10)) == .timePassed)
        let tapped = StaleResults.refreshed(query, for: .timePassed)
        #expect(tapped.query.time == .leaveNow)
        #expect(!tapped.searchesAgain, "the changed trip is searched by the page, once")
        let arrive = trip(.arriveBy(thu(14, 5)))
        #expect(RouteOptions.hasPassed(arrive.time, now: thu(14, 6)))
        #expect(!RouteOptions.hasPassed(.departAt(thu(14, 5)), now: thu(14, 6)))
    }

    @Test func clockTicksSearchNothingAndOneTapSearchesOnce() async throws {
        let run = RouteSearchRun()
        var starts: [JourneyQuery] = []
        var query = trip()
        await run.run(query, resolve: { $0 }, start: { starts.append($0) })
        let lead = journey(leaves: thu(14, 10))
        // The page works the bar out on every tick and every move: nothing searches.
        var reason: StaleResults.Reason?
        for second in stride(from: 0, to: 30 * 60, by: 15) {
            reason = StaleResults.reason(time: query.time, lead: lead, searchedAt: thu(14, 5), startsHere: true,
                                         searchedFrom: .init(latitude: 51.5, longitude: -0.1),
                                         here: .init(latitude: 51.5 + Double(second) / 1_000_000, longitude: -0.1),
                                         now: thu(14, 5).addingTimeInterval(TimeInterval(second)))
        }
        #expect(starts.count == 1)
        // A tap: the same trip again, once.
        let tapped = StaleResults.refreshed(query, for: try #require(reason))
        #expect(tapped.searchesAgain)
        await run.run(tapped.query, again: tapped.searchesAgain, resolve: { $0 }, start: { starts.append($0) })
        #expect(starts.count == 2)
        // A tap that changes the trip: the page's task runs it, once.
        query = trip(.departAt(thu(13, 0)))
        let fromNow = StaleResults.refreshed(query, for: .timePassed)
        await run.run(fromNow.query, again: fromNow.searchesAgain, resolve: { $0 }, start: { starts.append($0) })
        await run.run(fromNow.query, resolve: { $0 }, start: { starts.append($0) })
        #expect(starts.count == 3)
    }

    /// Holds a search at its location fix until the test opens it, and says when it's held.
    @MainActor private final class Gate {
        private var held: CheckedContinuation<Void, Never>?
        private var reached: CheckedContinuation<Void, Never>?

        func hold(_ trip: JourneyQuery) async -> JourneyQuery {
            reached?.resume()
            reached = nil
            await withCheckedContinuation { held = $0 }
            return trip
        }

        func untilHeld() async {
            guard held == nil else { return }
            await withCheckedContinuation { reached = $0 }
        }

        func open() {
            held?.resume()
            held = nil
        }
    }

    // Waits on a gate: a regression fails here instead of hanging the run.
    @Test(.timeLimit(.minutes(1))) func theLeadBoardReachesFromTheSearchItsRoutesCameFrom() async {
        let run = RouteSearchRun()
        let fromNow = trip()
        await run.run(fromNow, resolve: { $0 }, start: { _ in })
        // Options closed on 09:00 tomorrow: its search waits for a fix, over today's routes.
        var tomorrow = fromNow
        tomorrow.time = .departAt(thu(9, 0, plusDays: 1))
        let gate = Gate()
        let waiting = Task { await run.run(tomorrow, resolve: gate.hold, start: { _ in }) }
        await gate.untilHeld()
        #expect(run.isWaiting)
        #expect(run.listed(tomorrow) == fromNow, "the routes on show are today's")
        // So today's train, a 4-minute walk away, is still one you can get to, not dimmed as if
        // you were setting off tomorrow.
        let route = journey(leaves: thu(14, 10))
        let reach = Reach.forRide(route.legs[1], of: route, leaving: run.listed(tomorrow).time)
        #expect(reach.earliest(at: now) == thu(14, 12))
        gate.open()
        await waiting.value
        #expect(run.listed(tomorrow) == tomorrow, "once its search starts, the list is the new trip's")
    }

    // MARK: Share

    /// The Jubilee from Station: the planned 14:12 running 3 min late, into Canary Wharf at 14:35.
    private func board(for leg: Leg, plannedLate minutes: Double, later: Bool = true) -> DepartureBoard {
        func departure(_ id: String, at scheduled: Date, late: Double) -> Departure {
            let expected = scheduled.addingTimeInterval(late * 60)
            return Departure(id: id, line: "Jubilee", mode: .tube, headsign: "Stratford", stopName: "Station",
                             stopCoordinate: .init(latitude: 51.5, longitude: -0.1), scheduled: scheduled, expected: expected,
                             isRealtime: true, isCancelled: false, arrivalThere: expected.addingTimeInterval(leg.duration))
        }
        var departures = [departure("planned", at: leg.departure, late: minutes)]
        if later { departures.append(departure("next", at: leg.departure.addingTimeInterval(5 * 60), late: 0)) }
        return DepartureBoard(stopName: "Station", departures: departures, plannedID: "planned")
    }

    @Test func shareSendsTheLiveArrival() {
        let route = journey(leaves: thu(14, 8))   // the Jubilee 14:12 to 14:32, then 3 min: 14:35
        let ride = route.legs[1]
        let live = JourneySheet.liveTimes(route, now: now) { $0.id == ride.id ? board(for: ride, plannedLate: 3) : nil }
        let text = JourneySheet.shareText(route, live: live, destination: "B", now: now, calendar: calendar)
        #expect(text.contains("Arriving about 14:38"), "\(text)")
        #expect(text.contains("On my way to B, taking the Jubilee"))
    }

    @Test func aGuessIsNotSentAsTheArrival() {
        // The planned train has gone and the board knows nothing later: Go would guess.
        let route = journey(leaves: thu(13, 50))
        let ride = route.legs[1]
        let live = JourneySheet.liveTimes(route, now: now) { $0.id == ride.id ? board(for: ride, plannedLate: 0, later: false) : nil }
        let text = JourneySheet.shareText(route, live: live, destination: "B", now: now, calendar: calendar)
        #expect(!text.contains("Arriving"), "\(text)")
        #expect(!text.contains(route.arrival.clock), "the planned arrival can't happen either")
    }

    @Test func anArrivalOffATrainTheWalkCantReachIsNotSent() {
        // Set off at 14:05 with a 4 min walk to the 14:09. Shared at 14:08, the walk there runs to
        // 14:12, so the 14:09 can't be the train: the page's strip has it dimmed.
        let route = journey(leaves: thu(14, 5))
        let ride = route.legs[1]
        let live = JourneySheet.liveTimes(route, now: now) { $0.id == ride.id ? board(for: ride, plannedLate: 0) : nil }
        let text = JourneySheet.shareText(route, live: live, destination: "B", now: now, calendar: calendar)
        #expect(!text.contains("Arriving"), "\(text)")
        // A minute after setting off the walk still makes it: the arrival goes.
        let early = JourneySheet.liveTimes(route, now: thu(14, 5)) { $0.id == ride.id ? board(for: ride, plannedLate: 0) : nil }
        #expect(JourneySheet.shareText(route, live: early, destination: "B", now: thu(14, 5), calendar: calendar)
                    .contains("Arriving about \(route.arrival.clock)"))
    }

    @Test func aTripForLaterSaysItsDayWhenShared() {
        let route = journey(leaves: thu(9, 45, plusDays: 1))
        let live = JourneySheet.liveTimes(route, now: now) { _ in nil }
        let text = JourneySheet.shareText(route, live: live, destination: "B", now: now, calendar: calendar)
        #expect(!text.hasPrefix("On my way"), "\(text)")
        #expect(text.contains("tomorrow at 09:45"), "\(text)")
        #expect(text.contains("Arriving about \(route.arrival.clock)"))
    }

    // MARK: The timeline's "Now"

    @Test func nowOnlyWhileTheTripIsUnderWay() {
        // Under way: done, the step you're on, still to come.
        #expect((0..<4).map { Itinerary.state($0, legIndex: 1, upcoming: false, arrived: false) } == [.done, .current, .planned, .planned])
        // Set for tomorrow: nothing is happening yet.
        #expect((0..<4).map { Itinerary.state($0, legIndex: 0, upcoming: true, arrived: false) } == [.planned, .planned, .planned, .planned])
        // Arrived: the last step is done, not "Now".
        #expect((0..<4).map { Itinerary.state($0, legIndex: 3, upcoming: false, arrived: true) } == [.done, .done, .done, .done])
    }
}
