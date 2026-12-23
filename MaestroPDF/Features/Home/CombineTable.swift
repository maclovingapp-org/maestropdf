import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension CombineRow: Identifiable {
    /// The Modified column's sort value (unknown times last).
    var modifiedKey: Int64 { modified ?? Int64.max }
    /// The Warnings column's sort value: can't be combined, has warnings, fine.
    var severityKey: Int { !errors.isEmpty ? 0 : (warnings.isEmpty ? 2 : 1) }
}

/// What a row or card drag carries: a file or a page of the list as it was when the drag began.
enum CombineDrag {
    static let filePrefix = "maestro-combine-file:"
    static let pagePrefix = "maestro-combine-page:"

    static func file(_ id: UInt64, revision: UInt64) -> String { "\(filePrefix)\(id):\(revision)" }
    static func page(_ id: UInt64, nth: UInt32, revision: UInt64) -> String { "\(pagePrefix)\(id):\(nth):\(revision)" }

    /// (id, revision) of a dragged file.
    static func parseFile(_ s: String) -> (UInt64, UInt64)? {
        guard s.hasPrefix(filePrefix) else { return nil }
        let parts = s.dropFirst(filePrefix.count).split(separator: ":").compactMap { UInt64($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    /// (id, nth, revision) of a dragged page.
    static func parsePage(_ s: String) -> (UInt64, UInt32, UInt64)? {
        guard s.hasPrefix(pagePrefix) else { return nil }
        let parts = s.dropFirst(pagePrefix.count).split(separator: ":").compactMap { UInt64($0) }
        guard parts.count == 3, let nth = UInt32(exactly: parts[1]) else { return nil }
        return (parts[0], nth, parts[2])
    }
}

/// The list view (`combine_ui/table.rs`): sortable, movable and resizable columns, a drag grip,
/// the Pages field and the warnings of each file.
struct CombineTable: View {
    @Environment(AppModel.self) private var model
    @State private var columns = CombineTable.loadColumns()

    static let columnsKey = "combineColumns"

    static func loadColumns() -> TableColumnCustomization<CombineRow> {
        guard let data = AppModel.storage.data(forKey: columnsKey),
              let saved = try? JSONDecoder().decode(TableColumnCustomization<CombineRow>.self, from: data) else { return TableColumnCustomization() }
        return saved
    }

    var body: some View {
        let store = model.home.combine
        let revision = store.state?.revision ?? 0
        Table(of: CombineRow.self, selection: selection(store), sortOrder: sortOrder(store), columnCustomization: customization) {
            TableColumn("") { (row: CombineRow) in
                Image(icon: "line.3.horizontal").font(.system(size: 11)).foregroundStyle(.tertiary)
                    .help("Drag to reorder")
                    .accessibilityHidden(true)
            }
            .width(18)
            .customizationID("grip")
            .disabledCustomizationBehavior(.all)

            TableColumn("File name", value: \CombineRow.name) { row in
                HStack(spacing: 6) {
                    Image(icon: Symbols.name(for: "file-text")).foregroundStyle(.secondary)
                    Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name)
                }
            }
            .width(min: 120, ideal: 260)
            .customizationID("name")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Pages", value: \CombineRow.pages) { row in
                CombinePagesCell(row: row)
            }
            .width(min: 110, ideal: 170)
            .customizationID("pages")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Size", value: \CombineRow.size) { row in
                Text(HomeFormat.size(row.size)).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 60, ideal: 84)
            .customizationID("size")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Modified", value: \CombineRow.modifiedKey) { row in
                if let m = row.modified {
                    Text(HomeFormat.ago(m)).foregroundStyle(.secondary).help(HomeFormat.utcStamp(m))
                } else {
                    Text("—").foregroundStyle(.tertiary)
                }
            }
            .width(min: 80, ideal: 110)
            .customizationID("modified")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Warnings", value: \CombineRow.severityKey) { row in
                CombineWarningsCell(row: row)
            }
            .width(min: 100, ideal: 220)
            .customizationID("warnings")
            .disabledCustomizationBehavior(.visibility)
        } rows: {
            ForEach(store.rows) { row in
                TableRow(row)
                    .itemProvider { NSItemProvider(object: CombineDrag.file(row.id, revision: revision) as NSString) }
            }
            .onInsert(of: [.fileURL, .plainText]) { index, providers in
                insert(providers, at: index, revision: revision)
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: UInt64.self) { ids in
            let rows = store.rows.filter { ids.contains($0.id) }
            if rows.contains(where: { $0.lock != nil }), let first = rows.first(where: { $0.lock != nil }) {
                Button { store.askPassword(for: first.id, from: .row(first.id)) } label: { Label("Unlock…", icon: Symbols.name(for: "lock-open")) }
            }
            if !rows.isEmpty {
                Button(role: .destructive) { store.select(ids); store.removeSelected() } label: {
                    Label(rows.count == 1 ? String(localized: "Remove \(rows[0].name)") : String(localized: "Remove \(rows.count) files"), icon: Symbols.name(for: "trash-2"))
                }
            }
            if ids.isEmpty {
                Button("Reset columns", action: resetColumns)
            }
        } primaryAction: { ids in
            if let id = ids.first, store.rows.first(where: { $0.id == id })?.previewable == true { store.preview = (id, 0) }
        }
        .onKeyPress(.space) {
            store.previewSelected()
            return .handled
        }
        .onKeyPress(keys: [.upArrow, .downArrow], phases: .down) { press in
            guard press.modifiers.contains(.option) else { return .ignored }
            store.moveSelection(up: press.key == .upArrow)
            return .handled
        }
        .onDeleteCommand { store.removeSelected() }
        // A right-click on a column heading offers Reset columns (upstream `table.rs` `heading`).
        .background(HeadingMenu(title: String(localized: "Reset columns"), action: resetColumns))
    }

    private func resetColumns() {
        columns = TableColumnCustomization()
        AppModel.storage.removeObject(forKey: Self.columnsKey)
    }

    /// The columns' order and widths, kept in the settings.
    private var customization: Binding<TableColumnCustomization<CombineRow>> {
        Binding(get: { columns }, set: { new in
            columns = new
            if let data = try? JSONEncoder().encode(new) { AppModel.storage.set(data, forKey: Self.columnsKey) }
        })
    }

    private func selection(_ store: CombineStore) -> Binding<Set<UInt64>> {
        Binding(get: { Set(store.rows.filter(\.selected).map(\.id)) }, set: { store.select($0) })
    }

    /// The column the list is sorted by, read from and written to the engine's list.
    private func sortOrder(_ store: CombineStore) -> Binding<[KeyPathComparator<CombineRow>]> {
        Binding(get: {
            guard let key = store.state?.sortKey else { return [] }
            let order: SortOrder = (store.state?.sortAscending ?? true) ? .forward : .reverse
            switch key {
            case .name: return [KeyPathComparator(\CombineRow.name, order: order)]
            case .pages: return [KeyPathComparator(\CombineRow.pages, order: order)]
            case .size: return [KeyPathComparator(\CombineRow.size, order: order)]
            case .modified: return [KeyPathComparator(\CombineRow.modifiedKey, order: order)]
            case .warnings: return [KeyPathComparator(\CombineRow.severityKey, order: order)]
            }
        }, set: { new in
            guard let first = new.first else { return }
            let path = first.keyPath
            let key: CombineSortKey
            if path == \CombineRow.pages as PartialKeyPath<CombineRow> {
                key = .pages
            } else if path == \CombineRow.size as PartialKeyPath<CombineRow> {
                key = .size
            } else if path == \CombineRow.modifiedKey as PartialKeyPath<CombineRow> {
                key = .modified
            } else if path == \CombineRow.severityKey as PartialKeyPath<CombineRow> {
                key = .warnings
            } else {
                key = .name
            }
            store.sort(key, ascending: first.order == .forward)
        })
    }

    /// Rows dragged within the table move; files dragged from Finder join the list.
    private func insert(_ providers: [NSItemProvider], at index: Int, revision: UInt64) {
        let store = model.home.combine
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in store.add(urls: [url]) }
                }
            } else {
                _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                    guard let text = object as? String, let (id, rev) = CombineDrag.parseFile(text) else { return }
                    Task { @MainActor in store.dropFiles(id, revision: rev, gap: UInt32(max(index, 0))) }
                }
            }
        }
    }
}

