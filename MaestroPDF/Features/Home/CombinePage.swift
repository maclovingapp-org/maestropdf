import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Combine files page (`combine_ui/view.rs`): title and Combine, the toolbar, the files as a
/// grid or a table, and the totals.
struct CombinePage: View {
    @Environment(AppModel.self) private var model
    @State private var filesHovering = false

    var body: some View {
        let store = model.home.combine
        VStack(alignment: .leading, spacing: 0) {
            header(store)
            CombineToolbar().padding(.top, 12)
            card(store).padding(.top, 10)
            footer(store).padding(.top, 8)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .onAppear { store.bind(model) }
        // Files dropped on the page join the list (folders add what they hold).
        .dropDestination(for: URL.self) { urls, _ in
            store.add(urls: urls)
            return !urls.isEmpty
        } isTargeted: { filesHovering = $0 }
        .sheet(isPresented: Binding(get: { store.preview != nil }, set: { if !$0 { store.preview = nil } })) {
            CombinePreviewSheet()
        }
        .alert(String(localized: "Leave out files that can't be read?"), isPresented: Binding(get: { store.confirmSkip }, set: { store.confirmSkip = $0 })) {
            Button("Merge the Rest") { store.combine() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(skipMessage(store.leftOut))
        }
    }

    private func skipMessage(_ files: [LeftOutFile]) -> String {
        var lines = [String(localized: "These files can't be read, so they won't be in the merged PDF:")]
        lines += files.prefix(8).map { "• \($0.name) \($0.why)" }
        if files.count > 8 { lines.append(String(localized: "and \(files.count - 8) more")) }
        return lines.joined(separator: "\n")
    }

    private func header(_ store: CombineStore) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Merge PDFs").font(Typography.hero)
                Spacer()
                PillButton(title: String(localized: "Merge"), symbol: Symbols.name(for: "files"), isPrimary: true) { store.requestCombine() }
                    .disabled(store.state?.blocker != nil)
                    .help(store.state?.blocker ?? String(localized: "Merge into one PDF"))
            }
            Text(store.viewMode == .grid
                 ? "Files are merged in the order shown. Drag them to change it."
                 : "Files are merged from top to bottom. Leave Pages empty to take every page.")
                .font(Typography.body).foregroundStyle(.secondary)
        }
    }

    private func card(_ store: CombineStore) -> some View {
        Group {
            if store.isEmpty {
                CombineEmptyState(hovering: filesHovering)
            } else if store.viewMode == .grid {
                CombineGrid()
            } else {
                CombineTable()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.panelFill, in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                .strokeBorder(filesHovering ? Palette.accent : .clear, lineWidth: 2)
        )
    }

    @ViewBuilder private func footer(_ store: CombineStore) -> some View {
        if let s = store.state, !s.rows.isEmpty {
            HStack {
                Text("\(HomeFormat.files(Int(s.fileCount))) · \(HomeFormat.pages(Int(s.pageTotal))) · \(HomeFormat.size(s.sizeTotal))")
                    .font(Typography.body).foregroundStyle(.secondary)
                Spacer()
                if s.attention > 0 {
                    Text(s.attention == 1 ? String(localized: "1 file needs attention") : String(localized: "\(s.attention) files need attention"))
                        .font(Typography.body).foregroundStyle(Palette.danger)
                }
            }
            .frame(minHeight: 18)
        } else {
            Color.clear.frame(height: 18)
        }
    }
}

