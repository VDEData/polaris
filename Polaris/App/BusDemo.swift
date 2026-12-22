#if DEBUG
import Foundation

/// `-demo -demoBus live|two|busy|none|down|lost`: opens a route's page on a canned bus trip, King's Cross to
/// Newington Green, with buses that move. The route, stops and times are made up here and answered in
/// TfL's own shape, so the real reading, matching and picking runs; nothing is fetched for it.
/// - `live`: one line, a bus every few minutes.
/// - `two`: a second line that would do, and a train to change to.
/// - `busy`: six minutes from the stop, on a street with a bus a minute on two lines: ones you'd run
///   for, and one nobody could get.
/// - `none`: TfL answers with no buses, so the timetable stands.
/// - `down`: TfL can't be reached.
/// - `lost`: TfL answers once, then no more: after two minutes the buses stop.
enum BusDemo {
    static let scenario: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-demoBus"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()

    /// Everything is timed from the launch, so a minute later each bus is a minute nearer.
    private static let began = Date(timeIntervalSinceReferenceDate: (Date.now.timeIntervalSinceReferenceDate / 60).rounded(.up) * 60)

    private struct Call { var name: String, letter: String?, latitude: Double, longitude: Double, minutes: Double }

    /// Stops along the way, each with how long after the stop you get on at a bus is there.
    private static let calls: [Call] = [
        .init(name: "Warren Street Station", letter: "J", latitude: 51.5249, longitude: -0.1385, minutes: -9),
        .init(name: "Euston Square Station", letter: "P", latitude: 51.5259, longitude: -0.1352, minutes: -7),
        .init(name: "Euston Station", letter: "K", latitude: 51.5272, longitude: -0.1320, minutes: -5),
        .init(name: "British Library", letter: "C", latitude: 51.5291, longitude: -0.1275, minutes: -2),
        .init(name: "King's Cross St. Pancras Station", letter: "E", latitude: 51.5304, longitude: -0.1222, minutes: 0),
        .init(name: "Penton Street", letter: "D", latitude: 51.5318, longitude: -0.1130, minutes: 3),
        .init(name: "Angel Station", letter: "Z", latitude: 51.5322, longitude: -0.1060, minutes: 6),
        .init(name: "Islington Green", letter: "V", latitude: 51.5362, longitude: -0.1030, minutes: 9),
        .init(name: "Essex Road Station", letter: "G", latitude: 51.5407, longitude: -0.0962, minutes: 12),
        .init(name: "Balls Pond Road", letter: "N", latitude: 51.5468, longitude: -0.0860, minutes: 15),
        .init(name: "Newington Green", letter: "W", latitude: 51.5512, longitude: -0.0850, minutes: 18),
        .init(name: "Stoke Newington, Common", letter: nil, latitude: 51.5640, longitude: -0.0720, minutes: 25),
    ]
    private static let on = 4, off = 10

    private static let here = scenario == "busy" ? Coordinate(latitude: 51.5272, longitude: -0.1197) : Coordinate(latitude: 51.5312, longitude: -0.1245)
    /// Minutes to the stop on foot.
    private static let walk: Double = scenario == "busy" ? 6 : 3
    private static let there = Coordinate(latitude: 51.5518, longitude: -0.0846)
    private static func place(_ index: Int) -> Coordinate { Coordinate(latitude: calls[index].latitude, longitude: calls[index].longitude) }

    /// Buses due where you get on, in minutes from the launch.
    private static var buses: [(line: String, id: String, at: Double)] {
        switch scenario {
        case "none": []
        case "two": [("73", "LTZ1701", 3), ("476", "LTZ2102", 6), ("73", "LTZ1702", 9), ("73", "LTZ1703", 16), ("476", "LTZ2103", 21)]
        case "busy": [("476", "LTZ2100", 1.2), ("73", "LTZ1701", 3.3), ("476", "LTZ2101", 5.6), ("73", "LTZ1702", 7.8), ("476", "LTZ2102", 8.4),
                      ("73", "LTZ1703", 9.6), ("73", "LTZ1704", 12), ("476", "LTZ2103", 15)]
        default: [("73", "LTZ1701", 2.5), ("73", "LTZ1702", 7), ("73", "LTZ1703", 13), ("73", "LTZ1704", 19), ("73", "LTZ1705", 26)]
        }
    }

    // MARK: The trip

    static let query = JourneyQuery(origin: Place(name: "King's Cross", coordinate: here),
                                    destination: Place(name: "Newington Green", coordinate: there), time: .leaveNow)

