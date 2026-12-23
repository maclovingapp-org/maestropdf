import AppKit
import SwiftUI

/// The signature pad's Scan tab (upstream `fill_sign/scan.rs`): a photo of a signature on paper,
/// a frame around it (move inside, resize from a corner, or draw a new one), and how strongly
/// faint ink is picked up. Scans run off the main thread; only the newest answer counts.
struct ScanTab: View {
    @Environment(AppModel.self) private var model
    @State private var state = SigningState.shared
    @State private var thumbnail: NSImage?
    @State private var thumbVersion = -1
    @State private var drag: FrameDrag?
    private static var generation = 0

    enum FrameDrag {
        /// Moving the frame, grabbed at this offset from its top-left corner (photo pixels).
        case move(CGPoint)
        /// Drawing or resizing, with the opposite corner fixed here (photo pixels).
        case span(CGPoint)
    }

    var body: some View {
        @Bindable var state = state
        let d = state.signatureDraft
        VStack(alignment: .leading, spacing: 8) {
            Text("Sign a sheet of white paper and take a photo of it in bright, even light (use the flash). Choose the photo, drop it here, or take it with your iPhone or iPad: Maestro PDF finds the signature and removes the paper. On an iPhone or iPad you can also sign with your finger or Apple Pencil.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 4) {
                Button { choosePhoto() } label: { Label(String(localized: "Choose photo…"), icon: Symbols.name(for: "camera")) }
                    .buttonStyle(.pill)
                // Continuity Camera: a photo of the signed paper, or a sketch signed on the screen.
                DevicePhotoButton(title: String(localized: "From iPhone or iPad")) { data in Self.usePhoto(data, model: model) }
                    .fixedSize()
                    .help(String(localized: "Take a photo of your signature, or sign with your finger or Apple Pencil, on your iPhone or iPad"))
                if d.scan != nil {
                    IconButton(Symbols.name(for: "rotate-ccw"), help: "Rotate counterclockwise") { turn(clockwise: false) }
                        .padding(.leading, 8)
                    IconButton(Symbols.name(for: "rotate-cw"), help: "Rotate clockwise") { turn(clockwise: true) }
                }
            }
            photoArea
                .frame(height: 230)
            if d.scan != nil {
                HStack {
                    Text("Ink sensitivity")
                    Slider(value: $state.signatureDraft.sensitivity, in: 0...100) { editing in
                        Self.rescan(full: !editing)
                    }
                    .accessibilityLabel(Text("Ink sensitivity"))
                    .onChange(of: state.signatureDraft.sensitivity) { _, _ in Self.rescan(full: false) }
                }
            }
            SignatureSurface(height: 110) {
                if let image = d.scanned {
                    SignatureImageView(png: image.png).padding(8)
                } else if let problem = d.scanProblem {
                    Text(problem).foregroundStyle(Palette.warning).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onAppear { refreshThumbnail() }
        .onChange(of: d.photoVersion) { _, _ in refreshThumbnail() }
    }

    // MARK: Photo area

    private var photoArea: some View {
        GeometryReader { proxy in
            let area = CGRect(origin: .zero, size: proxy.size)
            ZStack(alignment: .topLeading) {
                Palette.pasteboard
                if let scan = state.signatureDraft.scan, let size = try? scan.size(), size.count == 2 {
                    let (pw, ph) = (CGFloat(max(size[0], 1)), CGFloat(max(size[1], 1)))
                    let fit = area.insetBy(dx: 8, dy: 8)
                    let scale = min(fit.width / pw, fit.height / ph)
                    let shown = CGRect(x: fit.midX - pw * scale / 2, y: fit.midY - ph * scale / 2, width: pw * scale, height: ph * scale)
                    if let thumbnail {
                        Image(nsImage: thumbnail).resizable().frame(width: shown.width, height: shown.height).offset(x: shown.minX, y: shown.minY)
                    }
                    if let frame = state.signatureDraft.frame {
                        let fr = screenRect(frame, shown: shown, scale: scale).intersection(shown)
                        // Dim outside the frame, then outline it with corner handles.
                        Path { p in
                            p.addRect(shown)
                            p.addRect(fr)
                        }
                        .fill(Palette.scrim(0.47), style: FillStyle(eoFill: true))
                        Rectangle().strokeBorder(Palette.marker, lineWidth: 2)
                            .frame(width: fr.width, height: fr.height).offset(x: fr.minX, y: fr.minY)
                        ForEach(Array([CGPoint(x: fr.minX, y: fr.minY), CGPoint(x: fr.maxX, y: fr.minY), CGPoint(x: fr.minX, y: fr.maxY), CGPoint(x: fr.maxX, y: fr.maxY)].enumerated()), id: \.offset) { _, c in
                            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(Palette.paper)
                                .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).strokeBorder(Palette.marker, lineWidth: 1.5))
                                .frame(width: 9, height: 9)
                                .offset(x: c.x - 4.5, y: c.y - 4.5)
                        }
                    }
                    Color.clear.contentShape(Rectangle())
                        .gesture(frameGesture(shown: shown, scale: scale, pw: pw, ph: ph))
                } else {
                    Text("No photo chosen").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous).strokeBorder(Palette.separator))
        .accessibilityElement()
        .accessibilityLabel(Text("Photo"))
    }

    private func screenRect(_ f: ScanFrame, shown: CGRect, scale: CGFloat) -> CGRect {
        CGRect(x: shown.minX + CGFloat(f.x) * scale, y: shown.minY + CGFloat(f.y) * scale, width: CGFloat(f.width) * scale, height: CGFloat(f.height) * scale)
    }

    private func frameGesture(shown: CGRect, scale: CGFloat, pw: CGFloat, ph: CGFloat) -> some Gesture {
        let toPhoto = { (p: CGPoint) in CGPoint(x: min(max((p.x - shown.minX) / scale, 0), pw), y: min(max((p.y - shown.minY) / scale, 0), ph)) }
        return DragGesture(minimumDistance: 1)
            .onChanged { value in
                guard let frame = state.signatureDraft.frame, let scan = state.signatureDraft.scan else { return }
                if drag == nil {
                    let fr = screenRect(frame, shown: shown, scale: scale)
                    let corners = [CGPoint(x: fr.minX, y: fr.minY), CGPoint(x: fr.maxX, y: fr.minY), CGPoint(x: fr.minX, y: fr.maxY), CGPoint(x: fr.maxX, y: fr.maxY)]
                    let opposite = [corners[3], corners[2], corners[1], corners[0]]
                    let start = value.startLocation
                    let at = toPhoto(start)
                    if let i = corners.firstIndex(where: { hypot($0.x - start.x, $0.y - start.y) <= 10 }) {
                        drag = .span(toPhoto(opposite[i]))
                    } else if fr.contains(start) {
                        drag = .move(CGPoint(x: at.x - CGFloat(frame.x), y: at.y - CGFloat(frame.y)))
                    } else {
                        drag = .span(at)
                    }
                }
                let at = toPhoto(value.location)
                let (x0, y0, x1, y1): (CGFloat, CGFloat, CGFloat, CGFloat)
                switch drag {
                case .move(let grab):
                    let (w, h) = (CGFloat(frame.width), CGFloat(frame.height))
                    let x = min(max(at.x - grab.x, 0), max(pw - w, 0)), y = min(max(at.y - grab.y, 0), max(ph - h, 0))
                    (x0, y0, x1, y1) = (x, y, x + w, y + h)
                case .span(let a):
                    (x0, y0, x1, y1) = (min(a.x, at.x), min(a.y, at.y), max(a.x, at.x), max(a.y, at.y))
                case nil:
                    return
                }
                let minimum = max(12 / scale, 1)
                let proposed = ScanFrame(x: UInt32(x0.rounded()), y: UInt32(y0.rounded()), width: UInt32(max(x1 - x0, minimum).rounded()), height: UInt32(max(y1 - y0, minimum).rounded()))
                let clamped = (try? scan.clamp(frame: proposed)) ?? proposed
                if clamped != frame {
                    state.signatureDraft.frame = clamped
                    Self.rescan(full: false)
                }
            }
            .onEnded { _ in
                if drag != nil {
                    drag = nil
                    Self.rescan(full: true)
                }
            }
    }

    // MARK: Actions

    private func refreshThumbnail() {
        guard let scan = state.signatureDraft.scan else { thumbnail = nil; return }
        guard thumbVersion != state.signatureDraft.photoVersion || thumbnail == nil else { return }
        thumbVersion = state.signatureDraft.photoVersion
        guard let t = try? scan.thumbnail(maxSide: 1024) else { return }
        thumbnail = Self.image(rgba: t.rgba, width: Int(t.width), height: Int(t.height))
    }

    private func choosePhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.message = String(localized: "Photo")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Self.usePhoto(url, model: model)
    }

    private func turn(clockwise: Bool) {
        let state = SigningState.shared
        guard let scan = state.signatureDraft.scan, let frame = state.signatureDraft.frame, let turned = try? scan.turn(clockwise: clockwise, frame: frame) else { return }
        state.signatureDraft.frame = turned
        state.signatureDraft.photoVersion += 1
        Self.rescan(full: true)
    }

    /// Frame the signature in a new photo and clean it up. A previous photo stays on failure.
    static func usePhoto(_ url: URL, model: AppModel) {
        do {
            usePhoto(try Data(contentsOf: url), model: model)
        } catch {
            model.toast(error.localizedDescription)
        }
    }

    static func usePhoto(_ bytes: Data, model: AppModel) {
        let state = SigningState.shared
        do {
            let scan = try SigningEngine.shared.fillOpenSignaturePhoto(bytes: bytes)
            state.signatureDraft.frame = try scan.autoFrame()
            state.signatureDraft.scan = scan
            state.signatureDraft.photoVersion += 1
            rescan(full: true)
        } catch {
            model.toast(error.localizedDescription)
        }
    }

    /// Clean the framed area: a quick preview while something moves, the full result otherwise.
    static func rescan(full: Bool) {
        let state = SigningState.shared
        guard let scan = state.signatureDraft.scan, let frame = state.signatureDraft.frame else { return }
        generation += 1
        let mine = generation
        let sensitivity = UInt8(min(max(state.signatureDraft.sensitivity.rounded(), 0), 100))
        state.signatureDraft.scanning = true
        Task {
            let result = await Task.detached { () -> Result<SignatureImageData, Error> in
                do { return .success(try scan.scan(frame: frame, sensitivity: sensitivity, full: full)) } catch { return .failure(error) }
            }.value
            guard mine == generation else { return }
            switch result {
            case .success(let image):
                state.signatureDraft.scanned = image
                state.signatureDraft.scanProblem = nil
            case .failure(let error):
                state.signatureDraft.scanned = nil
                state.signatureDraft.scanProblem = error.localizedDescription
            }
            // Only a full scan for the current frame and sensitivity is the result.
            state.signatureDraft.scanning = !full
        }
    }

    static func image(rgba: Data, width: Int, height: Int) -> NSImage? {
        guard width > 0, height > 0, rgba.count >= width * height * 4, let provider = CGDataProvider(data: rgba as CFData),
              let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil,
                               shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: width, height: height))
    }
}
