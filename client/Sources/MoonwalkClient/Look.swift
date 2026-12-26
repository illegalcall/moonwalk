import AppKit
import SwiftUI

/// The Glass look: colours, type, spacing, radii, motion and the glass. No other file defines these.
public enum Look {
    // MARK: Colour

    /// Detail text on glass: the glass's ink at 82%.
    public static let detailOpacity = 0.82
    /// Steps still to come.
    public static let pendingOpacity = 0.7
    /// Only for "connected".
    public static let connected = Color(red: 0.20, green: 0.78, blue: 0.35)
    /// Only for a failure.
    public static let failure = Color(red: 1, green: 0.27, blue: 0.23)
    /// The navy of every shade on the glass.
    public static let navy = Color(red: 0.05, green: 0.07, blue: 0.14)
    /// The light on the glass's edge: bright at the top left and the bottom right, nearly gone between.
    public static let edgeLight = LinearGradient(stops: [.init(color: .white.opacity(0.95), location: 0), .init(color: .white.opacity(0.3), location: 0.16),
                                                        .init(color: .white.opacity(0.02), location: 0.38), .init(color: .white.opacity(0.02), location: 0.62),
                                                        .init(color: .white.opacity(0.24), location: 0.84), .init(color: .white.opacity(0.8), location: 1)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing)

    /// Light glass with dark text above a light page (mean luminance 0.6 and up); clear glass with white text above a
    /// dark one (0.45 and down). Between them the tone stays as it was, so it does not flicker.
    public static func tone(luminance: Double, previous: GlassTone) -> GlassTone {
        luminance >= 0.6 ? .light : luminance <= 0.45 ? .dark : previous
    }

    /// How much soft shade white text on clear glass needs behind it above this luminance, 0 to 0.5.
    public static func scrim(luminance: Double) -> Double { min(0.6, max(0, (luminance - 0.02) * 2.0)) }

    /// The dark surface of the drawings and the pointer's label, drawn by Core Animation: the glass's shade, nearly opaque.
    public static let surface = CGColor(srgbRed: 0.07, green: 0.09, blue: 0.16, alpha: 0.9)
    /// The pointer's outline as parts of its size: the tip, the right corner, the notch and the bottom corner.
    public static let pointerCorners: [CGPoint] = [.zero, CGPoint(x: 1, y: 1.0 / 3), CGPoint(x: 0.516, y: 0.516), CGPoint(x: 1.0 / 3, y: 1)]
    public static let pointerSize: CGFloat = 22
    /// The pointer's fill, the only blue.
    public static let accent = CGColor(srgbRed: 44 / 255, green: 91 / 255, blue: 208 / 255, alpha: 1)
    /// The pointer's label: one line of the "what" style on the surface, as tall as a small button.
    public static var pointerLabelFont: NSFont { .systemFont(ofSize: 13, weight: .semibold) }
    public static let pointerLabelHeight: CGFloat = 28
    /// The light along the edge of what moonwalk looks at.
    public static let gaze = CGColor(srgbRed: 0.36, green: 0.74, blue: 1, alpha: 0.7)

    // MARK: Type (SF Pro)

    /// What: the step, the request, a button.
    public static let what = Font.system(size: 15, weight: .semibold)
    /// Detail, at `detailOpacity`. Digits are monospaced so counts do not jump.
    public static let detail = Font.system(size: 13).monospacedDigit()
    /// Card title.
    public static let title = Font.system(size: 18, weight: .semibold)
    /// The sentence to read aloud; its words that were not heard yet are at `unheardOpacity`.
    public static let sentence = Font.system(size: 20, weight: .semibold)
    public static let unheardOpacity = 0.5
    public static let whatTracking: CGFloat = -0.18

    // MARK: Spacing and radii

    /// Spacing comes in steps of 4.
    public static func space(_ steps: CGFloat) -> CGFloat { steps * 4 }
    /// A corner inside another: the outer radius minus the padding between them.
    public static func inner(_ outer: CGFloat, padding: CGFloat) -> CGFloat { max(0, outer - padding) }

    public static let ready = CGSize(width: 44, height: 44)
    public static let listening = CGSize(width: 196, height: 44)
    public static let working = CGSize(width: 300, height: 56)
    public static let workingRadius: CGFloat = 28
    public static let stepRow: CGFloat = 38
    /// Steps shown at once in the open list; the others are reached by scrolling.
    public static let stepRows = 6
    public static let cardWidth: CGFloat = 372
    public static let voiceSetupWidth: CGFloat = 326
    public static let cardRadius: CGFloat = 32
    public static let cardPadding: CGFloat = 11
    /// Inner radius of a picture or tile in a card.
    public static var cardInner: CGFloat { inner(cardRadius, padding: cardPadding) }
    /// The round control inside the capsule (mic, stop).
    public static let disc: CGFloat = 36
    /// Long text grows to this part of the screen's height, then scrolls.
    public static let maxHeightShare: CGFloat = 0.6

    // MARK: Window (Tasks, Usage, Settings, Chat)

    public enum Window {
        public static let radius: CGFloat = 24
        /// The page inside the window, inset by `pageInset`.
        public static let pageInset: CGFloat = 9
        public static var pageRadius: CGFloat { inner(radius, padding: pageInset) }
        public static let pagePadding: CGFloat = 24
        public static let sidebarWidth: CGFloat = 172
        public static let sidebarRow: CGFloat = 36
        public static let sidebarRowRadius: CGFloat = 12
        public static let cardRadius: CGFloat = 18
        public static let tileRadius: CGFloat = 10
        public static let row: CGFloat = 52
        public static let control: CGFloat = 30

        public static let pageTitle = Font.system(size: 23, weight: .semibold)
        public static let bigNumber = Font.system(size: 42, weight: .semibold)
        public static let cardTitle = Font.system(size: 15, weight: .semibold)
        public static let body = Font.system(size: 14, weight: .medium)
        public static let text = Font.system(size: 14)
        public static let secondary = Font.system(size: 13).monospacedDigit()
        public static let button = Font.system(size: 13, weight: .medium)
        public static let small = Font.system(size: 12).monospacedDigit()
        public static let code = Font.system(size: 12, design: .monospaced)

        /// `light` in the light appearance, `dark` in the dark one. Increase Contrast makes a see-through colour stronger.
        static func pair(_ light: (white: CGFloat, alpha: CGFloat), _ dark: (white: CGFloat, alpha: CGFloat)) -> Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                let c = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                let more = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1.5 : 1
                return NSColor(white: c.white, alpha: min(1, c.alpha * more))
            })
        }

        public static let ink = pair((0.08, 1), (1, 1))
        /// Detail text.
        public static let dim = pair((0.08, 0.68), (1, 0.72))
        /// Hairlines between rows.
        public static let line = pair((0, 0.09), (1, 0.1))
        /// Behind an icon, a button or a selected row.
        public static let tile = pair((0, 0.055), (1, 0.12))
        public static let tilePressed = pair((0, 0.12), (1, 0.22))
        /// A card on the page.
        public static let card = pair((1, 0.7), (1, 0.09))
        /// The edge of a page.
        public static let edge = pair((0, 0.07), (1, 0.12))
        /// The edge of a card or a button, with light along its upper side.
        public static let lit = LinearGradient(stops: [.init(color: pair((1, 0.95), (1, 0.4)), location: 0), .init(color: pair((0, 0.08), (1, 0.13)), location: 0.3)],
                                               startPoint: .top, endPoint: .bottom)
        /// The light on the rim of the window, brightest at the top left and the bottom right.
        public static let rim = LinearGradient(stops: [.init(color: pair((1, 1), (1, 0.7)), location: 0), .init(color: pair((1, 0.6), (1, 0.22)), location: 0.3),
                                                       .init(color: pair((1, 0.45), (1, 0.14)), location: 0.6), .init(color: pair((1, 0.95), (1, 0.5)), location: 1)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing)
        /// The part of a bar that is filled, and the rest of it.
        public static let bar = pair((0.08, 0.3), (1, 0.32))
        public static let barStrong = pair((0.08, 0.86), (1, 0.95))
        public static let track = pair((0, 0.08), (1, 0.15))
        /// On `barStrong`: the knob of a switch, the text of a main button.
        public static let onStrong = pair((1, 1), (0.1, 1))
        /// The page is calmer than the glass around it, so its text stays readable over any desktop.
        public static let page = Color(nsColor: NSColor(name: nil) {
            $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(red: 0.06, green: 0.08, blue: 0.15, alpha: 0.72)
                : NSColor(white: 1, alpha: 0.8)
        })
        /// A faint wash over the window's glass keeps the sidebar readable over a white or a black desktop.
        public static let glass = Color(nsColor: NSColor(name: nil) {
            $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(red: 0.06, green: 0.08, blue: 0.15, alpha: 0.22)
                : NSColor(white: 1, alpha: 0.1)
        })
        /// In place of the glass with Reduce Transparency.
        public static let solid = Color(nsColor: NSColor(name: nil) {
            $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(red: 0.13, green: 0.15, blue: 0.22, alpha: 1) : NSColor(white: 0.93, alpha: 1)
        })
    }

    /// The Chat window: one surface over the glass, the neutral dark of the floating mic or its light.
    public enum Chat {
        private static func grey(_ light: (CGFloat, CGFloat, CGFloat), _ dark: (CGFloat, CGFloat, CGFloat), _ alpha: CGFloat) -> Color {
            Color(nsColor: NSColor(name: nil) {
                let c = $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                return NSColor(red: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1 : alpha)
            })
        }
        public static let surface = LinearGradient(stops: [.init(color: grey((255, 255, 255), (44, 47, 54), 0.88), location: 0), .init(color: grey((247, 248, 250), (30, 32, 37), 0.88), location: 0.38),
                                                           .init(color: grey((236, 239, 243), (22, 23, 27), 0.88), location: 1)], startPoint: .topLeading, endPoint: .bottomTrailing)
        /// In place of the glass with Reduce Transparency.
        public static let solid = grey((247, 248, 250), (30, 32, 37), 1)
        /// Small lines: a file, what comes next, "Stopped".
        public static let said = Font.system(size: 15)
        /// The first sentence of a longer answer.
        public static let title = Font.system(size: 17, weight: .semibold)
        public static let margin: CGFloat = 28
        public static let disc: CGFloat = 38
    }

    // MARK: Motion

    /// Slows every animation down, so the gallery can take frames from the middle of a change. 1 in the app.
    nonisolated(unsafe) static var slowdown = 1.0
    /// The one spring for a change of shape: about 0.42 s with a slight overshoot.
    public static var shape: Animation { .spring(duration: 0.42 * slowdown, bounce: 0.22) }
    /// Content fading in after the shape.
    public static var fade: Animation { .easeOut(duration: 0.2 * slowdown) }
    /// The waveform and the ring of the running step are the only things that repeat.
    public static let ringPeriod: Double = 1.3

    /// The animation for a change of shape, or a fade with Reduce Motion.
    public static func shape(reduceMotion: Bool) -> Animation { reduceMotion ? fade : shape }
}

