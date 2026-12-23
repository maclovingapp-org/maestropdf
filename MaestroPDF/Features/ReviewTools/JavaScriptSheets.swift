import AppKit
import SwiftUI

@MainActor
enum ConsoleActions {
    /// The console's Run: evaluate the input in the active document.
    static func run(_ model: AppModel) {
        let store = ReviewToolsStore.shared
        guard let tab = model.activeTab else { return }
        let script = store.consoleInput
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.consoleLog.append("> \(script.trimmingCharacters(in: .whitespacesAndNewlines))")
        do {
            let run = try model.engine.runConsoleScript(document: tab.id, script: script)
            tab.update(run.summary)
            model.refreshCommands()
            store.consoleLog += run.lines
            handle(model, tab: tab, run.requests)
            run.alerts.forEach { model.toast(scriptMessage: $0) }
        } catch {
            store.consoleLog.append("Error: \(error.reviewMessage)")
        }
    }

    /// What a script asked for: printing, a page, a link, a submission, Save As, a side panel.
    static func handle(_ model: AppModel, tab: DocumentTab, _ requests: [ScriptRequest]) {
        for r in requests {
            switch r {
            case .print: model.run("print.dialog")
            case .goToPage(let page): tab.go(to: Int(page))
            // Web and email addresses wait for the user in the link prompt (upstream `request_document_url`).
            case .launchUrl(let url): ReadingActions.requestURL(url, model: model)
            case .submit(let url):
                model.toast(String(localized: "The form asks to be submitted to \(url); Maestro PDF doesn’t send form data. Save the document to keep your entries."))
            case .saveAs: model.run("file.save_as")
            case .showPanel(let name):
                if let panel = RightPanel(rawValue: name) { model.rightPanel = model.rightPanel == panel ? nil : panel }
            }
        }
    }
}

/// The toast kind for a script message's icon (`app.alert`'s `nIcon`).
func toastKind(_ icon: ScriptMessageIcon) -> Toast.Kind {
    switch icon {
    case .error: .error
    case .warning: .warning
    case .question: .question
    case .status: .status
    }
}

extension AppModel {
    /// A script's message in a toast, with its title and icon (as upstream shows it).
    func toast(scriptMessage m: ScriptMessage) {
        toast(m.text, title: m.title, kind: toastKind(m.icon))
    }

    /// A form script's message (a field or button script's `app.alert`).
    func toast(scriptMessage m: FormScriptMessage) {
        toast(m.text, title: m.title, kind: toastKind(m.icon))
    }
}

/// A monospaced multi-line code editor.
private struct CodeEditor: View {
    @Binding var text: String
    var prompt: String?
    var minHeight: CGFloat

    var body: some View {
        TextEditor(text: $text)
            .font(.system(.body, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(4)
            .frame(minHeight: minHeight)
            .background(Palette.content, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.separator))
            .overlay(alignment: .topLeading) {
                if text.isEmpty, let prompt {
                    Text(prompt).font(.system(.body, design: .monospaced)).foregroundStyle(.tertiary).padding(.horizontal, 9).padding(.vertical, 4).allowsHitTesting(false)
                }
            }
    }
}

/// The JavaScript console (⌘J): output, input, Run / Clear / Close (upstream `js_ui::console_body`).
struct JavaScriptConsoleSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var store = ReviewToolsStore.shared
        DialogScaffold(symbol: Symbols.name(for: "braces"), title: String(localized: "JavaScript console"),
                       subtitle: String(localized: "Runs JavaScript in this document and shows its output."), width: 560) {
            VStack(alignment: .leading, spacing: 10) {
                if !((try? model.engine.reviewJavascriptEnabled()) ?? true) {
                    Text("JavaScript is turned off (Preferences ▸ JavaScript).").font(Typography.secondary).foregroundStyle(.secondary)
                }
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            if store.consoleLog.isEmpty {
                                Text("Output appears here.").font(Typography.body).foregroundStyle(.secondary)
                            }
                            ForEach(Array(store.consoleLog.enumerated()), id: \.offset) { i, line in
                                Text(line).font(.system(.body, design: .monospaced)).textSelection(.enabled).id(i)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
                        .padding(8)
                    }
                    .frame(height: 220)
                    .background(Palette.hover.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                    .onChange(of: store.consoleLog.count) { _, n in if n > 0 { reader.scrollTo(n - 1, anchor: .bottom) } }
                }
                CodeEditor(text: $store.consoleInput, prompt: String(localized: "JavaScript, e.g. getField(\"total\").value"), minHeight: 80)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            // Return stays a newline in the editor: Run is ⌘Return, and nothing takes Return.
            Button("Clear") { store.consoleLog.removeAll() }
            Spacer(minLength: 0)
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Run") { ConsoleActions.run(model) }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.pillPrimary)
        }
    }
}

/// Document JavaScripts: list, edit, add and delete (upstream `js_ui::document_js_body`).
struct DocumentJavaScriptsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var store = ReviewToolsStore.shared
        let tab = model.activeTab
        let _ = tab?.revision
        let scripts = tab.flatMap { try? model.engine.documentScripts(document: $0.id) } ?? []
        let name = store.docScriptName.trimmingCharacters(in: .whitespaces)
        DialogScaffold(symbol: Symbols.name(for: "braces"), title: String(localized: "Document JavaScripts"),
                       subtitle: String(localized: "Add, edit or delete the scripts that run when this document opens."), width: 560) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Script Name:").font(Typography.body)
                    TextField("Script Name:", text: $store.docScriptName).textFieldStyle(.soft).labelsHidden().frame(width: 240)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if scripts.isEmpty {
                            Text("This document has no document-level scripts.").font(Typography.body).foregroundStyle(.secondary)
                        }
                        ForEach(scripts, id: \.name) { s in
                            Button {
                                store.docScriptName = s.name
                                store.docScript = s.script
                            } label: {
                                Text(s.name)
                                    .font(Typography.body)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 6)
                                    .frame(height: 24)
                                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(store.docScriptName == s.name ? Palette.selectionFill : .clear))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(8)
                }
                .frame(height: 120)
                .background(Palette.hover.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                CodeEditor(text: $store.docScript, minHeight: 150)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            // Return stays a newline in the script editor, so no button takes it.
            Button("Delete") {
                guard let tab, scripts.contains(where: { $0.name == name }) else { return }
                model.applyReviewEdit(tab) { try model.engine.setDocumentScript(document: tab.id, name: name, script: nil) }
                store.docScriptName = ""
                store.docScript = ""
            }
            Spacer(minLength: 0)
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Save") {
                guard let tab, !name.isEmpty else { return }
                let script = store.docScript
                model.applyReviewEdit(tab) { try model.engine.setDocumentScript(document: tab.id, name: name, script: script) }
            }
            .buttonStyle(.pillPrimary)
        }
    }
}
