import SwiftUI

/// The Fill & Sign left panel (upstream `panels/tools.rs` for `fill_sign`): the Fill items without
/// Signature and Initials, then "Sign yourself" with the saved signature and initials.
struct FillSignPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let group = model.group("fill_sign")
        let hue = group.map { Pastel.hue(red: $0.hueRed, green: $0.hueGreen, blue: $0.hueBlue) }
        VStack(spacing: 0) {
            ToolsPanelHeader(title: group?.label ?? String(localized: "Fill & Sign")) {
                if model.mode == .allTools || model.mode == .read { BackToAllToolsButton() }
            }
            Divider().padding(.horizontal, Metrics.rowInset)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(group?.sections ?? [], id: \.title) { section in
                        if !section.title.isEmpty { SectionHeading(title: section.title).padding(.horizontal, 6) }
                        ForEach(section.items.filter { !Self.isSignatureItem($0.command) }, id: \.command) { item in
                            ToolItemRow(item: item, hue: hue)
                        }
                    }
                    SectionHeading(title: String(localized: "Sign yourself")).padding(.horizontal, 6)
                    SignatureEntries { model.run($0) }
                        .padding(.horizontal, 6)
                }
                .padding(.horizontal, Metrics.rowInset - 6)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
        }
    }

    static func isSignatureItem(_ command: String) -> Bool {
        command.hasPrefix("sign.fill.signature") || command.hasPrefix("sign.fill.initials")
    }
}

/// Saved previews and add / change / remove controls for the signature and the initials
/// (upstream `signature_entries`), shared by the left panel and the hotbar flyout.
struct SignatureEntries: View {
    @Environment(AppModel.self) private var model
    let run: (String) -> Void

    var body: some View {
        let state = SigningState.shared
        VStack(alignment: .leading, spacing: 6) {
            entry(saved: state.signature, initials: false, what: String(localized: "signature"), use: "sign.fill.signature", change: "sign.fill.signature.change", remove: "sign.fill.signature.remove")
            entry(saved: state.initials, initials: true, what: String(localized: "initials"), use: "sign.fill.initials", change: "sign.fill.initials.change", remove: "sign.fill.initials.remove")
        }
    }

    @ViewBuilder
    private func entry(saved: SavedSignature?, initials: Bool, what: String, use: String, change: String, remove: String) -> some View {
        if let saved {
            let on = model.quickTool == .fill(initials ? FillTool.initials.rawValue : FillTool.signature.rawValue)
            SavedSignatureRow(saved: saved, isOn: on, useLabel: String(localized: "Use \(what)"), placeLabel: String(localized: "Place saved \(what)"), changeLabel: String(localized: "Change \(what)"), removeLabel: String(localized: "Remove saved \(what)")) { action in
                switch action {
                case .use: run(use)
                case .change: run(change)
                case .remove: run(remove)
                }
            }
        } else {
            Button { run(use) } label: {
                Label(String(localized: "Add \(what)"), icon: Symbols.name(for: "plus"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.pill)
            .controlSize(.regular)
        }
    }
}

struct SavedSignatureRow: View {
    enum Action { case use, change, remove }
    let saved: SavedSignature
    let isOn: Bool
    let useLabel: String
    let placeLabel: String
    let changeLabel: String
    let removeLabel: String
    let act: (Action) -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button { act(.use) } label: {
                SavedSignatureView(saved: saved)
                    .padding(8)
                    .frame(maxWidth: .infinity, minHeight: 52, maxHeight: 52)
                    .background(Palette.paper, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(isOn || isHovered ? Palette.accent : Palette.separator, lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .trackingHover($isHovered)
            .help(placeLabel)
            .accessibilityLabel(useLabel)
            .accessibilityAddTraits(isOn ? [.isSelected, .isButton] : .isButton)
            IconButton(Symbols.name(for: "pencil"), help: LocalizedStringKey(changeLabel), size: Metrics.headerButton, symbolSize: 12) { act(.change) }
            IconButton(Symbols.name(for: "x"), help: LocalizedStringKey(removeLabel), size: Metrics.headerButton, symbolSize: 12) { act(.remove) }
        }
        .padding(3)
        .background {
            if isOn { RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.selectionFill) }
        }
    }
}
