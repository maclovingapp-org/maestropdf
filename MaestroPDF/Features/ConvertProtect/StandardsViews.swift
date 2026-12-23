import SwiftUI

/// Standards ▸ PDF/A (upstream `dialogs/standards_ui.rs`): what the document declares, Verify
/// against PDF/A-2b or 3b, and Save as PDF/A (fix what can be fixed).
struct PdfaSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = CP.state
        let declared = model.activeTab.flatMap { tab -> PdfaDeclared? in
            _ = tab.summary
            return try? model.engine.pdfaDeclared(document: tab.id)
        }
        let level = pdfaLevelLabel(part: state.pdfaPart)
        DialogScaffold(symbol: "checkmark.seal", title: "PDF/A",
                       subtitle: String(localized: "Checks the document against the PDF/A archiving standard and fixes what it can."), width: 560) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Declared conformance: \(declared?.shown == "none" ? String(localized: "none") : (declared?.shown ?? String(localized: "none")))")
                    if let declared, declared.hasPdfa {
                        Button(LocalizedStringKey(declared.removeLabel)) { removeId() }
                    }
                }
                if let intents = declared?.outputIntents, !intents.isEmpty {
                    Text("Output intent: \(intents.joined(separator: ", "))").foregroundStyle(.secondary)
                }
                HStack {
                    Text("Conformance level:")
                    Picker("Conformance level", selection: $state.pdfaPart) {
                        Text(pdfaLevelLabel(part: 2)).tag(UInt8(2))
                        Text(pdfaLevelLabel(part: 3)).tag(UInt8(3))
                    }
                    .labelsHidden().fixedSize()
                    .onChange(of: state.pdfaPart) { _, _ in CP.state.pdfaIssues = nil }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        switch state.pdfaIssues {
                        case nil:
                            Text("Verify to see what the document needs.").foregroundStyle(.secondary)
                        case let issues? where issues.isEmpty:
                            Text("Maestro PDF’s checks found no problems for \(level). This is not a validator result.")
                        case let issues?:
                            ForEach(issues.indices, id: \.self) { i in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(issues[i].text).fixedSize(horizontal: false, vertical: true)
                                    Text("ISO 19005 \(issues[i].clause)" + (issues[i].fixable ? "" : String(localized: "  · not fixable here")))
                                        .font(Typography.secondary).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .frame(minHeight: 120, maxHeight: 260)
                .background(Palette.inspectorFill, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            Button("Verify", action: verify)
            DialogButtons(cancelTitle: String(localized: "Close"), primaryTitle: String(localized: "Save as PDF/A"),
                          cancel: { dismiss() }, primary: convert)
        }
    }

    private func verify() {
        guard let tab = model.activeTab else { return }
        CP.state.pdfaIssues = (try? model.engine.pdfaVerify(document: tab.id, part: CP.state.pdfaPart)) ?? []
    }

    private func convert() {
        let part = CP.state.pdfaPart
        guard CP.edit(model, { engine, id in try engine.pdfaConvert(document: id, part: part) }) else { return }
        verify()
        let left = CP.state.pdfaIssues?.count ?? 0
        let level = pdfaLevelLabel(part: part)
        model.toast(left == 0
            ? String(localized: "Maestro PDF’s checks now find no problems for \(level). This is not a validator result. Save to keep the changes.")
            : (left == 1 ? String(localized: "Fixed what could be fixed; 1 problem remains") : String(localized: "Fixed what could be fixed; \(left) problems remain")))
    }

    private func removeId() {
        if CP.edit(model, { engine, id in try engine.pdfaRemoveId(document: id) }) { CP.state.pdfaIssues = nil }
    }
}

/// The Action Wizard, opened on "Optimize Scanned Documents" (upstream `workflows/actions_ui.rs`):
/// the built-in actions, the selected one's steps, and Start (choose files, then a folder).
struct ScanActionWizardSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = CP.state
        let actions = scanBuiltinActions()
        let selected = actions.first { $0.name == state.wizardSelected } ?? actions.first
        DialogScaffold(symbol: "wand.and.stars", title: String(localized: "Action wizard"),
                       subtitle: String(localized: "Runs a set of steps on the files you choose and saves the results to a folder."), width: 620) {
            HStack(alignment: .top, spacing: 16) {
                List(selection: Binding(get: { selected?.name }, set: { CP.state.wizardSelected = $0 })) {
                    ForEach(actions, id: \.name) { a in Text(LocalizedStringKey(a.name)).tag(a.name) }
                }
                .listStyle(.bordered)
                .frame(width: 220, height: 260)
                VStack(alignment: .leading, spacing: 6) {
                    if let a = selected {
                        Text(LocalizedStringKey(a.name)).font(Typography.bodyEmphasis)
                        if !a.description.isEmpty { Text(LocalizedStringKey(a.description)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        Text("Steps").font(Typography.bodyEmphasis).padding(.top, 6)
                        ForEach(a.steps.indices, id: \.self) { i in Text("\(i + 1). \(a.steps[i])") }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(cancelTitle: String(localized: "Close"), primaryTitle: String(localized: "Start"), primaryEnabled: selected != nil,
                          cancel: { dismiss() }, primary: { start(selected) })
        }
    }

    private func start(_ action: ActionInfo?) {
        guard let action else { return }
        dismiss()
        let files = CP.filesPanel(message: String(localized: "Files for \(action.name)"))
        guard !files.isEmpty else { return }
        if CP.state.isRunning(.action) { return model.toast(String(localized: "An action is already running")) }
        guard let folder = CP.folderPanel(message: String(localized: "Choose a folder for the results")) else { return }
        do {
            let job = try startAction(name: action.name, paths: files.map(\.path), folder: folder.path)
            model.toast(String(localized: "Running action… file 1 of \(files.count)"))
            CP.state.track(job, kind: .action, engine: model.engine) { status in
                if let message = status.message { model.toast(message) }
            }
        } catch {
            model.toast(error.bridgeMessage)
        }
    }
}
