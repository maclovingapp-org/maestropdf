import AppKit
import SwiftUI

/// The colour swatches of Field Properties (upstream `comments::swatch_grid`, `SWATCHES`): ten
/// quick colours and the system colour picker for any other.
struct FieldSwatches: View {
    let current: FormColor?
    let pick: (FormColor) -> Void

    static let swatches: [(name: String, color: FormColor)] = [
        ("Yellow", FormColor(red: 1, green: 0.94, blue: 0)),
        ("Orange", FormColor(red: 1, green: 0.54, blue: 0)),
        ("Red", FormColor(red: 0.89, green: 0.13, blue: 0.13)),
        ("Pink", FormColor(red: 1, green: 0.37, blue: 0.64)),
        ("Purple", FormColor(red: 0.54, green: 0.25, blue: 0.82)),
        ("Blue", FormColor(red: 0, green: 0.47, blue: 0.84)),
        ("Light blue", FormColor(red: 0.36, green: 0.75, blue: 0.98)),
        ("Green", FormColor(red: 0.18, green: 0.62, blue: 0.36)),
        ("Gray", FormColor(red: 0.5, green: 0.5, blue: 0.5)),
        ("Black", FormColor(red: 0, green: 0, blue: 0)),
    ]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Self.swatches, id: \.name) { swatch in
                let on = current.map { Self.same($0, swatch.color) } ?? false
                Button { pick(swatch.color) } label: {
                    ColorOrb(color: Color(swatch.color), isOn: on)
                }
                .buttonStyle(.plain)
                .help(LocalizedStringKey(swatch.name))
                .accessibilityLabel(Text(LocalizedStringKey(swatch.name)))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            ColorPicker("Other colour", selection: Binding(
                get: { current.map { Color($0) } ?? .black },
                set: { pick(FormColor($0)) }), supportsOpacity: false)
                .labelsHidden()
                .help("Other colour")
        }
    }

    static func same(_ a: FormColor, _ b: FormColor) -> Bool {
        abs(a.red - b.red) < 0.01 && abs(a.green - b.green) < 0.01 && abs(a.blue - b.blue) < 0.01
    }
}

extension Color {
    init(_ c: FormColor) { self.init(red: c.red, green: c.green, blue: c.blue) }
}

extension FormColor {
    init(_ color: Color) {
        let c = NSColor(color).usingColorSpace(.sRGB) ?? .black
        self.init(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent))
    }
}
