import SwiftUI

/// The system's own colours, as Apple Maps uses them: label ink, system blue for anything you
/// can tap, green and orange for what they mean, a frosted material for the sheet. Line colours
/// are the only other colour on screen, and one gold star marks where you're going and the best
/// route: Polaris's mark, kept from the star atlas the app started as.
enum Theme {
    /// Behind a page that isn't on the glass sheet: a page covering the pane, a panel on the
    /// open Duo's map half. The sheet itself is the system's thick material.
    static let paper = Color(uiColor: .systemGroupedBackground)
    /// An opaque step up from the paper, for the few marks drawn on the map.
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    /// The raised part of a control on the sheet: the chosen segment, as the system draws its own.
    static let raised = adaptive(light: .white, dark: UIColor(white: 0.33, alpha: 1))
    /// Inside a stop on a route's line, over the sheet's material.
    static let stopFill = adaptive(light: .white, dark: UIColor(white: 0.11, alpha: 1))
    /// Body text.
    static let ink = Color(uiColor: .label)
    /// Second to the ink and still 4.5:1 on a control's grey or a tinted row, where the system's
    /// secondary label isn't.
    static let quiet = ink.opacity(0.7)
    /// Tint for controls and links.
    static let tint = Color(uiColor: .systemBlue)
    /// The tint as words on a button's own wash of it, where the system's blue is under 3:1 by day.
    static let tintInk = adaptive(light: rgb(0.0, 0.35, 0.78), dark: rgb(0.0, 0.569, 1.0))
    /// Gold that draws the star on the sheet or the map: darker by day, brighter by night.
    static let goldInk = adaptive(light: rgb(0.604, 0.416, 0.0), dark: rgb(0.949, 0.757, 0.306))
    static let hairline = Color(uiColor: .separator)

    /// Semantic colours, used only for what they mean. Shades that read as text on the sheet in
    /// either appearance (the system's orange and green are about 2:1 on a light sheet).
    static let live = adaptive(light: rgb(0.086, 0.478, 0.263), dark: rgb(0.310, 0.820, 0.545))
    static let warning = adaptive(light: rgb(0.761, 0.255, 0.047), dark: rgb(1.0, 0.561, 0.353))
    /// You, and where a trip starts: the system's blue, as Maps draws your dot.
    static let here = Color(uiColor: .systemBlue)

    /// Under route lines on the map, so they stand off the streets.
    static let casing = Color(uiColor: .systemBackground)

    /// Corner radius for grouped surfaces.
    static let radius: CGFloat = 18

    static func color(_ provider: ProviderID) -> Color {
        switch provider {
        case .google: Color(red: 0.26, green: 0.52, blue: 0.96)
        case .tfl: Color(red: 0.86, green: 0.14, blue: 0.12)
        case .transitous: Color(red: 0.10, green: 0.60, blue: 0.40)
        case .apple: adaptive(light: rgb(0.45, 0.45, 0.45), dark: rgb(0.62, 0.62, 0.62))
        }
    }

    /// A line's colour for drawing it (on the map, down the itinerary). The
    /// Northern line's black disappears at night, so near-black lines lift to grey.
    static func line(_ color: RGB?) -> Color {
        guard let color else { return .gray }
        let own = rgb(color.r, color.g, color.b)
        return color.luminance < 0.2 ? adaptive(light: own, dark: rgb(0.64, 0.67, 0.74)) : Color(uiColor: own)
    }

    private static func rgb(_ r: Double, _ g: Double, _ b: Double, _ alpha: Double = 1) -> UIColor {
        UIColor(red: r, green: g, blue: b, alpha: alpha)
    }

    private static func adaptive(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

}

extension Color {
    init(_ rgb: RGB) { self.init(red: rgb.r, green: rgb.g, blue: rgb.b) }
}

extension View {
    /// The sheet sets ink as its text colour, which also overrides the colour the system gives a
    /// button in a form. This puts the system's back: the accent for an action, red for a
    /// destructive one.
    func formButton(destructive: Bool = false) -> some View {
        modifier(FormButtonColour(destructive: destructive))
    }