/// Toolbar groups (`view.rs` 98-182), wrapping to a second line when the window is narrow.
struct CombineToolbar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = model.home.combine
        let s = store.state
        let selected = Int(s?.selectedCount ?? 0)
        let pagesPicked = Int(s?.selectedPagesCount ?? 0)
        let why = String(localized: "Select a file first")
        HomeWrapLayout(spacing: 6, lineSpacing: 6) {
            HStack(spacing: 6) {
                Menu {
                    Button { store.addFilesDialog() } label: { Label("Add files…", icon: Symbols.name(for: "file-plus")) }
                    Button { store.addFolderDialog(recursive: false) } label: { Label("Add folder…", icon: Symbols.name(for: "folder")) }
                        .help("Every PDF, image and text file in the folder")
                    Button { store.addFolderDialog(recursive: true) } label: { Label("Add folder and subfolders…", icon: Symbols.name(for: "folder-open")) }
                        .help("Every PDF, image and text file in the folder and the folders inside it")
                } label: {
                    Label("Add files…", icon: "plus")
                } primaryAction: {
                    store.addFilesDialog()
                }
                .menuStyle(.button)
                .buttonStyle(.pill)
                .fixedSize()
                .help("More ways to add files")
                openDocumentsMenu(store)
            }
            divided {
                tool("chevron-up", "Move up", enabled: s?.canMoveUp ?? false, why: why) { store.moveSelection(up: true) }
                tool("chevron-down", "Move down", enabled: s?.canMoveDown ?? false, why: why) { store.moveSelection(up: false) }
                tool("trash-2", removeLabel(store, selected: selected, pages: pagesPicked), enabled: selected > 0 || pagesPicked > 0, why: why) { store.removeSelected() }
                tool("lock-open", String(localized: "Unlock…"), enabled: s?.lockedSelected ?? false, why: String(localized: "Select a password-protected file first")) {
                    store.askPassword(for: nil, from: .toolbar)
                }
                .unlockPrompt(store, at: .toolbar)
            }
            divided {
                tool("undo-2", String(localized: "Undo"), enabled: s?.canUndo ?? false, why: String(localized: "Nothing to undo")) { store.undo() }
                tool("redo-2", String(localized: "Redo"), enabled: s?.canRedo ?? false, why: String(localized: "Nothing to redo")) { store.redo() }
            }
            divided {
                IconButton(Symbols.name(for: "layout-grid"), help: "Grid view", size: 30, isSelected: store.viewMode == .grid) { store.viewMode = .grid }
                IconButton(Symbols.name(for: "list"), help: "List view", size: 30, isSelected: store.viewMode == .list) { store.viewMode = .list }
                if selected > 1 {
                    Text("\(selected) selected").font(Typography.body).foregroundStyle(.secondary).padding(.leading, 6)
                }
            }
            if store.viewMode == .grid, !store.isEmpty {
                divided {
                    tool("maximize-2", String(localized: "Expand all"), enabled: s?.canExpandAll ?? false, why: String(localized: "Expand all")) { store.expandAll(true) }
                    tool("minimize-2", String(localized: "Collapse all"), enabled: s?.canCollapseAll ?? false, why: String(localized: "Collapse all")) { store.expandAll(false) }
                }
                zoomControls(store)
            }
        }
    }

    private func removeLabel(_ store: CombineStore, selected: Int, pages: Int) -> String {
        switch (pages, selected) {
        case (1, _): return String(localized: "Remove page")
        case (let k, _) where k > 1: return String(localized: "Remove \(k) pages")
        case (_, 1): return String(localized: "Remove \(store.rows.first { $0.selected }?.name ?? "")")
        case (_, 0): return String(localized: "Remove")
        default: return String(localized: "Remove \(selected) files")
        }
    }

    @ViewBuilder private func openDocumentsMenu(_ store: CombineStore) -> some View {
        let docs = model.tabs
        Menu {
            if docs.count > 1 {
                Button("All open documents") { store.addOpenDocuments(docs.map(\.id)) }
            }
            ForEach(docs) { tab in
                Button(tab.title) { store.addOpenDocuments([tab.id]) }
            }
        } label: {
            Label("Add open documents", icon: Symbols.name(for: "file-plus"))
        }
        .menuStyle(.button)
        .buttonStyle(.pill)
        .fixedSize()
        .disabled(docs.isEmpty)
        .help(docs.isEmpty ? "No documents are open" : "Add open documents")
    }

    /// A toolbar group after a divider.
    private func divided<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 6) {
            Divider().frame(height: 20).padding(.horizontal, 4)
            content()
        }
    }

    private func tool(_ lucide: String, _ label: String, enabled: Bool, why: String, action: @escaping () -> Void) -> some View {
        IconButton(Symbols.name(for: lucide), help: LocalizedStringKey(enabled ? label : why), size: 30, action: action)
            .disabled(!enabled)
            .accessibilityLabel(label)
    }

    /// The grid's card size: smaller, the slider with its exact percentage (F04), larger, and
    /// reset to 100%.
    private func zoomControls(_ store: CombineStore) -> some View {
        HStack(spacing: 4) {
            IconButton(Symbols.name(for: "zoom-out"), help: "Smaller pages", size: 30) { store.zoom = CombineStore.zoomStep(store.zoom, larger: false) }
                .disabled(store.zoom <= CombineStore.zoomRange.lowerBound)
            SliderField(title: String(localized: "Page size"), value: Binding(get: { (store.zoom * 100).rounded() }, set: { store.zoom = $0 / 100 }),
                        range: (CombineStore.zoomRange.lowerBound * 100)...(CombineStore.zoomRange.upperBound * 100), step: 1, unit: "%")
                .controlSize(.small)
                .frame(width: 176)
                .help("Page size")
            IconButton(Symbols.name(for: "zoom-in"), help: "Larger pages", size: 30) { store.zoom = CombineStore.zoomStep(store.zoom, larger: true) }
                .disabled(store.zoom >= CombineStore.zoomRange.upperBound)
            IconButton("arrow.counterclockwise", help: "Reset page size", size: 30) { store.zoom = 1 }
                .disabled(abs(store.zoom - 1) < 0.001)
        }
        .padding(.leading, 8)
    }
}

