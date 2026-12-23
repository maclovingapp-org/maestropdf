import SwiftUI

/// Protect Using Password (upstream `dialogs/protect.rs`): Viewing or Editing, the password
/// twice with a strength line, and Advanced Options (compatibility, what to encrypt, printing,
/// changes, copying, screen readers).
struct ProtectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var advanced = false

    var body: some View {
        @Bindable var state = CP.state
        let d = state.protect
        let problem = protectProblem(options: d)
        DialogScaffold(symbol: "lock.doc", title: String(localized: "Protect using password"),
                       subtitle: String(localized: "Sets a password to open the document or to change its restrictions."), width: 560) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Requires user to enter a password for:")
                Picker("Requires user to enter a password for:", selection: $state.protect.viewing) {
                    Text("Viewing").tag(true)
                    Text("Editing").tag(false)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Type Password")
                    SecureField("Type Password", text: $state.protect.password)
                        .textFieldStyle(.soft).frame(width: 290).labelsHidden()
                        .accessibilityLabel("Type Password")
                    if !d.password.isEmpty {
                        let s = passwordStrength(password: d.password)
                        Text("Strength: \(s.title)").font(Typography.secondaryMedium).foregroundStyle(s.color)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Re-type Password")
                    SecureField("Re-type Password", text: $state.protect.confirm)
                        .textFieldStyle(.soft).frame(width: 290).labelsHidden()
                        .accessibilityLabel("Re-type Password")
                }
                DisclosureGroup("Advanced Options", isExpanded: $advanced) {
                    advancedOptions.padding(.top, 8)
                }
                .font(Typography.bodyEmphasis)
                if let problem, !(d.password.isEmpty && d.confirm.isEmpty) {
                    Text(LocalizedStringKey(problem)).font(Typography.secondary).foregroundStyle(.secondary)
                }
                CPNote(text: d.viewing
                    ? String(localized: "Anyone opening the document will need this password. It’s applied when you save.")
                    : String(localized: "The document opens without a password; this password is needed to change the restrictions. It’s applied when you save."))
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Apply"), primaryEnabled: problem == nil, cancel: { dismiss() }, primary: apply)
        }
    }

    @ViewBuilder private var advancedOptions: some View {
        @Bindable var state = CP.state
        let rc4 = state.protect.algorithm == .rc4128 || state.protect.algorithm == .rc440
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("Compatibility").gridColumnAlignment(.trailing)
                Picker("Compatibility", selection: $state.protect.algorithm) {
                    Text("Acrobat X and later (256-bit AES)").tag(ProtectAlgorithm.aes256)
                    Text("Acrobat 7.0 and later (128-bit AES)").tag(ProtectAlgorithm.aes128)
                    Text("Acrobat 5.0 and later (128-bit RC4)").tag(ProtectAlgorithm.rc4128)
                    Text("Acrobat 3.0 and later (40-bit RC4)").tag(ProtectAlgorithm.rc440)
                }
                .labelsHidden().fixedSize().frame(maxWidth: 300, alignment: .leading)
                .onChange(of: state.protect.algorithm) { _, new in
                    if new == .rc4128 || new == .rc440 { state.protect.encryptMetadata = true }
                }
            }
            GridRow(alignment: .top) {
                Text("Encrypt")
                Picker("Encrypt", selection: $state.protect.encryptMetadata) {
                    Text("All document contents").tag(true)
                    Text("All document contents except metadata").tag(false)
                        .selectionDisabled(rc4)
                }
                .pickerStyle(.radioGroup).labelsHidden()
            }
            if !state.protect.viewing {
                GridRow {
                    Text("Printing allowed")
                    Picker("Printing allowed", selection: $state.protect.printing) {
                        Text("None").tag(ProtectPrinting.none)
                        Text("Low Resolution (150 dpi)").tag(ProtectPrinting.low)
                        Text("High Resolution").tag(ProtectPrinting.high)
                    }
                    .labelsHidden().fixedSize().frame(maxWidth: 300, alignment: .leading)
                }
                GridRow {
                    Text("Changes allowed")
                    Picker("Changes allowed", selection: $state.protect.changes) {
                        Text("None").tag(ProtectChanges.none)
                        Text("Inserting, deleting, and rotating pages").tag(ProtectChanges.pages)
                        Text("Filling in form fields and signing existing signature fields").tag(ProtectChanges.fillSign)
                        Text("Commenting, filling in form fields, and signing existing signature fields").tag(ProtectChanges.commentFillSign)
                        Text("Any except extracting pages").tag(ProtectChanges.anyExceptExtract)
                    }
                    .labelsHidden().fixedSize().frame(maxWidth: 300, alignment: .leading)
                }
                GridRow(alignment: .top) {
                    Color.clear.frame(width: 1, height: 1)
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Enable copying of text, images, and other content", isOn: $state.protect.copy)
                        Toggle("Enable text access for screen reader devices for the visually impaired", isOn: $state.protect.accessibility)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(Typography.body)
    }

    private func apply() {
        let options = CP.state.protect
        guard protectProblem(options: options) == nil else { return }
        if CP.edit(model, { engine, id in try engine.protect(document: id, options: options) }) {
            dismiss()
        }
    }
}

extension PasswordStrength {
    var title: String {
        switch self {
        case .weak: String(localized: "Weak")
        case .medium: String(localized: "Medium")
        case .strong: String(localized: "Strong")
        }
    }

    var color: Color {
        switch self {
        case .weak: Palette.danger
        case .medium: Palette.warning
        case .strong: Palette.success
        }
    }
}