    static let journey: Journey = {
        func at(_ minutes: Double) -> Date { began + minutes * 60 }
        let red = LineColors.color(line: "73", mode: .bus)
        var legs = [
            Leg(mode: .walk, fromName: "King's Cross", toName: "King's Cross St. Pancras Station", departure: at(6 - walk), arrival: at(6),
                distanceMeters: 70 * walk, path: [here, place(on)]),
            Leg(mode: .bus, line: "73", lineColor: red, headsign: "Stoke Newington, Common", fromName: "King's Cross St. Pancras Station",
                toName: "Newington Green", departure: at(6), arrival: at(24), stopCount: off - on, path: (on...off).map(place),
                platform: "E", intermediateStops: calls[(on + 1)..<off].map(\.name)),
        ]
        if scenario == "two" || scenario == "busy" {
            legs[1].alternativeLines = [Leg.AlternativeLine(line: "476", lineColor: red, headsign: "Northumberland Park",
                                                            fromName: "King's Cross St. Pancras Station", start: place(on), end: place(off))]
        }
        if scenario == "two" {
            legs += [
                Leg(mode: .walk, fromName: "Newington Green", toName: "Canonbury Station", departure: at(24), arrival: at(30), distanceMeters: 480,
                    path: [place(off), Coordinate(latitude: 51.5482, longitude: -0.0921)]),
                Leg(mode: .overground, line: "Mildmay", lineColor: LineColors.color(line: "Mildmay", mode: .overground), headsign: "Stratford",
                    fromName: "Canonbury Station", toName: "Hackney Central Station", departure: at(33), arrival: at(39), stopCount: 2,
                    path: [Coordinate(latitude: 51.5482, longitude: -0.0921), Coordinate(latitude: 51.5471, longitude: -0.0563)],
                    platform: "3", intermediateStops: ["Dalston Kingsland"]),
            ]
        } else {
            legs.append(Leg(mode: .walk, fromName: "Newington Green", toName: "Newington Green", departure: at(24), arrival: at(25),
                            distanceMeters: 70, path: [place(off), there]))
        }
        return Journey(departure: legs[0].departure, arrival: legs[legs.count - 1].arrival, legs: legs,
                       sources: [SourceTag(provider: .tfl, variant: "Fastest"), SourceTag(provider: .transitous, variant: "Fewest changes")], fare: "£1.85")
    }()

    /// The timetable: a bus every ten minutes, or the train's.
    @MainActor static func board(for leg: Leg) -> DepartureBoard {
        let offsets: [Double] = leg.mode == .bus ? [-4, 6, 16, 26, 36, 46] : [23, 33, 43, 53]
        let departures = offsets.map { minutes -> Departure in
            let leaves = began + minutes * 60
            return Departure(id: "\(leg.line ?? "")-\(Int(minutes))", line: leg.line ?? "", mode: leg.mode, lineColor: leg.lineColor,
                             headsign: leg.headsign ?? "", stopName: leg.fromName, stopCoordinate: leg.start ?? here, scheduled: leaves, expected: leaves,
                             isRealtime: leg.mode != .bus, isCancelled: false, platform: leg.platform, arrivalThere: leaves + leg.duration)
        }
        return DepartureBoard(stopName: leg.fromName, departures: departures, plannedID: departures.first { $0.expected == leg.departure }?.id)
    }

    // MARK: TfL's answers

    @Sendable static func answer(_ request: URLRequest) async throws -> Data {
        let path = request.url?.path ?? ""
        try await Task.sleep(for: .milliseconds(500))
        if scenario == "down" { throw URLError(.timedOut) }
        if path.contains("/Arrivals") {
            if scenario == "lost", Date.now.timeIntervalSince(began) > 20 { throw URLError(.timedOut) }
            return arrivals(for: Set((request.url?.pathComponents.dropFirst(2).first ?? "").split(separator: ",").map(String.init)))
        }
        guard path.hasSuffix("outbound"), let line = request.url?.pathComponents.dropFirst(2).first else { throw ProviderError.http(404) }
        return route(line)
    }

    private static func route(_ line: String) -> Data {
        let points = calls.map { [$0.longitude, $0.latitude] }
        let drawn = String(decoding: (try? JSONSerialization.data(withJSONObject: [points])) ?? Data(), as: UTF8.self)
        let stops = calls.enumerated().map { index, call -> [String: Any] in
            var stop: [String: Any] = ["id": "\(line)-\(index)", "name": call.name, "lat": call.latitude, "lon": call.longitude]
            if let letter = call.letter { stop["stopLetter"] = letter }
            return stop
        }
        let body: [String: Any] = ["lineId": line, "direction": "outbound", "lineStrings": [drawn],
                                   "stopPointSequences": [["direction": "outbound", "stopPoint": stops]]]
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }

    private static func arrivals(for lines: Set<String>) -> Data {
        let now = Date.now
        let times = buses.filter { lines.contains($0.line) }.flatMap { bus in
            calls.enumerated().compactMap { index, call -> [String: Any]? in
                let due = began + (bus.at + call.minutes) * 60
                // As TfL does: nothing already passed, and half an hour ahead.
                guard due > now, due < now + 30 * 60 else { return nil }
                return ["vehicleId": bus.id, "lineId": bus.line, "lineName": bus.line, "direction": "outbound", "naptanId": "\(bus.line)-\(index)",
                        "stationName": call.name, "destinationName": calls[calls.count - 1].name, "expectedArrival": Time.isoString(due)]
            }
        }
        return (try? JSONSerialization.data(withJSONObject: times)) ?? Data()
    }
}
#endif
