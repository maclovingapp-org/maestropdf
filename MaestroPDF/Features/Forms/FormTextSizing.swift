import AppKit
import SwiftUI

/// The size text fields show their text at on screen (upstream `forms_ui::field_text_size`,
/// `field_screen_font`): the `/DA` size, or for an automatic size (`0 Tf`) the engine's fit,
/// measured in the font the editor draws with so the text stays inside the box.
enum FormTextSizing {
    /// The largest font, in screen points, the on-page editor draws with.
    static let maxScreenFont: CGFloat = 256

    /// The size in page points `field` shows `text` at in `widget`.
    static func textSize(_ field: FormFieldInfo, _ widget: FormWidgetInfo, text: String) -> Double {
        if field.fontSize > 0, field.fontSize.isFinite { return field.fontSize }
        // The appearance's padding: 2 pt inside a 1 pt border.
        let pad = 3.0
        let r = widget.userRect.count == 4 ? widget.userRect : [0, 0, 0, 0]
        let width = abs(r[2] - r[0]) - 2 * pad
        let height = abs(r[3] - r[1]) - 2 * pad
        // Comb cells hold one character each, so only the height limits them, as on the page.
        if field.comb { return formCombAutoTextSize(height: height) }
        // Wrapped as the editor and the page preview wrap it.
        let measurer = ScreenTextMeasurer(text: text, wrap: max(width, 1))
        return formAutoTextSize(width: width, height: height, multiline: field.multiline, measurer: measurer)
    }

    /// The font, in screen points, `field`'s editor shows `text` at, `zoom` screen points per page
    /// point: `textSize` scaled, within 3 and `maxScreenFont`.
    static func screenFont(_ field: FormFieldInfo, _ widget: FormWidgetInfo, text: String, zoom: CGFloat) -> CGFloat {
        let font = CGFloat(textSize(field, widget, text: text)) * zoom
        return font.isNaN ? 3 : min(max(font, 3), maxScreenFont)
    }
}

/// Measures text in the system font, as the on-page editor draws it, for the engine's automatic
/// size. Measured at no more than `maxScreenFont` and scaled, as the upstream app's `bounded_line_width`.
final class ScreenTextMeasurer: FormTextMeasurer, @unchecked Sendable {
    let text: String
    let wrap: Double

    init(text: String, wrap: Double) {
        self.text = text
        self.wrap = wrap
    }

    func lineWidth(size: Double) -> Double {
        guard size.isFinite else { return .nan }
        let at = min(size, Double(FormTextSizing.maxScreenFont))
        guard at > 0 else { return 0 }
        let width = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: at)]).width
        return Double(width) * size / at
    }

    func wrappedHeight(size: Double) -> Double {
        guard size.isFinite, size > 0 else { return .nan }
        let shown = text.isEmpty ? " " : text
        let rect = (shown as NSString).boundingRect(
            with: CGSize(width: wrap, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin],
            attributes: [.font: NSFont.systemFont(ofSize: size)])
        return Double(rect.height)
    }
}

/// A field whose value changed but whose page raster isn't redrawn yet: drawn here so the new
/// value shows at once rather than the old one (upstream `paint_unbaked_widget`).
struct UnbakedFieldView: View {
    let field: FormFieldInfo
    let widget: FormWidgetInfo
    let rect: CGRect
    let zoom: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(FormPageColors.editorFill)
            Rectangle().strokeBorder(Color(white: 180 / 255.0), lineWidth: 1)
            content
        }
        .frame(width: max(rect.width, 1), height: max(rect.height, 1), alignment: .topLeading)
        .clipped()
        .offset(x: rect.minX, y: rect.minY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var content: some View {
        switch field.kind {
        case .text, .combo:
            let text = field.value.first ?? ""
            if !text.isEmpty {
                let size = FormTextSizing.screenFont(field, widget, text: text, zoom: zoom)
                let shown = field.password ? String(repeating: "•", count: text.count) : text
                let alignment: Alignment = field.quadding == 1 ? .top : (field.quadding == 2 ? .topTrailing : .topLeading)
                Text(verbatim: shown)
                    .font(.system(size: size))
                    .foregroundStyle(.black)
                    .multilineTextAlignment(field.quadding == 1 ? .center : (field.quadding == 2 ? .trailing : .leading))
                    .lineLimit(field.multiline ? nil : 1)
                    .fixedSize(horizontal: !field.multiline, vertical: true)
                    // Multi-line fields wrap at the box less 3 pt each side, as their page appearance.
                    .frame(width: field.multiline ? max(rect.width - 6 * zoom, 1) : nil, alignment: alignment)
                    .padding(.horizontal, 3)
                    .padding(.top, 1)
                    .frame(width: rect.width, height: rect.height, alignment: alignment)
            }
        case .list:
            listRows
        case .checkBox:
            if let v = field.value.first, v != "Off", !v.isEmpty {
                Text(verbatim: "✔")
                    .font(.system(size: min(max(rect.height * 0.75, 8), 32)))
                    .foregroundStyle(.black)
                    .frame(width: rect.width, height: rect.height)
            }
        case .radio:
            if field.value.first == widget.onState, widget.onState != nil {
                let radius = min(max(min(rect.height, rect.width) * 0.25, 2), 16)
                Circle().fill(.black)
                    .frame(width: radius * 2, height: radius * 2)
                    .frame(width: rect.width, height: rect.height)
            }
        case .pushButton, .signature:
            EmptyView()
        }
    }

    private var listRows: some View {
        let rows = widget.list ?? FormListRows(top: 0, inset: 2, row: 12 * 1.15, size: 12)
        let rotated = widget.rotation == 90 || widget.rotation == 270
        let r = widget.userRect.count == 4 ? widget.userRect : [0, 0, 1, 1]
        let heightPt = rotated ? max(r[2] - r[0], 1) : max(r[3] - r[1], 1)
        let picked = field.value.compactMap { v in field.options.firstIndex { $0.export == v } }
        let top = ListRowsMath.topShowing(current: Int(rows.top), selected: picked, visible: ListRowsMath.visible(rows, height: heightPt), count: field.options.count)
        let fontSize = min(max(CGFloat(rows.size) * zoom, 6), 64)
        let rowHeight = CGFloat(rows.row) * zoom
        let inset = CGFloat(rows.inset) * zoom
        let fitting = rowHeight > 0 ? max(Int(((rect.height - inset) / rowHeight).rounded(.down)), 0) : 0
        let shown = Array(field.options.dropFirst(top).prefix(fitting).enumerated())
        return ZStack(alignment: .topLeading) {
            ForEach(shown, id: \.offset) { k, option in
                ZStack(alignment: .topLeading) {
                    if field.value.contains(option.export) {
                        Rectangle().fill(Color(red: 0x99 / 255.0, green: 0xC0 / 255.0, blue: 0xDC / 255.0))
                            .frame(width: max(rect.width - 2, 0), height: rowHeight)
                            .offset(x: 1)
                    }
                    Text(verbatim: option.display)
                        .font(.system(size: fontSize))
                        .foregroundStyle(.black)
                        .lineLimit(1)
                        .fixedSize()
                        .offset(x: 3, y: fontSize * 0.15)
                }
                .offset(y: inset + CGFloat(k) * rowHeight)
            }
        }
    }
}
