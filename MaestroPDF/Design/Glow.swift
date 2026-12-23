import SwiftUI

/// Surfaces and light (owner's second reference, 2026-12-19): round icon grounds, dark glass for whatever
/// floats, a hairline on every surface, and a trace of colour behind the frame.
///
/// Colours are close to flat, and icons have no halo or coloured shadow (owner decisions, 2026-12-19).

// MARK: - Light and orbs

/// A soft pool of light, fading to nothing at the edge of its frame. For surfaces, never around an icon.
struct Halo: View {
    let color: Color
    /// The circle the light comes from.
    let diameter: CGFloat
    var strength: Double = 0.5
    /// How far the light reaches, as a multiple of the circle.
    var reach: CGFloat = 1.75

    var body: some View {
        let outer = diameter * reach
        Circle()
            .fill(RadialGradient(stops: [
                .init(color: color.opacity(strength), location: 0),
                .init(color: color.opacity(strength), location: 0.8 / reach),
                .init(color: color.opacity(strength * 0.38), location: 0.5 + 0.5 / reach),
                .init(color: color.opacity(0), location: 1),
            ], center: .center, startRadius: 0, endRadius: outer / 2))
            .frame(width: outer, height: outer)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The round ground of a tool's icon: a very light, flat tint, so the dark line icon stands out
/// (owner decision, 2026-12-19).
struct Orb: View {
    let pastel: Pastel
    let size: CGFloat
    /// One step deeper: under the pointer, or the tool in hand.
    var isRaised = false

    var body: some View {
        Circle()
            .fill(isRaised ? pastel.tone(0.2) : pastel.ground)
            .frame(width: size, height: size)
    }
}

/// A colour to pick, shown exactly. The chosen one has a ring.
struct ColorOrb: View {
    let color: Color
    var isOn = false
    var size: CGFloat = 18

    var body: some View {
        Circle().fill(color)
            .overlay { Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 1) }
            .frame(width: size, height: size)
            .padding(2)
            .overlay { Circle().strokeBorder(isOn ? Palette.accent : .clear, lineWidth: 1.5) }
            .contentShape(Circle())
    }
}

/// The rainbow ring that stands for "any other colour".
struct RainbowRing: View {
    var size: CGFloat = 18

    var body: some View {
        Circle()
            .strokeBorder(AngularGradient(colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink, .red], center: .center), lineWidth: 2.5)
            .frame(width: size, height: size)
    }
}

// MARK: - Edges and glass

/// The hairline around a surface, the same all the way round.
struct LitEdge<S: InsettableShape>: View {
    let shape: S
    /// For surfaces that are dark in both appearances.
    var onDark = false

    var body: some View {
        shape.strokeBorder(onDark ? Color.white.opacity(0.16) : Palette.rim, lineWidth: 1)
            .allowsHitTesting(false)
    }
}

extension View {
    /// A dark segmented control on the window frame: a shallow well with a hairline edge.
    func frameWell(in shape: some InsettableShape = Capsule()) -> some View {
        background { shape.fill(Palette.frameControl).overlay { LitEdge(shape: shape, onDark: true).opacity(0.6) } }
    }

    /// Dark glass, in both appearances, for what floats over the document or the window: the page
    /// shows through softly and what's on it draws in dark-mode colours.
    ///
    /// Never fade it: an opacity below 1 on glass or a parent flattens the material. Move or scale it.
    func darkGlass(in shape: some InsettableShape, floor: Double = GlassTint.text) -> some View {
        modifier(DarkGlass(shape: shape, floor: floor))
    }
}

/// How much ink lies between the glass and what's on it, so text stays readable over a white page.
enum GlassTint {
    /// Glass that carries text (4.5:1 for secondary text over white, checked by `DesignTests`).
    static let text = 0.86
    /// Glass that carries only orbs.
    static let orbs = 0.76
}

private struct DarkGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let floor: Double
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content
            .background {
                shape.fill(Palette.glassInk.opacity(reduceTransparency ? 1 : floor))
            }
            .overlay { LitEdge(shape: shape, onDark: true) }
            // Behind the content, not around it: glass recolours the text inside it, which would undo
            // the contrast the ink guarantees.
            .background { Color.clear.glassEffect(.regular, in: shape) }
            .environment(\.colorScheme, .dark)
    }
}

// MARK: - Light behind surfaces

/// The window's black frame with coloured light in it.
struct FrameBackdrop: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Palette.frame.overlay {
            if contrast != .increased {
                GeometryReader { proxy in
                    ZStack {
                        glow(.sky, 0.1, x: 0.04, y: 0, in: proxy.size)
                        glow(.lilac, 0.08, x: 0.96, y: 0, in: proxy.size)
                        glow(.pink, 0.07, x: 0, y: 1, in: proxy.size)
                        glow(.periwinkle, 0.11, x: 1, y: 1, in: proxy.size)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func glow(_ pastel: Pastel, _ strength: Double, x: Double, y: Double, in size: CGSize) -> some View {
        RadialGradient(colors: [pastel.core.opacity(strength), pastel.core.opacity(0)], center: UnitPoint(x: x, y: y), startRadius: 0, endRadius: max(size.width * 0.34, 160))
    }
}

/// Faint coloured light across the top of a page or a dialog, over its own fill.
struct PageLight: View {
    var colours: [Pastel] = [.periwinkle, .pink, .sky]
    var height: CGFloat = 320
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if contrast != .increased {
            GeometryReader { proxy in
                ZStack {
                    ForEach(Array(colours.enumerated()), id: \.offset) { index, pastel in
                        let x = (Double(index) + 0.5) / Double(colours.count)
                        EllipticalGradient(colors: [pastel.core.opacity(0.05), pastel.core.opacity(0)],
                                           center: UnitPoint(x: x, y: 0), startRadiusFraction: 0, endRadiusFraction: 0.9)
                    }
                }
                .frame(width: proxy.size.width, height: height)
                // Fades at the sides too, so it never ends in a line beside a panel.
                .mask { LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.25), .init(color: .black, location: 0.75), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing) }
            }
            .frame(height: height)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Lists

extension View {
    /// A row blurs and fades out as it slides past the edge of its list. Rows fully in view are untouched.
    func dissolvesAtEdge() -> some View { modifier(DissolveAtEdge()) }
}

private struct DissolveAtEdge: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let blur: CGFloat = Motion.reduces(reduceMotion) ? 0 : 4
        content.scrollTransition(.interactive, axis: .vertical) { row, phase in
            row.blur(radius: phase.isIdentity ? 0 : blur * abs(phase.value))
                .opacity(1 - abs(phase.value))
        }
    }
}
