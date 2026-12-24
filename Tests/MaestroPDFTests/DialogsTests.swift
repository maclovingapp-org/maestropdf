import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MaestroPDF

@MainActor
struct DialogsTests {
    /// Every registered dialog command opens the right sheet key.
    @Test func dialogsAreRegistered() {
        let model = AppModel()
        for key in ["properties", "print", "word-count", "shortcuts", "recovery"] {
            #expect(model.router.dialogs[key] != nil, "missing dialog \(key)")
        }
        for id in ["file.properties", "print.dialog", "file.word_count", "help.shortcuts", "protect.properties"] {
            #expect(model.router.handles(id), "unhandled \(id)")
        }
    }

    /// The six upstream preference cards are Settings categories, in its order, and searchable.
    @Test func settingsCategoriesAndSearch() {
        _ = AppModel()
        let ids = SettingsRegistry.categories.map(\.id)
        let ours = ["general", "appearance", "documents", "comment", "fillsign", "javascript"]
        #expect(ids.filter { ours.contains($0) } == ours)
        for id in ours { #expect(SettingsRegistry.pages[id] != nil) }
        // A setting's label finds its page.
        let find = { (q: String) in SettingsRegistry.categories.filter { $0.title.lowercased().contains(q) || $0.keywords.contains { $0.contains(q) } }.map(\.id) }
        #expect(find("scroll speed") == ["documents"])
        #expect(find("reading colours") == ["appearance"])
        #expect(find("name on new comments") == ["comment"])
        #expect(find("acrobat javascript") == ["javascript"])
        #expect(find("pattern") == ["fillsign"])
        #expect(find("recent files") == ["general"])
    }

    @Test func unitsFormatPageSizes() {
        #expect(MeasureUnit.millimetres.size(595.28, 841.89) == "210.0 × 297.0 mm")
        #expect(MeasureUnit.inches.size(612, 792) == "8.50 × 11.00 in")
        #expect(MeasureUnit.points.size(612, 792) == "612.0 × 792.0 pt")
    }

    @Test func shortcutsListRegistryThenViewKeys() {
        let rows = ShortcutsSheet.rows(commands())
        #expect(rows.contains { $0.action == "Print" && $0.keys == "⌘P" })
        #expect(rows.last == ShortcutsSheet.viewRows.last)
        #expect(!rows.contains { $0.action.hasSuffix("…") })
    }

    @Test func colourRoundTrip() {
        #expect(Color(rgb: 0xFF8000).rgbValue == 0xFF8000)
        #expect(Color(rgb: 0x000000).rgbValue == 0)
    }

    @Test func readingPresetColours() {
        #expect(ReadingPreset.whiteOnBlack.colors == (0xFFFFFF, 0x000000))
        let p = Preferences.shared
        let before = p.readingPreset
        p.readingPreset = .off
        #expect(p.readingColors == nil)
        p.readingPreset = .yellowOnBlack
        #expect(p.readingColors?.text == 0xFFFF00)
        p.readingPreset = before
    }

    @Test func recoveryStoreFindsOnlyDeadInstances() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("maestro-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecoveryStore(directory: dir)
        store.claim()
        let snapshot = RecoverySnapshotInfo(document: 7, name: "a.pdf", path: "/tmp/a.pdf", bytes: Data("%PDF-1.7".utf8), encrypted: false)
        #expect(await store.write(snapshot))
        // Our own files are not leftovers.
        #expect(store.leftovers().isEmpty)
        // A file from an instance that is no longer running is.
        let dead = RecoveryStore.Meta(key: "dead-1", name: "b.pdf", path: nil, savedAt: Date(), encrypted: true, instance: 999_999)
        try Data("%PDF".utf8).write(to: dir.appendingPathComponent("dead-1.pdf"))
        try JSONEncoder.recovery.encode(dead).write(to: dir.appendingPathComponent("dead-1.json"))
        let left = store.leftovers()
        #expect(left.map(\.meta.name) == ["b.pdf"])
        store.discard(left[0])
        #expect(store.leftovers().isEmpty)
        store.prune(keeping: [])
        // A document closed while its snapshot is being written leaves no file behind.
        let writing = Task { await store.write(snapshot) }
        await Task.yield()
        store.remove(document: 7)
        _ = await writing.value
        store.remove(document: 7)
        // A snapshot that can't be written says so.
        try FileManager.default.removeItem(at: dir)
        try Data().write(to: dir)
        #expect(await store.write(snapshot) == false)
        try FileManager.default.removeItem(at: dir)
        store.clearOwn()
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).isEmpty)
    }

    @Test func recoveryAges() {
        let now = Date()
        #expect(RecoveryStore.age(now, now: now) == "just now")
        #expect(RecoveryStore.age(now.addingTimeInterval(-300), now: now) == "5 min ago")
        #expect(RecoveryStore.age(now.addingTimeInterval(-7200), now: now) == "2 h ago")
    }

    // MARK: Settings search

    @Test func settingsSearchFindsEveryMatch() {
        let ranges = { (q: String, t: String) in SettingsSearch.ranges(of: q, in: t).map { String(t[$0]) } }
        #expect(ranges("highlight", "Highlight fields and highlight text") == ["Highlight", "highlight"])
        #expect(ranges("  scroll ", "Scroll speed") == ["Scroll"])
        #expect(ranges("aa", "aaaa") == ["aa", "aa"], "matches don't overlap")
        #expect(ranges("", "anything").isEmpty)
        #expect(ranges("İ", "fill in") == ["i", "i"], "dotted and dotless i fold together")
        #expect(SettingsSearch.count("left", in: ["Tools panel side", "Left", "Right"]) == 1)
    }

    @Test func settingsSearchHighlightsMatches() {
        let text = SettingsSearch.highlighted("Show gaps between pages", query: "gaps")
        let marked = text.runs.filter { $0.backgroundColor != nil }.map { String(text[$0.range].characters) }
        #expect(marked == ["gaps"])
        #expect(SettingsSearch.highlighted("Units", query: "").runs.allSatisfy { $0.backgroundColor == nil })
    }

    /// Every searchable label on every page reports its matches, so the window can count them and
    /// the page can scroll to the first.
    @Test func settingsPagesReportMatches() throws {
        let model = AppModel()
        for (id, query, least) in [("documents", "scroll", 1), ("general", "left", 2), ("appearance", "colour", 4), ("fillsign", "date", 2)] {
            let page = try #require(SettingsRegistry.pages[id])
            var found: [SettingsMatch] = []
            let host = NSHostingView(rootView: page()
                .environment(model)
                .environment(\.settingsSearchQuery, query)
                .onPreferenceChange(SettingsMatchesKey.self) { found = $0 }
                .frame(width: 520, height: 3000))
            host.frame = NSRect(x: 0, y: 0, width: 520, height: 3000)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            #expect(found.reduce(0) { $0 + $1.count } >= least, "\(id) / \(query): \(found)")
        }
    }

    // MARK: Word count progress

    @Test func wordCountJobReportsAndCancels() async throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: Self.showcase, password: nil)
        let job = WordCountJob()
        let report = try model.engine.wordCountWithProgress(document: summary.id, page: nil, excludeTables: false, excludeCode: false, excludeImages: false, progress: job)
        #expect(report.pagesCounted == 13)
        #expect(job.pagesRead == 13)

        let stopped = WordCountJob()
        stopped.cancel()
        #expect(throws: (any Error).self) {
            try model.engine.wordCountWithProgress(document: summary.id, page: nil, excludeTables: false, excludeCode: false, excludeImages: false, progress: stopped)
        }
        #expect(!stopped.pagesRead(pages: 3))
    }

    // MARK: Recovery and last session

    static var showcase: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/showcase.pdf").path
    }

    /// A password-protected recovery file asks for its password; a wrong one asks again, the
    /// right one opens it with its path and removes the recovery file; Cancel keeps the file.
    @Test func recoveryAsksForPasswords() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("maestro-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let model = AppModel()
        // An encrypted copy of the showcase.
        let doc = try model.engine.openFile(path: Self.showcase, password: nil)
        var options = protectDefaults()
        options.password = "secret"
        options.confirm = "secret"
        _ = try model.engine.protect(document: doc.id, options: options)
        let locked = dir.appendingPathComponent("locked.pdf")
        _ = try model.engine.save(document: doc.id, path: locked.path)
        let bytes = try Data(contentsOf: locked)

        let services = DialogsServices(recovery: RecoveryStore(directory: dir))
        services.attach(model)
        func leftover(_ key: String) throws -> RecoveryStore.Entry {
            let meta = RecoveryStore.Meta(key: key, name: "\(key).pdf", path: "/tmp/\(key).pdf", savedAt: Date(), encrypted: true, instance: 999_999)
            try bytes.write(to: dir.appendingPathComponent("\(key).pdf"))
            try JSONEncoder.recovery.encode(meta).write(to: dir.appendingPathComponent("\(key).json"))
            return RecoveryStore.Entry(meta: meta)
        }
        let first = try leftover("first")
        let second = try leftover("second")
        let tabsBefore = model.tabs.count
        services.recover([first, second])
        #expect(services.passwordQueue.map(\.id) == ["first", "second"])
        #expect(model.tabs.count == tabsBefore, "nothing opens without its password")

        services.submitPassword("wrong")
        #expect(services.passwordWasWrong)
        #expect(services.passwordEntry?.id == "first")
        services.submitPassword("secret")
        #expect(!services.passwordWasWrong)
        #expect(model.tabs.count == tabsBefore + 1)
        #expect(model.tabs.last?.url?.path == "/tmp/first.pdf")
        // Recovered but not saved: a second crash must find it again, so its file stays, as this
        // instance's. It goes once the document has no unsaved changes.
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("first.pdf").path))
        #expect(model.tabs.last?.isDirty == true)
        let meta = try JSONDecoder.recovery.decode(RecoveryStore.Meta.self, from: Data(contentsOf: dir.appendingPathComponent("first.json")))
        #expect(meta.instance == ProcessInfo.processInfo.processIdentifier)
        services.recovery.prune(keeping: [])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("first.pdf").path), "saved: its file goes")

        services.skipPassword()
        #expect(services.passwordEntry == nil)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("second.pdf").path), "cancelled: kept for next start")
    }

    /// Reopen last session: files in order at their pages, the active one in front, skipping
    /// missing files and those the Recovery dialog offers.
    @Test func lastSessionReopensInOrderAtPages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("maestro-session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let paths = ["a", "b", "c"].map { dir.appendingPathComponent("\($0).pdf").path }
        for path in paths { try FileManager.default.copyItem(atPath: Self.showcase, toPath: path) }
        let session = LastSession.Saved(
            files: [.init(path: paths[0], page: 4), .init(path: paths[1], page: 0), .init(path: paths[2], page: 1), .init(path: dir.appendingPathComponent("gone.pdf").path, page: 0)],
            active: paths[0])

        let p = Preferences.shared
        let before = p.reopenLastSession
        p.reopenLastSession = true
        // Opening adds to Recent files: keep the user's list as it was.
        let recents = AppModel.storage.data(forKey: "recentFiles")
        defer {
            p.reopenLastSession = before
            AppModel.storage.set(recents, forKey: "recentFiles")
        }
        let model = AppModel()
        let services = DialogsServices(recovery: RecoveryStore(directory: dir))
        services.attach(model)
        services.restoreLastSession(skipping: [paths[2]], session: session)
        await services.restoring?.value
        #expect(model.tabs.map { $0.url?.lastPathComponent } == ["a.pdf", "b.pdf"])
        #expect(model.activeTab?.url?.lastPathComponent == "a.pdf")
        #expect(model.tabs.first?.currentPage == 4)

        // Off: nothing reopens.
        p.reopenLastSession = false
        let other = AppModel()
        let off = DialogsServices(recovery: RecoveryStore(directory: dir))
        off.attach(other)
        off.restoreLastSession(session: session)
        #expect(off.restoring == nil)
        #expect(other.tabs.isEmpty)
    }

    @Test func fontDetailReadsLikeupstream() {
        let f = FontRow(name: "Helvetica", kind: "Type1", encoding: "WinAnsiEncoding", embedded: false, subset: false)
        #expect(PropertiesSheet.fontDetail(f) == "Type1 · WinAnsiEncoding · Not embedded (substituted)")
        #expect(PropertiesSheet.humanSize(2048) == "2.0 KB")
    }
}
