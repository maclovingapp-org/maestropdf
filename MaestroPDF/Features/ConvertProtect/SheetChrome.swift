import SwiftUI

/// A titled group with a soft rounded fill (the upstream app's OCR and scan dialog groups).
struct CPGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Typography.bodyEmphasis)
            VStack(alignment: .leading, spacing: 8) { content }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.inspectorFill, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
        }
    }
}

/// A small explanatory line under a control.
struct CPNote: View {
    let text: String
    var body: some View {
        Text(text)
            .font(Typography.secondary)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A 1-based page number field clamped to `1...max`.
struct ProtectPageNumberField: View {
    @Binding var value: Int
    let max: Int
    var isEnabled = true
    let label: String

    var body: some View {
        TextField(label, value: Binding(get: { value }, set: { value = Swift.min(Swift.max($0, 1), Swift.max(max, 1)) }), format: .number)
            .labelsHidden()
            .textFieldStyle(.soft)
            .multilineTextAlignment(.trailing)
            .frame(width: 56)
            .disabled(!isEnabled)
            .accessibilityLabel(label)
    }
}

/// A row of colour swatches with the system colour well (upstream `swatch_grid`).
struct SwatchRow: View {
    @Binding var color: [Double]
    var isEnabled = true
    let label: String

    private static let swatches: [[Double]] = [
        [0, 0, 0], [1, 1, 1], [0.89, 0.13, 0.13], [0.95, 0.55, 0.1], [0.98, 0.85, 0.15], [0.2, 0.65, 0.3], [0.08, 0.45, 0.9], [0.55, 0.3, 0.75],
    ]

    var body: some View {
        HStack(spacing: 5) {
            ForEach(Self.swatches.indices, id: \.self) { i in
                let swatch = Self.swatches[i]
                let selected = zip(swatch, color).allSatisfy { abs($0 - $1) < 0.01 }
                Button {
                    color = swatch
                } label: {
                    Circle()
                        .fill(Color(rgb: swatch))
                        .overlay(Circle().strokeBorder(Palette.separator))
                        .frame(width: 18, height: 18)
                        .padding(2)
                        .overlay(Circle().strokeBorder(selected ? Palette.accent : .clear, lineWidth: 2))
                }
                .buttonStyle(.plain)
                .help(swatchName(i))
                .accessibilityLabel(swatchName(i))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            ColorPicker(label, selection: Binding(get: { Color(rgb: color) }, set: { color = $0.rgbComponents }), supportsOpacity: false)
                .labelsHidden()
                .help(label)
        }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
    }

    private func swatchName(_ i: Int) -> String {
        [String(localized: "Black"), String(localized: "White"), String(localized: "Red"), String(localized: "Orange"),
         String(localized: "Yellow"), String(localized: "Green"), String(localized: "Blue"), String(localized: "Purple")][i]
    }
}
