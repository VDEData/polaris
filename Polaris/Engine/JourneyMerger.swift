import Foundation

/// Folds every source's copy of the same journey into one, keeping all their badges.
///
/// A merged journey is one departure. Copies are taken in `mergeOrder`, and each joins the first
/// merged journey whose leading copy boards within 4 minutes of its own first boarding; otherwise
/// it leads a new one. Copies are compared with the leader, never with each other, so departures
/// 3 minutes apart don't chain into one: 12:01, 12:04 and 12:07 on the same lines become 12:01
/// (with 12:04 folded in) and 12:07, and the ranker's card then offers 12:07 as "Or leave at".
/// A merged journey's times, legs and platforms are its leader's (the highest-priority source's
/// earliest copy); its fare is the first one in merge order; its sources are all of them. A ride
/// its source gave no stops for takes them from another copy of the same ride (`withStops`).
/// The Android engine's `JourneyMerger` follows the same rule.
enum JourneyMerger {
    /// Same lines boarding within this window of the leading copy are the same journey.
    static let sameDepartureWindow: TimeInterval = 4 * 60

    static func merge(_ journeys: [Journey]) -> [Journey] {
        var merged: [Journey] = []
        let ordered = journeys.sorted(by: mergeOrder)
        for journey in ordered {
            if let i = merged.firstIndex(where: { isSame($0, journey) }) {
                for tag in journey.sources where !merged[i].sources.contains(tag) { merged[i].sources.append(tag) }
                merged[i].fare = merged[i].fare ?? journey.fare
                merged[i].hasDisruption = merged[i].hasDisruption || journey.hasDisruption
                mergeAlternatives(into: &merged[i], from: journey)
                mergeReports(into: &merged[i], from: journey)
            } else {
                merged.append(journey)
            }
        }
        return merged.map { withStops($0, from: ordered) }
    }

    private static func mergeAlternatives(into target: inout Journey, from donor: Journey) {
        let targetIndices = target.legs.indices.filter { target.legs[$0].mode.isTransit }
        let donorLegs = donor.transitLegs
        guard targetIndices.count == donorLegs.count else { return }
        for (idx, donorLeg) in zip(targetIndices, donorLegs) {
            guard let extras = donorLeg.alternativeLines, !extras.isEmpty else { continue }
            var existing = target.legs[idx].alternativeLines ?? []
            var seen = Set(target.legs[idx].allLines.map(Journey.normalise))
            for alt in extras where seen.insert(Journey.normalise(alt.line)).inserted {
                existing.append(alt)
                if existing.count >= 4 { break }
            }
            if !existing.isEmpty { target.legs[idx].alternativeLines = existing }
        }
    }

    /// What was said about a ride goes with it, as `hasDisruption` does: a ride whose own copy
    /// said nothing takes the other's words.
    private static func mergeReports(into target: inout Journey, from donor: Journey) {
        let rides = target.legs.indices.filter { target.legs[$0].mode.isTransit }
        guard rides.count == donor.transitLegs.count else { return }
        for (i, leg) in zip(rides, donor.transitLegs) where target.legs[i].reports == nil { target.legs[i].reports = leg.reports }
    }

    /// Rides with no calling points (Google gives none) take them from another copy of the same
    /// ride, the same line between the same stations: the copies merged into it first, then the
    /// same ride at another time that takes as long. Either way it must call as often as the ride
    /// says it does (`stopCount`), since a line can have two ways between the same stations. TfL's
    /// closures are checked against these stops, as a departure board checks its trains', so the
    /// card says what the board will.
    static func withStops(_ journey: Journey, from copies: [Journey]) -> Journey {
        var journey = journey
        let same = copies.filter { isSame(journey, $0) }.flatMap(\.legs)
        let other = copies.flatMap(\.legs)
        for i in journey.legs.indices where journey.legs[i].mode.isTransit && journey.legs[i].intermediateStops.isEmpty {
            let leg = journey.legs[i]
            let donor = same.first { fits($0, leg) } ?? other.first { fits($0, leg) && abs($0.duration - leg.duration) <= 120 }
            if let donor { journey.legs[i].intermediateStops = donor.intermediateStops }
        }
        return journey
    }

    private static func fits(_ donor: Leg, _ leg: Leg) -> Bool {
        !donor.intermediateStops.isEmpty && rideKey(donor) == rideKey(leg)
            && (leg.stopCount == nil || leg.stopCount == donor.intermediateStops.count + 1)
    }

    /// The line and the stations at each end, as TfL's notices are matched.
    static func rideKey(_ leg: Leg) -> String {
        [leg.line.map(Journey.normalise) ?? leg.mode.rawValue, NetworkStatus.stationKey(leg.fromName),
         NetworkStatus.stationKey(leg.toName)].joined(separator: "|")
    }

    /// The order copies are taken in, so the result doesn't depend on which source or deep-search
    /// variant answered first: source by `mergePriority`, then the earliest boarding, departure and
    /// arrival, then lines, variant, fare, number of legs and, last, every leg's details, so two
    /// copies differing only in a platform still come out the same way. The Android engine uses the
    /// same order, comparing text as Swift's `<` does.
    static func mergeOrder(_ a: Journey, _ b: Journey) -> Bool {
        let pa = a.sources.first?.provider.mergePriority ?? 9, pb = b.sources.first?.provider.mergePriority ?? 9
        if pa != pb { return pa < pb }
        if a.firstBoarding != b.firstBoarding { return a.firstBoarding < b.firstBoarding }
        if a.departure != b.departure { return a.departure < b.departure }
        if a.arrival != b.arrival { return a.arrival < b.arrival }
        if a.routeSignature != b.routeSignature { return a.routeSignature < b.routeSignature }
        let va = a.sources.first?.variant ?? "", vb = b.sources.first?.variant ?? ""
        if va != vb { return va < vb }
        if (a.fare ?? "") != (b.fare ?? "") { return (a.fare ?? "") < (b.fare ?? "") }
        if a.legs.count != b.legs.count { return a.legs.count < b.legs.count }
        return legKey(a) < legKey(b)
    }

    /// Every leg's details in one string, the last tie-break.
    static func legKey(_ journey: Journey) -> String {
        journey.legs.map { l in
            [l.mode.rawValue, l.line ?? "", l.fromName, l.toName, l.platform ?? "", Time.isoString(l.departure),
             Time.isoString(l.arrival), l.stopCount.map(String.init) ?? ""].joined(separator: "|")
        }.joined(separator: ";")
    }

    static func isSame(_ a: Journey, _ b: Journey) -> Bool {
        a.routeSignature == b.routeSignature && abs(a.firstBoarding.timeIntervalSince(b.firstBoarding)) <= sameDepartureWindow
    }
}
