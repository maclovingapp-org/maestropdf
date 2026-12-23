#if DEBUG
import AppKit
import SwiftUI

/// DEBUG automation for screenshots: `--review-demo "step,step,…"` runs Review tools steps once a
/// document is showing. Steps: `left:<group>`, `right:<panel>`, `cmd:<command>`, `dialog:<key>`,
/// `a11y.run`, `compare.self`, `appearance:dark|light`, `page:<n>`.
struct ReviewToolsDemo: View {
    @Environment(AppModel.self) private var model
    let context: PageContext
    private static var started = false

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear { Self.start(model) }
    }

    private static func start(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard !started, let i = args.firstIndex(of: "--review-demo"), args.indices.contains(i + 1) else { return }
        started = true
        let steps = args[i + 1].split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            for step in steps {
                run(step, model)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private static func run(_ step: String, _ model: AppModel) {
        let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
        let value = parts.count > 1 ? parts[1] : ""
        switch parts.first ?? "" {
        case "left": model.selectTool(value)
        case "right": model.rightPanel = RightPanel(rawValue: value)
        case "cmd": model.run(value)
        case "dialog": model.activeDialog = value
        case "a11y.run":
            ReviewToolsStore.shared.a11yOptions.showDialog = false
            A11yActions.run(model)
        case "compare.self":
            if let tab = model.activeTab, let other = model.tabs.first(where: { $0.id != tab.id }) {
                ReviewToolsStore.shared.compareOld = other.id
                CompareActions.run(model)
            }
        case "appearance": NSApp.appearance = NSAppearance(named: value == "dark" ? .darkAqua : .aqua)
        case "page": model.activeTab?.go(to: (Int(value) ?? 1) - 1)
        case "copy":
            if let url = model.activeTab?.url, let data = try? Data(contentsOf: url) { model.openNew(name: "showcase (older).pdf", bytes: data) }
        case "stamp":
            if let tab = model.activeTab {
                model.applyReviewEdit(tab) { try model.engine.placeStamp(document: tab.id, page: UInt32(tab.currentPage), id: value, center: DisplayPoint(x: 300, y: 300), author: ReviewToolsStore.author) }
            }
        case "tab": if let n = Int(value), model.tabs.indices.contains(n) { model.activate(model.tabs[n].id) }
        // Correct recognized text over the first page's own words (no recognition models needed).
        case "ocr.demo":
            if let tab = model.activeTab, let id = try? model.engine.ocrReviewDemo(document: tab.id),
               let snapshot = try? model.engine.ocrReviewState(review: id) {
                let review = OcrReviewModel(id: id, document: tab.id, snapshot: snapshot)
                CP.state.review = review
                if value == "select", let key = try? model.engine.ocrReviewNextUncertain(review: id, from: nil, forward: true) {
                    review.select(key, engine: model.engine)
                }
                OcrVerify.open(model)
            }
        // A text selection marked for redaction: `redact.select:<glyphs>` selects the first glyphs, then Mark for redaction.
        case "redact.select":
            if let tab = model.activeTab, let run = try? model.engine.textRun(document: tab.id, page: UInt32(tab.currentPage), anchor: 0, head: UInt32(Int(value) ?? 20)) {
                ReadingStore.state(for: tab).selection = TextSelection(page: tab.currentPage, span: .run(anchor: 0, head: UInt32(Int(value) ?? 20)),
                                                                       rects: run.rects.map { CGRect(x: CGFloat($0.x0), y: CGFloat($0.y0), width: CGFloat($0.x1 - $0.x0), height: CGFloat($0.y1 - $0.y0)) },
                                                                       text: run.text, quads: run.quads)
                model.run("redact.mark")
            }
        default: break
        }
    }
}
#endif
