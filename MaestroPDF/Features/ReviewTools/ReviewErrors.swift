import Foundation

extension Error {
    /// The engine's own sentence for a bridge error (its generated `localizedDescription` is the
    /// Swift enum's debug text), else the system description.
    var reviewMessage: String {
        guard let e = self as? BridgeError else { return localizedDescription }
        switch e {
        case .Open(let message), .Edit(let message), .Io(let message):
            guard let first = message.first else { return message }
            return first.uppercased() + message.dropFirst()
        case .PasswordRequired: return String(localized: "This document needs a password.")
        case .WrongPassword: return String(localized: "The password is not correct.")
        case .NoDocument: return String(localized: "That document is no longer open.")
        case .Internal: return String(localized: "The engine stopped responding.")
        }
    }
}

extension AppModel {
    /// `applyEdit` with the engine's sentence when it fails.
    func applyReviewEdit(_ tab: DocumentTab, _ result: () throws -> DocumentSummary) {
        do {
            tab.update(try result())
            refreshCommands()
        } catch {
            errorMessage = error.reviewMessage
        }
    }
}
