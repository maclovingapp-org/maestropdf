import AppKit
import ApplicationServices
import PDFKit
import SwiftUI

extension PrintHandling: Identifiable {
    public var id: Self { self }
    var title: String {
        switch self {
        case .size: String(localized: "Size")
        case .poster: String(localized: "Poster")
        case .multiple: String(localized: "Multiple")
        case .booklet: String(localized: "Booklet")
        case .label: String(localized: "Label")
        }
    }
}

/// The Print dialog's choices kept between openings (upstream keeps its `print_draft`).
@MainActor
enum PrintMemory {
    static var options: PrintOptions?
    /// `nil` = Save as PDF; the printer chosen last time while it is still listed.
    static var printer: String??
}

/// Print (upstream `print_ui::body`): its options and sheet preview; Print hands the engine's
/// print-ready PDF to the native macOS print panel, Save as PDF writes it.
struct PrintSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var o: PrintOptions = PrintSheet.defaults
    @State private var printer: String?
    @State private var printers: [String] = []
    @State private var defaultPrinter: String?
    @State private var copies = 1
    @State private var collate = true
    @State private var plan: PrintPlan?
    @State private var sheet = 0
    @State private var preview: NSImage?
    @State private var previewBytes: Data?
    @State private var paperBeforeLabel: UInt32?
    @State private var showAdvanced = false
    @State private var working = false

    static let papers = printPapers()
    static let previewSize = CGSize(width: 300, height: 360)

    static var defaults: PrintOptions {
        PrintOptions(
            grayscale: false, duplex: .printerDefault, which: .all, range: "", selected: [], currentPage: 0, subset: .all, reverse: false,
            handling: .size, size: .fit, customScale: 100, perSheet: 2, order: .horizontal, border: false, autoRotate: true,
            bookletSubset: .bothSides, rightBinding: false, posterScale: 200, overlap: 18, cutMarks: true, labelFlip: false,
            orientation: .auto, content: .documentAndMarkups, asImage: false, dpi: 300, paper: defaultPaper)
    }

    /// Letter in US-Letter regions, else A4 (upstream `Paper::system`).
    static var defaultPaper: UInt32 {
        let letter = ["US", "CA", "MX", "PH", "CL", "CO", "VE", "PR", "GT", "CR", "PA", "DO", "SV", "NI", "BZ"]
        let region = Locale.current.region?.identifier ?? "US"
        let name = letter.contains(region) ? "US Letter" : "A4"
        return UInt32(papers.firstIndex { $0.name == name } ?? 0)
    }

    private var tab: DocumentTab? { model.activeTab }
    private var units: MeasureUnit { Preferences.shared.units }

    var body: some View {
        DialogScaffold(symbol: "printer", title: String(localized: "Print"),
                       subtitle: String(localized: "Prints the document, or saves a print-ready PDF."), width: 820) {
            HStack(alignment: .top, spacing: 20) {
                ScrollView {
                    settings.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
                }
                .frame(height: 520)
                previewColumn.frame(width: Self.previewSize.width)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            footer
        }
        .onAppear(perform: open)
        .task(id: o) { await refresh() }
        .onChange(of: sheet) { _, _ in drawPreview() }
    }

    // MARK: Opening

    private func open() {
        guard let tab else { return }
        printers = NSPrinter.printerNames
        defaultPrinter = Self.systemDefaultPrinter(in: printers)
        let selected = tab.selectedPages.sorted().map { UInt32($0) }
        var options = PrintMemory.options ?? Self.defaults
        options.currentPage = UInt32(tab.currentPage)
        options.selected = selected
        // Picked pages are what Print is for; without any, Selected falls back to All.
        if !selected.isEmpty { options.which = .selected } else if options.which == .selected { options.which = .all }
        o = options
        if let remembered = PrintMemory.printer, remembered.map({ printers.contains($0) }) ?? true {
            printer = remembered
        } else {
            printer = defaultPrinter ?? printers.first
        }
    }

    static func systemDefaultPrinter(in names: [String]) -> String? {
        let name = NSPrintInfo.shared.printer.name
        return names.contains(name) ? name : nil
    }

    // MARK: Settings column

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Printer:")
                Picker("Printer:", selection: $printer) {
                    ForEach(printers, id: \.self) { name in
                        Text(name == defaultPrinter ? String(localized: "\(name) (default)") : name).tag(Optional(name))
                    }
                    if !printers.isEmpty { Divider() }
                    Text("Save as PDF").tag(String?.none)
                }
                .labelsHidden().fixedSize()
            }
            if printers.isEmpty {
                Text("No printers were found. Check that the printer is installed and the print spooler is running, then open Print again.")
                    .font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("Copies:")
                    TextField("Copies:", value: $copies, format: .number).labelsHidden().frame(width: 44).textFieldStyle(.soft)
                    Stepper("Copies:", value: $copies, in: 1...999).labelsHidden()
                }
                Toggle("Collate", isOn: $collate)
                Toggle("Print in grayscale", isOn: $o.grayscale)
            }
            .disabled(printer == nil)
            if o.handling != .booklet {
                HStack {
                    Text("Two-sided:")
                    Picker("Two-sided:", selection: $o.duplex) {
                        Text("Printer default").tag(PrintDuplex.printerDefault)
                        Text("Off").tag(PrintDuplex.off)
                        Text("Flip on long edge").tag(PrintDuplex.longEdge)
                        Text("Flip on short edge").tag(PrintDuplex.shortEdge)
                    }
                    .labelsHidden().fixedSize()
                }
                .disabled(printer == nil)
            }
            HStack {
                Text("Paper:")
                Picker("Paper:", selection: $o.paper) {
                    ForEach(Array(Self.papers.enumerated()), id: \.offset) { i, p in Text(p.name).tag(UInt32(i)) }
                }
                .labelsHidden().frame(width: 260)
                .onChange(of: o.paper) { _, _ in if o.handling != .label { paperBeforeLabel = nil } }
            }
            if let tab, tab.summary.pages.indices.contains(tab.currentPage) {
                let page = tab.summary.pages[tab.currentPage]
                let matched = printMatchingPaper(width: Double(page.width), height: Double(page.height))
                HStack {
                    Text("PDF page: \(units.size(Double(page.width), Double(page.height)))").foregroundStyle(.secondary)
                    Button("Match page at 100%") {
                        guard let matched else { return }
                        o.paper = matched
                        paperBeforeLabel = nil
                        o.handling = .size
                        o.size = .actual
                        o.orientation = .auto
                        sheet = 0
                    }
                    .disabled(matched == nil)
                }
            }

            SectionHeading(title: String(localized: "Pages to Print"))
            HStack(spacing: 12) {
                Picker("Pages to Print", selection: $o.which) {
                    Text("All").tag(PrintWhich.all)
                    Text("Current page").tag(PrintWhich.current)
                    Text("Pages").tag(PrintWhich.range)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden().fixedSize()
                TextField("1-\(tab?.pageCount ?? 1)", text: $o.range)
                    .frame(width: 110).textFieldStyle(.soft)
                    .disabled(o.which != .range)
            }
            if !o.selected.isEmpty {
                Picker("Selected pages", selection: $o.which) {
                    Text("\(String(localized: "Selected pages")) (\(o.selected.count))").tag(PrintWhich.selected)
                }
                .pickerStyle(.radioGroup).labelsHidden().fixedSize()
            }
            HStack {
                Text("More options:")
                Picker("More options:", selection: $o.subset) {
                    Text("All pages in range").tag(PrintSubset.all)
                    Text("Odd pages only").tag(PrintSubset.odd)
                    Text("Even pages only").tag(PrintSubset.even)
                }
                .labelsHidden().fixedSize()
                Toggle("Reverse pages", isOn: $o.reverse)
            }

            SectionHeading(title: String(localized: "Page Sizing & Handling"))
            CapsuleSelector(items: [PrintHandling.size, .poster, .multiple, .booklet, .label], selection: Binding(get: { o.handling }, set: setHandling), trackHeight: 30) { Text($0.title) }
            handlingControls
            HStack {
                Text("Orientation:")
                Picker("Orientation:", selection: $o.orientation) {
                    Text("Auto portrait/landscape").tag(PrintOrientation.auto)
                    Text("Portrait").tag(PrintOrientation.portrait)
                    Text("Landscape").tag(PrintOrientation.landscape)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden().fixedSize()
            }

            SectionHeading(title: String(localized: "Comments & Forms"))
            Picker("Comments & Forms", selection: $o.content) {
                Text("Document").tag(PrintContent.document)
                Text("Document and markups").tag(PrintContent.documentAndMarkups)
                Text("Document and stamps").tag(PrintContent.documentAndStamps)
                Text("Form fields only").tag(PrintContent.formFieldsOnly)
            }
            .labelsHidden().frame(width: 220)

            DisclosureGroup(isExpanded: Binding(get: { showAdvanced || o.asImage }, set: { showAdvanced = $0 })) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Toggle("Print as image", isOn: $o.asImage)
                        Text("Resolution:").foregroundStyle(o.asImage ? .primary : .secondary)
                        Picker("Resolution:", selection: $o.dpi) {
                            Text("150 dpi").tag(150.0)
                            Text("300 dpi").tag(300.0)
                            Text("600 dpi").tag(600.0)
                        }
                        .labelsHidden().fixedSize().disabled(!o.asImage)
                    }
                    Text("Use it when a printer skips text, shading or transparency. The print is no longer searchable text; with Print in grayscale, the pictures are grey.")
                        .font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 4)
            } label: {
                Text("Advanced").font(Typography.sectionHeading).foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
    }

    @ViewBuilder private var handlingControls: some View {
        switch o.handling {
        case .size:
            VStack(alignment: .leading, spacing: 6) {
                Picker("Size", selection: $o.size) {
                    Text("Fit").tag(PrintSizeMode.fit)
                    Text("Actual size").tag(PrintSizeMode.actual)
                    Text("Shrink oversized pages").tag(PrintSizeMode.shrink)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden().fixedSize()
                HStack(spacing: 6) {
                    Picker("Custom scale", selection: $o.size) { Text("Custom scale:").tag(PrintSizeMode.custom) }
                        .pickerStyle(.radioGroup).labelsHidden().fixedSize()
                    NumberField(value: $o.customScale, range: 1...1000, suffix: "%").disabled(o.size != .custom)
                        .accessibilityLabel("Custom scale")
                }
            }
        case .label:
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Turn upside down (180°)", isOn: $o.labelFlip)
                Text("Cuts each page to its printed area, turns it upright and fits it to the sheet without stretching. One label per sheet.")
                    .font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        case .poster:
            HStack(spacing: 8) {
                Text("Tile scale:")
                NumberField(value: $o.posterScale, range: 10...1000, suffix: "%")
                Text("Overlap:")
                NumberField(value: $o.overlap, range: 0...144, suffix: "pt")
                Toggle("Cut marks", isOn: $o.cutMarks)
            }
        case .multiple:
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Pages per sheet:")
                    Picker("Pages per sheet:", selection: $o.perSheet) {
                        ForEach([2, 4, 6, 9, 16] as [UInt32], id: \.self) { Text("\($0)").tag($0) }
                    }
                    .labelsHidden().fixedSize()
                    Text("Page order:")
                    Picker("Page order:", selection: $o.order) {
                        Text("Horizontal").tag(PrintPageOrder.horizontal)
                        Text("Horizontal reversed").tag(PrintPageOrder.horizontalReversed)
                        Text("Vertical").tag(PrintPageOrder.vertical)
                        Text("Vertical reversed").tag(PrintPageOrder.verticalReversed)
                        Text("Cut and stack").tag(PrintPageOrder.cutStack)
                    }
                    .labelsHidden().fixedSize()
                }
                HStack {
                    Toggle("Print page border", isOn: $o.border)
                    Toggle("Auto-rotate pages", isOn: $o.autoRotate)
                }
                if o.order == .cutStack {
                    Text("Print single-sided. Keep the sheets in order, cut at the marks, then stack the piles left to right, top to bottom.")
                        .font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        case .booklet:
            HStack {
                Text("Booklet subset:")
                Picker("Booklet subset:", selection: $o.bookletSubset) {
                    Text("Both sides").tag(PrintBookletSubset.bothSides)
                    Text("Front side only").tag(PrintBookletSubset.frontOnly)
                    Text("Back side only").tag(PrintBookletSubset.backOnly)
                }
                .labelsHidden().fixedSize()
                Text("Binding:")
                Picker("Binding:", selection: $o.rightBinding) {
                    Text("Left").tag(false)
                    Text("Right").tag(true)
                }
                .labelsHidden().fixedSize()
            }
        }
    }

    /// Label loads label stock and remembers the paper it replaced; leaving Label gives it back.
    private func setHandling(_ handling: PrintHandling) {
        let leavingLabel = o.handling == .label && handling != .label
        o.handling = handling
        sheet = 0
        if handling == .label {
            if o.paper != printLabelPaper() {
                paperBeforeLabel = o.paper
                o.paper = printLabelPaper()
            }
        } else if leavingLabel, let paper = paperBeforeLabel, o.paper == printLabelPaper() {
            o.paper = paper
            paperBeforeLabel = nil
        }
    }

    // MARK: Preview

    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.hover)
                if let error = plan?.error {
                    Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(16)
                } else if let preview {
                    Image(nsImage: preview)
                        .resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                        .saturation(o.grayscale ? 0 : 1)
                        .overlay(Rectangle().stroke(Palette.separator, lineWidth: 1))
                        .padding(16)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: Self.previewSize.width, height: Self.previewSize.height)
            let n = plan?.sheets.count ?? 0
            HStack {
                IconButton("chevron.left", help: "Previous sheet") { sheet -= 1 }.disabled(sheet <= 0)
                Text(n == 0 ? String(localized: "No sheets") : String(localized: "Sheet \(min(sheet, n - 1) + 1) of \(n)")).monospacedDigit()
                IconButton("chevron.right", help: "Next sheet") { sheet += 1 }.disabled(sheet + 1 >= n)
            }
            if let plan, plan.sheets.indices.contains(sheet) {
                let s = plan.sheets[sheet]
                Text(units.size(s.width, s.height)).font(Typography.secondary).foregroundStyle(.secondary)
                if o.handling == .size, let scale = s.firstScale {
                    Text("PDF scale: \(String(format: "%.2f", scale))%")
                    Text("Printer paper and scaling may differ. Check driver settings.").font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if abs(scale - 100) > 0.01 {
                        Text("Drawing scale changes. Use Actual size for full-scale plans.").font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func refresh() async {
        guard let tab else { return }
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        let engine = model.engine
        let id = tab.id
        let options = o
        let newPlan = try? engine.printPlan(document: id, options: options)
        plan = newPlan
        sheet = min(sheet, max(0, (newPlan?.sheets.count ?? 1) - 1))
        guard newPlan?.error == nil, !(newPlan?.sheets.isEmpty ?? true) else { preview = nil; previewBytes = nil; return }
        let bytes = await Task.detached { try? engine.printDocument(document: id, options: options) }.value
        guard !Task.isCancelled else { return }
        previewBytes = bytes
        drawPreview()
    }

    private func drawPreview() {
        guard let previewBytes, let doc = PDFDocument(data: previewBytes), let page = doc.page(at: sheet) else { preview = nil; return }
        let box = page.bounds(for: .mediaBox).size
        let k = min((Self.previewSize.width - 32) / max(box.width, 1), (Self.previewSize.height - 32) / max(box.height, 1)) * 2
        preview = page.thumbnail(of: CGSize(width: box.width * k, height: box.height * k), for: .mediaBox)
    }

    // MARK: Footer

    private var footer: some View {
        DialogButtons(primaryTitle: printer == nil ? String(localized: "Save as PDF") : String(localized: "Print"),
                      primaryEnabled: !(working || plan?.error != nil || (plan?.sheets.isEmpty ?? true)),
                      cancel: { dismiss() },
                      primary: { go() })
    }

    private func go() {
        guard let tab else { return }
        PrintMemory.options = o
        PrintMemory.printer = .some(printer)
        working = true
        defer { working = false }
        let bytes: Data
        do {
            bytes = try model.engine.printDocument(document: tab.id, options: o)
        } catch {
            model.errorMessage = error.localizedDescription
            return
        }
        if let printer {
            dismiss()
            let job = PrintJob(bytes: bytes, title: tab.title, printer: printer, copies: copies, collate: collate,
                               duplex: o.handling == .booklet ? (o.bookletSubset == .bothSides ? .shortEdge : .off) : (o.handling == .multiple && o.order == .cutStack ? .off : o.duplex),
                               grayscale: o.grayscale)
            let model = model
            Task { @MainActor in job.run(model: model) }
        } else {
            savePDF(bytes, name: tab.title)
        }
    }

    private func savePDF(_ bytes: Data, name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let stem = name.hasSuffix(".pdf") || name.hasSuffix(".PDF") ? String(name.dropLast(4)) : name
        panel.nameFieldStringValue = "\(stem) (print).pdf"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try bytes.write(to: url, options: .atomic)
            model.toast(String(localized: "Saved the print-ready PDF to \(url.path)"))
            dismiss()
        } catch {
            model.toast(String(localized: "Could not save: \(error.localizedDescription)"))
        }
    }
}

/// Sends the print-ready PDF through the native print panel (the printer chosen in the dialog,
/// its copies, collation, two-sided and colour settings preset).
@MainActor
struct PrintJob {
    let bytes: Data
    let title: String
    let printer: String
    let copies: Int
    let collate: Bool
    let duplex: PrintDuplex
    let grayscale: Bool

    func run(model: AppModel) {
        guard let doc = PDFDocument(data: bytes), let first = doc.page(at: 0) else {
            model.errorMessage = String(localized: "There is nothing to print.")
            return
        }
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        if let p = NSPrinter(name: printer) { info.printer = p }
        let size = first.bounds(for: .mediaBox).size
        info.paperSize = size
        info.orientation = size.width > size.height ? .landscape : .portrait
        info.topMargin = 0
        info.bottomMargin = 0
        info.leftMargin = 0
        info.rightMargin = 0
        info.horizontalPagination = .fit
        info.verticalPagination = .fit
        info.dictionary()[NSPrintInfo.AttributeKey.copies] = max(copies, 1)
        let settings = OpaquePointer(info.pmPrintSettings())
        _ = PMSetCollate(settings, collate)
        switch duplex {
        case .printerDefault: break
        case .off: _ = PMSetDuplex(settings, PMDuplexMode(kPMDuplexNone))
        case .longEdge: _ = PMSetDuplex(settings, PMDuplexMode(kPMDuplexNoTumble))
        case .shortEdge: _ = PMSetDuplex(settings, PMDuplexMode(kPMDuplexTumble))
        }
        if grayscale { info.printSettings[NSPrintInfo.SettingKey("ColorModel")] = "Gray" }
        info.updateFromPMPrintSettings()
        guard let op = doc.printOperation(for: info, scalingMode: .pageScaleNone, autoRotate: false) else { return }
        op.jobTitle = title
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            op.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            op.run()
        }
    }
}

/// A compact number field with a suffix (the upstream app's DragValue).
struct NumberField: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let suffix: String

    var body: some View {
        HStack(spacing: 4) {
            TextField("", value: Binding(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound) }), format: .number.precision(.fractionLength(0...1)))
                .frame(width: 56).textFieldStyle(.soft).multilineTextAlignment(.trailing)
            Text(suffix).foregroundStyle(.secondary)
        }
    }
}
