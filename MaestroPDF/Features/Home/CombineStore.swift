import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// How the files are shown: a thumbnail of each (the default) or the table (kept in settings).
enum CombineViewMode: String {
    case grid, list
}

/// The Combine files page's state. The list itself (order, ranges, undo, locks) lives in the
/// engine's `CombineList`; this keeps what the page shows and forwards the user's actions.
@MainActor
@Observable
final class CombineStore {
    @ObservationIgnored let list = CombineList()
    @ObservationIgnored weak var model: AppModel?

    /// The list as last read from the engine.
    private(set) var state: CombineState?
    var viewMode: CombineViewMode = CombineViewMode(rawValue: AppModel.storage.string(forKey: "combineView") ?? "") ?? .grid {
        didSet { AppModel.storage.set(viewMode.rawValue, forKey: "combineView") }
    }
    /// The grid's card size (1.0 = the usual), 0.6...5.0.
    var zoom: Double = {
        let v = AppModel.storage.double(forKey: "combineZoom")
        return v == 0 ? 1 : min(max(v, CombineStore.zoomRange.lowerBound), CombineStore.zoomRange.upperBound)
    }() {
        didSet { AppModel.storage.set(zoom, forKey: "combineZoom") }
    }
    /// A file shown large: its id and the place among the pages it adds.
    var preview: (id: UInt64, at: Int)?
    /// Unlock…'s password prompt, for these files, and what it opened from.
    var unlocking: [UInt64]?
    var unlockAnchor: UnlockAnchor = .toolbar
    /// "Leave out files that can't be read?"
    var confirmSkip = false
    var leftOut: [LeftOutFile] = []
    let thumbnails = CombineThumbnails()

    nonisolated static let zoomRange: ClosedRange<Double> = 0.6...5.0
    nonisolated static let zoomSteps: [Double] = [0.6, 0.8, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 4.0, 5.0]

    nonisolated static func zoomStep(_ zoom: Double, larger: Bool) -> Double {
        let next = larger ? zoomSteps.first { $0 > zoom + 0.001 } : zoomSteps.last { $0 < zoom - 0.001 }
        return next ?? (larger ? zoomRange.upperBound : zoomRange.lowerBound)
    }

    var rows: [CombineRow] { state?.rows ?? [] }
    var isEmpty: Bool { rows.isEmpty }

    func bind(_ model: AppModel) {
        self.model = model
        thumbnails.list = list
        if state == nil { refresh() }
    }

    /// Read the list again from the engine.
    func refresh() {
        guard let model else { return }
        do {
            state = try list.state(engine: model.engine)
            // Renders of files no longer in the list go (undo re-renders them if they return).
            thumbnails.keep(groups: Set(rows.map(\.group)))
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    /// Run a change to the list, then show the result.
    func perform(_ change: () throws -> Void) {
        do { try change() } catch { model?.errorMessage = error.localizedDescription }
        refresh()
    }

    private func show(_ toasts: [String]) {
        toasts.filter { !$0.isEmpty }.forEach { model?.toast($0) }
    }

    func clear() {
        perform { try list.clear() }
        preview = nil
        unlocking = nil
        confirmSkip = false
        thumbnails.clear()
    }

    // MARK: Adding

    /// Add files (paths) and show the tab.
    func add(paths: [String]) {
        guard let model, !paths.isEmpty else { model?.openCombineTab(); return }
        do { show(try list.addPaths(engine: model.engine, paths: paths)) } catch { model.errorMessage = error.localizedDescription }
        refresh()
        model.openCombineTab()
    }

    /// Add dropped files: folders add what they hold (and their subfolders).
    func add(urls: [URL]) {
        var files: [String] = []
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                add(folder: url.path, recursive: true)
            } else {
                files.append(url.path)
            }
        }
        if !files.isEmpty { add(paths: files) }
    }

    func add(folder: String, recursive: Bool) {
        guard let model else { return }
        do { show(try list.addFolder(engine: model.engine, folder: folder, recursive: recursive)) } catch { model.errorMessage = error.localizedDescription }
        refresh()
        model.openCombineTab()
    }

