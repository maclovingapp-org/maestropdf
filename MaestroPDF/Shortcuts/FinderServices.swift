import AppKit
import UniformTypeIdentifiers

/// Finder services (right-click PDFs › Services, or Quick Actions): Reduce File Size, Make
/// Searchable and Merge PDFs each write a new file next to the first original, never replacing
/// one, then show it in Finder. Split PDF… opens the PDF in the app at the Split dialog, where the
/// way to split is chosen. Declared in Info.plist (`NSServices`).
@MainActor
final class FinderServices: NSObject {
    static let shared = FinderServices()
    /// The window's model, for services that work in the app (Split PDF…).
    weak var model: AppModel?

    static func install() {
        NSApp.servicesProvider = shared
        NSUpdateDynamicServices()
    }

    @objc func reduceFileSize(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        run(pasteboard, error: error, needsTwo: false) { urls in
            try urls.map { url in
                let bytes = try shortcutReduceSize(file: Self.file(url))
                return try Self.write(bytes, beside: url, suffix: String(localized: "reduced"))
            }
        }
    }

    @objc func makeSearchable(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        VisionOCR.register()
        run(pasteboard, error: error, needsTwo: false) { urls in
            try urls.map { url in
                let result = try shortcutMakeSearchable(file: Self.file(url), language: "auto")
                return try Self.write(result.bytes, beside: url, suffix: String(localized: "searchable"))
            }
        }
    }

    @objc func combine(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        run(pasteboard, error: error, needsTwo: true) { urls in
            let bytes = try shortcutCombine(files: urls.map(Self.file))
            let first = urls[0].deletingPathExtension().lastPathComponent
            return [try Self.write(bytes, in: urls[0].deletingLastPathComponent(), name: String(localized: "\(first) merged"))]
        }
    }

    @objc func split(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .pdf) == true }
        guard let url = urls.first else {
            error.pointee = String(localized: "Choose a PDF.") as NSString
            return
        }
        NSApp.activate()
        MainWindowOpener.show()
        guard let model = AppWindows.shared.front ?? model else {
            error.pointee = String(localized: "Maestro PDF isn’t ready yet. Try again in a moment.") as NSString
            return
        }
        model.open(url: url) { $0.run("page.split") }
    }

    // MARK: Plumbing

    private func run(_ pasteboard: NSPasteboard, error: AutoreleasingUnsafeMutablePointer<NSString>, needsTwo: Bool,
                     _ work: @escaping @Sendable ([URL]) throws -> [URL]) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .pdf) == true }
        guard needsTwo ? urls.count >= 2 : !urls.isEmpty else {
            error.pointee = (needsTwo ? String(localized: "Choose at least two PDFs to merge.") : String(localized: "Choose a PDF.")) as NSString
            return
        }
        // The work runs off the main thread; Finder gets its answer at once.
        Task.detached {
            do {
                let written = try work(urls)
                await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting(written) }
            } catch let failure {
                let message = failure.userMessage
                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = String(localized: "Maestro PDF couldn’t finish")
                    alert.informativeText = message
                    alert.runModal()
                }
            }
        }
    }

    nonisolated static func file(_ url: URL) throws -> ShortcutFile {
        ShortcutFile(name: url.lastPathComponent, bytes: try Data(contentsOf: url))
    }

    /// "<name> (<suffix>).pdf" beside `url`, numbered if taken.
    nonisolated static func write(_ bytes: Data, beside url: URL, suffix: String) throws -> URL {
        try write(bytes, in: url.deletingLastPathComponent(), name: "\(url.deletingPathExtension().lastPathComponent) (\(suffix))")
    }

    nonisolated static func write(_ bytes: Data, in folder: URL, name: String) throws -> URL {
        var target = folder.appendingPathComponent(name).appendingPathExtension("pdf")
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(name) \(n)").appendingPathExtension("pdf")
            n += 1
        }
        try bytes.write(to: target, options: .withoutOverwriting)
        return target
    }
}
