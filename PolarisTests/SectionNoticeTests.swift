import Foundation
import Testing
@testable import Polaris

/// One status per line, naming the part of the line it covers, and only on rides that use it.
/// TfL gives a line two statuses at once when parts of it differ ("Severe delays between Earl's
/// Court and Edgware Road … MINOR DELAYS on the rest of the line"), both carrying the same words.
struct SectionNoticeTests {
    /// While the recorded week's District status (severe between Earl's Court and Edgware Road,
    /// minor on the rest) was current.
    static let districtWeek = Time.iso("2026-11-09T15:00:00Z")!

    static func ride(_ line: String, from: String, to: String, via: [String] = [], at: Date = NotRunningTests.afternoon,
                     mode: LegMode = .tube) -> Leg {
        Leg(mode: mode, line: line, fromName: from, toName: to, departure: at, arrival: at + 600, intermediateStops: via)
    }

    static func week() throws -> NetworkStatus {
        try NetworkStatus.parse(lines: ProviderParsingTests.fixture("tfl-line-status-week"), stops: Data("[]".utf8))
    }

    /// The Central as critics saw it on 9 December: severe at both ends, minor in the middle.
    static let centralWords = "Central Line: Severe delays between White City and Ealing Broadway / West Ruislip and between Leytonstone and Epping / Hainault via Newbury Park MINOR DELAYS on the rest of the line due to an earlier signal failure at Queensway. Tickets are being accepted on London Buses, Elizabeth Line, Chiltern Railways and Greater Anglia services via any reasonable route."

    static var central: NetworkStatus {
        NetworkStatus(lines: [
            .init(name: "Central", key: "central", severity: 6, summary: "Severe Delays", reason: centralWords, isNationalRail: false, periods: []),
            .init(name: "Central", key: "central", severity: 9, summary: "Minor Delays", reason: centralWords, isNationalRail: false, periods: []),
        ], stops: [])
    }

    // MARK: Reading TfL's words

    @Test func readsEachPartOfTheMessage() {
        let clauses = NetworkStatus.clauses(Self.centralWords)
        let severe = try? #require(clauses.first { $0.status == "severe delays" })
        #expect(severe?.sections.map(\.from) == [["White City"], ["Leytonstone"]])
        #expect(severe?.sections.map(\.to) == [["Ealing Broadway", "West Ruislip"], ["Epping", "Hainault"]])
        #expect(severe?.via == ["Newbury Park"])
        #expect(clauses.first { $0.status == "minor delays" }?.isRest == true)

        // A stray comma after "between", as TfL wrote it on a quieter day.
        let quiet = NetworkStatus.clauses("Central Line: Minor delays between North Acton and Ealing Broadway / West Ruislip and between, Leytonstone and Epping / Hainault via Newbury Park due to train cancellations. GOOD SERVICE on the rest of the line.")
        #expect(quiet.first?.sections.map(\.from) == [["North Acton"], ["Leytonstone"]])
        #expect(quiet.contains { $0.status == "good service" && $0.isRest })

        let northern = NetworkStatus.clauses("Northern Line: Minor delays between Camden Town and Kennington via Charing Cross due to a points failure at Kennington. GOOD SERVICE on the rest of the line.")
        #expect(northern.first?.sections.first?.text == "Camden Town to Kennington")
        #expect(northern.first?.via == ["Charing Cross"])

        // No section named: the whole line.
        #expect(NetworkStatus.clauses("Bakerloo Line: Severe delays while we fix a signal failure at Baker Street.").first?.sections == [])
    }

    // MARK: One status per line, on the part you ride

    @Test func aRideThroughTheSevereStretchGetsThatAloneNamed() throws {
        let status = try Self.week()
        let through = Self.ride("District", from: "Earl's Court", to: "Edgware Road",
                                via: ["High Street Kensington", "Notting Hill Gate", "Bayswater", "Paddington"], at: Self.districtWeek)
        let notices = status.notices(for: through)
        #expect(notices.count == 1)
        #expect(notices.first?.title == "Severe delays on the District")
        #expect(notices.first?.section == "Earl's Court to Edgware Road")
        #expect(notices.first?.severity == .delays)
    }

