import SwiftUI
import UniformTypeIdentifiers

/// The dialog keys this area registers.
enum CPDialog {
    static let protect = "cp.protect"
    static let unlock = "cp.unlock"
    static let security = "cp.security"
    static let export = "cp.export"
    static let optimize = "cp.optimize"
    static let reduce = "cp.reduce"
    static let reduceResult = "cp.reduce.result"
    static let audit = "cp.audit"
    static let redactPages = "cp.redact.pages"
    static let redactSearch = "cp.redact.search"
    static let redactProps = "cp.redact.props"
    static let redactApply = "cp.redact.apply"
    static let removeHidden = "cp.remove_hidden"
    static let sanitize = "cp.sanitize"
    static let recognize = "cp.ocr.recognize"
    static let enhanceScan = "cp.ocr.enhance"
    static let pdfa = "cp.pdfa"
    static let wizard = "cp.wizard"
}

/// The Pages control shared by the export dialog (upstream `marks_ui::PageRange`).
struct PageRangeControl: View {
    @Binding var range: PageRangeDraft
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            Picker("Pages", selection: $range.all) {
                Text("All pages").tag(true)
                Text("Pages from").tag(false)
            }
            .pickerStyle(.radioGroup)
            .horizontalRadioGroupLayout()
            .labelsHidden()
            ProtectPageNumberField(value: $range.from, max: count, isEnabled: !range.all, label: String(localized: "From page"))
            Text("to")
            ProtectPageNumberField(value: Binding(get: { min(range.to, max(count, 1)) }, set: { range.to = $0 }), max: count, isEnabled: !range.all,
                            label: String(localized: "To page"))
            Text("Subset")
            Picker("Subset", selection: $range.subset) {
                ForEach(PageSubset.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }
}

/// Export to Image / Text / All Images (upstream `workflows/export_ui.rs`).
struct ExportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = CP.state
        let count = model.activeTab?.pageCount ?? 0
        let kind = state.exportKind
        let pages = state.export.range.pages(count: count)
        DialogScaffold(symbol: symbol(kind), title: title(kind), subtitle: subtitle(kind), width: 600) {
            VStack(alignment: .leading, spacing: 10) {
                switch kind {
                case .image:
                    HStack {
                        Text("Resolution")
                        Picker("Resolution", selection: $state.export.dpi) {
                            ForEach([72.0, 96, 150, 300, 600], id: \.self) { dpi in Text("\(Int(dpi)) pixels/inch").tag(dpi) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    HStack {
                        Text("Format")
                        Picker("Format", selection: $state.export.format) {
                            Text("PNG").tag(ExportImageFormat.png)
                            Text("JPEG").tag(ExportImageFormat.jpeg)
                            Text("TIFF").tag(ExportImageFormat.tiff)
                        }
                        .labelsHidden().fixedSize()
                        if state.export.format == .jpeg {
                            Text("Quality")
                            SliderField(title: String(localized: "Quality"), value: $state.export.quality, range: 10...100, step: 1)
                                .frame(width: 230)
                        }
                    }
                    CPNote(text: String(localized: "One \(formatLabel(state.export.format)) file per page, named after the document."))
                case .allImages:
                    HStack {
                        Text("Exclude images smaller than")
                        Picker("Exclude images smaller than", selection: $state.export.minSide) {
                            ForEach([UInt32(0), 16, 32, 64, 128, 256], id: \.self) { n in
                                Text(n == 0 ? String(localized: "No limit") : String(localized: "\(n) pixels")).tag(n)
                            }
                        }
                        .labelsHidden().fixedSize()
                    }
                    CPNote(text: String(localized: "Each image once, named after the document and page. JPEG images are saved unchanged; others as PNG."))
                case .text:
                    CPNote(text: String(localized: "Plain text in reading order; pages are separated by form feeds."))
                }
                Text("Pages").font(Typography.bodyEmphasis).padding(.top, 4)
                PageRangeControl(range: $state.export.range, count: count)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Export"), primaryEnabled: !pages.isEmpty, cancel: { dismiss() }, primary: start)
        }
    }

    private func title(_ kind: ExportKind) -> String {
        switch kind {
        case .image: String(localized: "Export to image")
        case .text: String(localized: "Export to text")
        case .allImages: String(localized: "Export all images")
        }
    }

    private func symbol(_ kind: ExportKind) -> String {
        switch kind {
        case .image: "photo"
        case .text: "doc.plaintext"
        case .allImages: "photo.on.rectangle"
        }
    }

    private func subtitle(_ kind: ExportKind) -> String {
        switch kind {
        case .image: String(localized: "Saves each chosen page as an image in a folder you pick.")
        case .text: String(localized: "Saves the text of the chosen pages as a plain text file.")
        case .allImages: String(localized: "Saves every picture on the chosen pages as its own file.")
        }
    }

    private func formatLabel(_ f: ExportImageFormat) -> String {
        switch f {
        case .png: "PNG"
        case .jpeg: "JPEG"
        case .tiff: "TIFF"
        }
    }

    private func start() {
        guard let tab = model.activeTab else { return }
        let d = CP.state.export
        let options = ExportOptions(kind: CP.state.exportKind, pages: d.range.pages(count: tab.pageCount), dpi: d.dpi, format: d.format,
                                    quality: UInt8(d.quality), minSide: d.minSide)
        dismiss()
        guard let folder = CP.folderPanel(message: String(localized: "Choose a folder for the exported files")) else { return }
        do {
            let job = try model.engine.startExport(document: tab.id, options: options, folder: folder.path)
            CP.state.track(job, kind: .export, engine: model.engine) { status in
                if let message = status.message { model.toast(message) }
            }
        } catch {
            model.toast(error.bridgeMessage)
        }
    }
}

enum OfficeExport {
    /// Export a PDF ▸ Word, PowerPoint, HTML or RTF: ask where, then write.
    @MainActor
    static func run(_ kind: OfficeKind, model: AppModel) {
        guard let tab = model.activeTab else { return }
        let ext = officeExtension(kind: kind)
        let stem = (try? model.engine.exportStem(document: tab.id)) ?? tab.title
        let type = UTType(filenameExtension: ext) ?? .data
        guard let url = CP.savePanel(name: "\(stem).\(ext)", types: [type], folder: CP.folder(of: tab), title: String(localized: "Export")) else { return }
        let engine = model.engine
        let id = tab.id
        Task {
            let result = await Task.detached { () -> Result<Void, Error> in
                do { return .success(try engine.exportOffice(document: id, kind: kind, path: url.path)) } catch { return .failure(error) }
            }.value
            switch result {
            case .success: model.toast(String(localized: "Exported to \(url.path)"))
            case .failure(let error): model.toast(error.bridgeMessage)
            }
        }
    }
}
