import AppKit
import SwiftUI

// The page dialogs (upstream `dialogs.rs`: Split, ReplacePages, Extract, RotatePages, NumberPages;
// `organize_panel::page_props_body`; `dialogs/pageboxes.rs`), as native sheets.

/// A whole-number field with a stepper, kept in `range` (the upstream app's DragValue).
struct PageNumberField: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var width: CGFloat = 56
    var label: String = ""

    var body: some View {
        HStack(spacing: 2) {
            TextField(label, value: Binding(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound) }), format: .number.grouping(.never))
                .textFieldStyle(.soft)
                .multilineTextAlignment(.trailing)
                .frame(width: width)
                .accessibilityLabel(label)
            Stepper(label, value: $value, in: range).labelsHidden()
        }
        .fixedSize()
    }
}

@MainActor private func closeDialog(_ model: AppModel) { model.activeDialog = nil }

// MARK: - Rotate Pages

struct RotatePagesSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable private var store = OrganizeStore.shared

    var body: some View {
        let n = max(1, model.activeTab?.pageCount ?? 1)
        DialogScaffold(symbol: "rotate.right", title: String(localized: "Rotate pages"),
                       subtitle: String(localized: "Turns the chosen pages by a quarter or half turn."), width: 480) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Direction:").gridColumnAlignment(.trailing)
                    Picker("Direction:", selection: $store.rotate.degrees) {
                        Text("Clockwise 90 degrees").tag(Int64(90))
                        Text("Counterclockwise 90 degrees").tag(Int64(270))
                        Text("180 degrees").tag(Int64(180))
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                GridRow {
                    Text("Pages:")
                    VStack(alignment: .leading, spacing: 6) {
                        whichToggle(.all, String(localized: "All"))
                        whichToggle(.selection, String(localized: "Selection"))
                        HStack(spacing: 6) {
                            whichToggle(.range, String(localized: "From"))
                            Group {
                                PageNumberField(value: $store.rotate.from, range: 1...n, label: String(localized: "From"))
                                Text("to")
                                PageNumberField(value: $store.rotate.to, range: 1...n, label: String(localized: "to"))
                            }
                            .disabled(store.rotate.which != .range)
                            Text("of \(n)").foregroundStyle(.secondary)
                        }
                        .fixedSize()
                    }
                }
                GridRow {
                    Text("Rotate:")
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Rotate:", selection: $store.rotate.parity) {
                            Text("Even and Odd Pages").tag(PageParityFilter.both)
                            Text("Even Pages Only").tag(PageParityFilter.even)
                            Text("Odd Pages Only").tag(PageParityFilter.odd)
                        }
                        .labelsHidden()
                        .fixedSize()
                        Picker("Orientation", selection: $store.rotate.orientation) {
                            Text("Landscape and Portrait Pages").tag(PageOrientationFilter.both)
                            Text("Landscape Pages").tag(PageOrientationFilter.landscape)
                            Text("Portrait Pages").tag(PageOrientationFilter.portrait)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"), cancel: { closeDialog(model) }, primary: { apply() })
        }
    }

    private func whichToggle(_ which: RotateDraft.Which, _ title: String) -> some View {
        Toggle(title, isOn: Binding(get: { store.rotate.which == which }, set: { if $0 { store.rotate.which = which } }))
            .toggleStyle(RadioToggleStyle())
            .fixedSize()
            .accessibilityAddTraits(store.rotate.which == which ? .isSelected : [])
    }

    private func apply() {
        guard let tab = model.activeTab else { return closeDialog(model) }
        let n = tab.pageCount
        var d = store.rotate
        if d.to < d.from { d.to = d.from; store.rotate.to = d.from }
        let base: [Int] = switch d.which {
        case .selection: Organize.targets(tab)
        case .range: Array((max(d.from, 1) - 1)..<min(d.to, n))
        case .all: Array(0..<n)
        }
        closeDialog(model)
        Organize.apply(model, tab) {
            try model.engine.rotateFilteredPages(document: tab.id, pages: base.pageIndices, degrees: d.degrees, parity: d.parity, orientation: d.orientation)
        }
    }
}

// MARK: - Extract pages

