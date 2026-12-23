import AppKit
import SwiftUI
import VisionKit

/// Live Text on pages that are pictures (scans and photos with no text of their own): with the
/// Select tool, the words in the picture can be selected, copied, looked up and translated, and
/// addresses, dates and phone numbers act as they do in Photos. Pages with real text keep the
/// app's own text selection. The overlay sits under every other page layer.
struct LiveTextOverlay: View {
    @Environment(AppModel.self) private var model
    let context: PageContext

    /// Whether Live Text handles this page now: a picture page, with the Select tool.
    static func isActive(model: AppModel, tab: DocumentTab, page: Int) -> Bool {
        ImageAnalyzer.isSupported && model.quickTool == .select && model.mode != .edit
            && LiveTextStore.shared.isPicture(engine: model.engine, tab: tab, page: page)
    }

    var body: some View {
        let tab = context.tab
        if Self.isActive(model: model, tab: tab, page: context.page) {
            LiveTextPage(tab: tab, page: context.page)
                .frame(width: context.pointSize.width * context.scale, height: context.pointSize.height * context.scale)
        }
    }
}

/// Which pages have no text, per document revision (asked once per page).
@MainActor
final class LiveTextStore {
    static let shared = LiveTextStore()
    private var known: [String: Bool] = [:]

    func isPicture(engine: Engine, tab: DocumentTab, page: Int) -> Bool {
        let key = "\(tab.id)/\(tab.revision)/\(page)"
        if let value = known[key] { return value }
        let value = (try? engine.pageTextLayout(document: tab.id, page: UInt32(page)).glyphCount == 0) ?? false
        if known.count > 2000 { known.removeAll() }
        known[key] = value
        return value
    }
}

/// One page's analysis and the system overlay that makes it interactive.
private struct LiveTextPage: View {
    let tab: DocumentTab
    let page: Int
    @State private var analysis: ImageAnalysis?

    var body: some View {
        LiveTextOverlayView(analysis: analysis)
            .task(id: "\(tab.id)/\(tab.revision)/\(page)/\(tab.viewRotation)") {
                analysis = nil
                // Wait for the page's picture, then read it once.
                var image: CGImage?
                for _ in 0..<40 {
                    image = tab.renderer.anyImage(page: page)
                    if image != nil || Task.isCancelled { break }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard let image, !Task.isCancelled else { return }
                let orientation: CGImagePropertyOrientation = switch ((tab.viewRotation % 4) + 4) % 4 {
                case 1: .right
                case 2: .down
                case 3: .left
                default: .up
                }
                let analyzer = ImageAnalyzer()
                analysis = try? await analyzer.analyze(image, orientation: orientation, configuration: .init([.text, .machineReadableCode]))
            }
    }
}

private struct LiveTextOverlayView: NSViewRepresentable {
    let analysis: ImageAnalysis?

    func makeNSView(context: Context) -> ImageAnalysisOverlayView {
        let view = ImageAnalysisOverlayView()
        view.preferredInteractionTypes = .automatic
        view.selectableItemsHighlighted = false
        return view
    }

    func updateNSView(_ view: ImageAnalysisOverlayView, context: Context) {
        if view.analysis !== analysis { view.analysis = analysis }
    }
}
