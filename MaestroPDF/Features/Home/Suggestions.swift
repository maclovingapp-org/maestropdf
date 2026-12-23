import AppKit
import Observation
import SwiftUI

/// Small, timely suggestions in the document's notice bar (owner request, 2026-11-21):
/// - a large file: offer Reduce File Size;
/// - redactions just applied: offer Sanitize Document, since hidden data can stay behind;
/// - a file opened with its password: offer to remove the password from this copy;
/// - a signature placed with Fill & Sign: offer to flatten it before sending.
/// Each shows once per document and can be dismissed.
@MainActor
@Observable
final class Suggestions {
    static let shared = Suggestions()

    /// Files at or above this size get the Compress suggestion.
    static let largeFileBytes: UInt64 = 20 * 1024 * 1024

    /// Documents that just had redactions applied.
    var redacted: Set<UInt64> = []
    /// Documents signed with Fill & Sign in this session.
    var signed: Set<UInt64> = []
    /// Documents opened by typing their password.
    var unlockedWithPassword: Set<UInt64> = []
    /// "<kind>:<document>" for suggestions the user closed.
    var dismissed: Set<String> = []

    func isDismissed(_ kind: String, _ tab: DocumentTab) -> Bool { dismissed.contains("\(kind):\(tab.id)") }
    func dismiss(_ kind: String, _ tab: DocumentTab) { dismissed.insert("\(kind):\(tab.id)") }

    func forget(_ document: UInt64) {
        redacted.remove(document)
        signed.remove(document)
        unlockedWithPassword.remove(document)
        dismissed = dismissed.filter { !$0.hasSuffix(":\(document)") }
    }

    /// Whether `tab` is large enough to suggest compressing.
    static func isLarge(_ tab: DocumentTab) -> Bool { tab.summary.fileSize >= largeFileBytes }

    static func register() {
        NoticeRegistry.add("suggest-sanitize", priority: 15) { model, tab in
            let s = Suggestions.shared
            guard s.redacted.contains(tab.id), !s.isDismissed("sanitize", tab) else { return nil }
            return AnyView(NoticeBar(symbol: Symbols.name(for: "sparkles"),
                                     message: String(localized: "Redactions applied. Hidden data such as metadata, comments and attachments can still be in the file."),
                                     onDismiss: { s.dismiss("sanitize", tab) }) {
                PillButton(title: String(localized: "Sanitize document…"), isPrimary: true) {
                    s.dismiss("sanitize", tab)
                    model.run("redact.sanitize")
                }
            })
        }
        NoticeRegistry.add("suggest-flatten", priority: 18) { model, tab in
            let s = Suggestions.shared
            guard s.signed.contains(tab.id), tab.summary.annotationCount > 0, !s.isDismissed("flatten", tab) else { return nil }
            return AnyView(NoticeBar(symbol: Symbols.name(for: "signature"),
                                     message: String(localized: "Signed. Before you send it, flatten the page so the signature and filled-in text can’t be moved or removed."),
                                     onDismiss: { s.dismiss("flatten", tab) }) {
                PillButton(title: String(localized: "Flatten comments"), isPrimary: true) {
                    s.dismiss("flatten", tab)
                    model.run("comment.flatten")
                }
            })
        }
        NoticeRegistry.add("suggest-remove-password", priority: 55) { model, tab in
            let s = Suggestions.shared
            guard s.unlockedWithPassword.contains(tab.id), !s.isDismissed("password", tab) else { return nil }
            return AnyView(NoticeBar(symbol: Symbols.name(for: "lock-open"),
                                     message: String(localized: "This PDF needs a password to open."),
                                     onDismiss: { s.dismiss("password", tab) }) {
                PillButton(title: String(localized: "Remove password…")) {
                    s.dismiss("password", tab)
                    model.run("protect.remove")
                }
                .help(String(localized: "Remove the password when you next save"))
            })
        }
        NoticeRegistry.add("suggest-compress", priority: 85) { model, tab in
            let s = Suggestions.shared
            guard isLarge(tab), !s.isDismissed("compress", tab) else { return nil }
            let size = ByteCountFormatter.file(tab.summary.fileSize)
            return AnyView(NoticeBar(symbol: Symbols.name(for: "file-down"),
                                     message: String(localized: "This file is \(size). A smaller copy is easier to email and upload."),
                                     onDismiss: { s.dismiss("compress", tab) }) {
                PillButton(title: String(localized: "Reduce file size…")) {
                    s.dismiss("compress", tab)
                    model.run("optimize.reduce")
                }
            })
        }
    }
}