struct ExtractPagesSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable private var store = OrganizeStore.shared

    var body: some View {
        let tab = model.activeTab
        let selected = tab.map { Organize.targets($0) } ?? []
        let total = tab?.pageCount ?? 0
        let chosen = Result(catching: { try parseExtractPages(text: store.extract.pages, selected: selected.pageIndices, pageCount: UInt32(total)) })
        DialogScaffold(symbol: "arrow.up.doc", title: String(localized: "Extract pages"),
                       subtitle: String(localized: "Copies pages into a new document or into separate files."), width: 500) {
            VStack(alignment: .leading, spacing: 14) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Pages").gridColumnAlignment(.trailing)
                        TextField(hint(selected: selected, total: total), text: $store.extract.pages)
                            .textFieldStyle(.soft)
                            .frame(width: 240)
                            .accessibilityLabel("Pages")
                    }
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        switch chosen {
                        case .success(let pages):
                            Text(pages.count == 1 ? String(localized: "1 page selected.") : String(localized: "\(pages.count) pages selected."))
                                .foregroundStyle(.secondary)
                        case .failure(let error):
                            Text(error.organizeMessage).foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    GridRow {
                        Text("File name")
                        TextField("", text: $store.extract.name)
                            .textFieldStyle(.soft)
                            .frame(width: 240)
                            .accessibilityLabel("File name")
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Delete pages after extracting", isOn: $store.extract.delete)
                    Toggle("Extract pages as separate files", isOn: $store.extract.separate)
                }
                .toggleStyle(.checkbox)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Extract"), primaryEnabled: (try? chosen.get()) != nil, cancel: { closeDialog(model) }) {
                if case .success(let pages) = chosen { extract(pages.map { Int($0) }) }
            }
        }
    }

    /// The hint is the selection, as ranges.
    private func hint(selected: [Int], total: Int) -> String {
        let text = formatPageSelection(pages: selected.pageIndices)
        if !text.isEmpty { return text }
        return total > 1 ? "1-\(total)" : "1"
    }

    /// Copy the pages into a new tab, or each into its own file in a chosen folder; then delete
    /// them from this document if asked (upstream `extract_selection`).
    private func extract(_ pages: [Int]) {
        guard let tab = model.activeTab else { return closeDialog(model) }
        let d = store.extract
        closeDialog(model)
        let doomed = pages.sorted()
        if d.separate {
            guard let folder = Organize.chooseFolder(title: String(localized: "Choose a folder for the extracted pages")) else { return }
            do {
                let written = try model.engine.extractPagesToFiles(document: tab.id, pages: pages.pageIndices, name: d.name, directory: folder.path)
                model.toast(Organize.wroteMessage(written))
            } catch {
                model.toast(String(localized: "Couldn’t extract pages: \(error.organizeMessage)"))
                return
            }
            if d.delete { Organize.delete(model, pages: doomed) }
            return
        }
        do {
            let summary = try model.engine.extractPagesToNewDocument(document: tab.id, pages: pages.pageIndices, name: d.name)
            Organize.showNewDocument(model, summary)
            model.toast(pages.count == 1 ? String(localized: "Extracted 1 page") : String(localized: "Extracted \(pages.count) pages"))
        } catch {
            model.toast(String(localized: "Couldn’t extract pages: \(error.organizeMessage)"))
            return
        }
        if d.delete {
            // Back on the original document.
            model.activate(tab.id)
            Organize.delete(model, pages: doomed)
        }
    }
}

// MARK: - Split document

