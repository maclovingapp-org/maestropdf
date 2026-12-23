import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum ActionRunner {
    static func allActions() -> [GuidedAction] { builtinActions() + ReviewToolsStore.shared.customActions }

    /// Start: ask for the files, then for the results folder, then run the action on them in the
    /// background (upstream `start_selected_action`, `run_action_on`).
    static func startSelected(_ model: AppModel) {
        let store = ReviewToolsStore.shared
        guard let action = allActions().first(where: { $0.name == store.wizardSelected }) else { return }
        guard !store.actionRunning else {
            model.toast(String(localized: "An action is already running"))
            return
        }
        let files = NSOpenPanel()
        files.title = String(localized: "Files for \(action.name)")
        files.allowedContentTypes = [.pdf]
        files.allowsMultipleSelection = true
        guard files.runModal() == .OK, !files.urls.isEmpty else { return }
        var inputs: [(String, Data)] = []
        for url in files.urls {
            do { inputs.append((url.lastPathComponent, try Data(contentsOf: url))) } catch {
                model.toast(String(localized: "Couldn’t read \(url.lastPathComponent): \(error.reviewMessage)"))
                return
            }
        }
        let folder = NSOpenPanel()
        folder.title = String(localized: "Choose a folder for the results")
        folder.canChooseDirectories = true
        folder.canChooseFiles = false
        folder.canCreateDirectories = true
        guard folder.runModal() == .OK, let dir = folder.url else { return }
        // Another run may have started while the folder picker was open.
        guard !store.actionRunning else {
            model.toast(String(localized: "An action is already running"))
            return
        }
        store.actionRunning = true
        Task {
            var ok = 0
            var failed: [String] = []
            for (i, (name, bytes)) in inputs.enumerated() {
                model.toast(String(localized: "Running action… file \(i + 1) of \(inputs.count)"))
                let result = await Task.detached { () -> Result<Data, Error> in
                    do { return .success(try runAction(action: action, name: name, bytes: bytes)) } catch { return .failure(error) }
                }.value
                switch result {
                case .success(let data):
                    do {
                        try writeResult(dir: dir, name: name, data: data)
                        ok += 1
                    } catch {
                        failed.append("\(name): \(error.reviewMessage)")
                    }
                case .failure(let error):
                    failed.append("\(name): \(error.reviewMessage)")
                }
            }
            let done = ok == 1 ? String(localized: "1 file done") : String(localized: "\(ok) files done")
            var message = "\(action.name): \(done)"
            if !failed.isEmpty { message += String(localized: "; failed: \(failed.joined(separator: "; "))") }
            store.actionRunning = false
            model.toast(message)
        }
    }

    /// Keep each result, including when names repeat or an earlier run used the name.
    nonisolated static func writeResult(dir: URL, name: String, data: Data) throws {
        let source = URL(fileURLWithPath: name)
        let stem = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        for number in 1...10_000 {
            let file = number == 1 ? source.lastPathComponent : (ext.isEmpty ? "\(stem) (\(number))" : "\(stem) (\(number)).\(ext)")
            let url = dir.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: url.path) { continue }
            try data.write(to: url, options: [.atomic, .withoutOverwriting])
            return
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

/// The Action Wizard: the actions, their steps, and making your own (upstream `actions_ui::body`).
struct ActionWizardSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let store = ReviewToolsStore.shared
        Group {
            if store.wizardEditing != nil {
                ActionEditor()
            } else {
                list
            }
        }
    }

    private var list: some View {
        @Bindable var store = ReviewToolsStore.shared
        let actions = ActionRunner.allActions()
        let selected = actions.first { $0.name == store.wizardSelected } ?? actions.first
        let custom = store.customActions.firstIndex { $0.name == selected?.name }
        return DialogScaffold(symbol: Symbols.name(for: "list-checks"), title: String(localized: "Action wizard"),
                              subtitle: String(localized: "Runs a saved series of steps on this document."), width: 600) {
            HStack(alignment: .top, spacing: 16) {
                List(selection: Binding(get: { selected?.name }, set: { store.wizardSelected = $0 })) {
                    ForEach(actions, id: \.name) { a in
                        Text(a.builtin ? String(localized: String.LocalizationValue(a.name)) : a.name).tag(a.name)
                    }
                }
                .listStyle(.bordered)
                .alternatingRowBackgrounds(.disabled)
                .frame(width: 220, height: 260)
                VStack(alignment: .leading, spacing: 6) {
                    if let a = selected {
                        Text(a.name).font(Typography.bodyEmphasis)
                        if !a.description.isEmpty {
                            Text(a.description).font(Typography.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Text("Steps").font(Typography.sectionHeading).foregroundStyle(.secondary).padding(.top, 6)
                        ForEach(Array(a.steps.enumerated()), id: \.offset) { i, s in
                            let arg = (s.arg?.isEmpty == false) ? ": \(s.arg ?? "")" : ""
                            Text("\(i + 1). \(s.label)\(arg)").font(Typography.body).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            Button("New Action…") { store.wizardEditing = ActionDraft(original: nil, action: GuidedAction(name: "", description: "", steps: [], builtin: false)) }
            if let i = custom {
                Button("Edit…") { store.wizardEditing = ActionDraft(original: store.customActions[i].name, action: store.customActions[i]) }
                Button("Delete") {
                    store.customActions.remove(at: i)
                    store.wizardSelected = nil
                }
            }
            DialogButtons(cancelTitle: String(localized: "Close"), primaryTitle: String(localized: "Start", comment: "action wizard"),
                          primaryEnabled: selected != nil, cancel: { dismiss() }, primary: {
                store.wizardSelected = selected?.name
                dismiss()
                DispatchQueue.main.async { ActionRunner.startSelected(model) }
            })
        }
    }
}

/// New Action / Edit Action: the name, description and ordered steps.
private struct ActionEditor: View {
    private let all = actionSteps()

    var body: some View {
        @Bindable var store = ReviewToolsStore.shared
        let draft = store.wizardEditing
        let name = draft?.action.name.trimmingCharacters(in: .whitespaces) ?? ""
        let taken = builtinActions().contains { $0.name == name } || store.customActions.contains { $0.name == name && draft?.original != name }
        let ok = !name.isEmpty && !taken && !(draft?.action.steps.isEmpty ?? true)
        DialogScaffold(symbol: Symbols.name(for: "list-checks"),
                       title: draft?.original != nil ? String(localized: "Edit action") : String(localized: "New action"),
                       subtitle: String(localized: "Name the action and add the steps it runs, in order."), width: 600) {
            VStack(alignment: .leading, spacing: 12) {
                Form {
                    TextField("Action name:", text: binding(\.action.name))
                    TextField("Description:", text: binding(\.action.description))
                }
                Text("Steps").font(Typography.sectionHeading).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    let steps = draft?.action.steps ?? []
                    if steps.isEmpty {
                        Text("Add the steps this action runs, in order.").font(Typography.body).foregroundStyle(.secondary)
                    }
                    ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                        HStack(spacing: 8) {
                            Text("\(i + 1). \(s.label)").font(Typography.body)
                            if s.arg != nil {
                                TextField(s.label, text: Binding(
                                    get: { store.wizardEditing?.action.steps[safe: i]?.arg ?? "" },
                                    set: { store.wizardEditing?.action.steps[i].arg = $0 }))
                                    .textFieldStyle(.soft)
                                    .labelsHidden()
                                    .frame(width: 220)
                            }
                            Spacer()
                            Button("Remove") { store.wizardEditing?.action.steps.remove(at: i) }.controlSize(.small)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.hover.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                HStack {
                    Picker("Add step", selection: Binding(get: { min(store.wizardEditing?.add ?? 0, all.count - 1) }, set: { store.wizardEditing?.add = $0 })) {
                        ForEach(Array(all.enumerated()), id: \.offset) { i, s in Text(s.label).tag(i) }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                    Button("Add Step") {
                        let i = min(store.wizardEditing?.add ?? 0, all.count - 1)
                        if all.indices.contains(i) { store.wizardEditing?.action.steps.append(all[i]) }
                    }
                }
                if taken {
                    Text("An action with this name already exists.").font(Typography.secondary).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Save"), primaryEnabled: ok,
                          cancel: { store.wizardEditing = nil }, primary: { save(name) })
        }
    }

    private func binding(_ key: WritableKeyPath<ActionDraft, String>) -> Binding<String> {
        Binding(get: { ReviewToolsStore.shared.wizardEditing?[keyPath: key] ?? "" }, set: { ReviewToolsStore.shared.wizardEditing?[keyPath: key] = $0 })
    }

    private func save(_ name: String) {
        let store = ReviewToolsStore.shared
        guard var d = store.wizardEditing else { return }
        d.action.name = name
        if let original = d.original, let i = store.customActions.firstIndex(where: { $0.name == original }) {
            store.customActions[i] = d.action
        } else {
            store.customActions.append(d.action)
        }
        store.wizardSelected = name
        store.wizardEditing = nil
    }
}

fileprivate extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
