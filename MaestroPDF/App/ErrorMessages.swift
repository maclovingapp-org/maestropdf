import Foundation

extension Error {
    /// The message to show people: the engine's own English text for bridge errors, the system's
    /// description otherwise (never a Swift enum dump).
    var userMessage: String {
        if let bridge = self as? BridgeError {
            switch bridge {
            case .Open(let message), .Edit(let message), .Io(let message): return message.sentenceCased
            case .PasswordRequired: return String(localized: "This document needs a password.")
            case .WrongPassword: return String(localized: "The password is not correct.")
            case .NoDocument: return String(localized: "That document is no longer open.")
            case .Internal: return String(localized: "The engine stopped responding.")
            }
        }
        return localizedDescription
    }
}

private extension String {
    /// Engine messages start lower-case ("page 1 cannot…"); a toast shows a sentence.
    var sentenceCased: String {
        guard let first = first, first.isLowercase else { return self }
        return first.uppercased() + dropFirst()
    }
}
