#if DEBUG
import Foundation

/// Launch with `-demo` to plan King's Cross → Canary Wharf straight away (add
/// `-demoDetail` to open the best journey, `-demoGo` to start it too), for
/// checking screens without tapping.
enum Demo {
    static let isOn = ProcessInfo.processInfo.arguments.contains("-demo")
    static let opensDetail = ProcessInfo.processInfo.arguments.contains("-demoDetail") || startsTrip
    static let startsTrip = ProcessInfo.processInfo.arguments.contains("-demoGo")
    /// `-demoLeg 2` starts Go at that step (0-based), for shooting a ride, a change or the last leg.
    static let startLeg: Int? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-demoLeg"), i + 1 < args.count else { return nil }
        return Int(args[i + 1])
    }()
    /// `-demoHeading` points the phone north-east, for the beam on your dot.
    static let heading: Double? = ProcessInfo.processInfo.arguments.contains("-demoHeading") ? 50 : nil
    /// `-demoNotices` adds two more TfL notices to every search, for the busiest routes page.
    static let addsNotices = ProcessInfo.processInfo.arguments.contains("-demoNotices")
    /// `-demoNoticesOpen` starts the results page's notices opened, for shooting them without a tap.
    static let opensNotices = ProcessInfo.processInfo.arguments.contains("-demoNoticesOpen")
    /// `-demoFares` gives every route without one a fare, for shooting a route's header with a
    /// fare and a delta on a narrow screen.
    static let addsFares = ProcessInfo.processInfo.arguments.contains("-demoFares")
    static let notices = [
        ServiceNotice(title: "Severe delays on the Elizabeth line", detail: "Severe delays between Paddington and Abbey Wood while we fix a signal failure.",
                      severity: .delays, source: .tfl, leg: UUID()),
        ServiceNotice(title: "Canary Wharf part closed (Jubilee line)", detail: "The westbound platform is closed. Use the eastbound platform and change at North Greenwich.",
                      severity: .closed, source: .tfl, leg: UUID()),
    ]
    /// `-demoReplan offer|wait|early`: opens Go on a canned trip, early onto the Bakerloo, with
    /// canned boards and a canned planner answer and no network at all (`ReplanDemo`).
    static let replan: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-demoReplan"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()
    /// No searches, boards, nearby departures or buses: the canned trip carries its own boards.
    static var offline: Bool { replan != nil }
    static var origin: Place {
        disrupted ? Place(name: "Uxbridge", coordinate: Stop.uxbridge.coordinate)
            : Place(name: "King's Cross", coordinate: .init(latitude: 51.5308, longitude: -0.1238))
    }
    static var destination: Place {
        disrupted ? Place(name: "King's Cross", coordinate: Stop.kingsCross.coordinate)
            : Place(name: "Canary Wharf", coordinate: .init(latitude: 51.5035, longitude: -0.0187))
    }

    // MARK: A bad day, offline

    /// `-demoDisrupted` (with `-demo`): Uxbridge to King's Cross with no Piccadilly service between
    /// Rayners Lane and Uxbridge and severe delays on the Central, from canned routes, a canned TfL
    /// status and canned boards. Nothing is fetched; the real notice, ranking and board code runs.
    static let disrupted = ProcessInfo.processInfo.arguments.contains("-demoDisrupted")

    struct Stop {
        var name: String
        var coordinate: Coordinate
        init(_ name: String, _ latitude: Double, _ longitude: Double) {
            (self.name, coordinate) = (name, Coordinate(latitude: latitude, longitude: longitude))
        }
        static let uxbridge = Stop("Uxbridge", 51.5463, -0.4786)
        static let kingsCross = Stop("King's Cross St. Pancras", 51.5308, -0.1238)
        static let westRuislip = Stop("West Ruislip", 51.5698, -0.4377)
        static let oxfordCircus = Stop("Oxford Circus", 51.5152, -0.1419)
        static let holborn = Stop("Holborn", 51.5174, -0.1200)
        static let greenPark = Stop("Green Park", 51.5067, -0.1428)
    }

    static let branch = ["Hillingdon", "Ickenham", "Ruislip", "Ruislip Manor", "Eastcote"]

    static let centralWords = "Central Line: Severe delays between West Ruislip and White City due to an earlier signal failure at North Acton. MINOR DELAYS on the rest of the line. Tickets are being accepted on London Buses."

    static var disruptedNetwork: NetworkStatus {
        NetworkStatus(lines: [
            .init(name: "Piccadilly", key: "piccadilly", severity: 3, summary: "Part Suspended",
                  reason: "Piccadilly Line: No service between Rayners Lane and Uxbridge while we fix a signal failure. Use the Metropolitan line. GOOD SERVICE on the rest of the line.",
                  isNationalRail: false, periods: []),
            // TfL's two statuses for one message: severe on a named stretch, minor on the rest.
            .init(name: "Central", key: "central", severity: 6, summary: "Severe Delays", reason: centralWords,
                  isNationalRail: false, periods: []),
            .init(name: "Central", key: "central", severity: 9, summary: "Minor Delays", reason: centralWords,
                  isNationalRail: false, periods: []),
        ], stops: (["Uxbridge"] + branch).map { name in
            // TfL lists the notice against every station on the stretch, which the Metropolitan shares.
            NetworkStatus.Stop(name: name, key: NetworkStatus.stationKey(name), mode: .tube, isClosure: false,
                               description: "PICCADILLY LINE: No service between Rayners Lane and Uxbridge while we fix a signal failure. Use the Metropolitan line.",
                               period: nil, line: "piccadilly")
        })
    }

    /// The first ride leaves a few minutes from now, so nothing on the list has gone yet.
    private static var start: Date {
        let now = Date.now.timeIntervalSinceReferenceDate
        return Date(timeIntervalSinceReferenceDate: (now / 60).rounded(.up) * 60 + 4 * 60)
    }

    private static func walk(_ from: Stop, _ to: Stop, _ at: Date, _ minutes: Double) -> Leg {
        Leg(mode: .walk, fromName: from.name, toName: to.name, departure: at, arrival: at + minutes * 60,
            distanceMeters: minutes * 80, path: [from.coordinate, to.coordinate])
    }

    private static func ride(_ mode: LegMode, _ line: String, _ hex: String, _ from: Stop, _ to: Stop, via: [String],
                             _ at: Date, _ minutes: Double, headsign: String, platform: String? = nil) -> Leg {
        Leg(mode: mode, line: line, lineColor: RGB(hex: hex), headsign: headsign, fromName: from.name, toName: to.name,
            departure: at, arrival: at + minutes * 60, stopCount: via.count + 1, path: [from.coordinate, to.coordinate],
            platform: platform, intermediateStops: via)
    }

    private static func journey(_ legs: [Leg], fare: String?, _ providers: [ProviderID]) -> Journey {
        Journey(departure: legs[0].departure, arrival: legs[legs.count - 1].arrival, legs: legs,
                sources: providers.map { SourceTag(provider: $0, variant: "Fastest") }, fare: fare)
    }

    static func disruptedJourneys(_ query: JourneyQuery) -> [Journey] {
        let t = start
        let here = Stop(query.origin.name, query.origin.coordinate.latitude, query.origin.coordinate.longitude)
        let there = Stop(query.destination.name, query.destination.coordinate.latitude, query.destination.coordinate.longitude)
        let metStops = branch + ["Rayners Lane", "West Harrow", "Harrow-on-the-Hill", "Finchley Road", "Baker Street",
                                 "Great Portland Street", "Euston Square"]
        let piccadilly = branch + ["Rayners Lane", "South Harrow", "Sudbury Hill", "Alperton", "Park Royal", "North Ealing",
                                   "Acton Town", "Hammersmith", "Earl's Court", "South Kensington", "Knightsbridge",
                                   "Hyde Park Corner"]
        let met = journey([
            walk(here, .uxbridge, t, 2),
            ride(.tube, "Metropolitan", "9B0058", .uxbridge, .kingsCross, via: metStops, t + 3 * 60, 47, headsign: "Aldgate", platform: "1"),
            walk(.kingsCross, there, t + 50 * 60, 2),
        ], fare: "£5.60", [.tfl, .transitous])
        let central = journey([
            walk(here, .uxbridge, t - 3 * 60, 1),
            ride(.bus, "U1", "DC241F", .uxbridge, .westRuislip, via: ["Hillingdon Road", "Ickenham Station"], t - 2 * 60, 10,
                 headsign: "Ruislip", platform: "E"),
            walk(.westRuislip, .westRuislip, t + 8 * 60, 2),
            ride(.tube, "Central", "DC241F", .westRuislip, .oxfordCircus,
                 via: ["Ruislip Gardens", "South Ruislip", "Northolt", "Greenford", "Perivale", "Hanger Lane", "North Acton",
                       "East Acton", "White City", "Shepherd's Bush", "Holland Park", "Notting Hill Gate", "Queensway",
                       "Lancaster Gate", "Marble Arch", "Bond Street"], t + 10 * 60, 28, headsign: "Epping"),
            walk(.oxfordCircus, .oxfordCircus, t + 38 * 60, 2),
            ride(.tube, "Victoria", "0098D4", .oxfordCircus, .kingsCross, via: ["Warren Street", "Euston"], t + 41 * 60, 5,
                 headsign: "Walthamstow Central"),
            walk(.kingsCross, there, t + 46 * 60, 2),
        ], fare: "£5.60", [.tfl])
        let centralPiccadilly = journey([
            walk(here, .uxbridge, t - 3 * 60, 1),
            ride(.bus, "U1", "DC241F", .uxbridge, .westRuislip, via: ["Hillingdon Road", "Ickenham Station"], t - 2 * 60, 10,
                 headsign: "Ruislip", platform: "E"),
            walk(.westRuislip, .westRuislip, t + 8 * 60, 2),
            ride(.tube, "Central", "DC241F", .westRuislip, .holborn,
                 via: ["Ruislip Gardens", "South Ruislip", "Northolt", "Greenford", "Perivale", "Hanger Lane", "North Acton",
                       "East Acton", "White City", "Shepherd's Bush", "Holland Park", "Notting Hill Gate", "Queensway",
                       "Lancaster Gate", "Marble Arch", "Bond Street", "Oxford Circus", "Tottenham Court Road"], t + 10 * 60, 32,
                 headsign: "Epping"),
            walk(.holborn, .holborn, t + 42 * 60, 3),
            ride(.tube, "Piccadilly", "0019A8", .holborn, .kingsCross, via: ["Russell Square"], t + 46 * 60, 4, headsign: "Cockfosters"),
            walk(.kingsCross, there, t + 50 * 60, 3),
        ], fare: nil, [.transitous])
        let direct = journey([
            walk(here, .uxbridge, t + 12 * 60, 2),
            ride(.tube, "Piccadilly", "0019A8", .uxbridge, .kingsCross, via: piccadilly + ["Green Park", "Piccadilly Circus",
                 "Leicester Square", "Covent Garden", "Holborn", "Russell Square"], t + 14 * 60, 66, headsign: "Cockfosters", platform: "2"),
            walk(.kingsCross, there, t + 80 * 60, 2),
        ], fare: nil, [.transitous])
        let viaGreenPark = journey([
            walk(here, .uxbridge, t + 12 * 60, 2),
            ride(.tube, "Piccadilly", "0019A8", .uxbridge, .greenPark, via: piccadilly, t + 14 * 60, 52, headsign: "Cockfosters", platform: "2"),
            walk(.greenPark, .greenPark, t + 66 * 60, 3),
            ride(.tube, "Victoria", "0098D4", .greenPark, .kingsCross, via: ["Oxford Circus", "Warren Street", "Euston"], t + 70 * 60, 8,
                 headsign: "Walthamstow Central"),
            walk(.kingsCross, there, t + 78 * 60, 2),
        ], fare: nil, [.transitous])
        return [met, central, centralPiccadilly, direct, viaGreenPark]
    }

    /// A Transitous stop-times answer for a ride's stop: its line every few minutes either side of
    /// it, and at Uxbridge the other line too (the Metropolitan and the Piccadilly share the branch
    /// and both reach King's Cross), each calling on the way to where the ride gets off.
    static func boardData(for leg: Leg) -> Data {
        let modes: [LegMode: String] = [.bus: "BUS", .tube: "SUBWAY"]
        var times: [[String: Any]] = []
        func add(line: String, hex: String, headsign: String, offsets: [Double], minutes: Double, via: [String]) {
            for offset in offsets {
                let leaves = leg.departure + offset * 60
                let step = minutes * 60 / Double(via.count + 1)
                let stops = (via + [leg.toName]).enumerated().map { i, name -> [String: Any] in
                    let at = Time.isoString(leaves + step * Double(i + 1))
                    let end = name == leg.toName ? leg.end : nil
                    return ["name": name, "lat": end?.latitude ?? 0, "lon": end?.longitude ?? 0, "arrival": at, "scheduledArrival": at]
                }
                times.append([
                    "place": ["name": leg.fromName, "lat": leg.start?.latitude ?? 0, "lon": leg.start?.longitude ?? 0,
                              "departure": Time.isoString(leaves), "scheduledDeparture": Time.isoString(leaves), "track": leg.platform ?? ""],
                    "mode": modes[leg.mode] ?? "SUBWAY", "realTime": false, "headsign": headsign,
                    "tripId": "\(line)-\(Int(leaves.timeIntervalSince1970))", "routeShortName": line, "routeColor": hex,
                    "agencyName": "London Underground", "nextStops": stops,
                ])
            }
        }
        let line = leg.line ?? ""
        let hex = leg.lineColor.map { String(format: "%02X%02X%02X", Int($0.r * 255), Int($0.g * 255), Int($0.b * 255)) } ?? "888888"
        add(line: line, hex: hex, headsign: leg.headsign ?? "", offsets: [-9, -3, 0, 7, 14, 21], minutes: leg.duration / 60,
            via: leg.intermediateStops)
        if leg.fromName == Stop.uxbridge.name, leg.line == "Piccadilly" {
            add(line: "Metropolitan", hex: "9B0058", headsign: "Aldgate", offsets: [-12, -1, 10, 20],
                minutes: leg.duration / 60 - 18, via: branch + ["Rayners Lane", "Harrow-on-the-Hill", "Baker Street"])
        }
        if leg.fromName == Stop.uxbridge.name, leg.line == "Metropolitan", leg.toName == Stop.kingsCross.name {
            add(line: "Piccadilly", hex: "0019A8", headsign: "Cockfosters", offsets: [-5, 2, 11],
                minutes: leg.duration / 60 + 19, via: branch + ["Rayners Lane", "Acton Town", "Holborn", "Russell Square"])
        }
        times.sort { (($0["place"] as? [String: Any])?["departure"] as? String ?? "") < (($1["place"] as? [String: Any])?["departure"] as? String ?? "") }
        return (try? JSONSerialization.data(withJSONObject: ["stopTimes": times])) ?? Data()
    }
}
#endif
