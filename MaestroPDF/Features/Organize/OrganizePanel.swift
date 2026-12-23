import AppKit
import SwiftUI

/// The Organize pages left panel (upstream `panels/organize_panel.rs`): the pages selected, page
/// options (rotate, delete, extract, Insert, Replace, Split, Bates numbering), page setup (boxes,
/// crop, transitions, templates, printing), and page labels and properties.
struct OrganizePanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: String(localized: "Organize pages")) {
                IconButton("chevron.left", help: "Back to all tools", size: Metrics.headerButton, symbolSize: 12) {
                    model.leftPanel = .allTools
                    model.switchMode(.allTools)
                }
            } trailing: {
                IconButton("xmark", help: "Close panel", size: Metrics.headerButton, symbolSize: 12) { Organize.close(model) }
            }
            .padding(.horizontal, Metrics.rowInset)
            Divider().padding(.horizontal, Metrics.rowInset)
            if let tab = model.activeTab {
                OrganizePanelBody(tab: tab)
            }
        }
    }
}

private struct OrganizePanelBody: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab

    var body: some View {
        let editable = model.isEnabled("page.rotate")
        let targets = Organize.targets(tab)
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                SectionHeading(title: String(localized: "Pages selected")).padding(.horizontal, 6)
                PageSelectionField(tab: tab).padding(.horizontal, 6)

                SectionHeading(title: String(localized: "Page options")).padding(.horizontal, 6)
                HStack(spacing: 6) {
                    IconButton(Symbols.name(for: "rotate-ccw"), help: "Rotate counterclockwise", size: 34, symbolSize: 16) {
                        Organize.rotate(model, degrees: -90)
                    }
                    IconButton(Symbols.name(for: "rotate-cw"), help: "Rotate clockwise", size: 34, symbolSize: 16) {
                        Organize.rotate(model, degrees: 90)
                    }
                    // A document keeps at least one page.
                    IconButton(Symbols.name(for: "trash-2"), help: "Delete pages (Delete)", size: 34, symbolSize: 16) {
                        Organize.delete(model)
                    }
                    .disabled(targets.count >= tab.pageCount)
                    IconButton(Symbols.name(for: "file-output"), help: "Extract pages to a new document", size: 34, symbolSize: 16) {
                        Organize.openExtract(model)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.bottom, 2)
                .disabled(!editable)

                Group {
                    // A submenu: it opens beside the row, as the upstream app's does.
                    SideMenuRow(icon: "file-plus-2", title: String(localized: "Insert"), items: [
                        (String(localized: "Insert a blank page after the selection"), { Organize.insertBlank(model) }),
                        (String(localized: "Insert pages from a file…"), { Organize.insertFromFile(model) }),
                        (String(localized: "Duplicate pages"), { model.run("page.duplicate") }),
                    ])
                    OrganizeRowButton(icon: "replace", title: String(localized: "Replace")) { Organize.replaceFromFile(model) }
                    OrganizeRowButton(icon: "scissors", title: String(localized: "Split")) { Organize.openSplit(model) }
                }
                .disabled(!editable)
                OrganizeRowButton(icon: "hash", title: String(localized: "Bates numbering")) { model.run("edit.bates") }

                Divider().padding(.vertical, 6).padding(.horizontal, 6)
                OrganizeRowButton(icon: "square-dashed-mouse-pointer", title: String(localized: "Set page boxes")) { model.run("page.boxes") }
                OrganizeRowButton(icon: "crop", title: String(localized: "Crop pages")) { model.run("page.crop") }
                OrganizeRowButton(icon: "printer", title: String(localized: "Print pages")) { model.run("print.dialog") }

                Divider().padding(.vertical, 6).padding(.horizontal, 6)
                OrganizeRowButton(icon: "tag", title: String(localized: "Page labels")) { model.run("page.number") }
                OrganizeRowButton(icon: "info", title: String(localized: "Page properties")) { model.run("page.properties") }
            }
            .padding(.horizontal, Metrics.rowInset - 6)
            .padding(.top, 2)
            .padding(.bottom, 16)
        }
    }
}

