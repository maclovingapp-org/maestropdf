import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Add a stamp (left panel): Dynamic, Sign Here and Standard Business stamps, then the custom
/// stamps (upstream `panels/edit.rs::stamp_palette` and `stamps_ui::palette_section`).
struct StampPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = ReviewToolsStore.shared
        VStack(spacing: 0) {
            ToolsPanelHeader(title: model.group("stamp")?.label ?? String(localized: "Add a stamp")) {
                if model.mode == .allTools || model.mode == .read { BackToAllToolsButton() }
            }
            Divider().padding(.horizontal, Metrics.rowInset)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Choose a stamp, then click on the page to place it.")
                        .font(Typography.secondary)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 2)
                    ForEach([StampSection.dynamic, .signHere, .standardBusiness], id: \.self) { section in
                        SectionHeading(title: title(section)).padding(.horizontal, 6)
                        ForEach(store.stamps.filter { $0.section == section }, id: \.id) { stamp in
                            StampRow(stamp: stamp, isActive: model.quickTool == .stamp(stamp.id)) {
                                model.quickTool = .stamp(stamp.id)
                            }
                        }
                    }
                    CustomStampsSection()
                }
                .padding(.horizontal, Metrics.rowInset - 6)
                .padding(.vertical, 8)
            }
        }
    }

    private func title(_ s: StampSection) -> String {
        switch s {
        case .dynamic: String(localized: "Dynamic")
        case .signHere: String(localized: "Sign Here")
        case .standardBusiness: String(localized: "Standard Business")
        }
    }
}

/// One stamp of the palette: a 38 pt row with the stamp's chip.
private struct StampRow: View {
    let stamp: StampInfo
    let isActive: Bool
    let action: () -> Void
    @State private var isHovered = false

    private var ink: Color { Color(.sRGB, red: Double(stamp.red), green: Double(stamp.green), blue: Double(stamp.blue)) }

    var body: some View {
        Button(action: action) {
            HStack {
                StampChip(stamp: stamp, ink: ink).frame(maxWidth: 200, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 38)
            .background {
                RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                    .fill(isActive ? Palette.selectionFill : (isHovered ? Palette.hover.opacity(0.7) : .clear))
            }
            .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
        .accessibilityLabel(Text(stamp.label))
        .accessibilityAddTraits(isActive ? [.isSelected, .isButton] : .isButton)
        .help(stamp.label)
    }
}

/// The stamp as the palette draws it: Sign Here as an arrow in the stamp's colour with a white
/// label; the others as an outlined, tinted label (Dynamic with its by-line).
private struct StampChip: View {
    let stamp: StampInfo
    let ink: Color

    var body: some View {
        if stamp.section == .signHere {
            Text(stamp.label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 18)
                .padding(.trailing, 8)
                .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                .background(ArrowTag().fill(ink))
        } else {
            VStack(spacing: 0) {
                Text(stamp.label).font(.system(size: 11, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                if stamp.section == .dynamic {
                    Text("By name at time, date").font(.system(size: 7.5)).lineLimit(1)
                }
            }
            .foregroundStyle(ink)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(ink.opacity(0.1)))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(ink, lineWidth: 1.5))
        }
    }
}

/// The Sign Here chip: a tag pointing left.
private struct ArrowTag: Shape {
    func path(in rect: CGRect) -> Path {
        let tip = rect.height * 0.45
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.minX + tip, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + tip, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

/// The palette's Custom section: the library by category, then Create custom stamp….
private struct CustomStampsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = ReviewToolsStore.shared
        let categories = Array(Set(store.customStamps.map(\.category))).sorted()
        SectionHeading(title: String(localized: "Custom")).padding(.horizontal, 6)
        ForEach(categories, id: \.self) { category in
            Text(category).font(Typography.secondary).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.top, 2)
            ForEach(Array(store.customStamps.enumerated()).filter { $0.element.category == category }, id: \.element.id) { i, stamp in
                Button { model.quickTool = .customStamp(i) } label: {
                    CompactRow(symbol: Symbols.name(for: "stamp"), title: stamp.name, isSelected: model.quickTool == .customStamp(i))
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Delete stamp", role: .destructive) {
                        store.customStamps.remove(at: i)
                        model.quickTool = .select
                    }
                }
            }
        }
        PillButton(title: String(localized: "Create custom stamp…")) { StampActions.pickFile(model) }
            .help("From a PDF page or an image")
            .padding(.horizontal, 6)
            .padding(.top, 6)
    }
}

@MainActor
enum StampActions {
    /// Create ▸ choose a PDF or an image for a new custom stamp.
    static func pickFile(_ model: AppModel) {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Select a file for the stamp")
        panel.message = String(localized: "PDF or image")
        let types = ["pdf", "png", "jpg", "jpeg", "tif", "tiff", "gif", "bmp", "jp2", "j2k", "jpx"].compactMap { UTType(filenameExtension: $0) }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            start(model, file: url.lastPathComponent, data: data)
        } catch {
            model.toast(String(localized: "Couldn’t read \(url.path): \(error.reviewMessage)"))
        }
    }

    static func start(_ model: AppModel, file: String, data: Data) {
        guard UInt64(data.count) <= maxStampBytes() else {
            model.toast(String(localized: "\(file) is too large for a stamp (at most 4 MB)"))
            return
        }
        let store = ReviewToolsStore.shared
        let name = file.split(separator: ".", omittingEmptySubsequences: false).dropLast().joined(separator: ".")
        store.stampDraft = StampDraft(file: file, data: data, category: store.customStamps.last?.category ?? String(localized: "My stamps"), name: name.isEmpty ? file : name)
        model.activeDialog = "review.create_stamp"
    }
}

/// Create Custom Stamp: the chosen file, its category and name.
struct CreateStampSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var category = ""
    @State private var name = ""

    var body: some View {
        let store = ReviewToolsStore.shared
        let categories = Array(Set(store.customStamps.map(\.category))).sorted()
        DialogScaffold(symbol: Symbols.name(for: "stamp"), title: String(localized: "Create custom stamp"),
                       subtitle: String(localized: "Adds the chosen file to your stamps under a category and a name."), width: 400) {
            VStack(alignment: .leading, spacing: 10) {
                Text("From \(store.stampDraft?.file ?? "")").font(Typography.body).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Form {
                    LabeledContent("Category:") {
                        HStack(spacing: 4) {
                            TextField("Category:", text: $category, prompt: Text("e.g. My stamps")).labelsHidden()
                            if !categories.isEmpty {
                                Menu {
                                    ForEach(categories, id: \.self) { c in Button(c) { category = c } }
                                } label: { EmptyView() }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                                .accessibilityLabel("Existing categories")
                            }
                        }
                    }
                    TextField("Name:", text: $name)
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"),
                          primaryEnabled: !(category.trimmingCharacters(in: .whitespaces).isEmpty || name.trimmingCharacters(in: .whitespaces).isEmpty),
                          cancel: { close() }, primary: { save() })
        }
        .onAppear {
            category = store.stampDraft?.category ?? ""
            name = store.stampDraft?.name ?? ""
        }
    }

    private func close() {
        ReviewToolsStore.shared.stampDraft = nil
        dismiss()
    }

    /// Save the stamp in the library and choose it.
    private func save() {
        let store = ReviewToolsStore.shared
        guard let d = store.stampDraft else { return close() }
        store.customStamps.append(CustomStamp(category: category.trimmingCharacters(in: .whitespaces), name: name.trimmingCharacters(in: .whitespaces), file: d.file, data: d.data))
        model.quickTool = .customStamp(store.customStamps.count - 1)
        close()
    }
}
