import AppKit
import CoreTransferable
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// The open document for the Share menu (Mail, Messages, AirDrop…). The file is written only
/// when a service is chosen, from the document as it is now (unsaved changes included), into a
/// private temporary folder under its own name.
struct SharedDocument: Transferable {
    let engine: Engine
    let id: UInt64
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .pdf) { document in
            let bytes = try document.engine.documentBytes(document: document.id)
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("Shared", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(SharedDocument.fileName(document.name))
            try Data(bytes).write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }

    /// The tab's name as a PDF file name.
    static func fileName(_ name: String) -> String {
        let base = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = trimmed.isEmpty ? String(localized: "Document") : trimmed
        return safe.lowercased().hasSuffix(".pdf") ? safe : safe + ".pdf"
    }
}

/// File › Email…: the document as it is now, in a new Mail message. A file too large for most
/// mail services asks first and offers Compress (owner request, 2026-11-21).
@MainActor
enum EmailDocument {
    /// Most mail services refuse attachments above about 20–25 MB.
    static let warnBytes = 20 * 1024 * 1024

    static func run(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        do {
            let bytes = try model.engine.documentBytes(document: tab.id)
            if bytes.count >= warnBytes {
                let alert = NSAlert()
                alert.messageText = String(localized: "“\(tab.title)” is \(ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file))")
                alert.informativeText = String(localized: "Many email services refuse attachments over 20 MB. A reduced copy is usually much smaller.")
                alert.addButton(withTitle: String(localized: "Reduce File Size…"))
                alert.addButton(withTitle: String(localized: "Email Anyway"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                switch alert.runModal() {
                case .alertFirstButtonReturn: return model.run("optimize.reduce")
                case .alertSecondButtonReturn: break
                default: return
                }
            }
            let url = try write(Data(bytes), name: tab.title)
            guard let mail = NSSharingService(named: .composeEmail), mail.canPerform(withItems: [url]) else {
                model.toast(String(localized: "Set up an email account in Mail to send PDFs from here."))
                return
            }
            mail.subject = (tab.title as NSString).deletingPathExtension
            mail.perform(withItems: [url])
        } catch {
            model.errorMessage = error.userMessage
        }
    }

    /// Write `data` into a private temporary folder under the document's name.
    static func write(_ data: Data, name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Shared", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(SharedDocument.fileName(name))
        try data.write(to: url, options: .atomic)
        return url
    }
}
