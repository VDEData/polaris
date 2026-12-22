import Foundation
import Testing
@testable import Polaris

/// Times that stay honest: a list that says when it has gone out of date (and only searches on a
/// tap), a time set for later that keeps its hour and says its day, a past time that never runs
/// silently, Share with the live arrival, and a timeline that only says "Now" while you travel.
@MainActor
struct HonestTimesTests {
    /// London time in British English, whatever the device is set to: the labels take the zone
    /// and the locale from the calendar they're given.
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        calendar.locale = Locale(identifier: "en_GB")
        return calendar
    }()

    /// "14:05" on the test's calendar, worked out here rather than by the code under test.
    private func clock(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: calendar.locale!, calendar: calendar, timeZone: calendar.timeZone)
            .hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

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
        #expect(RouteOptions.day(saturday, now: now, calendar: calendar) == "Sat 12 Dec")
        #expect(RouteOptions.summary(time: .departAt(saturday), sort: .fastest, filters: 0, now: now, calendar: calendar)
                == "Depart 09:00 Sat 12 Dec · Fastest first")
        #expect(RouteOptions.summary(time: .departAt(thu(18, 0)), sort: .best, filters: 0, now: now, calendar: calendar) == "Depart 18:00")
        #expect(RouteOptions.day(thu(23, 59), now: now, calendar: calendar) == nil)
    }

    @Test func theRoutesHeaderSaysTheDayWhenItIsntToday() {
        #expect(RouteOptions.dayHeading(thu(18, 0), now: now, calendar: calendar) == nil, "today needs no day")
        let tomorrow = RouteOptions.dayHeading(thu(9, 0, plusDays: 1), now: now, calendar: calendar)
        #expect(tomorrow == "Tomorrow, Fri 11 Dec")
        #expect(RouteOptions.dayHeading(thu(9, 0, plusDays: 2), now: now, calendar: calendar) == "Sat 12 Dec")
    }

    @Test func theJourneySaysItsDay() {
        let tomorrow = journey(leaves: thu(9, 45, plusDays: 1))
        #expect(JourneySheet.leaveText(tomorrow, now: now, calendar: calendar) == "Leave tomorrow at 09:45")
        let later = journey(leaves: thu(18, 0))
        #expect(JourneySheet.leaveText(later, now: now, calendar: calendar) == "Leave at 18:00")
        let saturday = journey(leaves: thu(9, 45, plusDays: 2))
        #expect(JourneySheet.leaveText(saturday, now: now, calendar: calendar) == "Leave Sat 12 Dec at 09:45")
    }

    @Test func aPassedTimeRollsOverMidnightAndSaysSo() {
        // Late on Thursday: a time gone today moves to Friday, and the labels say tomorrow.
        let late = thu(23, 55)
        #expect(RouteOptions.settled(.departAt(thu(23, 30)), now: late, calendar: calendar) == .departAt(thu(23, 30, plusDays: 1)))
        #expect(RouteOptions.passedNote(.departAt(thu(23, 30)), now: late, calendar: calendar)
                == "23:30 has passed today, so this plans for tomorrow, Fri 11 Dec")
        #expect(RouteOptions.timeLabel(.departAt(thu(0, 10, plusDays: 1)), now: late, calendar: calendar) == "Depart 00:10 tomorrow")
        #expect(RouteOptions.dayHeading(thu(0, 10, plusDays: 1), now: late, calendar: calendar) == "Tomorrow, Fri 11 Dec")
        // Just past midnight Friday is today: the same 00:10 loses its day, and Thursday's 23:50,
        // gone, moves to tonight's and says so (it said nothing, being today).
        let early = thu(0, 5, plusDays: 1)
        #expect(RouteOptions.timeLabel(.departAt(thu(0, 10, plusDays: 1)), now: early, calendar: calendar) == "Depart 00:10")
        #expect(RouteOptions.dayHeading(thu(0, 10, plusDays: 1), now: early, calendar: calendar) == nil)
        #expect(RouteOptions.settled(.departAt(thu(23, 50)), now: early, calendar: calendar) == .departAt(thu(23, 50, plusDays: 1)))
        #expect(RouteOptions.timeLabel(.departAt(thu(23, 50, plusDays: 1)), now: early, calendar: calendar) == "Depart 23:50")
        #expect(RouteOptions.passedNote(.departAt(thu(23, 50)), now: early, calendar: calendar)
                == "23:50 has passed, so this plans for later today")
        #expect(JourneySheet.leaveText(journey(leaves: thu(9, 45, plusDays: 2)), now: early, calendar: calendar) == "Leave tomorrow at 09:45")
    }

    @Test func theNoteChangesOnlyAtTheMomentsItIsRedrawn() {
        // Options left open: the sheet redraws its note at these moments, and between them Done
        // (`settled`, read at the tap) does what the note last said.
        let changes = RouteOptions.noteChanges(.departAt(thu(14, 0)), now: thu(14, 5), calendar: calendar)
        #expect(changes.count == 2)
        #expect(RouteOptions.passedNote(.departAt(thu(14, 0)), now: changes[0].addingTimeInterval(-0.002), calendar: calendar) == nil)
        #expect(RouteOptions.passedNote(.departAt(thu(14, 0)), now: changes[0], calendar: calendar)?.contains("tomorrow") == true)
        #expect(RouteOptions.settled(.departAt(thu(14, 0)), now: changes[0], calendar: calendar) == .departAt(thu(14, 0, plusDays: 1)))
        #expect(changes[1] == thu(0, 0, plusDays: 1), "and at midnight, when its day words move on")
        let arrive = RouteOptions.noteChanges(.arriveBy(thu(14, 30)), now: now, calendar: calendar)
        #expect(RouteOptions.passedNote(.arriveBy(thu(14, 30)), now: arrive[0].addingTimeInterval(-0.002), calendar: calendar) == nil)
        #expect(RouteOptions.passedNote(.arriveBy(thu(14, 30)), now: arrive[0], calendar: calendar) != nil)
        #expect(RouteOptions.noteChanges(.leaveNow, now: now, calendar: calendar) == [thu(0, 0, plusDays: 1)])
    }

    @Test func withTheDevicesCalendarTheLabelsReadAsDateClock() {
        // As the app calls them (the device's calendar), the labels' clock is the one every other
        // time on screen uses, in the afternoon too, where a 12-hour clock would differ.
        let afternoon = Calendar.current.date(bySettingHour: 14, minute: 30, second: 0, of: .now)!
        #expect(RouteOptions.clock(afternoon) == afternoon.clock)
        #expect(RouteOptions.timeLabel(.departAt(afternoon), now: afternoon) == "Depart \(afternoon.clock)")
        #expect(JourneySheet.leaveText(journey(leaves: afternoon), now: afternoon - 2 * 3600) == "Leave at \(afternoon.clock)")
    }

    @Test func aPassedTimeKeepsItsHourOverAClockChange() {
        // The clocks go forward at 01:00 on Sunday 29 March 2026 and back at 02:00 on Sunday
        // 25 October: Sunday's 09:00 is 23 or 25 hours after Saturday's, and still 09:00.
        for (month, day, name) in [(3, 28, "Sun 29 Mar"), (10, 24, "Sun 25 Oct")] {
            let saturday = { (hour: Int, minute: Int) in
                calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
            }
            let settled = RouteOptions.settled(.departAt(saturday(9, 0)), now: saturday(12, 0), calendar: calendar)
            #expect(clock(settled.date) == "09:00", "\(name)")
            #expect(abs(settled.date.timeIntervalSince(saturday(9, 0)) - 24 * 3600) == 3600, "\(name): a day an hour short or long")
            #expect(RouteOptions.timeLabel(settled, now: saturday(12, 0), calendar: calendar) == "Depart 09:00 tomorrow")
            #expect(RouteOptions.passedNote(.departAt(saturday(9, 0)), now: saturday(12, 0), calendar: calendar)
                    == "09:00 has passed today, so this plans for tomorrow, \(name)")
            #expect(RouteOptions.dayHeading(settled.date, now: saturday(12, 0), calendar: calendar) == "Tomorrow, \(name)")
        }
        // 01:30 on 29 March never comes: Saturday's 01:30 moves to a time that does, on Sunday,
        // and every label shows that time rather than the one set.
        let saturday0130 = calendar.date(from: DateComponents(year: 2026, month: 3, day: 28, hour: 1, minute: 30))!
        let noon = calendar.date(from: DateComponents(year: 2026, month: 3, day: 28, hour: 12))!
        let settled = RouteOptions.settled(.departAt(saturday0130), now: noon, calendar: calendar)
        #expect(clock(settled.date) != "01:30", "\(clock(settled.date))")
        #expect(RouteOptions.day(settled.date, now: noon, calendar: calendar) == "tomorrow")
        #expect(RouteOptions.timeLabel(settled, now: noon, calendar: calendar) == "Depart \(clock(settled.date)) tomorrow")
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

    @Test func aCardMovedOnBorrowsTheBoardAlreadyLoaded() {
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
        // Where you were when it searched is what counts: a few steps since is nothing (the control:
        // well away, it's out of date). With no fix then (it used the saved place) the dot now being
        // well away says nothing either: there is nothing to compare it with.
        let then = Coordinate(latitude: 51.53, longitude: -0.12)
        let steps = Coordinate(latitude: 51.5302, longitude: -0.12)   // about 20 m on
        let away = Coordinate(latitude: 51.545, longitude: -0.12)     // about 1.7 km on
        let moved = { (from: Coordinate?, here: Coordinate) in
            StaleResults.reason(time: .leaveNow, lead: journey(leaves: thu(14, 20)), searchedAt: thu(14, 6), startsHere: true,
                                searchedFrom: from, here: here, now: thu(14, 7))
        }
        #expect(moved(then, steps) == nil)
        #expect(moved(then, away) == .moved)
        #expect(moved(nil, away) == nil, "no fix then: nothing to compare")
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

    @Test func aTapOnTheBarSearchesOnce() async throws {
        // (What the page's clock does is work the bar out with `reason`, which only reads what it's
        // given: no search hangs off the clock.)
        let run = RouteSearchRun()
        var starts: [JourneyQuery] = []
        var query = trip()
        await run.run(query, resolve: { $0 }, start: { starts.append($0) })
        #expect(starts.count == 1)
        let reason = StaleResults.reason(time: query.time, lead: journey(leaves: thu(14, 10)), searchedAt: thu(14, 5), startsHere: false,
                                         searchedFrom: nil, here: nil, now: thu(14, 34))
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

    /// What the route's page has at `at`, and so what its Share sends.
    private func shared(_ route: Journey, at: Date, board: DepartureBoard?) -> TripTimeline {
        PlannedTrip.make(route, leaving: .leaveNow, now: at) { $0.id == route.legs[1].id ? board : nil }.shared
    }

    @Test func shareSendsTheLiveArrival() {
        let route = journey(leaves: thu(14, 8))   // the Jubilee 14:12 to 14:32, then 3 min: 14:35
        let live = shared(route, at: now, board: board(for: route.legs[1], plannedLate: 3))
        let text = JourneySheet.shareText(route, live: live, destination: "B", now: now, calendar: calendar)
        #expect(text.contains("Arriving about 14:38"), "\(text)")
        #expect(text.contains("On my way to B, taking the Jubilee"))
    }

    @Test func aGuessIsNotSentAsTheArrival() {
        // The planned train has gone and the board knows nothing later: Go would guess.
        let route = journey(leaves: thu(13, 50))
        let live = shared(route, at: now, board: board(for: route.legs[1], plannedLate: 0, later: false))
        let text = JourneySheet.shareText(route, live: live, destination: "B", now: now, calendar: calendar)
        #expect(!text.contains("Arriving"), "\(text)")
        #expect(!text.contains(clock(route.arrival)), "the planned arrival can't happen either")
    }

    @Test func theArrivalSharedIsOffATrainYouCanWalkTo() {
        // Set off at 14:05 with a 4 min walk to the 14:09. Shared at 14:08, the walk there runs to
        // 14:12, so the 14:09 can't be the train: the page has gone on to the 14:14.
        let route = journey(leaves: thu(14, 5))
        let ride = route.legs[1]
        let live = shared(route, at: now, board: board(for: ride, plannedLate: 0))
        #expect(JourneySheet.shareText(route, live: live, destination: "B", now: now, calendar: calendar).contains("Arriving about 14:37"))
        // With nothing after it, the page can only show the one you'd miss: no arrival goes.
        let none = shared(route, at: now, board: board(for: ride, plannedLate: 0, later: false))
        #expect(!JourneySheet.shareText(route, live: none, destination: "B", now: now, calendar: calendar).contains("Arriving"))
        // A minute after setting off the walk still makes it: the arrival goes.
        let early = shared(route, at: thu(14, 5), board: board(for: ride, plannedLate: 0))
        #expect(JourneySheet.shareText(route, live: early, destination: "B", now: thu(14, 5), calendar: calendar)
                    .contains("Arriving about \(clock(route.arrival))"))
    }

    @Test func aTripForLaterSaysItsDayWhenShared() {
        let route = journey(leaves: thu(9, 45, plusDays: 1))
        let live = PlannedTrip.make(route, leaving: .departAt(route.departure), now: now) { _ in nil }.shared
        let text = JourneySheet.shareText(route, live: live, destination: "B", now: now, calendar: calendar)
        #expect(!text.hasPrefix("On my way"), "\(text)")
        #expect(text.contains("tomorrow at 09:45"), "\(text)")
        #expect(text.contains("Arriving about \(clock(route.arrival))"))
    }

    // MARK: The timeline's "Now"

    @Test func nowOnlyWhileTheTripIsUnderWay() {
        // Under way: done, the step you're on, still to come.
        #expect((0..<4).map { RouteSteps.state($0, legIndex: 1, upcoming: false, arrived: false) } == [.done, .current, .planned, .planned])
        // Set for tomorrow: nothing is happening yet.
        #expect((0..<4).map { RouteSteps.state($0, legIndex: 0, upcoming: true, arrived: false) } == [.planned, .planned, .planned, .planned])
        // Arrived: the last step is done, not "Now".
        #expect((0..<4).map { RouteSteps.state($0, legIndex: 3, upcoming: false, arrived: true) } == [.done, .done, .done, .done])
    }
}
