import AppKit
import SwiftUI

/// Layout metrics for the whole app: one owner for every inset and size.
///
/// The upstream app's structure (Docs/egui-inventory.md, Part A) in the owner's 2026-12-19 look
/// (Docs/DESIGN.md): a black frame around one off-white card, grey rounded panels, 32 pt rows with
/// pastel icon circles, capsule controls and a 4-size type scale. Values are points.
enum Metrics {
    // Window chrome
    /// The document tab strip, which also holds the traffic lights.
    /// Room for the traffic lights at the leading edge of the top bar: in the unified title bar they
    /// end 80 pt in, then a 14 pt gap.
    static let trafficLightsInset: CGFloat = 94
    static let tabHeight: CGFloat = 28
    static let tabMinWidth: CGFloat = 140
    static let tabMaxWidth: CGFloat = 220
    /// The mode bar under the tab strip (All tools, Edit, Convert, E-Sign; search; actions).
    /// Capsule controls in the mode bar.
    static let barControlHeight: CGFloat = 36
    /// Equal top/bottom/trailing clearance for bar controls: (52 - 36) / 2.
    static let barInset: CGFloat = 8
    static let barSpacing: CGFloat = 10
    static let searchWidth: CGFloat = 260
    /// The single top bar (tabs, modes, Find and actions in one row) and its glass controls. 52 pt is
    /// the unified title bar's height, so the traffic lights sit on the bar's centre line.
    static let topBarHeight: CGFloat = 52
    static let topBarControlHeight: CGFloat = 34
    static let topBarSearchWidth: CGFloat = 150
    /// Find in a narrow window, where the open documents need the room.
    static let topBarSearchNarrowWidth: CGFloat = 116
    /// The rise in the content card's top edge under the current mode.
    static let modeBump = CGSize(width: 112, height: 11)
    /// The narrowest bar that still has room for an icon beside each mode's name.
    static let modeIconsMinWidth: CGFloat = 1240

    // Panes
    static let toolsPaneWidth: CGFloat = 272
    static let toolsPaneRange: ClosedRange<CGFloat> = 240...520
    static let inspectorWidth: CGFloat = 330
    static let inspectorRange: ClosedRange<CGFloat> = 260...520
    static let railWidth: CGFloat = 48
    static let railItem: CGFloat = 32
    /// Page and zoom fields in the rail: wide enough for "6400%" at 11 pt, 4 pt clear of each edge.
    static let railFieldWidth: CGFloat = 40
    /// The narrowest the document area gets before panes stop shrinking.
    static let canvasMinWidth: CGFloat = 360
    /// The window's minimum content size: tools (240) + canvas (360) + inspector (260 + gutters) + rail.
    static let windowMinSize = CGSize(width: 960, height: 600)

    // The off-white content card on the black window frame
    static let containerMargin: CGFloat = 8
    static let containerRadius: CGFloat = 20

    // Inspector (Macloving inset rounded panel)
    static let inspectorRadius: CGFloat = 20
    /// One gutter between the canvas and the inspector, and around the inspector.
    static let gutter: CGFloat = 10
    static let panelPadding: CGFloat = 14
    static let panelHeaderHeight: CGFloat = 44

    // Compact navigation rows (left tools panel, Settings categories)
    static let rowHeight: CGFloat = 32
    static let rowLabelSize: CGFloat = 13
    static let rowSymbolSize: CGFloat = 14
    static let rowIconColumn: CGFloat = 18
    /// The pastel circle behind a tool row's icon.
    static let rowIconCircle: CGFloat = 24
    static let rowIconGap: CGFloat = 8
    static let rowRadius: CGFloat = 12
    static let rowInset: CGFloat = 12
    /// Where a list's row highlights start: the list's own padding (rows add 6 pt inside).
    static let rowListInset: CGFloat = rowInset - 6

    // Shapes
    static let cardRadius: CGFloat = 20
    static let controlRadius: CGFloat = 12
    static let iconButton: CGFloat = 28
    /// Icon buttons in panel headers (close, search, filter, more).
    static let headerButton: CGFloat = 24

    /// The widest Home and other reading content grows before it stays put (R05).
    static let readableContentWidth: CGFloat = 1100

    // Canvas
    static let pageGap: CGFloat = 16
    static let canvasMargin: CGFloat = 24
    static let hotbarEdge: CGFloat = 14
    static let hotbarButton: CGFloat = 32
    /// Room kept free at the canvas's leading edge for the floating hotbar (button + padding + edge).
    static let hotbarClearance: CGFloat = 62
    static let noticeHeight: CGFloat = 40

