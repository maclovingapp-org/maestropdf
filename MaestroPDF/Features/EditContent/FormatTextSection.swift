import AppKit
import SwiftUI

/// Format text's paragraph-only controls (upstream `Extras`).
struct TextExtras: Equatable {
    var underline = false
    /// 0 is Auto: the paragraph's own.
    var lineSpacing: Double = 0
    var charSpacing: Double = 0
    var scale: Double = 100
}

/// A font picked from Format text's font list.
enum FontChoice: Equatable {
    case keepSource
    case resource(String)
    case family(EditFontFamily)
    case load
    case installed(String)
}

/// Text being typed, for the alignment and script buttons: with some of it selected they act on
/// the paragraphs the selection touches.
struct FormatParagraphs {
    var text: String
    var selection: NSRange
    /// The box's own alignment is known (added text), so a paragraph set to it keeps no entry.
    var tidy: Bool

    var selected: [UInt32] {
        selection.length > 0 ? selectedParagraphs(text: text, start: UInt32(selection.location), end: UInt32(selection.location + selection.length)) : []
    }
}

/// Format text, laid out as the upstream app's (Acrobat's) panel: the font across the panel; size, colour,
/// lists and alignment; bold, italic, underline, superscript and subscript; line and paragraph
/// spacing; horizontal scale and character spacing. What upstream can't apply yet is shown
/// disabled and says so.
struct FormatTextControls: View {
    let look: AddedTextStyle
    /// Paragraph controls; `nil` for added text.
    var extras: TextExtras?
    /// The page's fonts for a paragraph; `nil` for added text (standard families only).
    var sources: [EditSourceFont]?
    let fontShown: String
    var mixedSize = false
    var paragraphs: FormatParagraphs?
    let onChange: (AddedTextStyle, TextExtras?) -> Void
    var onFont: (FontChoice) -> Void = { _ in }
    var onScript: (Bool) -> Void = { _ in }

    private static let sizes: [Double] = [4, 6, 8, 9, 10, 11, 12, 14, 16, 18, 20, 24, 28, 36, 48, 72]
    private static let lineSpacings: [Double] = [1, 1.15, 1.2, 1.5, 2, 2.5, 3]
    private static let scales: [Double] = [50, 75, 90, 100, 110, 125, 150, 200]
    private static let charSpacings: [Double] = [-1, -0.5, 0, 0.5, 1, 2, 3, 5]

