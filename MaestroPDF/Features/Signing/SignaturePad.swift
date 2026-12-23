import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Create / Change signature or initials (upstream `fill_sign::signature_pad`): type, draw,
/// import an image or scan a photo.
struct SignaturePadSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var state = SigningState.shared
    static let padWidth: CGFloat = 460

    var body: some View {
        @Bindable var state = state
        let d = state.signatureDraft
        DialogScaffold(symbol: Symbols.name(for: "signature"),
                       title: d.editing ? String(localized: "Change \(d.what)") : String(localized: "Create \(d.what)"),
                       subtitle: String(localized: "Type, draw, import or scan your \(d.what)."), width: Self.padWidth + 2 * DialogMetrics.inset) {
            VStack(alignment: .leading, spacing: 10) {
                CapsuleSelector(items: SignatureDraft.Mode.allCases, selection: modeBinding, trackHeight: 30) { mode in
                    Text(Self.title(of: mode))
                }
                .fixedSize()
                Group {
                    switch d.mode {
                    case .type: typeTab
                    case .draw: DrawPad(strokes: $state.signatureDraft.strokes, what: d.what)
                    case .image: imageTab
                    case .scan: ScanTab()
                    }
                }
                .frame(width: Self.padWidth, alignment: .leading)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            footer
        }
        .onDrop(of: [.fileURL], isTargeted: nil, perform: drop)
    }

    static func title(of mode: SignatureDraft.Mode) -> String {
        switch mode {
        case .type: String(localized: "Type", comment: "signature pad")
        case .draw: String(localized: "Draw")
        case .image: String(localized: "Image")
        case .scan: String(localized: "Scan")
        }
    }

    private var modeBinding: Binding<SignatureDraft.Mode> {
        Binding(get: { state.signatureDraft.mode }, set: { mode in
            let was = state.signatureDraft.mode
            state.signatureDraft.mode = mode
            if mode == .scan, was != .scan { ScanTab.rescan(full: true) }
        })
    }

    // MARK: Type

    private var typeTab: some View {
        @Bindable var state = state
        let d = state.signatureDraft
        return VStack(alignment: .leading, spacing: 8) {
            Text("Type your \(d.what).").font(Typography.secondary).foregroundStyle(.secondary)
            TextField(d.initials ? String(localized: "Initials") : String(localized: "Your name"), text: $state.signatureDraft.text)
                .textFieldStyle(.soft)
                .accessibilityLabel(Text("Type your \(d.what)."))
                .onChange(of: state.signatureDraft.text) { _, new in
                    let limit = Int(state.constants.maxSignatureChars)
                    if new.count > limit { state.signatureDraft.text = String(new.prefix(limit)) }
                }
            SignatureSurface {
                ScriptTextShape(outline: SigningEngine.outline(d.text)).fill(Color.black)
                    .padding(4)
            }
            .accessibilityHidden(true)
        }
    }

    // MARK: Image

    private var imageTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose a PNG or JPEG image (up to 4 MiB). Transparency is preserved.").font(Typography.secondary).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button { browseImage() } label: { Label(String(localized: "Browse…"), icon: Symbols.name(for: "folder")) }
                .buttonStyle(.pill)
            SignatureSurface {
                if let image = state.signatureDraft.image {
                    SignatureImageView(png: image.png).padding(8)
                }
            }
        }
    }

    // MARK: Footer

    @ViewBuilder private var footer: some View {
        let d = state.signatureDraft
        if d.mode == .draw {
            Button("Undo") { state.signatureDraft.undoStroke() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(d.strokes.isEmpty)
        }
        Button("Clear") {
            state.signatureDraft.strokes.removeAll()
            state.signatureDraft.text = ""
            state.signatureDraft.image = nil
            if d.mode == .scan {
                state.signatureDraft.scan = nil
                state.signatureDraft.scanned = nil
                state.signatureDraft.frame = nil
                state.signatureDraft.scanProblem = nil
            }
        }
        DialogButtons(primaryTitle: String(localized: "Apply"), primaryEnabled: d.ready(maxChars: Int(state.constants.maxSignatureChars)),
                      cancel: { dismiss() }, primary: { apply() })
    }

    private func apply() {
        let d = state.signatureDraft
        guard d.ready(maxChars: Int(state.constants.maxSignatureChars)), let saved = d.saved else { return }
        let tool: FillTool
        if d.initials {
            state.initials = saved
            tool = .initials
        } else {
            state.signature = saved
            tool = .signature
        }
        state.lastTool = tool
        model.quickTool = .fill(tool.rawValue)
        dismiss()
    }

    // MARK: Files

    private func browseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.message = String(localized: "Image")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        useImage(url)
    }

    private func useImage(_ url: URL) {
        do {
            let bytes = try Data(contentsOf: url)
            state.signatureDraft.image = try SigningEngine.shared.fillImportSignatureImage(bytes: bytes)
        } catch {
            model.toast(error.localizedDescription)
        }
    }

    /// Files dropped while the Image or Scan tab shows are imported there (the first one).
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        let mode = state.signatureDraft.mode
        guard mode == .image || mode == .scan, let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in
                if mode == .scan { ScanTab.usePhoto(url, model: model) } else { useImage(url) }
            }
        }
        return true
    }
}

/// The Draw tab: a 460 × 150 pad with a baseline. Strokes are normalised: x 0–1 across the pad,
/// y up, in units of the pad's width.
struct DrawPad: View {
    @Binding var strokes: [[CGPoint]]
    let what: String
    @State private var drawing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Draw your \(what) below.").foregroundStyle(.secondary)
            GeometryReader { proxy in
                let size = proxy.size
                ZStack {
                    Color.white
                    Path { p in
                        p.move(to: CGPoint(x: 24, y: size.height - 34))
                        p.addLine(to: CGPoint(x: size.width - 24, y: size.height - 34))
                    }
                    .stroke(Color.black.opacity(0.15), lineWidth: 1)
                    Path { p in
                        for s in strokes {
                            let pts = s.map { CGPoint(x: $0.x * size.width, y: size.height - $0.y * size.width) }
                            guard let first = pts.first else { continue }
                            p.move(to: first)
                            pts.dropFirst().forEach { p.addLine(to: $0) }
                        }
                    }
                    .stroke(Color.black, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !drawing {
                                drawing = true
                                strokes.append([])
                            }
                            let x = min(max(value.location.x, 0), size.width), y = min(max(value.location.y, 0), size.height)
                            let n = CGPoint(x: x / size.width, y: (size.height - y) / size.width)
                            if let last = strokes.last?.last, abs(last.x - n.x) + abs(last.y - n.y) <= 0.002 { return }
                            strokes[strokes.count - 1].append(n)
                        }
                        .onEnded { _ in drawing = false }
                )
                .onHover { inside in if inside { NSCursor.crosshair.push() } else { NSCursor.pop() } }
            }
            .frame(height: 150)
            .clipShape(RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous).strokeBorder(Palette.separator))
            .accessibilityLabel(Text("Draw your \(what) below."))
        }
    }
}