/// The Pages field and how many pages it takes ("{k} of {n}").
private struct CombinePagesCell: View {
    @Environment(AppModel.self) private var model
    let row: CombineRow
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        let store = model.home.combine
        HStack(spacing: 6) {
            TextField("All pages", text: $text)
                .textFieldStyle(.plain)
                .padding(.horizontal, 5)
                .frame(width: 88, height: 20)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(row.rangeError != nil ? Palette.danger : Palette.separator, lineWidth: row.rangeError != nil ? 1.5 : 1))
                .focused($focused)
                .disabled(row.problem != nil)
                .help(row.rangeError ?? String(localized: "Pages of \(row.name) to combine, e.g. 1-3, 6"))
                .accessibilityLabel(String(localized: "Pages of \(row.name) to combine, e.g. 1-3, 6"))
                .onChange(of: text) { _, new in if new != row.range { store.setRange(row.id, new) } }
                .onChange(of: focused) { _, now in
                    if now {
                        store.select([row.id])
                        store.beginRangeEdit(row.id)
                    } else {
                        store.endRangeEdit()
                    }
                }
            Text(count).font(Typography.secondary).foregroundStyle(row.rangeError != nil ? AnyShapeStyle(Palette.danger) : AnyShapeStyle(.tertiary))
                .monospacedDigit()
        }
        .onAppear { text = row.range }
        .onChange(of: row.range) { _, new in if !focused || new != text { text = new } }
    }

    private var count: String {
        if row.problem != nil { return "—" }
        if let k = row.taken { return String(localized: "\(k) of \(row.pages)") }
        return String(localized: "? of \(row.pages)")
    }
}

