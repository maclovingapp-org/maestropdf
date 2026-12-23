import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Create a PDF (`workflows/create_ui.rs`, `create_multiple_ui.rs`): blank, from a file, from
/// several files (one PDF or separate PDFs), from images and from the clipboard.
@MainActor
enum CreatePDF {
    /// Largest clipboard image accepted (`create_ui.rs` `MAX_IMAGE_SIDE`, `MAX_IMAGE_BYTES`).
    static let maxImageSide = 16384
    static let maxImageBytes = 64 * 1024 * 1024
    static let imageExtensions = ["png", "jpg", "jpeg", "tif", "tiff", "gif", "bmp", "jp2", "j2k", "jpx"]

    private static func created(_ model: AppModel, _ make: () throws -> DocumentSummary) {
        do {
            model.adoptCreated(try make())
        } catch {
            model.toast(String(localized: "Couldn't create a PDF: \(error.localizedDescription)"))
        }
    }

    /// Create ▸ Blank page: a new untitled document on the region's paper.
    static func blank(_ model: AppModel) {
        let paper = HomeFormat.blankPaper()
        created(model) { try model.engine.createBlank(width: paper.width, height: paper.height) }
    }

    private static func types(_ extensions: [String]) -> [UTType] {
        extensions.compactMap { UTType(filenameExtension: $0) }
    }

    private static func pick(_ message: String, types: [UTType], multiple: Bool) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = multiple
        panel.canChooseDirectories = false
        panel.message = message
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    /// Open a file; an image or text file becomes a new, unsaved PDF.
    static func open(_ model: AppModel, url: URL) {
        let head = (try? FileHandle(forReadingFrom: url)).flatMap { handle -> Data? in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 4096)
        } ?? Data()
        guard isConvertible(name: url.lastPathComponent, head: head) else {
            model.open(url: url)
            return
        }
        do {
            let bytes = try Data(contentsOf: url)
            created(model) { try model.engine.openConverted(name: url.lastPathComponent, bytes: bytes) }
        } catch {
            model.toast(String(localized: "Couldn't read \(url.lastPathComponent): \(error.localizedDescription)"))
        }
    }

    /// Create ▸ Single file (the open dialog, with images and text files too).
    static func file(_ model: AppModel) {
        let urls = pick(String(localized: "Open a PDF"), types: types(["pdf"] + convertibleExtensions()), multiple: true)
        urls.forEach { open(model, url: $0) }
    }

    /// Create ▸ Merge multiple files: the picked files go to the Merge PDFs page, where they can be
    /// reordered, trimmed to page ranges and unlocked before they become one PDF (one merge flow
    /// instead of two).
    static func multiple(_ model: AppModel) {
        let urls = pick(String(localized: "Choose files to merge into one PDF"), types: types(["pdf"] + convertibleExtensions()), multiple: true)
        guard !urls.isEmpty else { return }
        model.home.combine.bind(model)
        model.home.combine.add(urls: urls)
    }

    /// Create ▸ Separate PDFs: one PDF per image or text file, written into a chosen folder.
    static func separate(_ model: AppModel) {
        let urls = pick(String(localized: "Create separate PDFs"), types: types(["pdf"] + convertibleExtensions()), multiple: true)
        guard !urls.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = String(localized: "Choose a folder for the exported files")
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        do {
            let report = try model.engine.createSeparate(paths: urls.map(\.path), folder: dir.path)
            if report.written > 0 { model.toast(String(localized: "Wrote \(report.written) files to \(dir.path)")) }
            if !report.leftOut.isEmpty { model.toast(String(localized: "Left out: \(report.leftOut.joined(separator: ", "))")) }
        } catch {
            model.toast(error.localizedDescription)
        }
    }

    /// Create ▸ Images: pick images, then choose their resolution.
    static func images(_ model: AppModel) {
        let urls = pick(String(localized: "Choose images"), types: types(imageExtensions), multiple: true)
        guard !urls.isEmpty else { return }
        var images: [NamedFile] = []
        for url in urls {
            do {
                images.append(NamedFile(name: url.lastPathComponent, bytes: try Data(contentsOf: url)))
            } catch {
                model.toast(String(localized: "Couldn't read \(url.path): \(error.localizedDescription)"))
                return
            }
        }
        model.home.imageImport = images
        model.activeDialog = HomeDialogs.createImages
    }

    static func finishImages(_ model: AppModel, resolution: ImageResolutionChoice) {
        let images = model.home.imageImport
        model.home.imageImport = []
        guard !images.isEmpty else { return }
        created(model) { try model.engine.createFromImages(images: images, resolution: resolution) }
    }

    /// Create ▸ Clipboard: the image on the clipboard (one page, its size), or else its text.
    static func clipboard(_ model: AppModel) {
        let pasteboard = NSPasteboard.general
        if let image = NSImage(pasteboard: pasteboard) {
            guard let png = pngData(image) else {
                model.toast(String(localized: "Couldn't create a PDF: the clipboard image is empty, malformed or exceeds size limits"))
                return
            }
            created(model) { try model.engine.createFromClipboardImage(png: png) }
            return
        }
        if let text = pasteboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            created(model) { try model.engine.createFromClipboardText(text: text) }
            return
        }
        model.toast(String(localized: "The clipboard has no image or text"))
    }

    private static func pngData(_ image: NSImage) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        guard cg.width > 0, cg.height > 0, cg.width <= maxImageSide, cg.height <= maxImageSide, cg.width * cg.height * 4 <= maxImageBytes else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }
}

private enum ResolutionOption: Hashable {
    case image, default72, custom
}

/// "Create PDF from images" (`create_ui.rs` `image_import_body`).
struct CreateImagesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var choice: ResolutionOption = .image
    @State private var dpi: Double = 300

    var body: some View {
        DialogScaffold(symbol: "photo.on.rectangle", title: String(localized: "Create PDF from images"),
                       subtitle: String(localized: "Turn the selected images into one PDF, one page per image."), width: 420) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Selected image files: \(model.home.imageImport.count)").font(Typography.body)
                Picker("Resolution", selection: $choice) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Use image resolution")
                        Text("Use each image's embedded DPI; use 72 DPI when it is absent.").font(Typography.secondary).foregroundStyle(.secondary)
                    }
                    .tag(ResolutionOption.image)
                    Text("Use 72 DPI (one point per pixel)").tag(ResolutionOption.default72)
                    Text("Use custom DPI").tag(ResolutionOption.custom)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                HStack(spacing: 6) {
                    TextField("DPI", value: $dpi, format: .number.precision(.fractionLength(0...2)))
                        .textFieldStyle(.soft)
                        .frame(width: 80)
                    Stepper("DPI", value: $dpi, in: 1...1200, step: 1).labelsHidden()
                    Text("DPI").foregroundStyle(.secondary)
                }
                .disabled(choice != .custom)
                .padding(.leading, 20)
                Text("DPI sets the printed page size without resampling the image.")
                    .font(Typography.secondary).foregroundStyle(.secondary)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Create"), cancel: {
                model.home.imageImport = []
                dismiss()
            }, primary: {
                let resolution: ImageResolutionChoice
                switch choice {
                case .image: resolution = .image
                case .default72: resolution = .default72
                case .custom: resolution = .custom(dpi: min(max(dpi, 1), 1200))
                }
                dismiss()
                CreatePDF.finishImages(model, resolution: resolution)
            })
        }
    }
}
