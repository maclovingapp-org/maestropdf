import SwiftUI

/// Notice bars this area owns (upstream `canvas/bars.rs`): file changed on disk (priority 10),
/// repaired file (70) and render warnings (80).
@MainActor
enum DialogsNotices {
    /// Documents whose "looks scanned" notice was dismissed.
    static var scannedDismissed: Set<UInt64> = []

    /// Whether the document's first pages (up to five) are all pictures with no text.
    static func isScan(model: AppModel, tab: DocumentTab) -> Bool {
        let count = min(tab.pageCount, 5)
        guard count > 0 else { return false }
        return (0..<count).allSatisfy { LiveTextStore.shared.isPicture(engine: model.engine, tab: tab, page: $0) }
    }

    static func register() {
        NoticeRegistry.add("disk-changed", priority: 10) { model, tab in
            DialogsServices.shared.startSoon(model)
            _ = NoticeObserver.shared.version
            guard DialogsServices.shared.showsDiskNotice(tab) else { return nil }
            return AnyView(
                NoticeBar(
                    symbol: Symbols.name(for: "rotate-cw"),
                    message: String(localized: "This file changed on disk. Reload shows the new version and drops your unsaved changes; Save replaces it with this version."),
                    onDismiss: { DialogsServices.shared.dismissDiskNotice(tab) }
                ) {
                    PillButton(title: String(localized: "Reload")) { DialogsServices.shared.reload(tab) }
                })
        }
        NoticeRegistry.add("repaired", priority: 70) { model, tab in
            _ = NoticeObserver.shared.version
            guard !tab.noticeDismissed, let notices = try? model.engine.documentNotices(document: tab.id), notices.repaired else { return nil }
            return AnyView(
                NoticeBar(
                    symbol: Symbols.name(for: "bandage"),
                    message: String(localized: "This file was damaged and has been repaired. Saving keeps the repaired version."),
                    onDismiss: { dismiss(tab) }
                ) {
                    if !notices.hasFieldsOrSecurity {
                        PillButton(title: String(localized: "Details")) {
                            PropertiesTab.requested = .advanced
                            model.activeDialog = "properties"
                        }
                    }
                })
        }
        // A scan (its first pages are pictures with no text): offer to make it searchable.
        NoticeRegistry.add("scanned", priority: 75) { model, tab in
            _ = NoticeObserver.shared.version
            guard !tab.noticeDismissed, !scannedDismissed.contains(tab.id), isScan(model: model, tab: tab) else { return nil }
            return AnyView(
                NoticeBar(
                    symbol: Symbols.name(for: "scan-text"),
                    message: String(localized: "This document looks scanned. Make it searchable so you can find and select its text."),
                    onDismiss: {
                        scannedDismissed.insert(tab.id)
                        NoticeObserver.shared.version += 1
                    }
                ) {
                    PillButton(title: String(localized: "Make Searchable")) { model.run("ocr.recognize") }
                })
        }
        NoticeRegistry.add("render-warnings", priority: 80) { model, tab in
            _ = NoticeObserver.shared.version
            guard !tab.noticeDismissed, let notices = try? model.engine.documentNotices(document: tab.id),
                  let first = notices.warnings.first else { return nil }
            return AnyView(
                NoticeBar(symbol: Symbols.name(for: "triangle-alert"), symbolColor: Palette.warning, message: first, onDismiss: { dismiss(tab) }) {
                    EmptyView()
                })
        }
    }

    /// the upstream app's one `notice_dismissed` flag: the bars after the signature notice stay hidden.
    private static func dismiss(_ tab: DocumentTab) {
        tab.noticeDismissed = true
    }
}

/// "Recover unsaved documents?" (upstream `dialog_recovery`, dialogs.rs:1469-1495).
struct RecoverySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [RecoveryStore.Entry] = DialogsServices.shared.leftovers

    var body: some View {
        DialogScaffold(symbol: "clock.arrow.circlepath", title: String(localized: "Recover unsaved documents?"),
                       subtitle: String(localized: "Maestro PDF didn’t shut down normally. These documents have autosaved changes."),
                       width: 520) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(entries) { entry in
                    HStack(spacing: 6) {
                        PastelIcon(symbol: "doc.richtext", pastel: .sky)
                        Text(entry.meta.name).lineLimit(1).truncationMode(.middle).help(entry.meta.path ?? entry.meta.name)
                        Text("· \(RecoveryStore.age(entry.meta.savedAt))\(entry.meta.encrypted ? " · " + String(localized: "password-protected") : "")")
                            .foregroundStyle(.secondary)
                    }
                    .font(Typography.body)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.hover.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            Button("Discard") {
                DialogsServices.shared.discardLeftovers()
                dismiss()
            }
            DialogButtons(showsCancel: false, primaryTitle: String(localized: "Recover"), cancel: {}, primary: {
                let chosen = entries
                dismiss()
                Task { @MainActor in DialogsServices.shared.recover(chosen) }
            })
        }
        .interactiveDismissDisabled()
    }
}

/// The password of a password-protected recovery file (upstream hands a recovered encrypted
/// document to its password prompt, which finishes the recovery once it opens). Cancel keeps the
/// recovery file, offered again at the next start.
struct RecoveryPasswordSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var entry = DialogsServices.shared.passwordEntry
    @State private var wrong = false
    @FocusState private var focused: Bool

    var body: some View {
        DialogScaffold(symbol: "lock", title: String(localized: "“\(entry?.meta.name ?? "")” is protected"),
                       subtitle: String(localized: "Enter the document’s password to recover its unsaved changes."), width: 400) {
            VStack(alignment: .leading, spacing: 8) {
                SecureField("Password", text: $password).textFieldStyle(.soft)
                    .focused($focused)
                if wrong {
                    Text("The password is not correct. Try again.")
                        .font(Typography.secondary).foregroundStyle(Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .help(entry?.meta.path ?? entry?.meta.name ?? "")
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Recover"), primaryEnabled: !password.isEmpty,
                          cancel: {
                              DialogsServices.shared.skipPassword()
                              next()
                          },
                          primary: {
                              DialogsServices.shared.submitPassword(password)
                              if DialogsServices.shared.passwordWasWrong {
                                  wrong = true
                                  password = ""
                                  focused = true
                              } else {
                                  next()
                              }
                          })
        }
        .interactiveDismissDisabled()
        .onAppear { focused = true }
    }

    /// The next encrypted file asks in a fresh sheet; with none left the sheet closes.
    private func next() {
        dismiss()
        DialogsServices.shared.askNextPassword()
    }
}
