import SwiftUI

// MARK: - Pastel surfaces

extension EnvironmentValues {
    /// Set inside a pastel card, where secondary buttons and fields are white instead of grey.
    @Entry var onPastel = false
}

extension View {
    /// Puts the view on a pastel surface. What's on it draws with light-mode colours in both
    /// appearances, so text stays black on the soft colour.
    func pastel(_ pastel: Pastel, in shape: some InsettableShape) -> some View {
        background {
            // Close to flat: only a trace deeper at the top.
            shape.fill(LinearGradient(colors: [pastel.tone(0.08), pastel.fill], startPoint: .top, endPoint: .bottom))
                .overlay { LitEdge(shape: shape) }
        }
            .environment(\.onPastel, true)
            .environment(\.colorScheme, .light)
    }

    /// Puts the view on a quiet card with only a hint of the pastel. Unlike `pastel(_:in:)` it follows
    /// the appearance, so text on it is dark in light mode and light in dark mode.
    func pastelWash(_ pastel: Pastel, in shape: some InsettableShape) -> some View {
        background { shape.fill(pastel.wash).overlay { LitEdge(shape: shape) } }
    }

    /// Flips the colours of what's on an ink (accent) fill: white on black, or black on white.
    func onInk(_ active: Bool = true) -> some View { modifier(OnInk(active: active)) }

    /// The root look of a window or sheet: the app's font, buttons, fields and control tint.
    func appStyle() -> some View {
        font(Typography.body)
            .tint(Palette.controlTint)
            .buttonStyle(.pill)
            .textFieldStyle(.soft)
    }
}

extension View {
    /// A small card floating over the document (Find, the selection actions, progress): dark glass.
    func floating(in shape: some InsettableShape) -> some View { darkGlass(in: shape) }
}

private struct OnInk: ViewModifier {
    let active: Bool
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.environment(\.colorScheme, active ? (scheme == .dark ? .light : .dark) : scheme)
    }
}

/// A dark line icon on a very light circle, the mark of a tool family.
struct PastelIcon: View {
    let symbol: String
    let pastel: Pastel
    var size: CGFloat = Metrics.rowIconCircle

    var body: some View {
        Image(icon: symbol)
            .font(.system(size: (size * 0.54).rounded()))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(.black)
            .frame(width: size, height: size)
            .background { Orb(pastel: pastel, size: size) }
    }
}

// MARK: - Buttons

/// A capsule button: ink for the primary action, soft grey (white on a pastel) for the rest.
struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, danger }
    var kind: Kind = .secondary
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    @Environment(\.onPastel) private var onPastel
    @State private var isHovered = false

    private var height: CGFloat {
        switch controlSize {
        case .mini: 20
        case .small: 26
        case .large, .extraLarge: 34
        default: 30
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(controlSize == .mini || controlSize == .small ? Typography.secondaryEmphasis : Typography.bodyEmphasis)
            .lineLimit(1)
            .foregroundStyle(foreground(configuration.role))
            .padding(.horizontal, height * 0.47)
            .frame(minHeight: height)
            .background {
                if kind == .primary {
                    Capsule().fill(Palette.accent)
                } else {
                    Capsule().fill(fill).overlay { LitEdge(shape: Capsule()) }
                }
            }
            // Hover and press shade the fill; the label never moves.
            .overlay { Capsule().fill(Color.primary.opacity(shade(configuration.isPressed))).allowsHitTesting(false) }
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape([.interaction, .focusEffect], Capsule())
            .trackingHover($isHovered)
            .animation(Motion.hover, value: isHovered)
    }

    private func foreground(_ role: ButtonRole?) -> Color {
        switch kind {
        case .primary: Palette.onAccent
        case .danger: .white
        case .secondary: role == .destructive ? Palette.danger : .primary
        }
    }

    private var fill: Color {
        switch kind {
        case .primary: Palette.accent
        case .danger: Palette.dangerFill
        case .secondary: onPastel ? .white : Palette.field
        }
    }

    private func shade(_ pressed: Bool) -> Double {
        guard isEnabled else { return 0 }
        if kind == .secondary { return pressed ? 0.12 : (isHovered ? 0.06 : 0) }
        return 0
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { PillButtonStyle() }
    static var pillPrimary: PillButtonStyle { PillButtonStyle(kind: .primary) }
    static var pillDanger: PillButtonStyle { PillButtonStyle(kind: .danger) }
}

// MARK: - Text fields

/// A rounded field: a soft fill, and a glowing blue outline while it has the keyboard.
struct SoftFieldStyle: TextFieldStyle {
    @Environment(\.onPastel) private var onPastel
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: Bool

    // swiftlint:disable:next identifier_name
    func _body(configuration: TextField<Self._Label>) -> some View {
        let shape = RoundedRectangle(cornerRadius: controlSize == .small || controlSize == .mini ? 7 : 9, style: .continuous)
        configuration
            .textFieldStyle(.plain)
            .focused($focused)
            .padding(.horizontal, controlSize == .small || controlSize == .mini ? 6 : 9)
            // Keeps a field of several lines off its own edge; one line is centred by the height below.
            .padding(.vertical, controlSize == .small || controlSize == .mini ? 2 : 5)
            .frame(minHeight: controlSize == .small || controlSize == .mini ? 20 : 26)
            .background(onPastel ? Color.white : Palette.field, in: shape)
            .overlay {
                shape.strokeBorder(onPastel ? Palette.marker : Palette.glow, lineWidth: 1.5)
                    .opacity(focused ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .opacity(isEnabled ? 1 : 0.5)
    }
}

extension TextFieldStyle where Self == SoftFieldStyle {
    static var soft: SoftFieldStyle { SoftFieldStyle() }
}

/// A button that reads as a link: underlined text in the accent colour.
struct TextLinkButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .underline()
            .foregroundStyle(Palette.accent)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == TextLinkButtonStyle {
    static var textLink: TextLinkButtonStyle { TextLinkButtonStyle() }
}
