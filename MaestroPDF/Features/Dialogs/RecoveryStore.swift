import Darwin
import Foundation

/// Crash recovery files (upstream `persist/recovery.rs`): `<key>.pdf` plus `<key>.json` in
/// Application Support/Maestro PDF/Recovery, written atomically every 60 s while a document has
/// unsaved changes. Each running instance holds `instance-<pid>.lock`; files of an instance that
/// is no longer running are the ones a crash left behind.
@MainActor
final class RecoveryStore {
    struct Meta: Codable, Equatable, Sendable {
        var key: String
        var name: String
        var path: String?
        var savedAt: Date
        var encrypted: Bool
        var instance: Int32
    }

    struct Entry: Identifiable, Equatable {
        let meta: Meta
        var id: String { meta.key }
    }

    let directory: URL
    private let pid = ProcessInfo.processInfo.processIdentifier
    /// Recovery keys this instance wrote, by document.
    private var own: [UInt64: String] = [:]

    init(directory: URL? = nil) {
        let base = AppModel.applicationSupport
        self.directory = directory ?? base.appendingPathComponent("Maestro PDF/Recovery", isDirectory: true)
    }

    private var lockURL: URL { directory.appendingPathComponent("instance-\(pid).lock") }

    /// Mark this instance as running.
    func claim() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? Data("\(pid)".utf8).write(to: lockURL, options: .atomic)
    }

    private static func isRunning(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    /// Entries of instances that are no longer running, newest first.
    func leftovers() -> [Entry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        // Locks of instances that ended without a clean quit.
        for lock in files where lock.lastPathComponent.hasPrefix("instance-") && lock.pathExtension == "lock" {
            let pidText = lock.deletingPathExtension().lastPathComponent.dropFirst("instance-".count)
            if let other = Int32(pidText), other != pid, !Self.isRunning(other) { try? FileManager.default.removeItem(at: lock) }
        }
        return files.filter { $0.pathExtension == "json" }.compactMap { url -> Entry? in
            guard let data = try? Data(contentsOf: url), let meta = try? JSONDecoder.recovery.decode(Meta.self, from: data) else { return nil }
            guard meta.instance != pid, !Self.isRunning(meta.instance) else { return nil }
            guard FileManager.default.fileExists(atPath: pdfURL(meta.key).path) else { return nil }
            return Entry(meta: meta)
        }
        .sorted { $0.meta.savedAt > $1.meta.savedAt }
    }

    private func pdfURL(_ key: String) -> URL { directory.appendingPathComponent("\(key).pdf") }
    private func jsonURL(_ key: String) -> URL { directory.appendingPathComponent("\(key).json") }

    /// Write a snapshot away from the main thread (it is the size of the document). False when it
    /// couldn't be written, so the caller can ask for it again.
    @discardableResult
    func write(_ snapshot: RecoverySnapshotInfo) async -> Bool {
        claim()
        let document = snapshot.document
        let key = own[document] ?? "\(pid)-\(document)-\(UUID().uuidString.prefix(8))"
        own[document] = key
        let meta = Meta(key: key, name: snapshot.name, path: snapshot.path, savedAt: Date(), encrypted: snapshot.encrypted, instance: pid)
        let (pdf, json) = (pdfURL(key), jsonURL(key))
        let written = await Task.detached(priority: .utility) { () -> Bool in
            do {
                try snapshot.bytes.write(to: pdf, options: .atomic)
                try JSONEncoder.recovery.encode(meta).write(to: json, options: .atomic)
                return true
            } catch {
                return false
            }
        }.value
        // Saved or closed meanwhile: there is nothing left to recover.
        if own[document] != key {
            try? FileManager.default.removeItem(at: pdf)
            try? FileManager.default.removeItem(at: json)
        }
        return written
    }

    /// `entry` was recovered into `document`, which still has to be saved: its files stay, now as
    /// this instance's, until the document is saved or closed.
    func adopt(_ entry: Entry, as document: UInt64) {
        claim()
        var meta = entry.meta
        meta.instance = pid
        own[document] = meta.key
        try? JSONEncoder.recovery.encode(meta).write(to: jsonURL(meta.key), options: .atomic)
    }

    func bytes(of entry: Entry) -> Data? { try? Data(contentsOf: pdfURL(entry.meta.key)) }

    func discard(_ entry: Entry) {
        try? FileManager.default.removeItem(at: pdfURL(entry.meta.key))
        try? FileManager.default.removeItem(at: jsonURL(entry.meta.key))
    }

    /// A document was closed: its recovery file goes.
    func remove(document: UInt64) {
        guard let key = own.removeValue(forKey: document) else { return }
        try? FileManager.default.removeItem(at: pdfURL(key))
        try? FileManager.default.removeItem(at: jsonURL(key))
    }

    /// Keep recovery files only for documents that still have unsaved changes (saved ones go).
    func prune(keeping dirty: Set<UInt64>) {
        for document in own.keys where !dirty.contains(document) { remove(document: document) }
    }

    /// A clean quit: this instance's files and lock go.
    func clearOwn() {
        for document in Array(own.keys) { remove(document: document) }
        try? FileManager.default.removeItem(at: lockURL)
    }

    /// "just now" / "{n} min ago" / "{n} h ago".
    static func age(_ date: Date, now: Date = Date()) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return String(localized: "just now") }
        if minutes < 60 { return String(localized: "\(minutes) min ago") }
        return String(localized: "\(minutes / 60) h ago")
    }
}

extension JSONEncoder {
    static var recovery: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

extension JSONDecoder {
    static var recovery: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
