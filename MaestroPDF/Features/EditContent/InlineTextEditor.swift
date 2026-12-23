import AppKit
import SwiftUI

/// A multiline text view drawn in the document's font, for typing added text and editing
/// paragraphs on the page. Reports its selection (UTF-16) so Format text can act on it.
/// ⌘Return commits and Esc cancels.
struct InlineTextEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    var font: NSFont
    var color: NSColor
    var alignment: NSTextAlignment = .left
    var placeholder: String?
    var accessibilityName: String
    var onCommit: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.borderType = .noBorder
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.setAccessibilityLabel(accessibilityName)
        view.string = text
        apply(to: view)
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.string != text {
            view.string = text
            if NSMaxRange(selection) <= (text as NSString).length { view.setSelectedRange(selection) }
        }
        apply(to: view)
    }

    private func apply(to view: NSTextView) {
        view.font = font
        view.textColor = color
        view.alignment = alignment
        view.insertionPointColor = color
        view.typingAttributes = [.font: font, .foregroundColor: color]
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: InlineTextEditor
        init(_ parent: InlineTextEditor) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            parent.text = view.string
        }

        func textViewDidChangeSelection(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            let range = view.selectedRange()
            if range != parent.selection { parent.selection = range }
        }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            if selector == #selector(NSResponder.insertNewline(_:)), NSEvent.modifierFlags.contains(.command) {
                parent.onCommit()
                return true
            }
            return false
        }
    }
}

extension EditTextAlign {
    var nsAlignment: NSTextAlignment {
        switch self {
        case .left: .left
        case .center: .center
        case .right: .right
        case .justify: .justified
        }
    }
}
