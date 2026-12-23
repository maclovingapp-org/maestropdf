import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Home's own state: pinned folders' listings, the Combine files list, and the Create dialogs.
/// One per window, `AppModel.home` (the app-wide `AppLibrary` holds the persisted lists: pinned
/// tools and folders, recent files).
@MainActor
@Observable
final class HomeStore {
    // Pinned folders (`home/folders_ui.rs`)
    @ObservationIgnored let limits = folderLimits()
    /// The latest finished listing of each folder.
    var listings: [String: FolderListing] = [:]
    /// Folders whose "Show more" is open.
    var expandedFolders: Set<String> = []
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var lastScan: Date?
    @ObservationIgnored private var stale = true

    // Create ▸ Images: the images waiting for the DPI choice.
    var imageImport: [NamedFile] = []

    // Combine files
    @ObservationIgnored let combine = CombineStore()

    /// List the pinned folders again if the last listing is older than a few seconds or the
    /// folders changed. Runs off the main thread.
    func refreshFolders(_ folders: [String], force: Bool = false) {
        guard !scanning else { return }
        if folders.isEmpty {
            listings = [:]
            return
        }
        let due = force || stale || lastScan.map { Date().timeIntervalSince($0) >= limits.rescanSeconds } ?? true
        guard due else { return }
        stale = false
        scanning = true
        lastScan = Date()
        Task {
            let result = await Task.detached { folders.map { listPinnedFolder(folder: $0) } }.value
            scanning = false
            // A folder unpinned while it was being listed stays gone.
            var next: [String: FolderListing] = [:]
            for listing in result where folders.contains(listing.folder) { next[listing.folder] = listing }
            listings = next
        }
    }

    func foldersChanged() { stale = true }
}

extension AppModel {
    /// Show a document the engine just created (unsaved, no file yet) in a new tab.
    func adoptCreated(_ summary: DocumentSummary) {
        let tab = DocumentTab(summary: summary, url: nil, engine: engine)
        tabs.append(tab)
        activate(tab.id)
        if mode == .allTools, allToolsExpanded { allToolsExpanded = false }
    }

    /// Open a recent or pinned-folder file: its tab if it is open, else from disk.
    func openRecent(path: String) {
        open(url: URL(fileURLWithPath: path))
    }

    // MARK: Pinned tools (upstream `pin_tool` / `unpin_tool`)

    func isToolPinned(_ id: String) -> Bool { pinnedTools.contains(id) }

    func pinTool(_ id: String) {
        guard let g = group(id), !isToolPinned(id) else { return }
        pinnedTools.append(id)
        toast(String(localized: "Pinned \(g.label) to Home"))
    }

    func unpinTool(_ id: String) {
        guard let index = pinnedTools.firstIndex(of: id) else { return }
        pinnedTools.remove(at: index)
        if let g = group(id) { toast(String(localized: "Unpinned \(g.label) from Home")) }
    }

    func togglePinTool(_ id: String) {
        if isToolPinned(id) { unpinTool(id) } else { pinTool(id) }
    }

    // MARK: Pinned folders

    /// File ▸ Pin folder to Home…: choose a folder whose newest PDFs Home lists.
    func pinFolderDialog() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Pin a folder to Home")
        panel.prompt = String(localized: "Pin")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pinFolder(url.path)
    }

    /// Pin `folder` (an absolute path). Returns false, after telling the user, when it can't be.
    @discardableResult
    func pinFolder(_ path: String) -> Bool {
        guard let folder = cleanFolderPath(path: path) else {
            toast(String(localized: "Choose a folder on this computer to pin"))
            return false
        }
        let name = folderName(folder: folder)
        if pinnedFolders.contains(folder) {
            toast(String(localized: "\(name) is already pinned to Home"))
            return true
        }
        if pinnedFolders.count >= Int(home.limits.maxPinned) {
            toast(String(localized: "You can pin up to \(home.limits.maxPinned) folders. Unpin one first."))
            return false
        }
        pinnedFolders.append(folder)
        home.foldersChanged()
        toast(String(localized: "Pinned \(name) to Home"))
        return true
    }

    /// Remove `folder` from Home. Its files are not touched.
    func unpinFolder(_ folder: String) {
        pinnedFolders.removeAll { $0 == folder }
        home.listings[folder] = nil
        home.expandedFolders.remove(folder)
    }

    // MARK: Combine files tab

    /// Show the Merge PDFs tab (File ▸ Merge PDFs…), opening it if needed.
    func openCombineTab() {
        activate(nil)
        showingCombine = true
    }

    var combineShowing: Bool { activeTabID == nil && showingCombine }

    /// Tab menu › Merge All Open Documents: every open document goes to the Merge PDFs page in tab
    /// order (unsaved edits included), ready to reorder and merge.
    func mergeOpenDocuments() {
        home.combine.bind(self)
        home.combine.addOpenDocuments(tabs.map(\.id))
        openCombineTab()
    }

    /// Several dropped PDFs: put them on the Merge PDFs page.
    func mergeFiles(_ urls: [URL]) {
        home.combine.bind(self)
        home.combine.add(urls: urls)
    }

    /// Recent file menu › Merge with Other Files…: the file goes first on the Merge PDFs page, then
    /// the Add files panel asks for the rest.
    func mergeStarting(with url: URL) {
        home.combine.bind(self)
        home.combine.add(urls: [url])
        home.combine.addFilesDialog()
    }

    // MARK: Home quick actions

    /// Home › Split PDF: choose a PDF, then the Split dialog.
    func splitFromHome() {
        openThen(message: String(localized: "Choose a PDF to split"), prompt: String(localized: "Split")) { $0.run("page.split") }
    }

    /// Home › Compress PDF: choose a PDF, then Reduce file size.
    func compressFromHome() {
        openThen(message: String(localized: "Choose a PDF to compress"), prompt: String(localized: "Compress")) { $0.run("optimize.reduce") }
    }

    /// Home › Sign PDF: choose a PDF, then place a signature.
    func signFromHome() {
        openThen(message: String(localized: "Choose a PDF to sign"), prompt: String(localized: "Sign")) { $0.startSigning() }
    }

    /// PDFs dropped on a Home quick action card: the first one opens and goes to the tool.
    func dropOnQuickAction(_ urls: [URL], _ action: @escaping @MainActor (AppModel) -> Void) {
        guard let first = urls.first else { return }
        open(url: first, then: action)
    }

    /// E-Sign mode with the signature tool chosen. Without a saved signature, the signature pad
    /// opens first.
    func startSigning() {
        switchMode(.sign)
        run("sign.fill.signature")
    }

    /// Close the Combine files tab and forget its list.
    func closeCombineTab() {
        home.combine.clear()
        showingCombine = false
        combineOpen = false
    }
}
