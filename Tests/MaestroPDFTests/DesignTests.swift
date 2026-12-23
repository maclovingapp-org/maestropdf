import AppKit
import SwiftUI
import Testing
@testable import MaestroPDF

struct DesignTests {
    /// I03: every symbol the app draws exists on the deployment target.
    @Test func everyMappedSymbolExists() {
        let missing = Symbols.map.values.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
        #expect(missing.isEmpty, "Missing SF Symbols: \(Set(missing).sorted())")
    }

    /// I03: every SF Symbol named literally in the app's source exists on the deployment target.
    @Test func everyLiteralSymbolExists() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MaestroPDF")
        let pattern = try NSRegularExpression(pattern: #"(?:systemName: |systemImage: |symbol: |Image\(icon: |, icon: )"([a-z0-9.]+)""#)
        var missing: [String] = []
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        for file in files where file.pathExtension == "swift" && !file.path.contains("/Generated/") {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let name = String(text[range])
                if NSImage(systemSymbolName: name, accessibilityDescription: nil) == nil {
                    missing.append("\(file.lastPathComponent): \(name)")
                }
            }
        }
        #expect(missing.isEmpty, "Missing SF Symbols: \(missing.sorted())")
    }

    /// Every icon name the engine uses has a mapping (no silent `square` fallback).
    @Test func everyEngineIconIsMapped() {
        var names = Set(toolGroups().flatMap { g in [g.icon] + g.sections.flatMap { $0.items.map(\.icon) } })
        names.formUnion(commands().map(\.icon))
        let unmapped = names.filter { !$0.isEmpty && Symbols.map[$0] == nil }
        #expect(unmapped.isEmpty, "Unmapped engine icons: \(unmapped.sorted())")
    }

    /// Every line icon the app maps to is in the asset catalogue, and its SF Symbol fallback exists.
    @Test func everyLineIconExists() {
        let missing = LineIcons.map.values.filter { NSImage(named: "lucide.\($0)") == nil }
        #expect(missing.isEmpty, "Missing line icons: \(Set(missing).sorted())")
        let unknown = LineIcons.map.keys.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
        #expect(unknown.isEmpty, "Not SF Symbols: \(unknown.sorted())")
    }

    /// The bundled typeface is registered, so the interface never falls back to another font.
    @Test func interfaceFontIsBundled() {
        for face in AppFont.faces { #expect(NSFont(name: face, size: 12)?.fontName == face, "\(face) is not registered") }
    }

    /// Text stays readable: at least 4.5:1 for each text colour on its own surface, light and dark.
    // On the main actor: SwiftUI resolves appearance colours there, and waiting for it from another
    // thread deadlocks the test run.
    @MainActor @Test func textContrast() {
        func luminance(_ color: Color, dark: Bool) -> Double {
            var values = EnvironmentValues()
            values.colorScheme = dark ? .dark : .light
            let c = color.resolve(in: values)
            return 0.2126 * Double(c.linearRed) + 0.7152 * Double(c.linearGreen) + 0.0722 * Double(c.linearBlue)
        }
        func ratio(_ a: Color, _ b: Color, dark: Bool) -> Double {
            let (x, y) = (luminance(a, dark: dark), luminance(b, dark: dark))
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
        for dark in [false, true] {
            #expect(ratio(Palette.onAccent, Palette.accent, dark: dark) >= 4.5)
            for text in [Palette.success, Palette.warning, Palette.danger] {
                for surface in [Palette.window, Palette.panelFill, Palette.content] { #expect(ratio(text, surface, dark: dark) >= 4.5) }
            }
        }
        #expect(ratio(.white, Palette.dangerFill, dark: false) >= 4.5)
        for pastel in Pastel.allCases {
            for text in [Palette.success, Palette.warning, Palette.danger] { #expect(ratio(text, pastel.inner, dark: false) >= 4.5, "\(pastel)") }
            #expect(ratio(.black, pastel.fill, dark: false) >= 4.5, "\(pastel)")
            #expect(ratio(.black, pastel.core, dark: false) >= 4.5, "icon on the heart of \(pastel)")
        }
    }

    /// Text, dates and status labels stay readable on the quiet comment cards, in both appearances.
    @MainActor @Test func washContrast() {
        typealias RGB = SIMD3<Double>
        func luminance(_ c: RGB) -> Double {
            func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(c.x) + 0.7152 * linear(c.y) + 0.0722 * linear(c.z)
        }
        func ratio(_ a: RGB, _ b: RGB) -> Double {
            (max(luminance(a), luminance(b)) + 0.05) / (min(luminance(a), luminance(b)) + 0.05)
        }
        for dark in [false, true] {
            var values = EnvironmentValues()
            values.colorScheme = dark ? .dark : .light
            func over(_ color: Color, _ below: RGB) -> RGB {
                let c = color.resolve(in: values), a = Double(c.opacity)
                return RGB(Double(c.red), Double(c.green), Double(c.blue)) * a + below * (1 - a)
            }
            for pastel in Pastel.allCases {
                let card = over(pastel.wash, RGB(0, 0, 0)), inner = over(Palette.washInner, card)
                for surface in [card, inner] {
                    #expect(ratio(over(Palette.commentDate, surface), surface) >= 4.5, "date on \(pastel), dark: \(dark)")
                    for text in [Color.primary, Palette.success, Palette.warning, Palette.danger] {
                        #expect(ratio(over(text, surface), surface) >= 4.5, "\(text) on \(pastel), dark: \(dark)")
                    }
                }
            }
        }
    }

    /// Dark glass stays readable at its worst: over a white page.
    @MainActor @Test func darkGlassContrast() {
        typealias RGB = SIMD3<Double>
        func rgb(_ color: Color) -> RGB {
            let c = color.resolve(in: EnvironmentValues())
            return RGB(Double(c.red), Double(c.green), Double(c.blue))
        }
        func over(_ top: RGB, _ alpha: Double, _ below: RGB) -> RGB { top * alpha + below * (1 - alpha) }
        func luminance(_ c: RGB) -> Double {
            func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(c.x) + 0.7152 * linear(c.y) + 0.0722 * linear(c.z)
        }
        let glass = over(rgb(Palette.glassInk), GlassTint.text, RGB(1, 1, 1))
        // Secondary text in dark mode is white at 55%.
        let text = over(RGB(1, 1, 1), 0.55, glass)
        #expect((luminance(text) + 0.05) / (luminance(glass) + 0.05) >= 4.5)
    }

    /// Each tool family's catalogue colour lands on the pastel of the same hue.
    @Test func pastelsFollowHue() {
        #expect(Pastel.nearest(red: 0.9, green: 0.1, blue: 0.1) == .pink)
        #expect(Pastel.nearest(red: 1, green: 0.8, blue: 0.1) == .yellow)
        #expect(Pastel.nearest(red: 0.1, green: 0.7, blue: 0.2) == .mint)
        #expect(Pastel.nearest(red: 0.2, green: 0.4, blue: 0.95) == .periwinkle)
        #expect(Pastel.nearest(red: 0.55, green: 0.3, blue: 0.9) == .lilac)
        #expect(Pastel.nearest(red: 0.5, green: 0.5, blue: 0.5) == .periwinkle)
    }

    @Test func nestedRadius() {
        #expect(Metrics.nested(16, inset: 4) == 12)
        #expect(Metrics.nested(4, inset: 8) == 0)
    }

    /// The top bar's controls keep equal clearance above and below.
    @Test func topBarControlsAreCentred() {
        let clearance = (Metrics.topBarHeight - Metrics.topBarControlHeight) / 2
        #expect(clearance >= 4 && clearance == clearance.rounded())
    }
}

@MainActor
struct PageMappingTests {
    /// X01: PDF ↔ view mapping round-trips at every view rotation, and the page's top-left corner
    /// lands on the right view corner.
    @Test func rotationRoundTrips() throws {
        let engine = Engine()
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/showcase.pdf").path
        let tab = DocumentTab(summary: try engine.openFile(path: path, password: nil), url: nil, engine: engine)
        let base = CGSize(width: 612, height: 792)
        for rotation in 0..<4 {
            let rotated = rotation % 2 == 0 ? base : CGSize(width: base.height, height: base.width)
            let ctx = PageContext(tab: tab, page: 0, pointSize: rotated, scale: 1.5, rotation: rotation, unrotatedSize: base)
            for p in [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 700), CGPoint(x: 612, y: 792)] {
                let back = ctx.toPDF(ctx.toView(p))
                #expect(abs(back.x - p.x) < 0.001 && abs(back.y - p.y) < 0.001, "rotation \(rotation) point \(p)")
            }
            let topLeft = ctx.toView(CGPoint(x: 0, y: base.height))
            let expected: [CGPoint] = [.zero, CGPoint(x: rotated.width * 1.5, y: 0), CGPoint(x: rotated.width * 1.5, y: rotated.height * 1.5), CGPoint(x: 0, y: rotated.height * 1.5)]
            #expect(abs(topLeft.x - expected[rotation].x) < 0.001 && abs(topLeft.y - expected[rotation].y) < 0.001, "rotation \(rotation)")
        }
    }
}
