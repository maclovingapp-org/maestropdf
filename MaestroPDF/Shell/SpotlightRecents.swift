import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

/// Recent files in Spotlight: searching a recent file's name lists it under Maestro PDF, and
/// choosing it opens it here (owner request, 2026-11-21). The index follows the Recent list.
enum SpotlightRecents {
    static let domain = "com.macloving.maestropdf.recent"

    static func items(_ files: [RecentFile]) -> [CSSearchableItem] {
        files.map { file in
            let attributes = CSSearchableItemAttributeSet(contentType: .pdf)
            attributes.title = file.name
            attributes.displayName = file.name
            attributes.contentURL = URL(fileURLWithPath: file.path)
            attributes.contentDescription = String(localized: "Recent in Maestro PDF · \(file.path)")
            return CSSearchableItem(uniqueIdentifier: file.path, domainIdentifier: domain, attributeSet: attributes)
        }
    }

    /// Replace the indexed recent files with `files`. Never runs under unit tests.
    static func update(_ files: [RecentFile]) {
        guard !AppModel.isTesting else { return }
        let items = items(files)
        let index = CSSearchableIndex.default()
        index.deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in
            guard !items.isEmpty else { return }
            index.indexSearchableItems(items) { _ in }
        }
    }

    /// The file a Spotlight result stands for (its identifier is the path).
    static func path(from activity: NSUserActivity) -> String? {
        guard activity.activityType == CSSearchableItemActionType else { return nil }
        return activity.userInfo?[CSSearchableItemActivityIdentifier] as? String
    }
}