    /// A group of rows or one distinct object on the sheet: the system's translucent fill, as
    /// Maps draws its cards on its sheet, never nested. An outline marks one that needs a look
    /// (a closure, a faster way on offer).
    func surface(outline: Color? = nil) -> some View {
        background(.fill.tertiary, in: .rect(cornerRadius: Theme.radius))
            .overlay {
                if let outline {
                    RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(outline.opacity(0.7), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// `formButton`'s colour, dimmed as the system dims a form button that can't be used.
private struct FormButtonColour: ViewModifier {
    var destructive: Bool
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.foregroundStyle(!isEnabled ? AnyShapeStyle(.tertiary)
                                : destructive ? AnyShapeStyle(Color.red) : AnyShapeStyle(.tint))
    }
}

/// A four-pointed star with long north and south rays.
struct NorthStar: Shape {
    /// How fat the star is where its rays meet, as a share of its size.
    var waist: CGFloat = 0.09

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let v = rect.height / 2, h = rect.width / 2 * 0.72, waist = min(rect.width, rect.height) * waist
        var p = Path()
        p.move(to: CGPoint(x: c.x, y: c.y - v))
        p.addQuadCurve(to: CGPoint(x: c.x + h, y: c.y), control: CGPoint(x: c.x + waist, y: c.y - waist))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + v), control: CGPoint(x: c.x + waist, y: c.y + waist))
        p.addQuadCurve(to: CGPoint(x: c.x - h, y: c.y), control: CGPoint(x: c.x - waist, y: c.y + waist))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - v), control: CGPoint(x: c.x - waist, y: c.y - waist))
        return p
    }
}

/// Polaris's mark: a north star whose four points each carry a smaller star,
/// and theirs smaller again. While a search runs, each of the four branches
/// stands for one source and fills in when that source answers.
struct FractalStar: View {
    var size: CGFloat = 28
    /// Branches drawn solid (north, east, south, west); the rest are outlines.
    var lit: [Bool] = [true, true, true, true]
    var color: Color = Theme.goldInk

    var body: some View {
        Canvas { context, canvas in
            let centre = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
            // The big star fills the middle; its children overhang to the edge.
            let radius = canvas.height / 2 / 1.52
            draw(&context, at: centre, radius: radius, depth: 0, lit: true)
            for (index, direction) in Self.directions.enumerated() {
                let tip = tipOffset(direction, radius: radius)
                draw(&context, at: CGPoint(x: centre.x + tip.x, y: centre.y + tip.y), radius: radius * 0.38,
                     depth: 1, lit: lit.indices.contains(index) ? lit[index] : true)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private static let directions: [CGPoint] = [CGPoint(x: 0, y: -1), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: -1, y: 0)]

    private func tipOffset(_ direction: CGPoint, radius: CGFloat) -> CGPoint {
        // North and south rays are longer than east and west.
        let reach = direction.x == 0 ? radius : radius * 0.72
        return CGPoint(x: direction.x * reach, y: direction.y * reach)
    }

    private func draw(_ context: inout GraphicsContext, at centre: CGPoint, radius: CGFloat, depth: Int, lit: Bool) {
        let rect = CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
        let star = NorthStar(waist: 0.045).path(in: rect)
        if lit {
            context.fill(star, with: .color(color))
        } else {
            context.stroke(star, with: .color(color.opacity(0.45)), lineWidth: max(0.6, radius * 0.08))
        }
        guard depth < 2 else { return }
        for direction in Self.directions {
            let tip = tipOffset(direction, radius: radius)
            draw(&context, at: CGPoint(x: centre.x + tip.x, y: centre.y + tip.y), radius: radius * 0.34, depth: depth + 1, lit: lit)
        }
    }
}

extension Date {
    var clock: String { formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }
}

extension TimeInterval {
    /// "26 min", "1 h 05".
    var minutesText: String {
        let minutes = Int((self / 60).rounded())
        return minutes < 60 ? "\(minutes) min" : String(format: "%d h %02d", minutes / 60, minutes % 60)
    }

    /// "+3 min", "−2 min", for comparing one time with another.
    var signedMinutesText: String {
        let minutes = Int((self / 60).rounded())
        return minutes == 0 ? "same time" : minutes > 0 ? "+\(minutes) min" : "−\(-minutes) min"
    }
}