    @Test func aRideThatCantBePlacedGetsTheWorstStatusWithItsStretch() throws {
        // Victoria to Tower Hill calls at neither Earl's Court nor Edgware Road. Without the line's
        // station order that looks the same as a ride inside the stretch: the severe status, named.
        let status = try Self.week()
        let east = Self.ride("District", from: "Victoria", to: "Tower Hill",
                             via: ["St. James's Park", "Westminster", "Embankment", "Temple", "Blackfriars", "Mansion House",
                                   "Cannon Street", "Monument"], at: Self.districtWeek)
        let notices = status.notices(for: east)
        #expect(notices.map(\.title) == ["Severe delays on the District"])
        #expect(notices.first?.severity == .delays)
        #expect(notices.first?.section == "Earl's Court to Edgware Road")
    }

    @Test func theCriticsCentralRidesEachGetOneStatus() {
        let status = Self.central
        // Ealing Broadway to Bank rides the severe western stretch, named the way it's ridden.
        let ealing = status.notices(for: Self.ride("Central", from: "Ealing Broadway", to: "Bank",
            via: ["West Acton", "North Acton", "East Acton", "White City", "Shepherd's Bush", "Holland Park", "Notting Hill Gate",
                  "Queensway", "Lancaster Gate", "Marble Arch", "Bond Street", "Oxford Circus", "Tottenham Court Road", "Holborn",
                  "Chancery Lane", "St. Paul's"]))
        #expect(ealing.count == 1)
        #expect(ealing.first?.severity == .delays)
        #expect(ealing.first?.section == "Ealing Broadway to White City")
        // Bond Street to Notting Hill Gate, Liverpool Street westward and Holborn eastward touch no end
        // of either severe stretch. They can't be placed without station order, so each gets the
        // worst status once, the stretches named, rather than a milder one that may not be theirs.
        for leg in [Self.ride("Central", from: "Bond Street", to: "Notting Hill Gate", via: ["Marble Arch", "Lancaster Gate", "Queensway"]),
                    Self.ride("Central", from: "Liverpool Street", to: "Notting Hill Gate", via: ["Bank", "St. Paul's", "Chancery Lane", "Holborn"]),
                    Self.ride("Central", from: "Holborn", to: "Liverpool Street", via: ["Chancery Lane", "St. Paul's", "Bank"])] {
            let notices = status.notices(for: leg)
            #expect(notices.map(\.title) == ["Severe delays on the Central"], "\(leg.fromName)")
            #expect(notices.first?.section == "White City to Ealing Broadway / West Ruislip and Leytonstone to Epping / Hainault", "\(leg.fromName)")
        }
        // Passing an end mid-ride rides part of the stretch; so does starting at one end.
        #expect(status.notices(for: Self.ride("Central", from: "Stratford", to: "Woodford", via: ["Leyton", "Leytonstone", "Snaresbrook",
                                                                                               "South Woodford"])).first?.severity == .delays)
        #expect(status.notices(for: Self.ride("Central", from: "West Ruislip", to: "Hanger Lane", via: ["Ruislip Gardens", "South Ruislip",
                                                                                                   "Northolt", "Greenford", "Perivale"])).first?.severity == .delays)
    }

    @Test func aMinorStretchTheRideMayBeOnIsToldWithItsStretch() throws {
        // "Minor delays between Wembley Park and Stanmore … GOOD SERVICE on the rest of the line."
        let status = try DisruptionTests.status()
        let south = status.notices(for: Self.ride("Jubilee", from: "London Bridge", to: "Canary Wharf",
                                                  via: ["Bermondsey", "Canada Water"]))
        #expect(south.map(\.title) == ["Minor delays on the Jubilee"])
        #expect(south.first?.section == "Wembley Park to Stanmore")
        let north = status.notices(for: Self.ride("Jubilee", from: "Baker Street", to: "Stanmore",
                                                  via: ["St. John's Wood", "Swiss Cottage", "Finchley Road", "West Hampstead", "Kilburn",
                                                        "Willesden Green", "Dollis Hill", "Neasden", "Wembley Park", "Kingsbury",
                                                        "Queensbury", "Canons Park"]))
        #expect(north.map(\.title) == ["Minor delays on the Jubilee"])
        #expect(north.first?.section == "Wembley Park to Stanmore")
    }

    /// A Central status with one named stretch, and what TfL says of the rest of the line.
    static func central(rest: String) -> NetworkStatus {
        let words = "Central Line: Severe delays between White City and Ealing Broadway due to a signal failure. \(rest)"
        var lines: [NetworkStatus.Line] = [.init(name: "Central", key: "central", severity: 6, summary: "Severe Delays", reason: words,
                                                 isNationalRail: false, periods: [])]
        if rest.hasPrefix("MINOR") {
            lines.append(.init(name: "Central", key: "central", severity: 9, summary: "Minor Delays", reason: words,
                               isNationalRail: false, periods: []))
        }
        return NetworkStatus(lines: lines, stops: [])
    }

    /// North Acton to West Acton calls at neither end of White City to Ealing Broadway, yet sits
    /// inside it. Without the line's station order a ride can't be placed, so the stretch is told.
    static let insideTheStretch = ride("Central", from: "North Acton", to: "West Acton")

    @Test func aRideTheStretchMayHoldKeepsItsStatusNamed() {
        let notices = Self.central(rest: "MINOR DELAYS on the rest of the line.").notices(for: Self.insideTheStretch)
        #expect(notices.map(\.title) == ["Severe delays on the Central"])
        #expect(notices.first?.severity == .delays)
        #expect(notices.first?.section == "White City to Ealing Broadway")
    }

    @Test func aRideTheStretchMayHoldKeepsItsStatusWhenTheRestRunsWell() {
        let notices = Self.central(rest: "GOOD SERVICE on the rest of the line.").notices(for: Self.insideTheStretch)
        #expect(notices.map(\.title) == ["Severe delays on the Central"])
        #expect(notices.first?.section == "White City to Ealing Broadway")
    }

    @Test func aStretchNamedViaAStationCountsThatStation() {
        let words = "Northern Line: Minor delays between Camden Town and Kennington via Charing Cross due to a points failure at Kennington. GOOD SERVICE on the rest of the line."
        let status = NetworkStatus(lines: [.init(name: "Northern", key: "northern", severity: 9, summary: "Minor Delays", reason: words,
                                                 isNationalRail: false, periods: [])], stops: [])
        // Euston to Waterloo goes by Charing Cross, inside the stretch.
        #expect(status.notices(for: Self.ride("Northern", from: "Euston", to: "Waterloo",
            via: ["Warren Street", "Goodge Street", "Tottenham Court Road", "Leicester Square", "Charing Cross", "Embankment"])).count == 1)
        // The Bank branch touches no end of it: it can't be placed, so it is told, the stretch named.
        let bank = status.notices(for: Self.ride("Northern", from: "Euston", to: "Moorgate", via: ["King's Cross St. Pancras", "Angel", "Old Street"]))
        #expect(bank.map(\.section) == ["Camden Town to Kennington"])
    }

    // MARK: Closures

    @Test func aClosureTheStationsListIsntOnARideElsewhereOnTheLine() {
        // The Piccadilly's Rayners Lane to Uxbridge suspension, listed at its stations: a ride in
        // central London gets nothing about it (critic-2, Russell Square).
        let status = Demo.disruptedNetwork
        #expect(status.notices(for: Self.ride("Piccadilly", from: "Russell Square", to: "Holborn")).isEmpty)
        // Riding into it still gets the closure, once.
        let into = status.notices(for: Self.ride("Piccadilly", from: "Uxbridge", to: "Acton Town", via: Demo.branch + ["Rayners Lane", "South Harrow"]))
        #expect(into.count == 1)
        #expect(into.first?.severity == .closed)
        #expect(into.first?.section == "Uxbridge to Rayners Lane")
    }

    @Test func aSuspensionNeverLooksMild() {
        // The line status alone, no station list: a ride from the stretch's end is told, as a closure.
        var status = Demo.disruptedNetwork
        status.stops = []
        let notices = status.notices(for: Self.ride("Piccadilly", from: "Rayners Lane", to: "Acton Town", via: ["South Harrow", "Sudbury Hill"]))
        let notice = try? #require(notices.first)
        #expect(notices.count == 1)
        #expect(notice?.isClosure == true)
        #expect(notice.map(NoticeStyle.warns) == true)
        #expect(notice.map(NoticeStyle.symbol) == "exclamationmark.triangle.fill")
        // Plain minor delays are only worth knowing.
        let minor = ServiceNotice(title: "Minor delays on the Jubilee", detail: "", severity: .minor, source: .tfl, leg: UUID())
        #expect(!NoticeStyle.warns(minor))
        #expect(NoticeStyle.symbol(minor) == "info.circle")
    }

    @Test func aTripSavedBeforeSectionsStillOpens() throws {
        // A trip.json written by the build before notices named their section.
        let saved = #"{"title":"Severe delays on the Central","detail":"","severity":1,"source":"tfl","leg":"6F9619FF-8B86-D011-B42D-00C04FC964FF"}"#
        let notice = try JSONDecoder().decode(ServiceNotice.self, from: Data(saved.utf8))
        #expect(notice.section == nil)
        #expect(notice.isClosure == nil)
        #expect(notice.severity == .delays)
    }

    // MARK: The results banner

    @Test func theBannerSaysEachMessageOnce() {
        let words = Self.centralWords
        let leg = UUID()
        let severe = ServiceNotice(title: "Severe delays on the Central", detail: words, severity: .delays, source: .tfl, leg: leg,
                                   section: "Ealing Broadway to White City")
        let other = ServiceNotice(title: "Severe delays on the Central", detail: words, severity: .delays, source: .tfl, leg: UUID(),
                                  section: "West Ruislip to White City")
        let minor = ServiceNotice(title: "Minor delays on the Central", detail: words, severity: .minor, source: .tfl, leg: UUID())
        let jubilee = ServiceNotice(title: "Minor delays on the Jubilee", detail: "Jubilee Line: Minor delays.", severity: .minor, source: .tfl, leg: UUID())
        let shown = Notices.shown([minor, jubilee, other, severe, severe])
        #expect(shown.count == 2)
        #expect(shown.first?.title == "Severe delays on the Central")
        #expect(shown.first?.section == "West Ruislip to White City and Ealing Broadway to White City"
            || shown.first?.section == "Ealing Broadway to White City and West Ruislip to White City")
        #expect(shown.last?.title == "Minor delays on the Jubilee")
    }

    @Test func theOpenedBannerShowsTheWordsInFullForOneNoticeOrBigText() {
        #expect(NoticeList.wordsInFull(count: 1, accessibilitySize: false))
        #expect(NoticeList.wordsInFull(count: 3, accessibilitySize: true))
        #expect(NoticeList.wordsInFull(count: 1, accessibilitySize: true))
        // Several at the default sizes: three lines each, and a tap for the rest.
        #expect(!NoticeList.wordsInFull(count: 3, accessibilitySize: false))
    }

    @Test func theBannerShowsAnotherStretchOfACardsMessage() {
        let words = Self.centralWords
        func severe(_ section: String) -> ServiceNotice {
            ServiceNotice(title: "Severe delays on the Central", detail: words, severity: .delays, source: .tfl, leg: UUID(), section: section)
        }
        let card = severe("Ealing Broadway to White City")
        let below = severe("Leytonstone to Epping")
        let banner = Notices.shown([card, below], besides: [card])
        #expect(banner.map(\.section) == ["Leytonstone to Epping"])
        // The card's own stretch alone: nothing more to say.
        #expect(Notices.shown([card, card], besides: [card]).isEmpty)
    }

    @Test func theBannerOpensToTheOperatorsWords() {
        let notice = ServiceNotice(title: "Severe delays on the Central", detail: Self.centralWords, severity: .delays, source: .tfl, leg: UUID())
        #expect(NoticeList.words(notice).hasPrefix("Severe delays between White City"))
        // With nothing more from TfL, it says so rather than opening to nothing.
        let bare = ServiceNotice(title: "Minor delays on the Jubilee", detail: "", severity: .minor, source: .tfl, leg: UUID())
        #expect(!NoticeList.words(bare).isEmpty)
        #expect(NoticeList.words(bare) != bare.title)
    }

    @Test func theFoldedHeadlineIsShort() {
        func notice(_ title: String, _ severity: ServiceNotice.Severity) -> ServiceNotice {
            ServiceNotice(title: title, detail: "", severity: severity, source: .tfl, leg: UUID())
        }
        #expect(NoticeList.headline(notice("Part closure on the Piccadilly", .closed)) == "Piccadilly part closed")
        #expect(NoticeList.headline(notice("Severe delays on the Central", .delays)) == "Central delays")
        #expect(NoticeList.headline(notice("Minor delays on the Jubilee", .minor)) == "Jubilee delays")
        #expect(NoticeList.headline(notice("Part suspended on the District", .minor)) == "District part closed")
        #expect(NoticeList.headline(notice("Burnt Oak station closed", .closed)) == "Burnt Oak closed")
        #expect(NoticeList.headline(notice("Canary Wharf part closed (Elizabeth line)", .closed)) == "Canary Wharf part closed")
        #expect(NoticeList.headline(notice("Waterloo & City: planned closure", .closed)) == "Waterloo & City closed")
        #expect(NoticeList.headline(notice("Reduced service on Southern", .delays)) == "Southern: reduced service")
    }
}