/// "Add the files to combine" (`view.rs` `empty_state`).
struct CombineEmptyState: View {
    @Environment(AppModel.self) private var model
    let hovering: Bool

    var body: some View {
        let store = model.home.combine
        VStack(spacing: 0) {
            Image(icon: Symbols.name(for: "files")).font(.system(size: 36))
                .foregroundStyle(hovering ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.tertiary))
            Text("Add the files to merge").font(Typography.title).padding(.top, 10)
            Text("Drop PDFs, images, text files or folders here, or choose them.")
                .font(Typography.body).foregroundStyle(.secondary).padding(.top, 4)
                .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                PillButton(title: String(localized: "Add files…"), isPrimary: true) { store.addFilesDialog() }
                PillButton(title: String(localized: "Add folder…"), symbol: Symbols.name(for: "folder")) { store.addFolderDialog(recursive: false) }
            }
            .padding(.top, 12)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension View {
    /// Unlock…'s password prompt as a popover under this view, while it is asked for from `anchor`.
    func unlockPrompt(_ store: CombineStore, at anchor: UnlockAnchor) -> some View {
        popover(isPresented: store.unlockBinding(anchor), arrowEdge: .bottom) {
            CombineUnlockSheet(ids: store.unlocking ?? [])
        }
    }
}

/// Unlock…'s password prompt (`view.rs` `unlock_prompt`).
struct CombineUnlockSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let ids: [UInt64]
    @State private var password = ""
    @State private var show = false
    @State private var wrong = false
    @FocusState private var focused: Bool

    var body: some View {
        let store = model.home.combine
        let files = store.rows.filter { ids.contains($0.id) }
        DialogScaffold(symbol: Symbols.name(for: "lock"),
                       title: files.count == 1 ? String(localized: "Unlock \(files[0].name)") : String(localized: "Unlock \(files.count) files"),
                       subtitle: files.allSatisfy { $0.lock == .permissions }
                           ? String(localized: "Enter the permissions password to allow merging.")
                           : String(localized: "Enter the password that opens it."),
                       width: 360) {
            VStack(alignment: .leading, spacing: 6) {
                if files.count > 1 {
                    Text("The same password is tried on each file.").font(Typography.secondary).foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Group {
                        if show {
                            TextField("Password", text: $password)
                        } else {
                            SecureField("Password", text: $password)
                        }
                    }
                    .textFieldStyle(.soft)
                    .focused($focused)
                    .onSubmit(submit)
                    .onChange(of: password) { wrong = false }
                    IconButton(show ? "eye.slash" : "eye", help: show ? "Hide password" : "Show password", size: Metrics.headerButton, symbolSize: 12) { show.toggle() }
                }
                if wrong {
                    Text("Wrong password").font(Typography.body).foregroundStyle(Palette.danger)
                }
                Text("The password is only used to read the file; it isn't saved.")
                    .font(Typography.secondary).foregroundStyle(.secondary).padding(.top, 4)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Unlock"), primaryEnabled: !password.isEmpty, cancel: { dismiss() }, primary: submit)
        }
        .onAppear { focused = true }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        if model.home.combine.unlock(ids, password: password) {
            dismiss()
        } else {
            wrong = true
            focused = true
        }
    }
}
