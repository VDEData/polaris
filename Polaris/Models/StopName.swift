import Foundation

/// A stop's name as it reads on screen. Feeds spell out what kind of station it is ("King's Cross
/// St. Pancras Underground Station"), which the line beside it already says and which pushes the
/// name itself off the end of a row. Only for show: matching and telling a change inside a station
/// from a walk between two (`GoGuide.station`) need the name as it came.
enum StopName {
    /// Endings that only say what kind of station it is. A plain "Station" stays: it can be the
    /// name on a bus stop's flag ("Euston Station") or part of the place ("Victoria Coach Station").
    private static let kinds = [" Underground Station", "-Underground", " Rail Station", " DLR Station", " Tram Stop"]

    static func short(_ name: String) -> String {
        guard let kind = kinds.first(where: { name.hasSuffix($0) }), name.count > kind.count else { return name }
        return String(name.dropLast(kind.count))
    }

    /// TfL pads some names out: "King's Cross Station   / York Way".
    static func tidy(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
