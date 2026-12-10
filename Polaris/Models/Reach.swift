import Foundation

/// When you can be at a ride's stop at the soonest. Kept as a rule rather than a time, so a strip
/// works it out against its own clock: for a first ride the answer moves on with the minutes.
///
/// The soonest is `max(now, notBefore) + leadIn`.
struct Reach: Hashable, Sendable {
    /// A time it can't be before. For a change, when the ride before gets in and you've walked
    /// across; for a first ride, the time you asked to leave at. Nil: now.
    var notBefore: Date?
    /// Time on foot still to come from then: for a first ride, the walk to the stop. Zero for a
    /// change, whose walk is already in `notBefore`.
    var leadIn: TimeInterval = 0

    func earliest(at now: Date) -> Date { max(now, notBefore ?? now).addingTimeInterval(leadIn) }

    /// The rule for the leg at `index` of `journey`.
    /// - Parameters:
    ///   - time: what the search asked for. Only a leave time moves a first ride; leaving now or
    ///     arriving by a time says nothing about when you set off.
    ///   - underWay: during Go, when the journey's times are the trip's as it's going. The walk
    ///     to the first ride may be half done, so the first ride is reached when that walk ends,
    ///     as a change is.
    static func forRide(_ index: Int, of journey: Journey, leaving time: TimeMode, underWay: Bool = false) -> Reach {
        let legs = journey.legs
        guard legs.indices.contains(index) else { return Reach(notBefore: time.leaveAt) }
        let before = legs[..<index]
        if let previous = before.lastIndex(where: \.mode.isTransit) {
            // A change: the ride before gets in, then the walk across.
            let walk = legs[(previous + 1) ..< index].reduce(0) { $0 + $1.duration }
            return Reach(notBefore: legs[previous].arrival.addingTimeInterval(walk))
        }
        if underWay, let walk = before.last {
            return Reach(notBefore: walk.arrival)
        }
        // The first ride: the walk there, from now or from the time you asked to leave.
        return Reach(notBefore: time.leaveAt, leadIn: before.reduce(0) { $0 + $1.duration })
    }

    /// The same, naming the ride by its leg. A leg not in the journey has no walk known.
    static func forRide(_ ride: Leg, of journey: Journey, leaving time: TimeMode, underWay: Bool = false) -> Reach {
        guard let index = journey.legs.firstIndex(where: { $0.id == ride.id }) else { return Reach(notBefore: time.leaveAt) }
        return forRide(index, of: journey, leaving: time, underWay: underWay)
    }
}

private extension TimeMode {
    /// The time the search asked to leave at, if it asked for one.
    var leaveAt: Date? {
        if case .departAt(let date) = self { date } else { nil }
    }
}
