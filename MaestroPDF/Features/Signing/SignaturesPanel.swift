import AppKit
import SwiftUI

/// The Signatures inspector (upstream `sign_ui/panel.rs`): Validate all, then each signature
/// field as a collapsible entry with its verdict, details and actions.
struct SignaturesPanel: View {
    @Environment(AppModel.self) private var model
    @State private var state = SigningState.shared

    var body: some View {
        let sigs = model.activeTab.map { SignatureCache.list(model: model, tab: $0) } ?? []
        VStack(spacing: 0) {
            InspectorHeader(title: RightPanel.signatures.title, count: sigs.isEmpty ? nil : "\(sigs.count)")
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        PillButton(title: String(localized: "Validate all")) { model.run("sign.validate") }
                        Spacer()
                    }
                    .padding(.bottom, 4)
                    if sigs.isEmpty {
                        EmptyStateView(symbol: Symbols.name(for: "signature"), message: String(localized: "This document has no signatures."))
                    }
                    ForEach(sigs, id: \.field) { s in
                        SignatureEntry(signature: s, isOpen: state.expandedSignatures.contains(s.field)) {
                            if state.expandedSignatures.contains(s.field) { state.expandedSignatures.remove(s.field) } else { state.expandedSignatures.insert(s.field) }
                        }
                    }
                }
                .padding(.horizontal, Metrics.panelPadding)
                .padding(.bottom, 20)
            }
        }
        .onAppear { SigningState.shared.restoreTrust(engine: model.engine) }
    }
}

/// How each verdict looks, shared by the panel and the notice bar.
enum SignatureLook {
    static func style(_ s: SignatureRecord) -> (symbol: String, color: Color) {
        guard s.signed else { return (Symbols.name(for: "pen-line"), Color.secondary) }
        return style(s.status)
    }

    static func style(_ v: SignatureVerdict) -> (symbol: String, color: Color) {
        switch v {
        case .valid: (Symbols.name(for: "circle-check"), Palette.success)
        case .unknown: (Symbols.name(for: "triangle-alert"), Palette.warning)
        case .invalid: (Symbols.name(for: "circle-x"), Palette.danger)
        }
    }
}

struct SignatureEntry: View {
    @Environment(AppModel.self) private var model
    let signature: SignatureRecord
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        let s = signature
        let look = SignatureLook.style(s)
        VStack(alignment: .leading, spacing: 4) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(icon: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Image(icon: look.symbol).foregroundStyle(look.color)
                    Text(heading).font(Typography.bodyEmphasis).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(heading))
            .accessibilityHint(Text(isOpen ? "Collapse" : "Expand"))
            if isOpen { details.padding(.leading, 34).padding(.bottom, 8) }
        }
        .padding(.vertical, 4)
    }

    private var heading: String {
        let s = signature
        guard s.signed else { return String(localized: "Unsigned signature field: \(s.field)") }
        switch (s.certify != nil, s.signer) {
        case (true, .some(let n)): return String(localized: "Rev. \(s.revision): Certified by \(n)")
        case (true, nil): return String(localized: "Rev. \(s.revision): Certified by an unknown signer")
        case (false, .some(let n)): return String(localized: "Rev. \(s.revision): Signed by \(n)")
        case (false, nil): return String(localized: "Rev. \(s.revision): Signed by an unknown signer")
        }
    }

    @ViewBuilder private var details: some View {
        let s = signature
        if !s.signed {
            PillButton(title: String(localized: "Sign this field…"), isPrimary: true) {
                SigningCommands.startSigning(model: model, page: model.activeTab?.currentPage ?? 0, rect: nil, field: s.field, certify: nil)
            }
        } else {
            VStack(alignment: .leading, spacing: 3) {
                Text(verdict).font(Typography.bodyEmphasis)
                ForEach(Array(s.details.enumerated()), id: \.offset) { _, d in
                    Text("• \(d)").font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("Signature Details").font(Typography.bodyEmphasis).padding(.top, 4)
                if let r = s.reason { row(String(localized: "Reason"), r) }
                if let l = s.location { row(String(localized: "Location"), l) }
                if let d = s.date { row(String(localized: "Signing time"), d) }
                if let a = s.algorithm { row(String(localized: "Algorithm"), a) }
                if let c = s.certificate {
                    row(String(localized: "Signer"), c.subject)
                    row(String(localized: "Issued by"), c.issuer)
                    row(String(localized: "Valid"), String(localized: "\(c.notBefore) to \(c.notAfter)"))
                }
                if let p = s.page {
                    Button(String(localized: "Field: \(s.field) on page \(p + 1)")) { model.activeTab?.go(to: Int(p)) }
                        .buttonStyle(.textLink)
                        .font(Typography.secondary)
                } else {
                    row(String(localized: "Field"), s.field)
                }
                FlowButtons(signature: s).padding(.top, 4)
            }
        }
    }

    private var verdict: String {
        switch signature.status {
        case .valid: String(localized: "Signature is valid:")
        case .unknown: String(localized: "Signature validity is UNKNOWN:")
        case .invalid: String(localized: "Signature is INVALID:")
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        Text("\(k): \(v)").font(Typography.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}

/// Add to trusted certificates, View signed version, Show certificate…, Export certificate….
private struct FlowButtons: View {
    @Environment(AppModel.self) private var model
    let signature: SignatureRecord

    var body: some View {
        let s = signature
        // Side by side, wrapping onto the next line when the inspector is narrow (upstream
        // `horizontal_wrapped`).
        SignatureButtonFlow(spacing: 6) {
            if let c = s.certificate, s.status == .unknown {
                Button("Add to trusted certificates") { SigningCommands.trust(c, model: model) }
            }
            Button("View signed version") { SigningCommands.viewSignedVersion(s, model: model) }
            if let c = s.certificate {
                Button("Show certificate…") {
                    SigningState.shared.certChain = s.chain.isEmpty ? [c] : s.chain
                    model.activeDialog = SigningCommands.certificateDialog
                }
                Button("Export certificate…") { SigningCommands.export(c, model: model) }
            }
        }
        .controlSize(.small)
    }
}

/// Lays its buttons out in a row, wrapping onto new lines when they don't fit.
struct SignatureButtonFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = Self.rows(width: proposal.width ?? .infinity, sizes: subviews.map { $0.sizeThatFits(.unspecified) }, spacing: spacing)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width.map { min(width, $0) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var y = bounds.minY
        for row in Self.rows(width: bounds.width, sizes: sizes, spacing: spacing) {
            var x = bounds.minX
            for i in row.items {
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - sizes[i].height) / 2), proposal: ProposedViewSize(sizes[i]))
                x += sizes[i].width + spacing
            }
            y += row.height + spacing
        }
    }

    struct Row: Equatable {
        var items: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    /// Which items go on which line for a given width (an item wider than the line gets one).
    static func rows(width: CGFloat, sizes: [CGSize], spacing: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (i, size) in sizes.enumerated() {
            if !row.items.isEmpty, row.width + spacing + size.width > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append(i)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}
