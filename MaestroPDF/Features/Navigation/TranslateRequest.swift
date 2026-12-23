import SwiftUI
import Translation

/// The text the page menu's Translate asked for; the main window presents the system panel.
@MainActor
@Observable
final class TranslateRequest {
    static let shared = TranslateRequest()
    var text = ""
    var isPresented = false

    func show(_ text: String) {
        self.text = text
        isPresented = true
    }
}

extension View {
    /// The system translation panel for `TranslateRequest` (on-device; nothing leaves the Mac
    /// unless the person chooses a language that must be downloaded first).
    func translatePanel() -> some View {
        modifier(TranslatePanel())
    }
}

private struct TranslatePanel: ViewModifier {
    @Bindable private var request = TranslateRequest.shared

    func body(content: Content) -> some View {
        content.translationPresentation(isPresented: $request.isPresented, text: request.text)
    }
}
