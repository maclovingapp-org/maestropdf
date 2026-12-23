import SwiftUI

/// The Prepare a form left panel: the catalogue group's items with the Preview / Edit fields pill
/// above them (upstream `panels/tools.rs`, group "form").
struct PrepareFormPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let group = model.group("form")
        let store = FormsStore.shared
        VStack(spacing: 0) {
            ToolsPanelHeader(title: group?.label ?? String(localized: "Prepare a form")) {
                if model.mode == .allTools || model.mode == .read { BackToAllToolsButton() }
            }
            Divider().padding(.horizontal, Metrics.rowInset)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        PillButton(title: store.preview ? String(localized: "Edit fields") : String(localized: "Preview"), isPrimary: store.preview) {
                            store.preview.toggle()
                            if store.preview { model.quickTool = .select }
                        }
                        .help("Try the form as people filling it in will see it")
                        Spacer()
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 4)
                    ForEach(group?.sections ?? [], id: \.title) { section in
                        if !section.title.isEmpty { SectionHeading(title: section.title).padding(.horizontal, 6) }
                        ForEach(section.items, id: \.command) { item in
                            ToolItemRow(item: item, hue: group.map { Pastel.hue(red: $0.hueRed, green: $0.hueGreen, blue: $0.hueBlue) })
                                .help("\(item.label) — \(item.command)")
                        }
                    }
                }
                .padding(.horizontal, Metrics.rowInset - 6)
                .padding(.vertical, 8)
            }
        }
    }
}