    /// "Add files…": PDFs, images and text files.
    func addFilesDialog() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Self.combinableTypes
        panel.message = String(localized: "Add files to merge")
        guard panel.runModal() == .OK else { return }
        add(paths: panel.urls.map(\.path))
    }

    func addFolderDialog(recursive: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = recursive ? String(localized: "Add folder and subfolders") : String(localized: "Add folder")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        add(folder: url.path, recursive: recursive)
    }

    func addOpenDocuments(_ ids: [UInt64]) {
        guard let model else { return }
        do { show(try list.addOpenDocuments(engine: model.engine, documents: ids)) } catch { model.errorMessage = error.localizedDescription }
        refresh()
    }

    /// PDFs, images and text files, by extension (any case).
    static var combinableTypes: [UTType] {
        (["pdf"] + convertibleExtensions()).compactMap { UTType(filenameExtension: $0) }
    }

    // MARK: Actions

    func undo() { perform { try list.undo() } }
    func redo() { perform { try list.redo() } }
    func moveSelection(up: Bool) { perform { try list.moveSelection(up: up) } }
    func removeSelected() { perform { try list.removeSelected() } }
    func remove(file id: UInt64) { perform { try list.removeFile(id: id) } }
    func remove(page id: UInt64, nth: UInt32) { perform { try list.removePage(id: id, nth: nth) } }
    func select(_ ids: Set<UInt64>) {
        let ordered = rows.map(\.id).filter { ids.contains($0) }
        perform { try list.setSelection(ids: ordered) }
    }
    func click(index: Int, modifiers: NSEvent.ModifierFlags) {
        perform { try list.click(index: UInt32(index), shift: modifiers.contains(.shift), command: modifiers.contains(.command)) }
    }
    func clickPage(id: UInt64, nth: UInt32, modifiers: NSEvent.ModifierFlags) {
        perform { try list.clickPage(id: id, nth: nth, shift: modifiers.contains(.shift), command: modifiers.contains(.command)) }
    }
    func selectAll() { perform { try list.selectAll() } }
    func step(down: Bool, by: Int, extend: Bool) { perform { try list.step(down: down, by: UInt32(max(by, 1)), extend: extend) } }
    func sort(_ key: CombineSortKey, ascending: Bool) { perform { try list.sort(key: key, ascending: ascending) } }
    func dropFiles(_ id: UInt64, revision: UInt64, gap: UInt32) { perform { try list.dropAt(file: id, revision: revision, gap: gap) } }
    func dropPage(_ id: UInt64, nth: UInt32, revision: UInt64, gap: UInt32) { perform { try list.movePages(id: id, nth: nth, revision: revision, gap: gap) } }
    func expand(_ id: UInt64, _ on: Bool) { perform { try list.expand(id: id, on: on) } }
    func expandAll(_ on: Bool) { perform { try list.expandAll(on: on) } }
    func beginRangeEdit(_ id: UInt64) { perform { try list.beginRangeEdit(id: id) } }
    func endRangeEdit() { perform { try list.endRangeEdit() } }
    func setRange(_ id: UInt64, _ range: String) { perform { try list.setRange(id: id, range: range) } }

    /// Unlock… on file `id` (and the rest of the selection, if it is selected), or on the selected
    /// locked files.
    func askPassword(for id: UInt64?, from anchor: UnlockAnchor? = nil) {
        guard let targets = try? list.unlockTargets(id: id), !targets.isEmpty else { refresh(); return }
        refresh()
        unlockAnchor = anchor ?? id.map { .row($0) } ?? .toolbar
        unlocking = targets
    }

    /// Whether Unlock…'s prompt shows under `anchor`.
    func unlockBinding(_ anchor: UnlockAnchor) -> Binding<Bool> {
        Binding(get: { [weak self] in self?.unlocking != nil && self?.unlockAnchor == anchor },
                set: { [weak self] on in if !on, self?.unlockAnchor == anchor { self?.unlocking = nil } })
    }

    /// Try `password`; `false` when it opened none of the files.
    func unlock(_ ids: [UInt64], password: String) -> Bool {
        do {
            guard let message = try list.unlock(ids: ids, password: password) else { return false }
            show([message])
            refresh()
            return true
        } catch {
            model?.errorMessage = error.localizedDescription
            return false
        }
    }

    /// Show the file the selection is on large (Space).
    func previewSelected() {
        guard let row = rows.first(where: { $0.selected && $0.previewable }) else { return }
        preview = (row.id, 0)
    }

    // MARK: Combining

    /// Combine: asks before leaving out files that can't be read.
    func requestCombine() {
        guard state?.blocker == nil else { return }
        leftOut = (try? list.unreadableFiles()) ?? []
        if leftOut.isEmpty { combine() } else { confirmSkip = true }
    }

    func combine() {
        guard let model else { return }
        do {
            let result = try list.combine(engine: model.engine)
            thumbnails.clear()
            preview = nil
            refresh()
            model.showingCombine = false
            model.adoptCreated(result.document)
            model.toast(String(localized: "Merged \(result.files) files into “\(result.document.name)”"), kind: .status, actions: [
                Toast.Action(title: String(localized: "Save…")) { model.run("file.save_as") },
            ])
        } catch {
            refresh()
            model.toast(error.localizedDescription)
        }
    }
}

