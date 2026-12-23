import AppKit

/// Rename… and Move To… for an open document's file (the tab's menu), as in the Mac's own title
/// menu (owner request, 2026-11-21). The file moves on disk; the open document follows it, with
/// unsaved changes and undo kept.
extension AppModel {
    /// Ask for a new name, then rename the file in its folder. The name is checked as it is typed:
    /// Rename stays off, with the reason shown, until the name can be used.
    func renameDocument(_ tab: DocumentTab) {
        guard let url = tab.url else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Rename “\(url.lastPathComponent)”")
        alert.informativeText = Self.renameHint
        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let field = NSTextField(string: url.deletingPathExtension().lastPathComponent)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        field.setAccessibilityLabel(String(localized: "Name"))
        let checker = RenameChecker(alert: alert, original: url)
        field.delegate = checker
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let answer = withExtendedLifetime(checker) { alert.runModal() }
        guard answer == .alertFirstButtonReturn, let target = Self.renameTarget(field.stringValue, original: url).url else { return }
        relocateFile(tab, to: target)
    }

    static let renameHint = String(localized: "The name can’t start with “.” or contain “/” or “:”.")

    /// Where `typed` would rename `original` to, or why it can't.
    static func renameTarget(_ typed: String, original: URL) -> (url: URL?, problem: String?) {
        guard let name = cleanFileName(typed) else { return (nil, renameHint) }
        let ext = original.pathExtension.isEmpty ? "pdf" : original.pathExtension
        let target = original.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(ext)
        if target.standardizedFileURL != original.standardizedFileURL, FileManager.default.fileExists(atPath: target.path) {
            return (nil, String(localized: "“\(target.lastPathComponent)” already exists in this folder."))
        }
        return (target, nil)
    }

    /// Choose a folder, then move the file there.
    func moveDocument(_ tab: DocumentTab) {
        guard let url = tab.url else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = url.deletingLastPathComponent()
        panel.message = String(localized: "Move “\(url.lastPathComponent)” to")
        panel.prompt = String(localized: "Move")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        relocateFile(tab, to: folder.appendingPathComponent(url.lastPathComponent))
    }

    /// Move `tab`'s file to `target` and point the document there. Refuses to replace a file.
    @discardableResult
    func relocateFile(_ tab: DocumentTab, to target: URL) -> Bool {
        guard let url = tab.url else { return false }
        if url.standardizedFileURL == target.standardizedFileURL { return true }
        if FileManager.default.fileExists(atPath: target.path) {
            toast(String(localized: "“\(target.lastPathComponent)” already exists there."))
            return false
        }
        do {
            try FileManager.default.moveItem(at: url, to: target)
            let summary = try engine.relocate(document: tab.id, path: target.path)
            tab.url = target
            tab.update(summary, pixelsChanged: false)
            if let index = recentFiles.firstIndex(where: { $0.path == url.path }) {
                recentFiles[index].name = target.lastPathComponent
                recentFiles[index].path = target.path
                persistRecent()
            }
            memory.remember(pages: [(path: target.path, page: tab.currentPage)])
            NSDocumentController.shared.noteNewRecentDocumentURL(target)
            let moved = url.deletingLastPathComponent() != target.deletingLastPathComponent()
            toast(moved ? String(localized: "Moved to “\(FileManager.default.displayName(atPath: target.deletingLastPathComponent().path))”")
                        : String(localized: "Renamed to “\(target.lastPathComponent)”"),
                  kind: .status,
                  actions: [Toast.Action(title: String(localized: "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([target]) }])
            return true
        } catch {
            errorMessage = String(localized: "“\(url.lastPathComponent)” couldn’t be moved. \(error.localizedDescription)")
            return false
        }
    }

    /// A file name from what was typed: trimmed, a typed “.pdf” dropped, nil if empty or unusable.
    static func cleanFileName(_ typed: String) -> String? {
        var name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".pdf") { name = String(name.dropLast(4)).trimmingCharacters(in: .whitespaces) }
        guard !name.isEmpty, !name.contains("/"), !name.contains(":"), !name.hasPrefix(".") else { return nil }
        return name
    }
}

/// Checks the Rename field as it changes: turns Rename off and says why while the name can't be
/// used, keeping what was typed.
@MainActor
final class RenameChecker: NSObject, NSTextFieldDelegate {
    private weak var alert: NSAlert?
    private let original: URL

    init(alert: NSAlert, original: URL) {
        self.alert = alert
        self.original = original
    }

    func controlTextDidChange(_ note: Notification) {
        guard let field = note.object as? NSTextField, let alert else { return }
        let check = AppModel.renameTarget(field.stringValue, original: original)
        alert.buttons.first?.isEnabled = check.url != nil
        alert.informativeText = check.problem ?? AppModel.renameHint
    }
}
