import SwiftUI

/// A hotbar entry. The Comments, Fill & Sign and Edit areas supply their flyouts.
struct HotbarItem: Identifiable {
    let id: String
    let symbol: String
    let help: String
    let isActive: Bool
    /// Extra choices shown on a second click or right-click.
    var flyout: [HotbarItem] = []
    /// A colour shown in the button instead of the symbol (Colour, Fill, Border controls).
    var swatch: Color? = nil
    let action: @MainActor () -> Void
}

/// Registry for hotbar groups that feature areas own (comment tools, fill tools…).
@MainActor
enum HotbarRegistry {
    /// Builders called in order after Select and Hand.
    static var groups: [(key: String, build: @MainActor (AppModel) -> [HotbarItem])] = []

    static func add(_ key: String, _ build: @escaping @MainActor (AppModel) -> [HotbarItem]) {
        groups.removeAll { $0.key == key }
        groups.append((key, build))
    }
}

/// The floating vertical tool strip on the canvas: a dark glass dock of pastel circles, with a white ring
/// around the tool in hand.
struct Hotbar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let groups = HotbarRegistry.groups.flatMap { $0.build(model) }
        VStack(spacing: 5) {
            Image(icon: "line.3.horizontal")
                .font(.system(size: 7))
                .foregroundStyle(.white.opacity(0.5))
                .frame(height: 12)
                .help("Drag hotbar")
                .accessibilityHidden(true)
            button(HotbarItem(id: "select", symbol: "cursorarrow", help: String(localized: "Select (V)"), isActive: model.quickTool == .select) { model.quickTool = .select }, Self.colours[0])
            button(HotbarItem(id: "hand", symbol: "hand.raised", help: String(localized: "Hand (H)"), isActive: model.quickTool == .hand) { model.quickTool = .hand }, Self.colours[1])
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, item in
                button(item, Self.colours[(index + 2) % Self.colours.count])
            }
        }
        .padding(.horizontal, 7)
        .padding(.top, 5)
        .padding(.bottom, 8)
        .darkGlass(in: RoundedRectangle(cornerRadius: 23, style: .continuous), floor: GlassTint.orbs)
    }

    /// The circles' colours, in the order they repeat down the dock.
    private static let colours: [Pastel] = [.periwinkle, .sky, .pink, .yellow, .lilac, .mint]

    @ViewBuilder
    private func button(_ item: HotbarItem, _ pastel: Pastel) -> some View {
        let base = Group {
            if let swatch = item.swatch {
                Button(action: item.action) {
                    Circle().fill(swatch)
                        .overlay(Circle().strokeBorder(.white.opacity(0.35)))
                        .frame(width: 15, height: 15)
                }
                .buttonStyle(DockButtonStyle(pastel: nil, isActive: item.isActive))
            } else {
                Button(action: item.action) {
                    Image(icon: item.symbol).font(.system(size: 14)).foregroundStyle(.black)
                }
                .buttonStyle(DockButtonStyle(pastel: pastel, isActive: item.isActive))
            }
        }
        .help(item.help)
        .accessibilityLabel(Text(item.help))
        .accessibilityAddTraits(item.isActive ? .isSelected : [])
        if item.flyout.isEmpty {
            base
        } else {
            base
                .overlay(alignment: .bottomTrailing) {
                    Image(icon: "arrowtriangle.down.fill")
                        .font(.system(size: 5))
                        .rotationEffect(.degrees(-45))
                        .foregroundStyle(.white.opacity(0.75))
                        .offset(x: 1, y: 0)
                        .accessibilityHidden(true)
                }
                .contextMenu {
                    ForEach(item.flyout) { choice in
                        Button { choice.action() } label: { Label(choice.help, icon: choice.symbol) }
                    }
                }
        }
    }
}

/// A circle in the dock. The ring sits in a slot the button always reserves, so nothing around it moves;
/// pressed, the circle gives a little. Without a pastel it is the dark well of a colour control.
private struct DockButtonStyle: ButtonStyle {
    let pastel: Pastel?
    let isActive: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: Metrics.hotbarButton, height: Metrics.hotbarButton)
            .background {
                let size = Metrics.hotbarButton - (isActive ? 8 : 4)
                if let pastel {
                    Orb(pastel: pastel, size: size, isRaised: isActive || isHovered)
                } else {
                    Circle().fill(.white.opacity(isHovered ? 0.24 : 0.16)).overlay { LitEdge(shape: Circle(), onDark: true) }.frame(width: size, height: size)
                }
            }
            .scaleEffect(configuration.isPressed && !Motion.reduces(reduceMotion) ? 0.92 : 1)
            .overlay { Circle().strokeBorder(.white, lineWidth: 2).opacity(isActive ? 1 : 0) }
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Circle())
            .trackingHover($isHovered)
            .animation(Motion.hover, value: isHovered)
            .animation(Motion.hover, value: isActive)
            .animation(Motion.press, value: configuration.isPressed)
    }
}
