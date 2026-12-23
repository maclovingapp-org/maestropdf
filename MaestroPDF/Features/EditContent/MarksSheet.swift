import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Add/Update Header and Footer, Watermark and Background (upstream `marks_ui::body`): the mark's
/// settings, Page Range Options and a preview of a page the range selects.
struct MarksSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var d = EditContentState.shared.marks
    @State private var backdrops: [Int: PageBackdrop] = [:]
    @State private var checking = false
    @State private var unmarked: [Int: CGImage] = [:]

    static let pageFormats = ["<<1>>", "<<1 of n>>", "<<1/n>>", "<<Page 1>>", "<<Page 1 of n>>"]
    static let dateFormats = ["<<m/d/yyyy>>", "<<mm/dd/yyyy>>", "<<d/m/yyyy>>", "<<yyyy-mm-dd>>", "<<m/d/yy>>", "<<mmmm d, yyyy>>", "<<yyyy/mm/dd>>", "<<yyyy/m/d>>",
                              "<<dd.mm.yyyy>>", "<<d.m.yyyy>>", "<<dd.mm.yy>>"]
    static let boxNames = [String(localized: "Left Header Text"), String(localized: "Center Header Text"), String(localized: "Right Header Text"),
                           String(localized: "Left Footer Text"), String(localized: "Center Footer Text"), String(localized: "Right Footer Text")]

    private var tab: DocumentTab? { model.activeTab }
    private var count: Int { tab?.pageCount ?? 0 }

    var body: some View {
        DialogScaffold(symbol: symbol, title: title, subtitle: subtitle, width: d.kind == .headerFooter ? 760 : 580) {
            VStack(alignment: .leading, spacing: 12) {
                switch d.kind {
                case .headerFooter: headerFooter
                case .watermark: watermark
                case .background: background
                }
                Divider()
                pageRange
                HStack(alignment: .top, spacing: 16) {
                    MarksPreview(draft: d, tab: tab, page: shownPage, backdrop: backdrops[shownPage], unmarked: unmarked[shownPage])
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            IconButton("chevron.left", help: "Previous page", size: 22, symbolSize: 11) { d.preview = step(false) ?? d.preview }
                                .disabled(step(false) == nil)
                            Text("Preview: page \(shownPage + 1) of \(count)").font(Typography.secondary).foregroundStyle(.secondary)
                            IconButton("chevron.right", help: "Next page", size: 22, symbolSize: 11) { d.preview = step(true) ?? d.preview }
                                .disabled(step(true) == nil)
                        }
                        let n = d.range.pages(count).count
                        Text(n == 1 ? String(localized: "Applies to 1 page") : String(localized: "Applies to \(n) pages")).font(Typography.secondary).foregroundStyle(.secondary)
                        if d.replace {
                            Text("Replaces the existing one on those pages.").font(Typography.secondary).foregroundStyle(.secondary)
                        }
                    }
                }
                if let c = undrawable {
                    Text(undrawableMessage(c)).font(Typography.secondary).foregroundStyle(Palette.danger)
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"), primaryEnabled: ready, cancel: { close() }, primary: { apply() })
        }
        .task(id: backdropKey) { await checkBackdrops() }
        .task(id: "\(shownPage)-\(d.replace)") { await loadUnmarked() }
    }

    private var title: String {
        let verb = d.replace ? String(localized: "Update") : String(localized: "Add")
        switch d.kind {
        case .headerFooter: return String(localized: "\(verb) header and footer")
        case .watermark: return String(localized: "\(verb) watermark")
        case .background: return String(localized: "\(verb) background")
        }
    }

    private var symbol: String {
        switch d.kind {
        case .headerFooter: Symbols.name(for: "panels-top-left")
        case .watermark: Symbols.name(for: "droplet")
        case .background: "square.2.layers.3d.bottom.filled"
        }
    }

    private var subtitle: String {
        switch d.kind {
        case .headerFooter: String(localized: "Put text, page numbers or dates at the top and bottom of pages.")
        case .watermark: String(localized: "Place text or an image across the pages you choose.")
        case .background: String(localized: "Fill the pages you choose with a colour or an image behind the content.")
        }
    }

    // MARK: Header and footer

    private var headerFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Picker("Font:", selection: $d.hf.font) {
                    ForEach(EditFontFamily.all, id: \.self) { Text($0.title).tag($0) }
                }
                .fixedSize()
                Text("Size")
                TextField("Size", value: $d.hf.fontSize, format: .number.precision(.fractionLength(0...1))).frame(width: 44).labelsHidden()
                Stepper("Size", value: $d.hf.fontSize, in: 4...72, step: 0.5).labelsHidden()
                Toggle("Underline", isOn: $d.hf.underline)
                ColorPicker("Colour", selection: Binding(get: { d.hf.color.color }, set: { d.hf.color = EditColor($0) }), supportsOpacity: false).labelsHidden()
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                // Margins follow the units preference (upstream `app.units`); stored in points.
                let units = Preferences.shared.units
                Text("Margins (\(units.label))")
                ForEach(Array([String(localized: "Top"), String(localized: "Bottom"), String(localized: "Left"), String(localized: "Right")].enumerated()), id: \.offset) { k, label in
                    Text(label).foregroundStyle(.secondary)
                    TextField(label, value: Binding(get: { MarginUnits.shown(d.hf.margins, k, units) }, set: { v in
                        MarginUnits.set(&d.hf.margins, k, v, units)
                    }), format: .number.precision(.fractionLength(0...units.decimals)))
                    .frame(width: 52)
                    .labelsHidden()
                }
                Spacer(minLength: 0)
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                ForEach(0..<2) { row in
                    GridRow {
                        ForEach(0..<3) { col in Text(Self.boxNames[row * 3 + col]).font(Typography.secondary).foregroundStyle(.secondary) }
                    }
                    GridRow {
                        ForEach(0..<3) { col in
                            let k = row * 3 + col
                            MarkTextBox(text: Binding(get: { d.hf.text.indices.contains(k) ? d.hf.text[k] : "" }, set: { v in if d.hf.text.indices.contains(k) { d.hf.text[k] = v } }),
                                        label: Self.boxNames[k]) { d.focusedBox = k }
                                .frame(width: 228, height: 40)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Picker("Page number format", selection: $d.pageFormat) {
                    ForEach(Self.pageFormats.indices, id: \.self) { Text(Self.pageFormats[$0].trimmingCharacters(in: CharacterSet(charactersIn: "<>"))).tag($0) }
                }
                .labelsHidden().fixedSize()
                Button("Insert Page Number") { insert(Self.pageFormats[d.pageFormat]) }
                Picker("Date format", selection: $d.dateFormat) {
                    ForEach(Self.dateFormats.indices, id: \.self) { Text(Self.dateFormats[$0].trimmingCharacters(in: CharacterSet(charactersIn: "<>"))).tag($0) }
                }
                .labelsHidden().fixedSize()
                Button("Insert Date") { insert(Self.dateFormats[d.dateFormat]) }
                Spacer(minLength: 8)
                Text("Start page number")
                TextField("Start page number", value: Binding(get: { Int(d.hf.startNumber) }, set: { d.hf.startNumber = UInt32(min(max($0, 1), 999_999)) }), format: .number.grouping(.never))
                    .frame(width: 64).labelsHidden()
            }
            Toggle("Shrink the page content to make room for the header and footer", isOn: $d.hf.shrink)
        }
    }

    private func insert(_ token: String) {
        guard d.hf.text.indices.contains(d.focusedBox) else { return }
        d.hf.text[d.focusedBox] += token
    }

    // MARK: Watermark

    private var watermark: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Source", selection: $d.useFile) {
                Text("Text").tag(false)
                Text("File").tag(true)
            }
            .pickerStyle(.radioGroup).horizontalRadioGroupLayout()
            if d.useFile { fileSource(scale: $d.wm.scale) }
            VStack(alignment: .leading, spacing: 4) {
                Text("Text").foregroundStyle(d.useFile ? .secondary : .primary)
                MarkTextBox(text: $d.wm.text, label: String(localized: "Text"), placeholder: "CONFIDENTIAL") {}
                    .frame(width: 320, height: 40)
            }
            .disabled(d.useFile)
            HStack(spacing: 8) {
                Toggle("Fit to page", isOn: $d.fit).disabled(d.useFile)
                Group {
                    Text("Size")
                    TextField("Size", value: Binding(get: { d.wm.fontSize == 0 ? 72 : d.wm.fontSize }, set: { d.wm.fontSize = min(max($0, 6), 300) }), format: .number.precision(.fractionLength(0...1)))
                        .frame(width: 50).labelsHidden()
                }
                .disabled(d.fit)
                ColorPicker("Colour", selection: Binding(get: { d.wm.color.color }, set: { d.wm.color = EditColor($0) }), supportsOpacity: false).labelsHidden()
            }
            HStack(spacing: 8) {
                Text("Rotation")
                Picker("Rotation", selection: Binding(get: { [-45.0, 0, 45].contains(d.wm.rotation) ? d.wm.rotation : .nan }, set: { if !$0.isNaN { d.wm.rotation = $0 } })) {
                    Text(verbatim: "-45°").tag(-45.0)
                    Text("None").tag(0.0)
                    Text(verbatim: "45°").tag(45.0)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden()
                TextField("Rotation", value: Binding(get: { d.wm.rotation }, set: { d.wm.rotation = min(max($0, -180), 180) }), format: .number.precision(.fractionLength(0...1)))
                    .frame(width: 50).labelsHidden()
                Text(verbatim: "°")
            }
            opacity($d.wm.opacity)
            Picker("Location", selection: $d.wm.behind) {
                Text("Appear behind page").tag(true)
                Text("Appear on top of page").tag(false)
            }
            .pickerStyle(.radioGroup).horizontalRadioGroupLayout()
            HStack(spacing: 8) {
                Text("Offset from centre")
                Text("Horizontal").foregroundStyle(.secondary)
                TextField("Horizontal", value: Binding(get: { d.wm.offsetX }, set: { d.wm.offsetX = min(max($0, -20_000), 20_000) }), format: .number.precision(.fractionLength(0...1)))
                    .frame(width: 60).labelsHidden()
                Text(verbatim: "pt").foregroundStyle(.secondary)
                Text("Vertical").foregroundStyle(.secondary)
                TextField("Vertical", value: Binding(get: { d.wm.offsetY }, set: { d.wm.offsetY = min(max($0, -20_000), 20_000) }), format: .number.precision(.fractionLength(0...1)))
                    .frame(width: 60).labelsHidden()
                Text(verbatim: "pt").foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Background

    private var background: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Picker("Source", selection: $d.useFile) {
                    Text("From colour").tag(false)
                    Text("File").tag(true)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden()
                ColorPicker("Colour", selection: Binding(get: { d.bg.color.color }, set: { d.bg.color = EditColor($0) }), supportsOpacity: false)
                    .labelsHidden().disabled(d.useFile)
            }
            if d.useFile { fileSource(scale: $d.bg.scale) }
            opacity($d.bg.opacity)
            backdropOptions
        }
    }

    @ViewBuilder private var backdropOptions: some View {
        let pages = d.range.pages(count)
        let fills = pages.filter { backdrops[$0] == .fill }
        let images = pages.filter { backdrops[$0] == .image }
        if checking { Text("Checking pages…").font(Typography.secondary).foregroundStyle(.secondary) }
        if !fills.isEmpty {
            Toggle(isOn: $d.bg.replaceBackdrop) {
                Text(fills.count == 1
                     ? String(localized: "Page \(Self.runs(fills)) paints its own white backdrop, which would hide the background. Replace it")
                     : String(localized: "Pages \(Self.runs(fills)) paint their own white backdrop, which would hide the background. Replace it"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Removing the background puts the page’s own backdrop back.").font(Typography.secondary).foregroundStyle(.secondary)
        }
        if !images.isEmpty {
            Text(images.count == 1
                 ? String(localized: "A picture covers page \(Self.runs(images)) (a scan?), so the background won’t show there.")
                 : String(localized: "Pictures cover pages \(Self.runs(images)) (scans?), so the background won’t show there."))
                .font(Typography.secondary).foregroundStyle(Palette.danger)
        }
    }

    /// 0-based pages as 1-based runs ("1-3, 6"), stopping with "…" after eight runs.
    static func runs(_ pages: [Int]) -> String {
        var runs: [String] = []
        var i = 0
        let sorted = pages.sorted()
        while i < sorted.count {
            var j = i
            while j + 1 < sorted.count, sorted[j + 1] == sorted[j] + 1 { j += 1 }
            runs.append(i == j ? "\(sorted[i] + 1)" : "\(sorted[i] + 1)-\(sorted[j] + 1)")
            i = j + 1
        }
        if runs.count > 8 { return (runs.prefix(8) + ["…"]).joined(separator: ", ") }
        return runs.joined(separator: ", ")
    }

    // MARK: Shared

    private func opacity(_ value: Binding<Double>) -> some View {
        HStack(spacing: 8) {
            Text("Opacity")
            SliderField(title: String(localized: "Opacity"), value: Binding(get: { value.wrappedValue * 100 }, set: { value.wrappedValue = $0 / 100 }),
                        range: 0...100, step: 1, unit: "%")
                .frame(width: 280)
        }
    }

    private func fileSource(scale: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button("Browse…") { browse() }
                Text(d.file?.lastPathComponent ?? String(localized: "No file chosen")).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                if d.file?.pathExtension.lowercased() == "pdf" {
                    Text("Page number")
                    TextField("Page number", value: Binding(get: { d.filePage }, set: { d.filePage = min(max($0, 1), 9999) }), format: .number.grouping(.never))
                        .frame(width: 54).labelsHidden()
                }
            }
            HStack(spacing: 8) {
                Text("Scale relative to target page")
                SliderField(title: String(localized: "Scale relative to target page"), value: Binding(get: { scale.wrappedValue * 100 }, set: { scale.wrappedValue = $0 / 100 }),
                            range: 5...100, step: 1, unit: "%")
                    .frame(width: 260)
            }
        }
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "PDF or image")
        panel.allowedContentTypes = [.pdf, .png, .jpeg, .tiff, .gif, .bmp, UTType("public.jpeg-2000") ?? .image]
        if panel.runModal() == .OK { d.file = panel.url }
    }

    private var pageRange: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Page Range Options").font(Typography.bodyEmphasis)
            HStack(spacing: 8) {
                Picker("Pages", selection: $d.range.all) {
                    Text("All pages").tag(true)
                    Text("Pages from").tag(false)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden()
                TextField("From", value: Binding(get: { min(d.range.from, max(count, 1)) }, set: { d.range.from = min(max($0, 1), max(count, 1)) }), format: .number.grouping(.never))
                    .frame(width: 50).labelsHidden().disabled(d.range.all)
                Text("to")
                TextField("To", value: Binding(get: { min(d.range.to, max(count, 1)) }, set: { d.range.to = min(max($0, 1), max(count, 1)) }), format: .number.grouping(.never))
                    .frame(width: 50).labelsHidden().disabled(d.range.all)
                Text("Subset")
                Picker("Subset", selection: $d.range.subset) {
                    ForEach(MarkPageRange.Subset.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
        }
    }

    // MARK: Preview pages

    /// The current page when the range selects it (or the page stepped to), else the range's first.
    private var shownPage: Int {
        let pages = d.range.pages(count)
        let current = d.preview ?? tab?.currentPage ?? 0
        return pages.contains(current) ? current : (pages.first ?? current)
    }

    private func step(_ forward: Bool) -> Int? {
        let pages = d.range.pages(count)
        return forward ? pages.first { $0 > shownPage } : pages.last { $0 < shownPage }
    }

    private var backdropKey: String { d.kind == .background ? "\(tab?.revision ?? 0)-\(d.range.pages(count))" : "" }

    private func checkBackdrops() async {
        guard d.kind == .background, let tab else { return }
        let pages = d.range.pages(count).filter { backdrops[$0] == nil }
        guard !pages.isEmpty else { return }
        checking = true
        let engine = model.engine
        let id = tab.id
        for chunk in stride(from: 0, to: pages.count, by: 24).map({ Array(pages[$0..<min($0 + 24, pages.count)]) }) {
            let found = await Task.detached { (try? engine.pageBackdrops(document: id, pages: chunk.map { UInt32($0) })) ?? [] }.value
            for (p, b) in zip(chunk, found) { backdrops[p] = b }
            if Task.isCancelled { break }
        }
        checking = false
    }

    private func loadUnmarked() async {
        guard let tab else { return }
        let page = shownPage
        if !d.replace { tab.renderer.request(pages: [page], scale: 0.6, preview: true, client: "marks"); return }
        guard unmarked[page] == nil else { return }
        let engine = model.engine, id = tab.id, kind = d.kind
        let image = await Task.detached { () -> CGImage? in
            guard let r = (try? engine.renderWithoutMarks(document: id, kind: kind, page: UInt32(page), scale: 0.6)) ?? nil else { return nil }
            return PageRenderer.makeImage(r)
        }.value
        if let image { unmarked[page] = image } else { tab.renderer.request(pages: [page], scale: 0.6, preview: true, client: "marks") }
    }

    // MARK: OK

    private var undrawable: String? {
        switch d.kind {
        case .headerFooter: headerFooterUndrawable(settings: d.hf)
        case .watermark where !d.useFile: watermarkUndrawable(settings: d.wm)
        default: nil
        }
    }

    private var ready: Bool {
        guard undrawable == nil, !d.range.pages(count).isEmpty else { return false }
        switch d.kind {
        case .headerFooter: return d.hf.text.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        case .watermark: return d.useFile ? d.file != nil : !d.wm.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .background: return !d.useFile || d.file != nil
        }
    }

    private func apply() {
        guard let tab else { return close() }
        let pages = d.range.pages(count).map { UInt32($0) }
        let file = d.useFile ? d.file.map { MarkFileSource(path: $0.path, page: UInt32(max(d.filePage, 1) - 1)) } : nil
        switch d.kind {
        case .headerFooter:
            model.applyEdit(tab) { try model.engine.addHeaderFooter(document: tab.id, pages: pages, settings: d.hf, replace: d.replace) }
        case .watermark:
            var wm = d.wm
            if d.fit { wm.fontSize = 0 }
            model.applyEdit(tab) { try model.engine.addWatermark(document: tab.id, pages: pages, settings: wm, replace: d.replace, file: file) }
        case .background:
            model.applyEdit(tab) { try model.engine.addBackground(document: tab.id, pages: pages, settings: d.bg, replace: d.replace, file: file) }
        }
        close()
    }

    private func close() {
        // Settings carry over to the next time the dialog opens.
        EditContentState.shared.marks = d
        model.activeDialog = nil
        dismiss()
    }
}

/// A two-line text box that reports when it takes the focus (for Insert Page Number / Date).
private struct MarkTextBox: View {
    @Binding var text: String
    let label: String
    var placeholder: String?
    let onFocus: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text, prompt: Text(verbatim: placeholder ?? ""), axis: .vertical)
            .lineLimit(2, reservesSpace: true)
            .textFieldStyle(.soft)
            .labelsHidden()
            .focused($focused)
            .onChange(of: focused) { _, now in if now { onFocus() } }
    }
}

