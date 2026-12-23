import AppIntents
import Foundation
import UniformTypeIdentifiers

/// Shortcuts actions. Each works on the files it is given, in a session of its own, and returns a
/// new PDF; the documents open in the window are never touched.

/// An action's failure, in the engine's words.
struct ShortcutError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }

    init(_ error: Error) { message = error.userMessage }
    init(message: String) { self.message = message }
}

enum ShortcutFiles {
    static func input(_ file: IntentFile) -> ShortcutFile {
        ShortcutFile(name: file.filename, bytes: file.data)
    }

    /// `name` with " (suffix)" before its extension, as a PDF name.
    static func output(_ bytes: Data, from name: String, suffix: String) -> IntentFile {
        let stem = (name as NSString).deletingPathExtension
        let base = stem.isEmpty ? String(localized: "Document") : stem
        return IntentFile(data: bytes, filename: "\(base) (\(suffix)).pdf", type: .pdf)
    }
}

struct CombinePDFsIntent: AppIntent {
    static let title: LocalizedStringResource = "Merge PDFs"
    static let description = IntentDescription("Merges PDFs into one PDF, in the order given.", categoryName: "PDF")

    @Parameter(title: "PDFs", supportedContentTypes: [.pdf])
    var files: [IntentFile]

    static var parameterSummary: some ParameterSummary {
        Summary("Merge \(\.$files)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        guard files.count >= 2 else { throw ShortcutError(message: String(localized: "Choose at least two PDFs to merge.")) }
        do {
            let bytes = try shortcutCombine(files: files.map(ShortcutFiles.input))
            let first = (files[0].filename as NSString).deletingPathExtension
            let name = first.isEmpty ? String(localized: "Merged.pdf") : String(localized: "\(first) merged.pdf")
            return .result(value: IntentFile(data: bytes, filename: name, type: .pdf))
        } catch {
            throw ShortcutError(error)
        }
    }
}

struct ReducePDFSizeIntent: AppIntent {
    static let title: LocalizedStringResource = "Reduce PDF File Size"
    static let description = IntentDescription(
        "Makes a smaller copy of a PDF. A PDF that can't be made smaller comes back unchanged.", categoryName: "PDF")

    @Parameter(title: "PDF", supportedContentTypes: [.pdf])
    var file: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Reduce the file size of \(\.$file)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        do {
            let bytes = try shortcutReduceSize(file: ShortcutFiles.input(file))
            return .result(value: ShortcutFiles.output(bytes, from: file.filename, suffix: String(localized: "reduced")))
        } catch {
            throw ShortcutError(error)
        }
    }
}

struct MakePDFSearchableIntent: AppIntent {
    static let title: LocalizedStringResource = "Make PDF Searchable"
    static let description = IntentDescription(
        "Recognises the text of scanned pages with Apple Vision and adds it as an invisible, searchable layer.",
        categoryName: "PDF")

    @Parameter(title: "PDF", supportedContentTypes: [.pdf])
    var file: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Make \(\.$file) searchable")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        VisionOCR.register()
        do {
            let result = try shortcutMakeSearchable(file: ShortcutFiles.input(file), language: "auto")
            return .result(value: ShortcutFiles.output(result.bytes, from: file.filename, suffix: String(localized: "searchable")))
        } catch {
            throw ShortcutError(error)
        }
    }
}

struct SplitPDFIntent: AppIntent {
    static let title: LocalizedStringResource = "Split PDF"
    static let description = IntentDescription(
        "Splits a PDF into several PDFs, each with the given number of pages (1 makes one PDF per page).", categoryName: "PDF")

    @Parameter(title: "PDF", supportedContentTypes: [.pdf])
    var file: IntentFile
    @Parameter(title: "Pages per file", default: 1, inclusiveRange: (1, 10_000))
    var every: Int

    static var parameterSummary: some ParameterSummary { Summary("Split \(\.$file) every \(\.$every) pages") }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        do {
            let parts = try shortcutSplit(file: ShortcutFiles.input(file), every: UInt32(clamping: max(every, 1)))
            return .result(value: parts.map { IntentFile(data: $0.bytes, filename: $0.name, type: .pdf) })
        } catch { throw ShortcutError(error) }
    }
}

struct ExtractPagesIntent: AppIntent {
    static let title: LocalizedStringResource = "Extract PDF Pages"
    static let description = IntentDescription("Makes a new PDF of the chosen pages, in the order given (for example 1-3, 5).", categoryName: "PDF")

    @Parameter(title: "PDF", supportedContentTypes: [.pdf])
    var file: IntentFile
    @Parameter(title: "Pages", description: "Page numbers and ranges, such as 1-3, 5.")
    var pages: String

    static var parameterSummary: some ParameterSummary { Summary("Extract pages \(\.$pages) of \(\.$file)") }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        do {
            let bytes = try shortcutExtractPages(file: ShortcutFiles.input(file), pages: pages)
            return .result(value: ShortcutFiles.output(bytes, from: file.filename, suffix: String(localized: "pages \(pages)")))
        } catch { throw ShortcutError(error) }
    }
}

