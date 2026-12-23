import SwiftUI

/// Certificate Viewer (upstream `cert_viewer`): the chain on the left (root at the top), the
/// selected certificate's Summary, Details and Trust on the right.
struct CertificateViewerSheet: View {
    enum Tab: String, CaseIterable, Identifiable { case summary, details, trust; var id: String { rawValue } }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selected = 0
    @State private var tab: Tab = .summary
    @State private var trusted: [Data] = []

    var body: some View {
        let chain = SigningState.shared.certChain
        DialogScaffold(symbol: Symbols.name(for: "badge-check"), title: String(localized: "Certificate viewer"),
                       subtitle: String(localized: "Shows the details of a certificate and its chain."), width: 700) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(chain.indices.reversed().enumerated()), id: \.element) { depth, i in
                        Button { selected = i } label: {
                            Text(chain[i].displayName)
                                .font(Typography.body)
                                .lineLimit(1).truncationMode(.middle)
                                .padding(.horizontal, 6)
                                .frame(height: Metrics.rowHeight)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(selected == i ? Palette.selectionFill : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, CGFloat(depth) * 12)
                        .help(chain[i].displayName)
                        .accessibilityAddTraits(selected == i ? [.isSelected, .isButton] : .isButton)
                    }
                }
                .frame(width: 200, alignment: .topLeading)
                if chain.indices.contains(selected) {
                    let c = chain[selected]
                    VStack(alignment: .leading, spacing: 10) {
                        CapsuleSelector(items: Tab.allCases, selection: $tab, trackHeight: 30) { t in
                            switch t {
                            case .summary: Text("Summary")
                            case .details: Text("Details")
                            case .trust: Text("Trust")
                            }
                        }
                        .fixedSize()
                        switch tab {
                        case .summary:
                            grid([
                                (String(localized: "Issued to"), c.subject),
                                (String(localized: "Issued by"), c.issuer),
                                (String(localized: "Valid from"), c.notBefore),
                                (String(localized: "Valid to"), c.notAfter),
                                (String(localized: "Intended usage"), c.keyUsage.map(Self.keyUsage) ?? String(localized: "Any")),
                            ])
                        case .details:
                            grid([
                                (String(localized: "Version"), "3"),
                                (String(localized: "Serial number"), c.serialHex),
                                (String(localized: "Issuer"), c.issuer),
                                (String(localized: "Subject"), c.subject),
                                (String(localized: "Validity starts"), c.notBefore),
                                (String(localized: "Validity ends"), c.notAfter),
                                (String(localized: "Public key"), c.publicKey),
                                (String(localized: "Basic constraints"), c.isCa ? String(localized: "Certificate authority") : String(localized: "End entity")),
                                (String(localized: "Key usage"), c.keyUsage.map(Self.keyUsage) ?? String(localized: "Not present")),
                                (String(localized: "Self-signed"), c.selfSigned ? String(localized: "Yes") : String(localized: "No")),
                                (String(localized: "SHA-1 digest"), c.sha1),
                                (String(localized: "SHA-256 digest"), c.sha256),
                            ])
                        case .trust:
                            let isTrusted = trusted.contains(c.der)
                            let anchored = chain.contains { trusted.contains($0.der) }
                            Text(isTrusted ? String(localized: "This certificate is in your list of trusted certificates.")
                                 : anchored ? String(localized: "This certificate is trusted through a certificate above it in the chain.")
                                 : String(localized: "This certificate is not trusted. Signatures made with it show an unknown identity."))
                                .font(Typography.body)
                                .fixedSize(horizontal: false, vertical: true)
                            if !isTrusted {
                                PillButton(title: String(localized: "Add to Trusted Certificates")) {
                                    SigningCommands.trust(c, model: model)
                                    refreshTrusted()
                                }
                            }
                        }
                        PillButton(title: String(localized: "Export…")) { SigningCommands.export(c, model: model) }
                    }
                    .frame(width: 440, alignment: .topLeading)
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(showsCancel: false, primaryTitle: String(localized: "OK"), cancel: { dismiss() }, primary: { dismiss() })
        }
        .onAppear {
            selected = 0
            refreshTrusted()
        }
    }

    private func refreshTrusted() {
        trusted = ((try? model.engine.signatureTrustedCertificates()) ?? []).map(\.der)
    }

    private func grid(_ rows: [(String, String)]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.0).font(Typography.body).foregroundStyle(.secondary)
                    Text(row.1).font(Typography.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    static func keyUsage(_ bits: UInt16) -> String {
        let names = [
            String(localized: "Digital Signature"), String(localized: "Non-Repudiation"), String(localized: "Key Encipherment"),
            String(localized: "Data Encipherment"), String(localized: "Key Agreement"), String(localized: "Certificate Signing"),
            String(localized: "CRL Signing"), String(localized: "Encipher Only"), String(localized: "Decipher Only"),
        ]
        let used = names.enumerated().filter { bits & (1 << UInt16($0.offset)) != 0 }.map(\.element)
        return used.isEmpty ? String(localized: "None") : used.joined(separator: ", ")
    }
}
