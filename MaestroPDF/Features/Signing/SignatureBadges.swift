import SwiftUI

/// Validation badges over signed, visible signature widgets (upstream `page_input.rs`, viewer
/// chrome only: an outline in the verdict's colour and its icon, the verdict as the tooltip).
/// A click on a signed one opens the Signatures panel at it; on an empty field it starts signing.
struct SignatureBadges: View {
    @Environment(AppModel.self) private var model
    let context: PageContext

    var body: some View {
        let sigs = SignatureCache.list(model: model, tab: context.tab).filter { $0.page == UInt32(context.page) && $0.widget != nil }
        let selecting = model.quickTool == .select || model.quickTool == .hand
        ZStack(alignment: .topLeading) {
            ForEach(sigs, id: \.field) { s in
                if let w = s.widget, w.count == 4 {
                    let r = context.overlayRect(x0: w[0], y0: w[1], x1: w[2], y1: w[3])
                    badge(s, rect: r, clickable: selecting && model.activeTabID == context.tab.id)
                }
            }
        }
        .frame(width: context.pointSize.width * context.scale, height: context.pointSize.height * context.scale, alignment: .topLeading)
    }

    @ViewBuilder
    private func badge(_ s: SignatureRecord, rect: CGRect, clickable: Bool) -> some View {
        let look = SignatureLook.style(s.status)
        let side = min(16, max(9, min(rect.width, rect.height) * 0.6))
        ZStack(alignment: .topTrailing) {
            if s.signed {
                Rectangle().strokeBorder(look.color, lineWidth: 1.5).padding(-1.5)
                Image(icon: look.symbol)
                    .font(.system(size: side * 0.8, weight: .semibold))
                    .foregroundStyle(look.color)
                    .frame(width: side, height: side)
                    .background(Circle().fill(Color.white))
                    .offset(x: side / 2, y: -side / 2)
            }
            if clickable {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { open(s) }
                    // Assistive input (VoiceOver, Switch Control) activates it like a click.
                    .accessibilityAction { open(s) }
            }
        }
        .frame(width: rect.width, height: rect.height)
        .offset(x: rect.minX, y: rect.minY)
        .help(s.summary)
        .allowsHitTesting(clickable)
        .accessibilityElement()
        .accessibilityLabel(Text(s.signed ? s.summary : String(localized: "Unsigned signature field: \(s.field)")))
    }

    private func open(_ s: SignatureRecord) {
        if s.signed {
            SigningState.shared.expandedSignatures.insert(s.field)
            model.rightPanel = .signatures
            model.lastRightPanel = .signatures
        } else {
            SigningCommands.startSigning(model: model, page: context.page, rect: nil, field: s.field, certify: nil)
        }
    }
}

/// The active documents' signature lists, read again when a document's pixels change (an edit,
/// a signing, or a change of trust).
@MainActor
enum SignatureCache {
    private static var lists: [UInt64: (revision: Int, list: [SignatureRecord])] = [:]

    static func list(model: AppModel, tab: DocumentTab) -> [SignatureRecord] {
        if let hit = lists[tab.id], hit.revision == tab.revision { return hit.list }
        let list = (try? model.engine.signatureList(document: tab.id)) ?? []
        lists[tab.id] = (tab.revision, list)
        return list
    }
}