/// Which glass a floating part is: light with dark text, or clear with white text. Everything drawn on it takes its
/// colours from here.
public enum GlassTone: Equatable, Sendable {
    case light, dark
    /// Text and marks.
    public var ink: Color { self == .light ? Color(red: 0.07, green: 0.086, blue: 0.118) : .white }
    /// A round button or a tile inside the glass.
    public var control: Color { self == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.15) }
    public var controlEdge: Color { self == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.22) }
    public var hairline: Color { self == .light ? Color.black.opacity(0.1) : Color.white.opacity(0.17) }
    /// The one solid thing on the glass (the listening mic, the main button): the opposite of the glass.
    public var solid: Color { self == .light ? Color(red: 0.094, green: 0.129, blue: 0.227) : .white }
    public var onSolid: Color { self == .light ? .white : Color(red: 0.094, green: 0.129, blue: 0.227) }
    /// A faint shadow under text, lifting it off what shows through.
    var textShadow: Color { self == .light ? Color.white.opacity(0.5) : Look.navy.opacity(0.3) }
}

extension EnvironmentValues {
    /// The tone of the glass this view is on.
    @Entry var glassTone: GlassTone = .dark
    /// How much soft shade white text on clear glass needs behind it (`Look.scrim`).
    @Entry var glassScrim: Double = 0
}