struct SplitDocumentSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable private var store = OrganizeStore.shared
    @State private var marks: [BookmarkSplit] = []

    var body: some View {
        let tab = model.activeTab
        let n = tab?.pageCount ?? 0
        let selected = (tab?.selectedPages ?? []).filter { $0 > 0 }.sorted()
        let plan = method(selected: selected)
        let fileCount = files(method: plan, n: n)
        DialogScaffold(symbol: "scissors", title: String(localized: "Split document"),
                       subtitle: String(localized: "Saves the document as several smaller files in a folder."), width: 520) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    radio(.pages, String(localized: "Number of pages"))
                    HStack(spacing: 6) {
                        Text("Pages per file")
                        PageNumberField(value: $store.split.every, range: 1...max(1, n), label: String(localized: "Pages per file"))
                    }
                    .padding(.leading, 24)
                    .disabled(store.split.mode != .pages)
                    radio(.size, String(localized: "File size"))
                    HStack(spacing: 6) {
                        Text("At most")
                        TextField("", value: Binding(get: { store.split.sizeMB }, set: { store.split.sizeMB = min(max($0, 0.05), 2000) }), format: .number.precision(.fractionLength(0...2)))
                            .textFieldStyle(.soft)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                            .accessibilityLabel("At most")
                        Stepper("", value: $store.split.sizeMB, in: 0.05...2000, step: 0.1).labelsHidden()
                        Text("MB")
                    }
                    .padding(.leading, 24)
                    .disabled(store.split.mode != .size)
                    radio(.bookmarks, String(localized: "Top-level bookmarks (\(marks.count))"))
                        .disabled(marks.isEmpty)
                    radio(.selection, String(localized: "Before each selected page (select pages in Organize)"))
                        .disabled(selected.isEmpty)
                }
                Text(previewText(files: fileCount, n: n)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Split"), primaryEnabled: fileCount.map { $0 > 1 } ?? true,
                          cancel: { closeDialog(model) }, primary: { split(plan) })
        }
        .onAppear {
            if let tab { marks = (try? model.engine.bookmarkSplits(document: tab.id)) ?? [] }
            if selected.isEmpty, store.split.mode == .selection { store.split.mode = .pages }
            if marks.isEmpty, store.split.mode == .bookmarks { store.split.mode = .pages }
        }
    }

    private func radio(_ mode: SplitMode, _ title: String) -> some View {
        Toggle(isOn: Binding(get: { store.split.mode == mode }, set: { if $0 { store.split.mode = mode } })) {
            Text(title)
        }
        .toggleStyle(RadioToggleStyle())
        .accessibilityAddTraits(store.split.mode == mode ? .isSelected : [])
    }

    private func method(selected: [Int]) -> SplitMethod {
        switch store.split.mode {
        case .pages: .pageCount(every: UInt32(max(1, store.split.every)))
        case .selection: .before(pages: selected.pageIndices)
        case .size: .fileSize(maxBytes: UInt64(store.split.sizeMB * 1_048_576))
        case .bookmarks: .bookmarks
        }
    }

    private func files(method: SplitMethod, n: Int) -> Int? {
        if case .bookmarks = method {
            return splitFileCount(pageCount: UInt32(n), method: .before(pages: marks.map(\.page))).map { Int($0) }
        }
        return splitFileCount(pageCount: UInt32(n), method: method).map { Int($0) }
    }

    private func previewText(files: Int?, n: Int) -> String {
        guard let files else { return String(localized: "Each file holds as many of the \(n) pages as fit.") }
        return files == 1 ? String(localized: "Creates 1 file from \(n) pages.") : String(localized: "Creates \(files) files from \(n) pages.")
    }

    private func split(_ method: SplitMethod) {
        guard let tab = model.activeTab else { return closeDialog(model) }
        closeDialog(model)
        guard let folder = Organize.chooseFolder(title: String(localized: "Choose a folder for the split files")) else { return }
        do {
            let written = try model.engine.splitDocument(document: tab.id, method: method, directory: folder.path)
            let folderURL = URL(fileURLWithPath: written.directory, isDirectory: true)
            model.toast(Organize.wroteMessage(written), kind: .status, actions: [
                Toast.Action(title: String(localized: "Show in Finder")) { NSWorkspace.shared.open(folderURL) },
            ])
        } catch {
            model.toast(String(localized: "Couldn’t split: \(error.organizeMessage)"))
        }
    }
}