/// The permissions password prompt: lifts the restrictions of an open document, then carries on
/// with what asked for it (upstream `prompts::unlock`).
struct UnlockSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var error: String?

    var body: some View {
        let name = model.activeTab?.title ?? ""
        DialogScaffold(symbol: "lock.open", title: String(localized: "Permissions password"),
                       subtitle: String(localized: "Lifts the restrictions on the open document."), width: 460) {
            VStack(alignment: .leading, spacing: 10) {
                Text("“\(name)” has security restrictions. Enter its permissions password to lift them.")
                    .fixedSize(horizontal: false, vertical: true)
                SecureField("Password", text: $password)
                    .textFieldStyle(.soft)
                    .onSubmit(submit)
                if let error { Text(error).font(Typography.secondary).foregroundStyle(Palette.danger) }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Unlock"), primaryEnabled: !password.isEmpty,
                          cancel: { CP.state.unlockThen = nil; dismiss() }, primary: submit)
        }
    }

    private func submit() {
        guard let tab = model.activeTab, !password.isEmpty else { return }
        do {
            tab.update(try model.engine.unlock(document: tab.id, password: password))
            model.refreshCommands()
            let then = CP.state.unlockThen
            CP.state.unlockThen = nil
            dismiss()
            if let then {
                // The next dialog opens once this sheet has gone.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    model.run(then)
                }
            } else {
                model.toast(String(localized: "Restrictions lifted"))
            }
        } catch BridgeError.WrongPassword {
            password = ""
            error = String(localized: "Incorrect password. Try again.")
        } catch {
            dismiss()
            model.toast(String(localized: "Couldn’t unlock \(model.activeTab?.title ?? ""): \(error.bridgeMessage)"))
        }
    }
}

/// Security properties: Document Properties ▸ Security (upstream `dialogs.rs:673`).
struct SecurityPropertiesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let info = model.activeTab.flatMap { tab in
            _ = tab.summary
            return try? model.engine.securityInfo(document: tab.id)
        }
        DialogScaffold(symbol: "lock.shield", title: String(localized: "Document security"),
                       subtitle: String(localized: "Shows how this document is secured and what it allows."), width: 560) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Security")
                    .font(Typography.sectionHeading)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, DialogMetrics.inset)
                    .accessibilityAddTraits(.isHeader)
                if let info {
                    Form {
                        if !info.secured {
                            LabeledContent("Security method", value: String(localized: "No security"))
                            LabeledContent("Restrictions", value: String(localized: "None — everything is allowed"))
                            if info.allowsSecurityChange {
                                Button("Protect using password…") { follow("protect.password") }
                            }
                        } else {
                            Section {
                                LabeledContent("Security method", value: String(localized: "Password security"))
                                LabeledContent("Encryption", value: info.method)
                                LabeledContent("Opened with", value: openedWith(info))
                                if info.allowsSecurityChange || info.canUnlock {
                                    HStack {
                                        if info.canUnlock { Button("Unlock…") { follow("protect.unlock") } }
                                        Button("Change settings…") { follow("protect.password") }
                                        Button("Remove security") { follow("protect.remove") }
                                    }
                                }
                            }
                            Section {
                                LabeledContent("Printing", value: String(localized: String.LocalizationValue(info.printing)))
                                permission("Changing the document", info.modify)
                                permission("Document assembly", info.assemble)
                                permission("Content copying", info.copy)
                                permission("Content copying for accessibility", info.accessibility)
                                permission("Commenting", info.annotate)
                                permission("Filling of form fields", info.fillForms)
                            }
                        }
                    }
                    .formStyle(.grouped)
                    .scrollContentBackground(.hidden)
                    .scrollDisabled(true)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    EmptyStateView(symbol: "lock", message: String(localized: "Open a document first"))
                        .padding(.horizontal, DialogMetrics.inset)
                        .padding(.vertical, 16)
                }
            }
        } footer: {
            DialogButtons(showsCancel: false, primaryTitle: String(localized: "Close"), cancel: { dismiss() }, primary: { dismiss() })
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private func permission(_ title: LocalizedStringKey, _ allowed: Bool) -> some View {
        LabeledContent(title, value: allowed ? String(localized: "Allowed") : String(localized: "Not allowed"))
    }

    private func openedWith(_ info: ProtectSecurityInfo) -> String {
        if info.pending { return String(localized: "— (protection is applied when you save)") }
        return info.owner ? String(localized: "Owner password (no restrictions apply)") : String(localized: "User password")
    }

    private func follow(_ command: String) {
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            model.run(command)
        }
    }
}

/// The secured-document notice (upstream `canvas/bars.rs`, row 5): what restricts the document,
/// with Highlight fields for a form, Security settings, Unlock… and Don't show again.
struct SecuredNotice: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    let info: ProtectSecurityInfo

    var body: some View {
        let security = String(localized: "This document is secured. Some changes are restricted by its security settings.")
        let fields = tab.summary.formFieldCount > 0
        let message = fields ? String(localized: "This document contains \(tab.summary.formFieldCount) interactive form fields.") + " " + security : security
        NoticeBar(symbol: Symbols.name(for: fields ? "text-cursor-input" : "lock"), message: message, onDismiss: { tab.noticeDismissed = true }) {
            HStack(spacing: 6) {
                if fields {
                    PillButton(title: tab.fieldHighlights ? String(localized: "Hide field highlights") : String(localized: "Highlight fields"),
                               isPrimary: tab.fieldHighlights) { tab.fieldHighlights.toggle() }
                }
                // Document Properties at its Security tab (upstream `Notice::Security`).
                PillButton(title: String(localized: "Security settings")) { model.openProperties(.security) }
                if info.canUnlock {
                    PillButton(title: String(localized: "Unlock…"), isPrimary: true) {
                        CP.state.unlockThen = nil
                        model.activeDialog = CPDialog.unlock
                    }
                }
                PillButton(title: String(localized: "Don’t show again")) { CP.state.showSecuredNotice = false }
            }
        }
    }
}
