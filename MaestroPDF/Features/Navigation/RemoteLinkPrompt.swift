import SwiftUI

/// "Open this local PDF?" before a link opens a PDF by an absolute path (upstream
/// `remote_link_prompt`).
enum RemoteLinkPrompt {
    static let key = "navigation.remote_link_prompt"
    /// The source document, the resolved path and the link.
    @MainActor static var pending: (source: UInt64, path: String, link: ReadingActions.RemoteLink)?
}

struct RemoteLinkPromptSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let pending = RemoteLinkPrompt.pending
        DialogScaffold(symbol: "arrow.up.forward.app", title: String(localized: "Open this local PDF?"),
                       subtitle: String(localized: "This document is trying to open a local file."), width: 460) {
            VStack(alignment: .leading, spacing: 10) {
                ScrollView {
                    // A path reads left to right, so its file name stays last.
                    Text(pending?.path ?? "")
                        .font(.system(.subheadline, design: .monospaced))
                        .textSelection(.enabled)
                        .environment(\.layoutDirection, .leftToRight)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 160)
                .background(Palette.content, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous).strokeBorder(Palette.separator))
                Text("Only allow this if you trust the source document.")
                    .font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            // Cancel stays the default (Return), as before.
            Spacer(minLength: 0)
            Button("Allow") { finish(open: true) }
            Button("Cancel", role: .cancel) { finish(open: false) }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.pillPrimary)
        }
    }

    private func finish(open: Bool) {
        let pending = RemoteLinkPrompt.pending
        RemoteLinkPrompt.pending = nil
        model.activeDialog = nil
        dismiss()
        // Closing the source document since withdraws the request.
        if open, let pending, model.tab(pending.source) != nil {
            ReadingActions.openResolved(path: pending.path, link: pending.link, model: model)
        }
    }
}