/// A radio button for a choice that has its own controls under it.
struct RadioToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn = true } label: {
            HStack(spacing: 6) {
                Image(icon: configuration.isOn ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(configuration.isOn ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.secondary))
                    .font(.system(size: 13))
                configuration.label.foregroundStyle(isEnabled ? .primary : .tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Replace Pages

struct ReplacePagesSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable private var store = OrganizeStore.shared

    var body: some View {
        let count = max(1, model.activeTab?.pageCount ?? 1)
        if let d = store.replace {
            let n = d.rangeEdited ? d.to - d.from + 1 : max(d.pages.count, 1)
            let maxStart = max(1, d.sourcePages - n + 1)
            let fits = n <= d.sourcePages
            DialogScaffold(symbol: "arrow.2.squarepath", title: String(localized: "Replace pages"),
                           subtitle: String(localized: "Swaps the content of pages for pages from another file."), width: 540) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text("Original: replace pages")
                        PageNumberField(value: binding(\.from, count: count), range: 1...count, label: String(localized: "From"))
                        Text("to")
                        PageNumberField(value: binding(\.to, count: count), range: 1...count, label: String(localized: "to"))
                        Text("of \(count)").foregroundStyle(.secondary)
                    }
                    .fixedSize()
                    HStack(spacing: 6) {
                        Text("Replacement: pages of \(d.name)").lineLimit(1).truncationMode(.middle).help(d.name).layoutPriority(-1)
                        PageNumberField(value: Binding(get: { min(max(d.sourceFrom, 1), maxStart) }, set: { store.replace?.sourceFrom = $0 }), range: 1...maxStart, label: String(localized: "From"))
                        Text("to \(min(max(d.sourceFrom, 1), maxStart) + n - 1)").fixedSize()
                        Text("of \(d.sourcePages)").fixedSize().foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(fits
                        ? String(localized: "Only the page content changes: links, comments, form fields and bookmarks on the original pages stay.")
                        : String(localized: "The replacement file doesn’t have that many pages."))
                        .font(Typography.secondary)
                        .foregroundStyle(fits ? AnyShapeStyle(.secondary) : AnyShapeStyle(Palette.danger))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, DialogMetrics.inset)
                .padding(.bottom, 16)
            } footer: {
                DialogButtons(primaryTitle: String(localized: "OK"), primaryEnabled: fits, cancel: {
                    store.replace = nil
                    closeDialog(model)
                }, primary: {
                    store.replace?.sourceFrom = min(max(d.sourceFrom, 1), maxStart)
                    closeDialog(model)
                    Organize.finishReplace(model)
                })
            }
        } else {
            Color.clear.frame(width: 1, height: 1).onAppear { closeDialog(model) }
        }
    }

    /// From/To of the original: editing either replaces that span instead of the selection.
    private func binding(_ key: WritableKeyPath<ReplaceDraft, Int>, count: Int) -> Binding<Int> {
        Binding(get: { store.replace?[keyPath: key] ?? 1 }, set: { value in
            guard var d = store.replace else { return }
            d[keyPath: key] = value
            d.to = min(max(d.to, 1), count)
            d.from = min(max(d.from, 1), d.to)
            d.rangeEdited = true
            store.replace = d
        })
    }
}

// MARK: - Number pages

struct NumberPagesSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable private var store = OrganizeStore.shared

    static let styles: [(PageLabelStyle, String)] = [
        (.decimal, "1, 2, 3"), (.lowerRoman, "i, ii, iii"), (.upperRoman, "I, II, III"),
        (.lowerAlpha, "a, b, c"), (.upperAlpha, "A, B, C"), (.none, String(localized: "None (prefix only)")),
    ]

    var body: some View {
        let n = max(1, model.activeTab?.pageCount ?? 1)
        DialogScaffold(symbol: "number", title: String(localized: "Number pages"),
                       subtitle: String(localized: "Sets the page labels shown for these pages, such as i, ii, iii."), width: 480) {
            VStack(alignment: .leading, spacing: 14) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("Pages").gridColumnAlignment(.trailing)
                        HStack(spacing: 6) {
                            PageNumberField(value: $store.number.from, range: 1...n, label: String(localized: "From"))
                            Text("to")
                            PageNumberField(value: $store.number.to, range: 1...n, label: String(localized: "to"))
                            Text("of \(n)").foregroundStyle(.secondary)
                        }
                        .fixedSize()
                    }
                    GridRow {
                        Text("Style")
                        Picker("Style", selection: $store.number.style) {
                            ForEach(Self.styles, id: \.0) { style, label in Text(label).tag(style) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    GridRow {
                        Text("Prefix")
                        TextField("", text: $store.number.prefix).textFieldStyle(.soft).frame(width: 160).accessibilityLabel("Prefix")
                    }
                    GridRow {
                        Text("Start")
                        PageNumberField(value: $store.number.start, range: 1...99_999, width: 70, label: String(localized: "Start"))
                    }
                }
                Text("Labels: \(preview). Later pages keep their labels.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"), cancel: { closeDialog(model) }, primary: { apply() })
        }
    }

    private var preview: String {
        let d = store.number
        let label: (Int) -> String = { d.prefix + formatPageLabel(style: d.style, n: UInt32(clamping: $0)) }
        if d.to <= d.from { return label(d.start) }
        return "\(label(d.start)), \(label(d.start + 1)) … \(label(d.start + (d.to - d.from)))"
    }

    private func apply() {
        guard let tab = model.activeTab else { return closeDialog(model) }
        let d = store.number
        closeDialog(model)
        Organize.apply(model, tab) {
            try model.engine.numberPages(document: tab.id, from: UInt32(d.from - 1), to: UInt32(max(d.to, d.from) - 1), style: d.style, prefix: d.prefix, first: UInt32(d.start))
        }
    }
}