    @State private var installed: [InstalledTextFont]?
    @State private var showingColours = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeading(title: String(localized: "Format text"))
            fontMenu
            row {
                sizeField
                colourButton
                Divider().frame(height: 18).padding(.horizontal, 1)
                alignmentMenu
            }
            row {
                toggle("bold", String(localized: "Bold"), on: look.bold) { var l = look; l.bold.toggle(); onChange(l, extras) }
                toggle("italic", String(localized: "Italic"), on: look.italic) { var l = look; l.italic.toggle(); onChange(l, extras) }
                if let e = extras {
                    toggle("underline", String(localized: "Underline"), on: e.underline) { var x = e; x.underline.toggle(); onChange(look, x) }
                }
                if let p = paragraphs {
                    let range = (UInt32(p.selection.location), UInt32(p.selection.location + p.selection.length))
                    toggle("textformat.superscript", String(localized: "Superscript"), on: textScriptIsIn(text: p.text, start: range.0, end: range.1, superscript: true)) { onScript(true) }
                    toggle("textformat.subscript", String(localized: "Subscript"), on: textScriptIsIn(text: p.text, start: range.0, end: range.1, superscript: false)) { onScript(false) }
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    labelIcon("arrow.up.and.down", String(localized: "Line spacing"))
                    lineSpacingMenu.disabled(extras == nil)
                }
                GridRow {
                    labelIcon("arrow.left.and.right", String(localized: "Horizontal scale")).opacity(extras == nil ? 0.4 : 1)
                    NumberWithPresets(label: String(localized: "Horizontal scale"), value: extras?.scale ?? 100, range: 10...400, suffix: " %", presets: Self.scales) { v in
                        guard var e = extras else { return }
                        e.scale = v
                        onChange(look, e)
                    }
                    .disabled(extras == nil)
                    labelIcon("character.textbox", String(localized: "Character spacing"))
                    NumberWithPresets(label: String(localized: "Character spacing"), value: extras?.charSpacing ?? look.charSpacing, range: -5...50, suffix: " pt", presets: Self.charSpacings) { v in
                        if var e = extras {
                            e.charSpacing = v
                            onChange(look, e)
                        } else {
                            var l = look
                            l.charSpacing = v
                            onChange(l, nil)
                        }
                    }
                }
            }
            Divider().padding(.top, 4)
        }
        .controlSize(.small)
    }

    // MARK: Rows

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 6) { content() }.frame(minHeight: 30)
    }

    private func toggle(_ symbol: String, _ help: String, on: Bool, action: @escaping () -> Void) -> some View {
        IconButton(symbol, help: LocalizedStringKey(help), size: 28, symbolSize: 13, isSelected: on, action: action)
            .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func labelIcon(_ symbol: String, _ label: String) -> some View {
        Image(icon: symbol)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .frame(width: 20)
            .help(label)
            .accessibilityLabel(Text(label))
    }

    // MARK: Font

    private var fontMenu: some View {
        FieldMenu(text: fontShown) {
            if let sources {
                Button("Keep source fonts") { onFont(.keepSource) }
                ForEach(sources, id: \.resource) { f in Button(f.face) { onFont(.resource(f.resource)) } }
                Divider()
            }
            ForEach(EditFontFamily.all, id: \.self) { f in
                Toggle(f.title, isOn: Binding(get: { sources == nil && look.family == f }, set: { _ in onFont(.family(f)) }))
            }
            if sources != nil {
                Divider()
                Button("Load font…") { onFont(.load) }
                Menu("Installed fonts…") { installedFonts }
            }
        }
        .frame(maxWidth: .infinity)
        .help(String(localized: "Font\nThai and Arabic use regular fallback fonts when available."))
        .accessibilityLabel(Text("Font"))
        .task(id: sources != nil) {
            guard sources != nil, installed == nil else { return }
            installed = await Task.detached { installedTextFonts() }.value
        }
    }

    @ViewBuilder private var installedFonts: some View {
        Button("Reload") {
            installed = nil
            Task { installed = await Task.detached { installedTextFonts() }.value }
        }
        Divider()
        switch installed {
        case nil:
            Text("Finding document fonts…")
        case let list? where list.isEmpty:
            Text("No openly licensed document fonts found. Load a font file.")
        case let list?:
            let families = Dictionary(grouping: list, by: \.family).sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            ForEach(families, id: \.key) { family, faces in
                if faces.count == 1, let font = faces.first {
                    Button(font.face.isEmpty || font.face == font.family ? family : font.face) { onFont(.installed(font.path)) }
                } else {
                    Menu(family) {
                        ForEach(faces, id: \.path) { font in
                            let name = font.face.hasPrefix(family) ? String(font.face.dropFirst(family.count)).trimmingCharacters(in: .whitespaces) : font.face
                            Button(name.isEmpty ? font.face : name) { onFont(.installed(font.path)) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Size and colour

    private var sizeField: some View {
        NumberWithPresets(label: String(localized: "Font size:"), value: look.size, range: 1...1000, suffix: "", presets: Self.sizes, placeholder: mixedSize ? String(localized: "Mixed") : nil, width: 62) { v in
            var l = look
            l.size = v
            onChange(l, extras)
        }
    }

    private var colourButton: some View {
        Button { showingColours.toggle() } label: {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(look.color.color)
                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Palette.separator))
                .frame(width: 20, height: 20)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(IconButtonStyle())
        .help("Colour")
        .accessibilityLabel(Text("Colour"))
        .popover(isPresented: $showingColours, arrowEdge: .bottom) {
            EditSwatchGrid(current: look.color) { picked in
                var l = look
                l.color = picked
                onChange(l, extras)
                showingColours = false
            }
            .padding(12)
        }
    }

    // MARK: Alignment

    private var shownAlign: EditTextAlign {
        guard let p = paragraphs, let first = p.selected.first else { return look.align }
        let i = Int(first)
        return look.aligns.indices.contains(i) ? (look.aligns[i] ?? look.align) : look.align
    }

    private var alignmentMenu: some View {
        let supported = paragraphs.map { $0.tidy || $0.selection.length == 0 } ?? true
        return Menu {
            ForEach([(EditTextAlign.left, "text.alignleft", String(localized: "Align left")), (.center, "text.aligncenter", String(localized: "Centre")),
                     (.right, "text.alignright", String(localized: "Align right")), (.justify, "text.justify", String(localized: "Justify"))], id: \.1) { a, symbol, tip in
                Toggle(isOn: Binding(get: { shownAlign == a }, set: { _ in choose(a) })) { Label(tip, icon: symbol) }
            }
        } label: {
            Image(icon: symbol(shownAlign))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.visible)
        .frame(width: 40, height: 28)
        .disabled(!supported)
        .help(supported ? String(localized: "Alignment") : String(localized: "To change the alignment of this paragraph, click in it without selecting text."))
        .accessibilityLabel(Text("Alignment"))
    }

    private func symbol(_ a: EditTextAlign) -> String {
        switch a {
        case .left: "text.alignleft"
        case .center: "text.aligncenter"
        case .right: "text.alignright"
        case .justify: "text.justify"
        }
    }

    private func choose(_ a: EditTextAlign) {
        var l = look
        if let p = paragraphs, p.selection.length > 0 {
            guard p.tidy else { return }
            l.aligns = setParagraphAlignment(text: p.text, aligns: l.aligns, start: UInt32(p.selection.location), end: UInt32(p.selection.location + p.selection.length), align: a, base: l.align)
        } else {
            l.align = a
            l.aligns = []
        }
        onChange(l, extras)
    }

    // MARK: Spacing

    private var lineSpacingMenu: some View {
        let value = extras?.lineSpacing ?? 0
        let shown = value == 0 ? String(localized: "Auto") : Self.number(value)
        return FieldMenu(text: shown) {
            Toggle("Auto", isOn: Binding(get: { value == 0 }, set: { _ in setLineSpacing(0) }))
            ForEach(Self.lineSpacings, id: \.self) { v in
                Toggle(Self.number(v), isOn: Binding(get: { value == v }, set: { _ in setLineSpacing(v) }))
            }
        }
        .frame(minWidth: 70, maxWidth: .infinity)
        .help(shown)
        .accessibilityLabel(Text("Line spacing"))
    }

    private func setLineSpacing(_ v: Double) {
        guard var e = extras else { return }
        e.lineSpacing = v
        onChange(look, e)
    }

    static func number(_ v: Double) -> String {
        var s = String(format: "%.2f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
}

/// A number field with an arrow that lists common values: type any value in its range, or pick one.
struct NumberWithPresets: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    let suffix: String
    let presets: [Double]
    var placeholder: String?
    var width: CGFloat?
    let commit: (Double) -> Void

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 0) {
            TextField(placeholder ?? "", text: $text)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .focused($focused)
                .onSubmit(apply)
                .onChange(of: focused) { _, now in if !now { apply() } }
                .padding(.leading, 6)
                .accessibilityLabel(Text(label))
            Menu {
                ForEach(presets, id: \.self) { v in
                    Button(FormatTextControls.number(v) + suffix) { commit(v) }
                }
            } label: {
                Image(icon: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .frame(width: 22, height: 22)
            .help(label)
            .accessibilityLabel(Text("\(label) presets"))
        }
        .frame(width: width, height: 24)
        .frame(minWidth: width ?? 74)
        .background(Palette.content, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.separator))
        .onAppear(perform: sync)
        .onChange(of: value) { _, _ in sync() }
        .onChange(of: placeholder) { _, _ in sync() }
    }

    private func sync() {
        text = placeholder == nil ? FormatTextControls.number(value) + suffix : ""
    }

    private func apply() {
        let digits = text.replacingOccurrences(of: suffix.trimmingCharacters(in: .whitespaces), with: "").trimmingCharacters(in: .whitespaces)
        guard let v = Double(digits.replacingOccurrences(of: ",", with: ".")) else { sync(); return }
        let clamped = min(max(v, range.lowerBound), range.upperBound)
        if clamped != value || placeholder != nil { commit(clamped) } else { sync() }
    }
}

/// the upstream app's colour swatches, plus Other colour… (the system colour panel).
struct EditSwatchGrid: View {
    let current: EditColor?
    let pick: (EditColor) -> Void
    @State private var other = Color.black
    @State private var armed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(22), spacing: 6), count: 5), spacing: 6) {
                ForEach(EditSwatches.all, id: \.name) { s in
                    let on = current.map { abs($0.r - s.color.r) + abs($0.g - s.color.g) + abs($0.b - s.color.b) < 0.01 } ?? false
                    Button { pick(s.color) } label: {
                        ColorOrb(color: s.color.color, isOn: on)
                    }
                    .buttonStyle(.plain)
                    .help(s.name)
                    .accessibilityLabel(Text(s.name))
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            ColorPicker("Other colour…", selection: $other, supportsOpacity: false)
                .onChange(of: other) { _, c in if armed { pick(EditColor(c)) } }
        }
        .onAppear {
            other = current?.color ?? .black
            DispatchQueue.main.async { armed = true }
        }
    }
}

/// A list's face in Format text: its value and an arrow in one outlined field, as wide as offered.
struct FieldMenuLabel: View {
    let text: String
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 4) {
            Text(text).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 2)
            Image(icon: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 24)
        .foregroundStyle(isEnabled ? .primary : .tertiary)
        .background(Palette.content, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.separator))
        .contentShape(Rectangle())
    }
}

/// An outlined list field: the value and an arrow, with the menu over the whole field (a plain
/// SwiftUI menu draws only its title on macOS and won't take the panel's width).
struct FieldMenu<Content: View>: View {
    let text: String
    @ViewBuilder var content: Content

    var body: some View {
        FieldMenuLabel(text: text)
            .overlay {
                Menu { content } label: { Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity) }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .opacity(0.02)
            }
    }
}
