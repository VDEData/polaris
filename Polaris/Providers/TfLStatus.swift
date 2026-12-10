import Foundation

/// TfL's view of the whole network right now: every line's status, and every
/// station that's closed or skipped. It's checked against every source's routes,
/// because the planner that knew about a closure routes round it and says nothing,
/// while the ones that didn't know put you straight through it.
struct NetworkStatus: Sendable {
    struct Line: Sendable {
        var name: String
        var key: String
        /// TfL's severity: 10 is good service, lower is worse.
        var severity: Int
        var summary: String
        var reason: String
        var isNationalRail: Bool
        var periods: [ClosedRange<Date>]
    }

    struct Stop: Sendable {
        var name: String
        var key: String
        var mode: LegMode
        /// The whole station is shut, rather than part of it or one line through it.
        var isClosure: Bool
        var description: String
        var period: ClosedRange<Date>?
        /// The line the notice is about when it opens with one ("WINDRUSH LINE: …").
        var line: String?
    }

    var lines: [Line]
    var stops: [Stop]

    static let modes = "tube,dlr,elizabeth-line,overground,tram,national-rail"

    static func requests(appKey: String?) -> [URLRequest] {
        ["Line/Mode/\(modes)/Status", "StopPoint/Mode/\(modes)/Disruption"].map { path in
            var components = URLComponents(string: "https://api.tfl.gov.uk/\(path)")!
            if let appKey, !appKey.isEmpty { components.queryItems = [URLQueryItem(name: "app_key", value: appKey)] }
            return URLRequest(url: components.url!)
        }
    }

    static func fetch(appKey: String?) async throws -> NetworkStatus {
        let requests = requests(appKey: appKey)
        async let lines = HTTP.data(for: requests[0])
        async let stops = HTTP.data(for: requests[1])
        return try parse(lines: try await lines, stops: try await stops)
    }

    static func parse(lines: Data, stops: Data) throws -> NetworkStatus {
        let lineDTOs = try HTTP.decode([LineDTO].self, from: lines)
        let parsedLines = lineDTOs.flatMap { line in
            line.lineStatuses.map { status in
                Line(name: line.name, key: Journey.normalise(line.name), severity: status.statusSeverity,
                     summary: status.statusSeverityDescription, reason: status.reason ?? "",
                     isNationalRail: line.modeName == "national-rail",
                     periods: (status.validityPeriods ?? []).compactMap { period in
                         guard let from = Time.iso(period.fromDate), let to = Time.iso(period.toDate), from <= to else { return nil }
                         return from...to
                     })
            }
        }
        let lineKeys = Set(parsedLines.map(\.key))
        let parsedStops: [Stop] = try HTTP.decode([StopDTO].self, from: stops).compactMap { stop in
            guard stop.type == "Closure" || stop.type == "Part Closure", let mode = mode(stop.mode),
                  let name = stop.commonName, let description = stop.description else { return nil }
            let from = Time.iso(stop.fromDate), to = Time.iso(stop.toDate)
            // "MILDMAY LINE: no service between …" is about that line only, though it's listed
            // against every station on the way, which other lines share.
            let opening = description.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            let line = description.contains(":") && lineKeys.contains(Journey.normalise(opening)) ? Journey.normalise(opening) : nil
            return Stop(name: TfLProvider.cleanName(name), key: stationKey(name), mode: mode, isClosure: stop.type == "Closure",
                        description: description, period: from.flatMap { f in to.flatMap { f <= $0 ? f...$0 : nil } }, line: line)
        }
        return NetworkStatus(lines: parsedLines, stops: parsedStops)
    }

    // MARK: Matching

    /// What TfL says about each ride in a journey.
    func notices(for journey: Journey) -> [ServiceNotice] {
        journey.legs.filter(\.mode.isTransit).flatMap(notices(for:))
    }

