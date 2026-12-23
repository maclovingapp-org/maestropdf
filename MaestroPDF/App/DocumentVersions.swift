import AppKit
import SwiftUI

/// Version history through macOS's own version store: each save is recorded, and File ›
/// Revert To lists the earlier versions; one opens in a new tab, the file itself untouched.
@MainActor
enum DocumentVersions {
    /// Record the file as just saved. Volumes without a version store (some network or
    /// external drives) simply keep no history.
    static func record(_ url: URL) {
        _ = try? NSFileVersion.addOfItem(at: url, withContentsOf: url, options: [])
    }

    /// Earlier versions, newest first (at most `limit`).
    static func versions(of url: URL, limit: Int = 20) -> [NSFileVersion] {
        let others = NSFileVersion.otherVersionsOfItem(at: url) ?? []
        return Array(others.sorted { ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast) }.prefix(limit))
    }

    /// Open `version` in a new tab, named after the file and the version's date.
    static func open(_ version: NSFileVersion, of url: URL, model: AppModel) {
        guard let data = try? Data(contentsOf: version.url) else {
            model.toast(String(localized: "That version can’t be read any more."))
            return
        }
        let date = version.modificationDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        let stem = url.deletingPathExtension().lastPathComponent
        model.openNew(name: "\(stem) (\(date)).pdf", bytes: data)
    }
}

/// File › Revert To: the active document's earlier versions.
struct RevertToMenu: View {
    let model: AppModel

    var body: some View {
        let url = model.activeTab?.url
        let versions = url.map { DocumentVersions.versions(of: $0) } ?? []
        Menu("Revert To") {
            if let url, !versions.isEmpty {
                ForEach(versions, id: \.url) { version in
                    Button(version.modificationDate?.formatted(date: .abbreviated, time: .shortened) ?? version.localizedName ?? "") {
                        DocumentVersions.open(version, of: url, model: model)
                    }
                }
            } else {
                Text("No Earlier Versions")
            }
        }
        .disabled(url == nil)
    }
}