/// Where Unlock…'s password prompt points from (upstream anchors it under the link or button).
enum UnlockAnchor: Equatable {
    case toolbar
    /// A list row's Unlock… link, or its context menu.
    case row(UInt64)
    /// A grid card's context menu.
    case card(UInt64)
}

/// Grid thumbnails, rendered by the engine off the main thread, three at a time at most.
@MainActor
@Observable
final class CombineThumbnails {
    @ObservationIgnored weak var list: CombineList?
    private(set) var images: [String: CGImage] = [:]
    private(set) var failures: [String: String] = [:]
    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private var queue: [(key: String, id: UInt64, page: UInt32, side: UInt32)] = []
    @ObservationIgnored private var running = 0
    @ObservationIgnored private let maxRunning = 3

    static func key(group: UInt64, page: UInt32, side: UInt32) -> String { "\(group)-\(page)-\(side)" }

    /// The thumbnail if it is ready; otherwise asks for it.
    func image(id: UInt64, group: UInt64, page: UInt32, side: UInt32) -> CGImage? {
        let key = Self.key(group: group, page: page, side: side)
        if let image = images[key] { return image }
        if failures[key] == nil, !pending.contains(key) {
            pending.insert(key)
            queue.append((key, id, page, side))
            pump()
        }
        // A smaller or larger render of the same page stands in meanwhile.
        return images.first { $0.key.hasPrefix("\(group)-\(page)-") }?.value
    }

    func failure(group: UInt64, page: UInt32, side: UInt32) -> String? {
        failures[Self.key(group: group, page: page, side: side)]
    }

    /// Drop renders of files (by group) that are no longer listed.
    func keep(groups: Set<UInt64>) {
        let gone: (String) -> Bool = { key in
            guard let group = key.split(separator: "-").first.flatMap({ UInt64($0) }) else { return true }
            return !groups.contains(group)
        }
        if images.keys.contains(where: gone) { images = images.filter { !gone($0.key) } }
        if failures.keys.contains(where: gone) { failures = failures.filter { !gone($0.key) } }
        queue.removeAll { gone($0.key) }
    }

    var cachedCount: Int { images.count + failures.count }

    func clear() {
        images.removeAll()
        failures.removeAll()
        pending.removeAll()
        queue.removeAll()
    }

    private func pump() {
        while running < maxRunning, !queue.isEmpty {
            let job = queue.removeLast() // the newest ask is the one in view
            guard let list else { return }
            running += 1
            Task {
                let result = await Task.detached { () -> Result<RenderedImage?, Error> in
                    do { return .success(try list.thumbnail(id: job.id, page: job.page, maxSide: job.side)) } catch { return .failure(error) }
                }.value
                running -= 1
                pending.remove(job.key)
                switch result {
                case .success(let rendered?):
                    if let error = rendered.error {
                        failures[job.key] = error
                    } else if let image = PageRenderer.makeImage(rendered) {
                        images[job.key] = image
                        trim()
                    }
                case .success(nil): break
                case .failure(let error): failures[job.key] = error.localizedDescription
                }
                pump()
            }
        }
    }

    /// Keep the cache to a reasonable size.
    private func trim() {
        guard images.count > 400 else { return }
        for key in images.keys.prefix(images.count - 300) { images[key] = nil }
    }
}