    // Horizontal overflow fade (table and strip overflow cue)
    static let edgeFadeWidth: CGFloat = 20

    /// Nested radius for a uniform inset: `max(0, outer - inset)`.
    static func nested(_ outer: CGFloat, inset: CGFloat) -> CGFloat { max(0, outer - inset) }
}

/// The app's typeface: Plus Jakarta Sans (OFL, bundled), a geometric sans. Characters it lacks fall
/// back to the system font. User content (document text, font previews) keeps its own fonts.
enum AppFont {
    /// The bundled cuts, by PostScript name.
    static let faces = ["PlusJakartaSans-Regular", "PlusJakartaSans-Medium", "PlusJakartaSans-SemiBold", "PlusJakartaSans-Bold"]

    static func face(_ weight: Font.Weight) -> String {
        switch weight {
        case .medium: faces[1]
        case .semibold: faces[2]
        case .bold, .heavy, .black: faces[3]
        default: faces[0]
        }
    }
}

extension Font {
    /// Interface text at a fixed point size.
    static func app(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom(AppFont.face(weight), fixedSize: size)
    }
}

/// The type scale: four sizes.
enum Typography {
    /// 11 pt: secondary text, captions, section headings.
    static let secondary = Font.app(11)
    static let secondaryMedium = Font.app(11, .medium)
    static let secondaryEmphasis = Font.app(11, .semibold)
    /// 12.5 pt: almost everything (Plus Jakarta Sans runs wider than the system font's 13 pt).
    static let body = Font.app(12.5)
    static let bodyMedium = Font.app(12.5, .medium)
    static let bodyEmphasis = Font.app(12.5, .semibold)
    /// 16 pt: section, panel and dialog titles.
    static let title = Font.app(16, .semibold)
    /// 28 pt: the page title on Home and Merge PDFs.
    static let hero = Font.app(28, .semibold)
    static let sectionHeading = Font.app(11, .semibold)
}

/// Colour roles. Views use these, never literals.
enum Palette {
    /// A colour with a light and a dark value, from 0xRRGGBB.
    static func dynamic(_ light: UInt32, _ dark: UInt32, alpha: (light: CGFloat, dark: CGFloat) = (1, 1)) -> Color {
        func color(_ hex: UInt32, _ a: CGFloat) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
        }
        let l = color(light, alpha.light), d = color(dark, alpha.dark)
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? d : l })
    }

    /// The window's frame and top bar: black in both appearances.
    static let frame = Color.black
    /// A control sitting on the frame (Find, the action groups): a veil, so the frame's light shows through.
    static let frameControl = Color.white.opacity(0.13)
    /// The ink inside dark glass.
    static let glassInk = Color(.sRGB, red: 0x10 / 255, green: 0x10 / 255, blue: 0x18 / 255)
    /// The hairline around a surface.
    static let rim = dynamic(0x000000, 0xFFFFFF, alpha: (0.06, 0.1))

    /// The page everything sits on, and the area behind PDF pages: warm off-white.
    static let window = dynamic(0xF7F7F5, 0x1A1A1C)
    static let pasteboard = window
    /// Cards, fields and round buttons on the page or a panel.
    static let content = dynamic(0xFFFFFF, 0x2E2E32)
    /// Side panels: one step darker than the page. Opaque, because the canvas scrolls beneath them.
    static let panelFill = dynamic(0xEEEEEC, 0x242427)
    static let inspectorFill = dynamic(0x000000, 0xFFFFFF, alpha: (0.045, 0.06))

    /// The lighter box inside a quiet (`Pastel.wash`) card.
    static let washInner = dynamic(0xFFFFFF, 0xFFFFFF, alpha: (0.75, 0.06))
    /// Dates on a quiet card: grey, but readable at the small size.
    static let commentDate = dynamic(0x000000, 0xFFFFFF, alpha: (0.6, 0.62))
    static let separator = dynamic(0x000000, 0xFFFFFF, alpha: (0.09, 0.13))
    static let hover = dynamic(0x000000, 0xFFFFFF, alpha: (0.075, 0.11))
    static let track = dynamic(0xE6E6E3, 0x333337)
    /// A text field's or secondary button's fill.
    static let field = dynamic(0x000000, 0xFFFFFF, alpha: (0.06, 0.09))

    /// The one strong colour is ink: black on light, white on dark. Text on it uses `onAccent`.
    static let accent = dynamic(0x0B0B0C, 0xF6F6F4)
    static let onAccent = dynamic(0xFFFFFF, 0x0B0B0C)
    /// Native switches, checkboxes and sliders, which always draw a white mark on their tint.
    static let controlTint = dynamic(0x0B0B0C, 0x4F9E57)
    /// The soft lilac behind selected rows and cards.
    static let selectionFill = dynamic(0xF0DAFB, 0xF4D3FE, alpha: (1, 0.2))
    /// Selection outlines, handles and guides drawn over a PDF page: the blue of the second reference's
    /// text selection, deep enough for small text on white. Ink would vanish among a page's own black text.
    static let marker = Color(.sRGB, red: 0, green: 0x78 / 255, blue: 0xCC / 255)
    /// A brighter version of that blue: the line around a selection and the focused field.
    static let glow = Color(.sRGB, red: 0, green: 0xA8 / 255, blue: 0xF0 / 255)

    static let pageShadow = Color.black.opacity(0.16)
    /// The page background behind a page shown with dark colours (dark pages in dark mode).
    static let darkPage = Color(white: 0.11)
    static let success = dynamic(0x256B2D, 0x8BDD92)
    static let warning = dynamic(0x875800, 0xF6D77C)
    static let danger = dynamic(0xB01F44, 0xFF8FAC)
    /// A destructive button's fill (white text in both appearances).
    static let dangerFill = Color(.sRGB, red: 0xC6 / 255, green: 0x27 / 255, blue: 0x4F / 255)
    static let searchHit = Color(nsColor: .findHighlightColor)
    /// Dims everything outside a crop or capture region over the page.
    static func scrim(_ amount: Double = 0.35) -> Color { Color.black.opacity(amount) }
    /// The white "paper" behind signature and stamp previews, so they read as on a page in both appearances.
    static let paper = Color.white
}

