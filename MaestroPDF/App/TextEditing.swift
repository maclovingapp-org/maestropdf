import AppKit

/// Whether a text field is being edited in the key window, and routing of Undo/Redo to it.
@MainActor
enum TextEditing {
    static var editor: NSTextView? { NSApp.keyWindow?.firstResponder as? NSTextView }

    static var isEditing: Bool { editor != nil }

    /// Undo or redo in the field being edited. `false` when no field is being edited, so the
    /// caller undoes the document instead.
    static func handle(redo: Bool) -> Bool {
        guard let editor else { return false }
        if redo { editor.undoManager?.redo() } else { editor.undoManager?.undo() }
        return true
    }
}