/// The preview page: its thumbnail (or, in Update, the page without the marks being replaced),
/// with the marks laid out on it.
private struct MarksPreview: View {
    let draft: MarksDraft
    let tab: DocumentTab?
    let page: Int
    let backdrop: PageBackdrop?
    let unmarked: CGImage?

    var body: some View {
        let size = tab?.pageSize(page) ?? CGSize(width: 612, height: 792)
        let s = 190 / max(size.width, size.height, 1)
        let w = size.width * s, h = size.height * s
        ZStack {
            Rectangle().fill(tint)
            if let image = picture {
                Image(decorative: image, scale: 1).resizable().interpolation(.high)
                    .blendMode(draft.kind == .background && !draft.useFile ? .multiply : .normal)
            }
            Canvas { gc, area in drawMarks(&gc, CGRect(origin: .zero, size: area), s: s) }
        }
        .frame(width: w, height: h)
        .overlay(Rectangle().strokeBorder(Palette.separator))
        .frame(width: 210, height: 210)
        .accessibilityLabel(Text("Preview"))
    }

    private var picture: CGImage? {
        if let unmarked { return unmarked }
        _ = tab?.renderer.generation
        return tab?.renderer.anyImage(page: page)
    }

    /// A background colour tints the page where it will show after OK.
    private var tint: Color {
        guard draft.kind == .background, !draft.useFile else { return .white }
        let hidden = backdrop == .image || (backdrop == .fill && !draft.bg.replaceBackdrop)
        if hidden { return .white }
        let a = min(max(draft.bg.opacity, 0), 1)
        let c = draft.bg.color
        return Color(.sRGB, red: 1 - a * (1 - c.r), green: 1 - a * (1 - c.g), blue: 1 - a * (1 - c.b))
    }