// MARK: - Page Properties

struct PagePropertiesSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable private var store = OrganizeStore.shared

    var body: some View {
        DialogScaffold(symbol: "doc.badge.gearshape", title: String(localized: "Page properties"),
                       subtitle: String(localized: "Sets the order Tab moves through fields and links on these pages."), width: 440) {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeading(title: String(localized: "Tab Order"))
                Picker("Tab Order", selection: Binding(get: { store.pageProps?.tabOrder }, set: { store.pageProps?.tabOrder = $0 })) {
                    Text("Use Row Order").tag(PageTabOrder?.some(.row))
                    Text("Use Column Order").tag(PageTabOrder?.some(.column))
                    Text("Use Document Structure").tag(PageTabOrder?.some(.structure))
                    Text("Unspecified").tag(PageTabOrder?.some(.annotations))
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"), primaryEnabled: store.pageProps?.tabOrder != nil, cancel: {
                store.pageProps = nil
                closeDialog(model)
            }, primary: { apply() })
        }
    }

    /// An order every page already has adds no undo step; a document changed since is left alone.
    private func apply() {
        let d = store.pageProps
        store.pageProps = nil
        closeDialog(model)
        guard let d, let order = d.tabOrder, d.before != order, let tab = model.tab(d.document),
              (try? model.engine.editGeneration(document: tab.id)) == d.generation else { return }
        Organize.apply(model, tab) { try model.engine.setTabOrder(document: tab.id, pages: d.pages.pageIndices, order: order) }
    }
}

// MARK: - Set Page Boxes