    func notices(for leg: Leg) -> [ServiceNotice] {
        let mode = leg.mode.refined(line: leg.line, agency: nil)
        guard [.tube, .dlr, .elizabeth, .overground, .tram, .rail].contains(mode) else { return [] }
        let lineKey = leg.line.map(Journey.normalise)
        let label = leg.line ?? mode.label
        let ends = [leg.fromName, leg.toName].map(Self.stationKey)
        let calls = ends + leg.intermediateStops.map(Self.stationKey)
        // In the order the ride makes them, to tell where it meets a stretch.
        let route = [leg.fromName] + leg.intermediateStops + [leg.toName]

        var found: [ServiceNotice] = []
        // Stations, grouped by notice: one closure is listed against every station it covers.
        let relevant = stops.filter { stop in
            stop.mode == mode && (stop.period?.contains(leg.departure) ?? true)
                && (stop.line == nil || lineKey == nil || stop.line == lineKey)
        }
        for (description, group) in Dictionary(grouping: relevant, by: \.description).sorted(by: { $0.key < $1.key }) {
            let keys = Set(group.map(\.key))
            let lower = description.lowercased()
            if lower.contains("no service") || lower.contains("suspended") {
                // A stretch of line: riding within it (two of its stations) won't work; touching
                // one end of it may well, since the end station is usually still served. A station
                // inside it, not one of the ends the notice names, has no trains on the line at all.
                let touched = Set(calls).intersection(keys)
                guard !touched.isEmpty else { continue }
                let named = Self.stretches(description).flatMap { $0.from + $0.to }
                let inside = !named.isEmpty && ends.contains { end in keys.contains(end) && !named.contains { Self.isCalled($0, [end]) } }
                let clause = Self.clauses(description).first { !$0.sections.isEmpty }
                found.append(ServiceNotice(title: "Part closure on the \(label)", detail: description,
                                           severity: touched.count >= 2 || inside ? .closed : .delays, source: .tfl, leg: leg.id,
                                           section: clause.flatMap { Self.placement(route, in: $0).named }, isClosure: true))
            } else if let stop = group.first(where: { ends.contains($0.key) }) {
                // One station. Trains not calling one way only still call the other way.
                let oneWay = ["westbound", "eastbound", "northbound", "southbound"].contains { lower.contains($0) }
                found.append(ServiceNotice(
                    title: stop.isClosure ? "\(stop.name) station closed" : "\(stop.name) part closed (\(label))",
                    detail: description, severity: stop.isClosure || !oneWay ? .closed : .delays, source: .tfl, leg: leg.id,
                    isClosure: true))
            }
        }

        // The line's own status: one, the worst that holds on this ride. TfL gives a line several at
        // once when its parts differ ("Severe delays between … MINOR DELAYS on the rest of the line"),
        // each carrying the whole message, so each is checked against the part of the line it names.
        if let lineKey {
            let statuses = lines.filter { $0.key == lineKey && ($0.periods.isEmpty || $0.periods.contains { $0.contains(leg.departure) }) }
            let worst = statuses
                .compactMap { lineNotice($0, among: statuses, for: leg, label: label, mode: mode, calls: calls, route: route) }
                .max { $0.severity < $1.severity }
            if let worst { found.append(worst) }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0.title + $0.detail).inserted }
    }

    /// What one of a line's statuses says about a ride, or nil when it doesn't hold there.
    private func lineNotice(_ line: Line, among statuses: [Line], for leg: Leg, label: String, mode: LegMode,
                            calls: [String], route: [String]) -> ServiceNotice? {
        guard var severity = Self.severity(line.severity) else { return nil }
        let partClosure = [3, 5, 11].contains(line.severity)
        // A part closure TfL lists at its stations is told by them above, on the rides that touch it.
        if partClosure, stationsTell(line, mode: mode, at: leg.departure) { return nil }
        let clauses = Self.clauses(line.reason)
        var section: String?
        if let clause = Self.clause(for: line, in: clauses) {
            if clause.isRest {
                // Everywhere the line's other statuses don't name.
                let named = statuses.compactMap { Self.clause(for: $0, in: clauses) }.filter { !$0.sections.isEmpty }
                if named.contains(where: { Self.placement(route, in: $0).placement != .none }) { return nil }
            } else if !clause.sections.isEmpty {
                let (placement, named) = Self.placement(route, in: clause)
                if placement == .none {
                    // Calling at none of what it names, the ride may be elsewhere or wholly inside:
                    // without the line's station order the two look alike. So it is told, naming
                    // the stretch; the worst status still goes first. Never milder, never left off.
                    section = clause.sections.map(\.text).joined(separator: " and ")
                } else {
                    section = named
                }
            }
        }
        if partClosure {
            // No station listed it: TfL names the stretch only in words. Riding from one of its ends to
            // the other goes through it; anything else is only worth knowing, but shown as a closure.
            if Self.ridesThrough(line.reason, calls: calls) {
                return ServiceNotice(title: "Part closure on the \(label)", detail: line.reason, severity: .closed, source: .tfl,
                                     leg: leg.id, section: section, isClosure: true)
            }
            severity = .minor
        }
        let name = line.isNationalRail ? line.name : "the \(line.name)"
        let summary = line.summary.prefix(1).uppercased() + line.summary.dropFirst().lowercased()
        return ServiceNotice(title: severity == .closed ? "\(line.name): \(summary.lowercased())" : "\(summary) on \(name)",
                             detail: line.reason, severity: severity, source: .tfl, leg: leg.id, section: section,
                             isClosure: partClosure || severity == .closed ? true : nil)
    }

    /// TfL's station notices list this line's stretch with no service, so they tell it.
    private func stationsTell(_ line: Line, mode: LegMode, at date: Date) -> Bool {
        let listed = stops.filter { stop in
            let lower = stop.description.lowercased()
            return stop.mode == mode && stop.line == line.key && (stop.period?.contains(date) ?? true)
                && (lower.contains("no service") || lower.contains("suspended"))
        }
        guard !listed.isEmpty else { return false }
        let ends = { (stretch: (from: [String], to: [String])) in Set(stretch.from + stretch.to) }
        let told = Set(listed.flatMap { Self.stretches($0.description) }.map(ends))
        return Self.stretches(line.reason).allSatisfy { told.contains(ends($0)) }
    }

    /// The part of TfL's message that is this status's: "minor delays" for Minor Delays, "no
    /// service" for a part closure. Nil when TfL words it otherwise, and then it holds everywhere.
    static func clause(for line: Line, in clauses: [Clause]) -> Clause? {
        let words = [2, 3, 5, 11].contains(line.severity) ? ["no service", "part suspended", "suspended", "part closure"]
            : [line.summary.lowercased()]
        let matching = clauses.filter { words.contains($0.status) }
        guard let first = matching.first else { return nil }
        let sections = matching.flatMap(\.sections)
        return Clause(status: first.status, sections: sections, via: matching.flatMap(\.via),
                      isRest: sections.isEmpty && matching.allSatisfy(\.isRest))
    }

    enum Placement: Comparable, Sendable { case none, touches, rides }

    /// Where a ride, by its stations in order, meets a clause's stretches: through one (calling at
    /// both its ends, passing an end on the way, or calling where it goes via), touching one
    /// (starting or ending at an end, which may be either side of it), or none (elsewhere, or
    /// wholly inside: without the line's station order the two look alike). With the stretch as
    /// the ride meets it: "Ealing Broadway to White City" riding east from Ealing Broadway.
    static func placement(_ route: [String], in clause: Clause) -> (placement: Placement, named: String?) {
        let keys = route.map(stationKey)
        let last = keys.count - 1
        func index(_ names: [String]) -> (Int, String)? {
            for (i, key) in keys.enumerated() { if let name = names.first(where: { isCalled($0, [key]) }) { return (i, name) } }
            return nil
        }
        var best: (placement: Placement, named: [String]) = (.none, [])
        func note(_ placement: Placement, _ name: String) {
            if placement > best.placement { best = (placement, [name]) }
            else if placement == best.placement, placement != .none, !best.named.contains(name) { best.named.append(name) }
        }
        for section in clause.sections {
            let from = index(section.from), to = index(section.to)
            if let from, let to {
                let (a, b) = from.0 <= to.0 ? (from.1, to.1) : (to.1, from.1)
                note(.rides, "\(Section.display(a)) to \(Section.display(b))")
            } else if let end = from ?? to {
                note(end.0 > 0 && end.0 < last ? .rides : .touches, section.text)
            }
        }
        if clause.via.contains(where: { name in keys.contains { isCalled(name, [$0]) } }), let section = clause.sections.last {
            note(.rides, section.text)
        }
        return (best.placement, best.named.isEmpty ? nil : best.named.joined(separator: " and "))
    }

    /// The closure that stops this ride running, if TfL reports one.
    func closure(for leg: Leg) -> ServiceNotice? {
        notices(for: leg).first { $0.severity == .closed }
    }

    /// The same status without what it says about one station alone (shut, or part shut),
    /// keeping any stretch of line it lists the station in.
    func ignoringStation(_ name: String) -> NetworkStatus {
        let key = Self.stationKey(name)
        var status = self
        status.stops.removeAll { stop in
            let lower = stop.description.lowercased()
            return stop.key == key && !lower.contains("no service") && !lower.contains("suspended")
        }
        return status
    }

    /// The stretches a notice says have no service, each end with its alternatives:
    /// "no service between Surrey Quays and Clapham Junction / Battersea Park" is
    /// (["surrey quays"], ["clapham junction", "battersea park"]). Lower case, as written, except:
    /// "St." loses its full stop, which isn't the end of the name; "Heathrow (all terminals)" is
    /// "heathrow*", every station whose name starts so; any other bracket is an aside and goes.
    static func stretches(_ text: String) -> [(from: [String], to: [String])] {
        let lower = text.lowercased()
            .replacingOccurrences(of: #"\bst\.\s*"#, with: "st ", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\(all [^)]*\)"#, with: "*", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\([^)]*\)"#, with: "", options: .regularExpression)
        let stops = [".", ",", ";", ":", " while", " until", " due", " because", " following", " after ", " on ", " from ",
                     " and ", " - ", " except", " to allow", " for ", " with ", " at ", " via "]
        var found: [(from: [String], to: [String])] = []
        var rest = Substring(lower)
        // Only the "between" that follows "no service" or "suspended" closely: a notice also names
        // where replacement buses run ("operates between Canada Water and Clapham Junction").
        while let keyword = ["no service", "suspended"].compactMap({ rest.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            let near = rest[keyword.upperBound...].prefix(40)
            guard let between = near.range(of: "between ") else {
                rest = rest[keyword.upperBound...]
                continue
            }
            let after = rest[between.upperBound...]
            guard let and = after.range(of: " and ") else { break }
            let tail = after[and.upperBound...]
            let end = stops.compactMap { tail.range(of: $0)?.lowerBound }.min() ?? tail.endIndex
            let names = { (text: Substring) in
                text.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            let (from, to) = (names(after[..<and.lowerBound]), names(tail[..<end]))
            if !from.isEmpty, !to.isEmpty { found.append((from, to)) }
            rest = tail[end...]
        }
        return found
    }

    /// One part of TfL's message: a status in its words and where it holds.
    struct Clause: Equatable, Sendable {
        /// Lower case: "severe delays", "minor delays", "no service", "good service".
        var status: String
        var sections: [Section] = []
        /// Stations the stretch is said to go by ("via Charing Cross").
        var via: [String] = []
        /// "On the rest of the line": everywhere the other clauses don't name.
        var isRest = false
    }

    /// A stretch of line, each end with its alternatives, as TfL spells them.
    struct Section: Equatable, Sendable {
        var from: [String]
        var to: [String]
        var text: String { "\(from.map(Self.display).joined(separator: " / ")) to \(to.map(Self.display).joined(separator: " / "))" }
        /// A name as the screen shows it: "Heathrow*" (any Heathrow station) is "Heathrow".
        static func display(_ name: String) -> String { name.hasSuffix("*") ? String(name.dropLast()) : name }
    }

    /// The words a status starts with in TfL's messages, longest first so "part suspended" wins
    /// over "suspended".
    static let statusWords = ["severe delays", "minor delays", "no service", "good service", "reduced service", "part suspended",
                              "part closure", "suspended", "bus service", "special service", "diverted"]

    /// TfL's message in its parts: "Severe delays between White City and Ealing Broadway / West
    /// Ruislip and between Leytonstone and Epping / Hainault via Newbury Park MINOR DELAYS on the
    /// rest of the line" is severe delays on two stretches (by Newbury Park) and minor delays on the
    /// rest. A status with no stretch and no "rest of the line" holds on the whole line. Names keep
    /// TfL's spelling, except that "St." loses its full stop and brackets go ("Heathrow (all
    /// terminals)" is "Heathrow*", any Heathrow station).
    static func clauses(_ text: String) -> [Clause] {
        let text = text
            .replacingOccurrences(of: #"\b(St|ST|st)\.\s*"#, with: "$1 ", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\((all|ALL) [^)]*\)"#, with: "*", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\([^)]*\)"#, with: "", options: .regularExpression)
        // Where each status's words are, in order, not counting words inside longer ones.
        var starts: [(range: Range<String.Index>, words: String)] = []
        for words in statusWords {
            var from = text.startIndex
            while let range = text.range(of: words, options: .caseInsensitive, range: from..<text.endIndex) {
                from = range.upperBound
                if !starts.contains(where: { $0.range.overlaps(range) }) { starts.append((range, words)) }
            }
        }
        starts.sort { $0.range.lowerBound < $1.range.lowerBound }
        return starts.enumerated().map { index, start in
            let end = index + 1 < starts.count ? starts[index + 1].range.lowerBound : text.endIndex
            let after = start.range.upperBound
            var clause = Clause(status: start.words)
            let near = text.index(after, offsetBy: 40, limitedBy: end) ?? end
            if let rest = text.range(of: "rest of", options: .caseInsensitive, range: after..<end),
               text.distance(from: after, to: rest.lowerBound) <= 12 {
                clause.isRest = true
            } else if let between = text.range(of: "between ", options: .caseInsensitive, range: after..<near) {
                (clause.sections, clause.via) = sections(text, from: between.upperBound, to: end)
            }
            return clause
        }
    }

    /// "White City and Ealing Broadway / West Ruislip and between Leytonstone and Epping / Hainault
    /// via Newbury Park …": the stretches and the stations they go by, up to `end`.
    private static func sections(_ text: String, from start: String.Index, to end: String.Index)
        -> (sections: [Section], via: [String]) {
        let stops = [".", ",", ";", ":", " while", " until", " due", " because", " following", " after ", " on ", " from ",
                     " and ", " - ", " except", " to allow", " for ", " with ", " at ", " via ", " but ", " as ", " towards "]
        func find(_ words: String, from index: String.Index) -> Range<String.Index>? {
            text.range(of: words, options: .caseInsensitive, range: index..<end)
        }
        func opens(_ words: String, at index: String.Index) -> Bool { text[index..<end].prefix(words.count).lowercased() == words }
        func names(_ range: Range<String.Index>) -> [String] {
            text[range].split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        func nameEnd(after index: String.Index) -> String.Index { stops.compactMap { find($0, from: index)?.lowerBound }.min() ?? end }
        var found: [Section] = []
        var via: [String] = []
        var index = start
        while true {
            // "between, Leytonstone": TfL sometimes leaves a comma there.
            while index < end, text[index] == "," || text[index] == " " { index = text.index(after: index) }
            guard let and = find(" and ", from: index) else { break }
            let toEnd = nameEnd(after: and.upperBound)
            let (from, to) = (names(index..<and.lowerBound), names(and.upperBound..<toEnd))
            guard !from.isEmpty, !to.isEmpty, from.allSatisfy({ $0.count <= 40 }) else { break }
            found.append(Section(from: from, to: to))
            index = toEnd
            if opens(" via ", at: index) {
                let viaStart = text.index(index, offsetBy: 5)
                let viaEnd = nameEnd(after: viaStart)
                via += names(viaStart..<viaEnd)
                index = viaEnd
            }
            guard opens(" and between", at: index) else { break }
            index = text.index(index, offsetBy: " and between".count)
        }
        return (found, via)
    }

    /// The ride calls at both ends of a stretch with no service, so it runs through it.
    static func ridesThrough(_ text: String, calls: [String]) -> Bool {
        let calls = Set(calls.map(stationKey))
        return stretches(text).contains { stretch in
            stretch.from.contains { isCalled($0, calls) } && stretch.to.contains { isCalled($0, calls) }
        }
    }

    /// One end of a stretch is among a ride's calls: "heathrow*" is any Heathrow station.
    static func isCalled(_ end: String, _ calls: Set<String>) -> Bool {
        guard end.hasSuffix("*") else { return calls.contains(stationKey(end)) }
        let start = stationKey(String(end.dropLast()))
        return !start.isEmpty && calls.contains { $0.hasPrefix(start) }
    }

    /// How much a line status matters to a route on that line; nil when it doesn't.
    static func severity(_ tfl: Int) -> ServiceNotice.Severity? {
        switch tfl {
        case 1, 2, 4, 16, 20: .closed
        case 6, 7, 8, 15, 17: .delays
        case 3, 5, 9, 11: .minor
        // Good service, step-free notes, and National Rail's "special service" (a link to its site).
        default: nil
        }
    }

    static func mode(_ tfl: String?) -> LegMode? {
        switch tfl {
        case "tube": .tube
        case "dlr": .dlr
        case "elizabeth-line": .elizabeth
        case "overground": .overground
        case "tram": .tram
        case "national-rail": .rail
        default: nil
        }
    }

    /// Station names as different sources spell them: "Shepherd's Bush", "Shepherds Bush Rail Station".
    static func stationKey(_ name: String) -> String {
        var name = name.lowercased()
        while let open = name.firstIndex(of: "("), let close = name[open...].firstIndex(of: ")") { name.removeSubrange(open...close) }
        for suffix in [" underground station", " rail station", " dlr station", " station"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
        }
        return name.replacingOccurrences(of: "&", with: "and").filter { $0.isLetter || $0.isNumber }
    }

    struct LineDTO: Decodable {
        var name: String
        var modeName: String?
        var lineStatuses: [StatusDTO]
    }

    struct StatusDTO: Decodable {
        var statusSeverity: Int
        var statusSeverityDescription: String
        var reason: String?
        var validityPeriods: [Period]?

        struct Period: Decodable {
            var fromDate: String?
            var toDate: String?
        }
    }

    struct StopDTO: Decodable {
        var commonName: String?
        var description: String?
        var type: String?
        var mode: String?
        var fromDate: String?
        var toDate: String?
    }
}
