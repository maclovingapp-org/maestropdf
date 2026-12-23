import Foundation
import SwiftUI
import Testing
@testable import MaestroPDF

/// The motion tokens and their Reduce Motion / Animation effects gates (Docs/MOTION-AUDIT.md).
@MainActor
@Suite(.serialized)
struct MotionTests {
    private func with(_ effects: AnimationEffects, _ body: () -> Void) {
        let saved = Preferences.shared.animationEffects
        Preferences.shared.animationEffects = effects
        defer { Preferences.shared.animationEffects = saved }
        body()
    }

    /// System follows Reduce Motion: travel stops, presentations become the short crossfade.
    @Test func systemFollowsReduceMotion() {
        with(.system) {
            #expect(Motion.respecting(false, Motion.scroll) == Motion.scroll)
            #expect(Motion.respecting(true, Motion.scroll) == nil)
            #expect(Motion.presenting(false) == Motion.panel)
            #expect(Motion.presenting(true) == Motion.reduced)
            #expect(Motion.reduces(true))
            #expect(!Motion.reduces(false))
        }
    }

    /// On ignores Reduce Motion; Off removes every authored animation.
    @Test func preferenceOverridesSystem() {
        with(.on) {
            #expect(Motion.respecting(true, Motion.selection) == Motion.selection)
            #expect(Motion.presenting(true) == Motion.panel)
            #expect(!Motion.reduces(true))
        }
        with(.off) {
            #expect(Motion.respecting(false, Motion.selection) == nil)
            #expect(Motion.presenting(false) == nil)
            #expect(Motion.reduces(false))
        }
    }

    /// Curves are named once in `Motion`: no hand-picked springs or easings elsewhere, and no
    /// underdamped presets (nothing in this app is thrown, so nothing overshoots).
    @Test func curvesLiveOnlyInTokens() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MaestroPDF")
        let pattern = try NSRegularExpression(pattern: #"\.(spring|snappy|bouncy|smooth|easeIn|easeOut|easeInOut|linear|interpolatingSpring)\("#)
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        for file in files where file.pathExtension == "swift" && !file.path.contains("/Generated/") && file.lastPathComponent != "Tokens.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                offenders.append(file.lastPathComponent)
            }
        }
        #expect(offenders.isEmpty, "Animation curves outside Motion: \(offenders.sorted())")
    }
}
