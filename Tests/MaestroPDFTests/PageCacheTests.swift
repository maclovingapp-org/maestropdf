import CoreGraphics
import Foundation
import Testing
@testable import MaestroPDF

/// The page image cache with a long document's worth of thumbnails in it.
@MainActor
struct PageCacheTests {
    private func image(width: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }

    @Test func keepsAThousandThumbnailsQuickly() throws {
        let renderer = PageRenderer(engine: Engine(), document: 1)
        let (small, large) = (try image(width: 16), try image(width: 32))
        let start = ContinuousClock.now
        for page in 0..<1_000 {
            renderer.keep(small, key: PageRenderer.key(page: page, scale: 0.25), page: page)
            // What the visible cells of a grid ask for on every arrival.
            for cell in max(0, page - 40)...page { #expect(renderer.anyImage(page: cell) != nil) }
        }
        print("1,000 thumbnails kept and drawn in \(ContinuousClock.now - start)")
        #expect(ContinuousClock.now - start < .seconds(5))

        // The widest picture of a page wins; page 1 is not page 10.
        renderer.keep(large, key: PageRenderer.key(page: 1, scale: 2), page: 1)
        #expect(renderer.anyImage(page: 1)?.width == 32)
        #expect(renderer.anyImage(page: 10)?.width == 16)

        // Trimming keeps the pages nearest the one asked for.
        renderer.trim(around: 500, limit: 10)
        #expect(renderer.images.byKey.count == 10)
        #expect(renderer.images.widest(page: 500) != nil)
        #expect(renderer.images.widest(page: 1) == nil)
        #expect(renderer.images.bytes == renderer.images.byKey.values.reduce(0) { $0 + $1.bytesPerRow * $1.height })

        // After an edit the old pictures stay as placeholders until new ones arrive.
        renderer.invalidate()
        #expect(renderer.images.byKey.isEmpty)
        #expect(renderer.anyImage(page: 500) != nil)
    }
}