/// Blocking problems first (red), then warnings, with Unlock… for a protected file.
private struct CombineWarningsCell: View {
    @Environment(AppModel.self) private var model
    let row: CombineRow

    var body: some View {
        // A protected file always shows its Unlock… link (the prompt opens under it).
        let first = row.errors.first ?? row.warnings.first ?? (row.lock != nil ? String(localized: "Password-protected") : nil)
        if let first {
            let isError = !row.errors.isEmpty || row.lock != nil
            HStack(spacing: 5) {
                Image(icon: Symbols.name(for: isError ? "circle-x" : "triangle-alert"))
                    .foregroundStyle(isError ? Palette.danger : Palette.warning)
                if row.lock != nil {
                    Button("Unlock…") { model.home.combine.askPassword(for: row.id, from: .row(row.id)) }
                        .buttonStyle(.textLink)
                        .help(row.lock == .permissions ? "Enter the permissions password to allow combining" : "Enter the password that opens it")
                        .unlockPrompt(model.home.combine, at: .row(row.id))
                }
                Text(first).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(isError ? AnyShapeStyle(Palette.danger) : AnyShapeStyle(.primary))
            }
            .help((row.errors + row.warnings).joined(separator: "\n"))
        }
    }
}

/// Puts a menu on the column headings of the table it is laid behind. SwiftUI's `Table` has no
/// hook for the heading's right-click menu, so the AppKit table is found next to this view.
private struct HeadingMenu: NSViewRepresentable {
    let title: String
    let action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.probe = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        let c = context.coordinator
        c.action = action
        c.title = title
        DispatchQueue.main.async { c.attach() }
    }

    @MainActor
    final class Coordinator: NSObject {
        weak var probe: NSView?
        weak var table: NSTableView?
        var action: () -> Void = {}
        var title = ""
        private lazy var menu: NSMenu = {
            let menu = NSMenu()
            let item = NSMenuItem(title: title, action: #selector(run), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            return menu
        }()

        @objc private func run() { action() }

        func attach() {
            if table == nil { table = findTable() }
            guard let header = table?.headerView else { return }
            menu.items.first?.title = title
            if header.menu !== menu { header.menu = menu }
        }

        /// The table whose frame is this view's: the nearest one under a shared ancestor.
        private func findTable() -> NSTableView? {
            guard let probe, let window = probe.window else { return nil }
            let target = probe.convert(probe.bounds, to: nil)
            var ancestor = probe.superview
            for _ in 0..<8 {
                guard let a = ancestor else { break }
                let tables = Self.tables(in: a)
                if let best = tables.min(by: { Self.distance($0, target) < Self.distance($1, target) }), best.window === window {
                    return best
                }
                ancestor = a.superview
            }
            return nil
        }

        private static func distance(_ table: NSTableView, _ target: CGRect) -> CGFloat {
            let frame = (table.enclosingScrollView ?? table).convert((table.enclosingScrollView ?? table).bounds, to: nil)
            return abs(frame.midX - target.midX) + abs(frame.midY - target.midY)
        }

        private static func tables(in view: NSView) -> [NSTableView] {
            var out: [NSTableView] = []
            var queue = [view]
            while !queue.isEmpty, out.count < 4 {
                let v = queue.removeFirst()
                if let t = v as? NSTableView { out.append(t); continue }
                queue.append(contentsOf: v.subviews)
            }
            return out
        }
    }
}