/// The glass of a floating part: the Mac's own glass, light above a light page and clear above a dark one, with light
/// on its edge. A plain surface with Reduce Transparency.
struct LookGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.glassTone) private var tone
    @Environment(\.glassScrim) private var scrim

    func body(content: Content) -> some View {
        let edge = contrast == .increased ? tone.ink.opacity(0.7) : .clear
        if reduceTransparency {
            content
                .background(shape.fill(tone == .light ? Color(white: 0.95) : Color(red: 0.11, green: 0.13, blue: 0.19)))
                .overlay(shape.strokeBorder(tone.ink.opacity(contrast == .increased ? 0.7 : 0.18), lineWidth: 1))
        } else {
            content
                .background(shape.fill(tone == .light
                    ? AnyShapeStyle(LinearGradient(colors: [.white.opacity(0.6), .white.opacity(0.4)], startPoint: .top, endPoint: .bottom))
                    : AnyShapeStyle(Look.navy.opacity(max(0.15, scrim * 0.75)))))
                .glassEffect(.regular, in: shape)
                .environment(\.colorScheme, tone == .light ? .light : .dark)
                .overlay(shape.strokeBorder(Look.edgeLight, lineWidth: 1.2).blendMode(.plusLighter))
                .overlay(shape.strokeBorder(edge, lineWidth: 1))
                .shadow(color: Color(red: 0.02, green: 0.04, blue: 0.12).opacity(tone == .light ? 0.16 : 0.26), radius: 14, y: 7)
        }
    }
}

/// Soft shade behind text on clear glass, as much as the page behind needs, with no visible edge.
struct GlassScrim: ViewModifier {
    @Environment(\.glassTone) private var tone
    @Environment(\.glassScrim) private var scrim
    func body(content: Content) -> some View {
        content.background {
            if tone == .dark, scrim > 0 {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Look.navy.opacity(scrim)).padding(-16).blur(radius: 8)
            }
        }
    }
}

/// Text on glass, in the glass's ink.
struct OnGlass: ViewModifier {
    var opacity: Double
    @Environment(\.glassTone) private var tone
    func body(content: Content) -> some View {
        content.foregroundStyle(tone.ink.opacity(opacity)).shadow(color: tone.textShadow, radius: 1, y: tone == .light ? 0.5 : 1)
    }
}

extension View {
    /// This view on moonwalk's glass.
    func lookGlass<S: InsettableShape>(_ shape: S) -> some View {
        modifier(LookGlass(shape: shape))
    }

    /// Text on glass, in the glass's ink.
    func onGlass(opacity: Double = 1) -> some View { modifier(OnGlass(opacity: opacity)) }

    /// Soft shade behind this text when the glass is clear and the page behind it is bright.
    func glassScrim() -> some View { modifier(GlassScrim()) }
}