/// The soft colours that tell things apart: tool families, notices, comments. Each is a fill with a
/// lighter inner tone; text and icons on them are always black, in both appearances (`pastel(_:)`).
enum Pastel: String, CaseIterable, Sendable {
    case periwinkle, sky, pink, yellow, lilac, mint, cyan

    private var hex: (fill: UInt32, inner: UInt32, core: UInt32) {
        switch self {
        case .periwinkle: (0xCBC6FB, 0xE3E0FD, 0x8C7BFF)
        case .sky: (0xB7E1FA, 0xD9EFFC, 0x4FB4FF)
        case .pink: (0xFBA9C9, 0xFDD3E3, 0xFF6B93)
        case .yellow: (0xF9E8B4, 0xFDF3D3, 0xFFC247)
        case .lilac: (0xF0D1FB, 0xF8E7FD, 0xD47BFF)
        case .mint: (0xCAF8CE, 0xE5FBE7, 0x5FDD7C)
        case .cyan: (0xDDF7FC, 0xEFFBFD, 0x5AD8EE)
        }
    }

    private static func color(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    var fill: Color { Self.color(hex.fill) }
    /// The lighter box inside a pastel card.
    var inner: Color { Self.color(hex.inner) }
    /// The saturated version of the colour, for tinting. Too strong for a surface of its own.
    var core: Color { Self.color(hex.core) }
    /// The fill deepened towards `core` by a share from 0 to 1.
    func tone(_ share: Double) -> Color {
        func mix(_ shift: UInt32) -> Double {
            let a = Double(hex.fill >> shift & 0xFF), b = Double(hex.core >> shift & 0xFF)
            return (a + (b - a) * share) / 255
        }
        return Color(.sRGB, red: mix(16), green: mix(8), blue: mix(0))
    }

    /// The very light circle under a dark line icon: between `fill` and `inner`, so it still shows on
    /// the off-white page (cyan, the palest, is a step deeper than its fill).
    var ground: Color {
        switch self {
        case .periwinkle: Self.color(0xDAD6FC)
        case .sky: Self.color(0xCBE9FB)
        case .pink: Self.color(0xFCC5D9)
        case .yellow: Self.color(0xFBEEC5)
        case .lilac: Self.color(0xF3D9FC)
        case .mint: Self.color(0xD5F8D8)
        case .cyan: Self.color(0xCBF2FA)
        }
    }

    /// The quiet card colour: 30% of the pastel's strength, over white in light mode and over the dark
    /// card grey in dark mode, where text is light.
    var wash: Color {
        let strength = 0.3
        func channels(_ hex: UInt32) -> [Double] { [16, 8, 0].map { Double(hex >> $0 & 0xFF) } }
        func pack(_ c: [Double]) -> UInt32 { c.reduce(0) { $0 << 8 | UInt32(min(max($1, 0), 255).rounded()) } }
        let fill = channels(hex.fill), grey = fill.reduce(0, +) / 3
        let light = fill.map { 255 + ($0 - 255) * strength }
        let dark = zip(channels(0x2E2E32), fill).map { $0 + ($1 - grey) * strength }
        return Palette.dynamic(pack(light), pack(dark))
    }

    /// A tool family's pastel, from its colour in the engine's catalogue.
    static func hue(red: UInt8, green: UInt8, blue: UInt8) -> Pastel {
        nearest(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
    }

    /// The pastel whose hue is closest to a colour; greys and near-blacks are periwinkle.
    static func nearest(red: Double, green: Double, blue: Double) -> Pastel {
        let high = max(red, green, blue), low = min(red, green, blue), range = high - low
        guard range > 0.08 else { return .periwinkle }
        var hue = if high == red { (green - blue) / range } else if high == green { (blue - red) / range + 2 } else { (red - green) / range + 4 }
        if hue < 0 { hue += 6 }
        switch hue * 60 {
        case 0..<18: return .pink
        case 18..<70: return .yellow
        case 70..<165: return .mint
        case 165..<190: return .cyan
        case 190..<215: return .sky
        case 215..<255: return .periwinkle
        case 255..<310: return .lilac
        default: return .pink
        }
    }

    /// The notice and toast colour for a status colour.
    static func status(_ color: Color) -> Pastel {
        switch color {
        case Palette.warning: .yellow
        case Palette.danger: .pink
        case Palette.success: .mint
        default: .cyan
        }
    }
}

/// The app's motion, named once (Docs/MOTION-AUDIT.md). Every interaction here is a click, tap or
/// key press, and bounce is earned only by momentum, so every spring is critically damped.
enum Motion {
    /// Hover and press highlights, card-lift shadows, edge fades: colour only, no travel, so never
    /// gated on Reduce Motion (a fade is already the reduced form).
    static let hover = Animation.smooth(duration: 0.15)
    /// A round control giving under the pointer's press.
    static let press = Animation.smooth(duration: 0.2)
    /// The capsule selection lens gliding to the clicked segment.
    static let selection = Animation.smooth(duration: 0.3)
    /// Side panels, toasts, the progress card and ⌘K opening.
    static let panel = Animation.smooth(duration: 0.32)
    /// Programmatic scrolls (a tab, a comment, a field brought into view).
    static let scroll = Animation.smooth(duration: 0.35)
    /// Progress bars advancing.
    static let progress = Animation.smooth(duration: 0.3)
    /// Short-lived highlights leaving (the review flash).
    static let fade = Animation.easeOut(duration: 0.2)
    /// The Reduce Motion substitute for things that appear and disappear: short, no travel.
    static let reduced = Animation.easeOut(duration: 0.15)

    /// Whether authored motion is reduced: Preferences ▸ Animation effects On ignores the system
    /// setting, System follows it (Off is handled by the callers: no animation at all).
    @MainActor
    static func reduces(_ reduceMotion: Bool) -> Bool {
        switch Preferences.shared.animationEffects {
        case .off: true
        case .on: false
        case .system: reduceMotion
        }
    }

    /// Travel with no useful substitute (scrolls, the selection lens, progress): none when
    /// Animation effects is Off, or when it follows the system and Reduce Motion is on.
    @MainActor
    static func respecting(_ reduceMotion: Bool, _ animation: Animation) -> Animation? {
        switch Preferences.shared.animationEffects {
        case .off: nil
        case .on: animation
        case .system: reduceMotion ? nil : animation
        }
    }

    /// Things that appear and disappear (panels, toasts, cards): under Reduce Motion a short
    /// crossfade instead of the spring, so the change still has feedback; none when Off.
    @MainActor
    static func presenting(_ reduceMotion: Bool, _ animation: Animation = panel) -> Animation? {
        switch Preferences.shared.animationEffects {
        case .off: nil
        case .on: animation
        case .system: reduceMotion ? reduced : animation
        }
    }

    /// Content (not glass) sliding in from an edge; a crossfade in place under Reduce Motion.
    @MainActor
    static func slide(from edge: Edge, reduceMotion: Bool) -> AnyTransition {
        reduces(reduceMotion) ? .opacity : .move(edge: edge).combined(with: .opacity)
    }

    /// A glass surface sliding in from an edge. Never an opacity fade: fading glass composites the
    /// material as a flat image. Under Reduce Motion it appears in place.
    @MainActor
    static func glassSlide(from edge: Edge, reduceMotion: Bool) -> AnyTransition {
        reduces(reduceMotion) ? .identity : .move(edge: edge)
    }
}