enum RotationChoice: Int, AppEnum {
    case right = 90, upsideDown = 180, left = 270
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Rotation"
    static let caseDisplayRepresentations: [RotationChoice: DisplayRepresentation] = [
        .right: "90° clockwise", .upsideDown: "180°", .left: "90° counterclockwise",
    ]
}

struct RotatePagesIntent: AppIntent {
    static let title: LocalizedStringResource = "Rotate PDF Pages"
    static let description = IntentDescription("Turns pages of a PDF. Leave Pages empty to turn every page.", categoryName: "PDF")

    @Parameter(title: "PDF", supportedContentTypes: [.pdf])
    var file: IntentFile
    @Parameter(title: "Rotation", default: .right)
    var rotation: RotationChoice
    @Parameter(title: "Pages", description: "Page numbers and ranges; empty for all.", default: "")
    var pages: String

    static var parameterSummary: some ParameterSummary { Summary("Rotate \(\.$file) \(\.$rotation)") { \.$pages } }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        do {
            let bytes = try shortcutRotate(file: ShortcutFiles.input(file), degrees: Int32(rotation.rawValue), pages: pages)
            return .result(value: ShortcutFiles.output(bytes, from: file.filename, suffix: String(localized: "rotated")))
        } catch { throw ShortcutError(error) }
    }
}

struct ProtectPDFIntent: AppIntent {
    static let title: LocalizedStringResource = "Password-Protect PDF"
    static let description = IntentDescription("Makes a copy that needs the password to open (AES 256-bit).", categoryName: "PDF")

    @Parameter(title: "PDF", supportedContentTypes: [.pdf])
    var file: IntentFile
    @Parameter(title: "Password")
    var password: String

    static var parameterSummary: some ParameterSummary { Summary("Protect \(\.$file) with \(\.$password)") }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        do {
            let bytes = try shortcutProtect(file: ShortcutFiles.input(file), password: password)
            return .result(value: ShortcutFiles.output(bytes, from: file.filename, suffix: String(localized: "protected")))
        } catch { throw ShortcutError(error) }
    }
}

struct ExportPDFTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Text from PDF"
    static let description = IntentDescription("The document's text in reading order. Scans need Make PDF Searchable first.", categoryName: "PDF")

    @Parameter(title: "PDF", supportedContentTypes: [.pdf])
    var file: IntentFile

    static var parameterSummary: some ParameterSummary { Summary("Get the text of \(\.$file)") }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        do { return .result(value: try shortcutText(file: ShortcutFiles.input(file))) } catch { throw ShortcutError(error) }
    }
}

enum PageImageFormat: String, AppEnum {
    case png, jpeg
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Image Format"
    static let caseDisplayRepresentations: [PageImageFormat: DisplayRepresentation] = [.png: "PNG", .jpeg: "JPEG"]
}

struct ExportPageImagesIntent: AppIntent {
    static let title: LocalizedStringResource = "Convert PDF Pages to Images"
    static let description = IntentDescription("Each page as an image. Leave Pages empty for every page.", categoryName: "PDF")

    @Parameter(title: "PDF", supportedContentTypes: [.pdf])
    var file: IntentFile
    @Parameter(title: "Format", default: .png)
    var format: PageImageFormat
    @Parameter(title: "Resolution (dpi)", default: 150, inclusiveRange: (36, 600))
    var dpi: Int
    @Parameter(title: "Pages", description: "Page numbers and ranges; empty for all.", default: "")
    var pages: String

    static var parameterSummary: some ParameterSummary { Summary("Convert \(\.$file) to \(\.$format) images") { \.$dpi; \.$pages } }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        do {
            let images = try shortcutPageImages(file: ShortcutFiles.input(file), dpi: UInt32(dpi), jpeg: format == .jpeg, pages: pages)
            return .result(value: images.map { IntentFile(data: $0.bytes, filename: $0.name, type: format == .jpeg ? .jpeg : .png) })
        } catch { throw ShortcutError(error) }
    }
}

struct MaestroShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CombinePDFsIntent(), phrases: ["Merge PDFs with \(.applicationName)", "Combine PDFs with \(.applicationName)"],
                    shortTitle: "Merge PDFs", systemImageName: "doc.on.doc")
        AppShortcut(intent: ReducePDFSizeIntent(), phrases: ["Reduce a PDF with \(.applicationName)"],
                    shortTitle: "Reduce PDF Size", systemImageName: "arrow.down.right.and.arrow.up.left")
        AppShortcut(intent: SplitPDFIntent(), phrases: ["Split a PDF with \(.applicationName)"],
                    shortTitle: "Split PDF", systemImageName: "scissors")
        AppShortcut(intent: MakePDFSearchableIntent(), phrases: ["Make a PDF searchable with \(.applicationName)"],
                    shortTitle: "Make PDF Searchable", systemImageName: "text.viewfinder")
    }
}