    private func drawMarks(_ gc: inout GraphicsContext, _ r: CGRect, s: CGFloat) {
        switch draft.kind {
        case .headerFooter:
            let hf = draft.hf
            let m = hf.margins.count == 4 ? hf.margins.map { CGFloat($0) } : [36, 36, 72, 72]
            for (k, text) in hf.text.enumerated() where !text.trimmingCharacters(in: .whitespaces).isEmpty {
                let shown = text.replacingOccurrences(of: "<<", with: "").replacingOccurrences(of: ">>", with: "")
                let y = k < 3 ? r.minY + m[0] * s : r.maxY - m[1] * s
                let size = max(CGFloat(hf.fontSize) * s, 5)
                let font: Font = hf.font == .courier ? .system(size: size, design: .monospaced) : (hf.font == .times ? .system(size: size, design: .serif) : .system(size: size))
                let resolved = gc.resolve(Text(shown).font(font).foregroundStyle(hf.color.color))
                switch k % 3 {
                case 0: gc.draw(resolved, at: CGPoint(x: r.minX + m[2] * s, y: y), anchor: .leading)
                case 1: gc.draw(resolved, at: CGPoint(x: r.midX, y: y), anchor: .center)
                default: gc.draw(resolved, at: CGPoint(x: r.maxX - m[3] * s, y: y), anchor: .trailing)
                }
            }
        case .watermark:
            let wm = draft.wm
            let centre = CGPoint(x: r.midX + CGFloat(wm.offsetX) * s, y: r.midY - CGFloat(wm.offsetY) * s)
            if draft.useFile, let name = draft.file?.lastPathComponent {
                let side = min(r.width, r.height) * CGFloat(wm.scale)
                gc.stroke(Path(CGRect(x: centre.x - side / 2, y: centre.y - side / 2, width: side, height: side)), with: .color(.gray), lineWidth: 1)
                gc.draw(gc.resolve(Text(name).font(.system(size: 10)).foregroundStyle(.gray)), at: centre)
            } else if !draft.useFile {
                let text = wm.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "CONFIDENTIAL" : wm.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let size: CGFloat = draft.fit ? min(max(hypot(r.width, r.height) * 0.5 / (CGFloat(max(text.count, 1)) * 0.55), 6), 80) : max(CGFloat(wm.fontSize == 0 ? 72 : wm.fontSize) * s, 5)
                var g = gc
                g.translateBy(x: centre.x, y: centre.y)
                g.rotate(by: .degrees(-wm.rotation))
                g.opacity = wm.opacity
                g.draw(g.resolve(Text(text).font(.system(size: size)).foregroundStyle(wm.color.color)), at: .zero)
            }
        case .background:
            if draft.useFile, let name = draft.file?.lastPathComponent {
                gc.stroke(Path(r.insetBy(dx: 6, dy: 6)), with: .color(.gray), lineWidth: 1)
                gc.draw(gc.resolve(Text(name).font(.system(size: 10)).foregroundStyle(.gray)), at: CGPoint(x: r.midX, y: r.midY))
            }
        }
    }
}

/// Header & footer margins in the units preference; the settings keep points, up to 10 inches.
enum MarginUnits {
    static let maxPoints = 720.0

    static func shown(_ margins: [Double], _ k: Int, _ units: MeasureUnit) -> Double {
        margins.indices.contains(k) ? margins[k] * units.perPoint : 0
    }

    static func set(_ margins: inout [Double], _ k: Int, _ value: Double, _ units: MeasureUnit) {
        guard margins.indices.contains(k), value.isFinite else { return }
        margins[k] = min(max(value / units.perPoint, 0), maxPoints)
    }
}
