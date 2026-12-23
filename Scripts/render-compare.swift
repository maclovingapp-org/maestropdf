// Compares our engine's page images with PDFKit/CoreGraphics renders of the same pages.
//
//   swift Scripts/render-compare.swift <file.pdf> <ours-dir> <out-dir> [threshold] [worst]
//
// `ours-dir` holds `page-<n>.png` (1-based) rendered by `pdfcraft-cli render`. Each page is drawn
// by PDFKit at exactly the size of our image, both are put on white, and the script prints one
// tab-separated line per page:
//
//   <file> <page> <mean abs difference, 0-255> <% of pixels whose largest channel difference is
//   over `threshold` (default 40)> <width>x<height>
//
// The `worst` pages (default 3, by % differing) get `<out-dir>/<file>-page-<n>-compare.png`:
// ours | PDFKit | difference (amplified, red where over the threshold).
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 4 else {
    FileHandle.standardError.write("usage: render-compare.swift <file.pdf> <ours-dir> <out-dir> [threshold] [worst]\n".data(using: .utf8)!)
    exit(2)
}
let pdfURL = URL(fileURLWithPath: args[1])
let oursDir = URL(fileURLWithPath: args[2])
let outDir = URL(fileURLWithPath: args[3])
let threshold = args.count > 4 ? Int(args[4]) ?? 40 : 40
let worstCount = args.count > 5 ? Int(args[5]) ?? 3 : 3
let stem = pdfURL.deletingPathExtension().lastPathComponent

guard let document = PDFDocument(url: pdfURL) else {
    FileHandle.standardError.write("PDFKit could not open \(pdfURL.path)\n".data(using: .utf8)!)
    exit(1)
}
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let info = CGImageAlphaInfo.premultipliedLast.rawValue

/// An sRGB RGBA8 context of `w`×`h`, filled white.
func whiteContext(_ w: Int, _ h: Int) -> CGContext? {
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) else {
        return nil
    }
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    return ctx
}

func pixels(_ ctx: CGContext) -> [UInt8] {
    guard let data = ctx.data else { return [] }
    return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: ctx.bytesPerRow * ctx.height))
}

func loadPNG(_ url: URL) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

func writePNG(_ image: CGImage, _ url: URL) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

/// PDFKit's drawing of `page` (crop box, rotation applied) scaled to `w`×`h`.
func pdfkitRender(_ page: PDFPage, _ w: Int, _ h: Int) -> CGContext? {
    guard let ctx = whiteContext(w, h) else { return nil }
    let box = page.bounds(for: .cropBox)
    let quarter = ((page.rotation % 360) + 360) % 360 / 90
    let (pw, ph) = quarter % 2 == 1 ? (box.height, box.width) : (box.width, box.height)
    ctx.scaleBy(x: CGFloat(w) / pw, y: CGFloat(h) / ph)
    // PDFKit applies the page's rotation and crop-box origin itself.
    page.draw(with: .cropBox, to: ctx)
    return ctx
}

struct Result { let page: Int; let mad: Double; let pct: Double; let w: Int; let h: Int; let ours: [UInt8]; let theirs: [UInt8] }
var results: [Result] = []

for index in 0..<document.pageCount {
    let n = index + 1
    guard let page = document.page(at: index), let oursImage = loadPNG(oursDir.appendingPathComponent("page-\(n).png")) else {
        print("\(stem)\t\(n)\tmissing\tmissing\t-")
        continue
    }
    let w = oursImage.width, h = oursImage.height
    guard let oursCtx = whiteContext(w, h), let theirsCtx = pdfkitRender(page, w, h) else { continue }
    oursCtx.draw(oursImage, in: CGRect(x: 0, y: 0, width: w, height: h))
    let a = pixels(oursCtx), b = pixels(theirsCtx)
    var total = 0
    var differing = 0
    for p in stride(from: 0, to: min(a.count, b.count), by: 4) {
        let dr = abs(Int(a[p]) - Int(b[p])), dg = abs(Int(a[p + 1]) - Int(b[p + 1])), db = abs(Int(a[p + 2]) - Int(b[p + 2]))
        total += dr + dg + db
        if max(dr, dg, db) > threshold { differing += 1 }
    }
    let count = max(1, w * h)
    let r = Result(page: n, mad: Double(total) / Double(count * 3), pct: 100 * Double(differing) / Double(count), w: w, h: h, ours: a, theirs: b)
    print(String(format: "%@\t%d\t%.2f\t%.2f\t%dx%d", stem, n, r.mad, r.pct, w, h))
    results.append(r)
}

/// ours | PDFKit | difference, side by side.
func sideBySide(_ r: Result) -> CGImage? {
    let gap = 8
    let W = r.w * 3 + gap * 2
    guard let ctx = whiteContext(W, r.h), let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
    let row = ctx.bytesPerRow
    for y in 0..<r.h {
        for x in 0..<r.w {
            let s = (y * r.w + x) * 4
            let left = y * row + x * 4, mid = left + (r.w + gap) * 4, right = left + (2 * (r.w + gap)) * 4
            var worst = 0
            for c in 0..<3 {
                data[left + c] = r.ours[s + c]
                data[mid + c] = r.theirs[s + c]
                worst = max(worst, abs(Int(r.ours[s + c]) - Int(r.theirs[s + c])))
            }
            data[left + 3] = 255; data[mid + 3] = 255; data[right + 3] = 255
            if worst > threshold {
                data[right] = 255; data[right + 1] = 0; data[right + 2] = 0
            } else {
                let v = UInt8(max(0, 255 - worst * 6))
                data[right] = v; data[right + 1] = v; data[right + 2] = v
            }
        }
    }
    return ctx.makeImage()
}

for r in results.sorted(by: { $0.pct > $1.pct }).prefix(worstCount) where r.pct > 0 {
    if let image = sideBySide(r) {
        writePNG(image, outDir.appendingPathComponent("\(stem)-page-\(r.page)-compare.png"))
    }
}