struct PageBoxesSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable private var store = OrganizeStore.shared
    @State private var boxes: [PageBoxSet] = []

    static let names: [(PageBoxKind, String)] = [(.crop, "CropBox"), (.trim, "TrimBox"), (.bleed, "BleedBox"), (.art, "ArtBox"), (.media, "MediaBox")]

    var body: some View {
        let tab = model.activeTab
        let current = tab?.currentPage ?? 0
        let count = max(1, boxes.count)
        DialogScaffold(symbol: "crop", title: String(localized: "Set page boxes"),
                       subtitle: String(localized: "Sets the crop, trim, bleed, art or media box by its margins."), width: 620) {
            HStack(alignment: .top, spacing: 16) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Box").gridColumnAlignment(.trailing)
                        Picker("Box", selection: $store.boxes.which) {
                            ForEach(Self.names, id: \.0) { kind, name in Text(name).tag(kind) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    GridRow {
                        Text("Units")
                        Picker("Units", selection: $store.boxes.unit) {
                            ForEach([LengthUnit.millimetres, .centimetres, .inches, .points]) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    margin(String(localized: "Top"), 3)
                    margin(String(localized: "Bottom"), 1)
                    margin(String(localized: "Left"), 0)
                    margin(String(localized: "Right"), 2)
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Button("Set to zero") { store.boxes.margins = [0, 0, 0, 0] }
                    }
                    GridRow {
                        Text("Pages")
                        pagesChoice(current: current, count: count)
                    }
                }
                preview(current: current)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"), cancel: {
                store.boxes.seeded = nil
                closeDialog(model)
            }, primary: { apply() })
        }
        .onAppear {
            if let tab { boxes = (try? model.engine.pageBoxes(document: tab.id)) ?? [] }
            if store.boxes.seeded == nil { store.boxes.unit = LengthUnit.preferred }
            seed(current: current)
        }
        .onChange(of: store.boxes.which) { _, _ in seed(current: current) }
    }

    /// Seed the margins from the current page's box when the dialog opens or the box changes.
    private func seed(current: Int) {
        guard store.boxes.seeded?.page != current || store.boxes.seeded?.box != store.boxes.which, boxes.indices.contains(current) else { return }
        let b = boxes[current]
        let m = b.media
        let x: [Double] = switch store.boxes.which {
        case .media: b.media
        case .crop: b.crop
        case .bleed: b.bleed
        case .trim: b.trim
        case .art: b.art
        }
        if store.boxes.which == .media || m.count != 4 || x.count != 4 {
            store.boxes.margins = [0, 0, 0, 0]
        } else {
            store.boxes.margins = [x[0] - m[0], x[1] - m[1], m[2] - x[2], m[3] - x[3]].map { (max($0, 0) * 100).rounded() / 100 }
        }
        store.boxes.seeded = (current, store.boxes.which)
    }

    private func margin(_ label: String, _ index: Int) -> some View {
        let unit = store.boxes.unit
        let binding = Binding<Double>(
            get: { store.boxes.margins[index] * unit.perPoint },
            set: { store.boxes.margins[index] = max(0, min($0, 10_000) / unit.perPoint) })
        return GridRow {
            Text(label)
            HStack(spacing: 4) {
                TextField(label, value: binding, format: .number.precision(.fractionLength(0...3)))
                    .textFieldStyle(.soft)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .accessibilityLabel(label)
                Stepper(label, value: binding, in: 0...10_000, step: unit == .inches || unit == .centimetres ? 0.01 : 0.5).labelsHidden()
                Text(unit.label).foregroundStyle(.secondary)
            }
        }
    }

    private func pagesChoice(current: Int, count: Int) -> some View {
        let (a, b): (Int, Int) = switch store.boxes.range {
        case .pages(let a, let b): (a, b)
        default: (1, count)
        }
        let isRange: Bool = switch store.boxes.range {
        case .pages: true
        default: false
        }
        return VStack(alignment: .leading, spacing: 6) {
            Toggle("All", isOn: Binding(get: { store.boxes.range == .all }, set: { if $0 { store.boxes.range = .all } }))
                .toggleStyle(RadioToggleStyle())
            Toggle(isOn: Binding(get: { store.boxes.range == .current }, set: { if $0 { store.boxes.range = .current } })) {
                Text("Current page (\(current + 1))")
            }
            .toggleStyle(RadioToggleStyle())
            HStack(spacing: 6) {
                Toggle("From", isOn: Binding(get: { isRange }, set: { if $0 { store.boxes.range = .pages(a, b) } }))
                    .fixedSize()
                    .toggleStyle(RadioToggleStyle())
                PageNumberField(value: Binding(get: { a }, set: { store.boxes.range = .pages(min($0, b), max($0, b)) }), range: 1...count, label: String(localized: "From"))
                Text("to")
                PageNumberField(value: Binding(get: { b }, set: { store.boxes.range = .pages(min(a, $0), max(a, $0)) }), range: 1...count, label: String(localized: "to"))
            }
            .fixedSize()
        }
    }

    /// The media box and the new box, to scale.
    @ViewBuilder
    private func preview(current: Int) -> some View {
        if boxes.indices.contains(current), boxes[current].media.count == 4 {
            let m = boxes[current].media
            let (w, h) = (max(m[2] - m[0], 1), max(m[3] - m[1], 1))
            let s = 180 / max(w, h)
            let margins = store.boxes.margins.map { $0 * s }
            VStack(spacing: 6) {
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(.white).overlay(Rectangle().strokeBorder(Palette.separator))
                    let inner = CGRect(x: margins[0], y: margins[3], width: w * s - margins[0] - margins[2], height: h * s - margins[1] - margins[3])
                    if inner.width > 0, inner.height > 0 {
                        Rectangle().stroke(Palette.marker, lineWidth: 1.5)
                            .frame(width: inner.width, height: inner.height)
                            .offset(x: inner.minX, y: inner.minY)
                    }
                }
                .frame(width: w * s, height: h * s)
                .frame(width: 200, height: 190)
                Text("Page \(current + 1)").font(Typography.secondary).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Preview of page \(current + 1)")
        }
    }

    private func apply() {
        guard let tab = model.activeTab else { return closeDialog(model) }
        let pages = store.boxes.pages(current: tab.currentPage, count: tab.pageCount)
        let which = store.boxes.which
        let margins = store.boxes.margins
        store.boxes.seeded = nil
        closeDialog(model)
        Organize.apply(model, tab) { try model.engine.setPageBox(document: tab.id, pages: pages.pageIndices, which: which, margins: margins) }
    }
}