/// One panel row: a monochrome icon and the label; a menu row ends in a small chevron.
struct OrganizeRow: View {
    let icon: String
    let title: String
    var opensMenu = false
    var planned = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        CompactRow(symbol: Symbols.name(for: icon), title: title, isDimmed: planned || !isEnabled) {
            if opensMenu {
                Image(icon: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .opacity(planned ? 0.6 : 1)
    }
}

/// A row whose menu opens to its right, level with it, like a submenu (the upstream app's Insert row).
struct SideMenuRow: View {
    let icon: String
    let title: String
    let items: [(String, () -> Void)]
    @State private var anchor = MenuAnchor()

    var body: some View {
        Button { anchor.show(items) } label: {
            OrganizeRow(icon: icon, title: title, opensMenu: true)
        }
        .buttonStyle(.plain)
        .background(MenuAnchorView(anchor: anchor))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text("Opens a menu"))
    }
}

/// Pops an AppKit menu at the trailing edge of the view it is laid behind.
@MainActor
final class MenuAnchor: NSObject {
    fileprivate weak var view: NSView?
    private var actions: [() -> Void] = []

    func show(_ items: [(String, () -> Void)]) {
        guard let view else { return }
        let menu = NSMenu()
        actions = items.map(\.1)
        for (i, item) in items.enumerated() {
            let entry = NSMenuItem(title: item.0, action: #selector(pick(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = i
            menu.addItem(entry)
        }
        // The first item level with the row, just past its trailing edge.
        menu.popUp(positioning: menu.items.first, at: NSPoint(x: view.bounds.maxX + 4, y: view.isFlipped ? view.bounds.minY : view.bounds.maxY), in: view)
    }

    @objc private func pick(_ sender: NSMenuItem) {
        guard actions.indices.contains(sender.tag) else { return }
        actions[sender.tag]()
    }
}

private struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}

/// A row that runs an action; a planned row is faint and says "Planned" when hovered.
struct OrganizeRowButton: View {
    let icon: String
    let title: String
    var planned = false
    let action: () -> Void

    var body: some View {
        if planned {
            OrganizeRow(icon: icon, title: title, planned: true)
                .help("Planned")
                .accessibilityElement(children: .combine)
                .accessibilityHint("Planned")
        } else {
            Button(action: action) { OrganizeRow(icon: icon, title: title) }
                .buttonStyle(.plain)
        }
    }
}

/// The "Pages selected" field (upstream `PageSelectionInput`): typed pages apply on Enter or when
/// the field loses focus, Esc reverts, and the chevron menu picks pages by kind. With nothing
/// selected the hint shows the current page, which actions apply to.
struct PageSelectionField: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    @State private var text = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                TextField(String(tab.currentPage + 1), text: $text)
                    .textFieldStyle(.soft)
                    .focused($focused)
                    .onSubmit(commit)
                    .onKeyPress(.escape) {
                        revert()
                        focused = false
                        return .handled
                    }
                    .accessibilityLabel("Selected pages")
                Menu {
                    Button("All pages") { choose(Organize.filtered(model, tab, parity: .both, orientation: .both)) }
                    Button("Even pages") { choose(Organize.filtered(model, tab, parity: .even, orientation: .both)) }
                    Button("Odd pages") { choose(Organize.filtered(model, tab, parity: .odd, orientation: .both)) }
                    Button("Landscape pages") { choose(Organize.filtered(model, tab, parity: .both, orientation: .landscape)) }
                    Button("Portrait pages") { choose(Organize.filtered(model, tab, parity: .both, orientation: .portrait)) }
                    Button("None") { choose([]) }
                } label: {
                    Image(icon: "chevron.down").font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .menuStyle(.button)
                .buttonStyle(IconButtonStyle())
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Select pages")
                .accessibilityLabel("Select pages")
            }
            if let error {
                Text(error).font(Typography.secondary).foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear(perform: revert)
        .onChange(of: tab.selectedPages) { _, _ in revert() }
        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
    }

    private func formatted() -> String { formatPageSelection(pages: tab.selectedPages.sorted().pageIndices) }

    private func revert() {
        text = formatted()
        error = nil
    }

    private func commit() {
        guard text != formatted() else {
            error = nil
            return
        }
        do {
            let pages = try parsePageSelection(text: text, pageCount: UInt32(tab.pageCount)).map { Int($0) }
            Organize.select(tab, pages)
            text = formatted()
            error = nil
        } catch {
            self.error = error.organizeMessage
        }
    }

    private func choose(_ pages: [Int]) {
        Organize.select(tab, pages)
        text = formatted()
        error = nil
    }
}
