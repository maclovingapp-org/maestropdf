// Draws the app icon concepts in code: a red ground, a pencil, and the scalloped "M" seal (or its
// signature) from the current icon. Usage: swift Scripts/icon-concepts.swift <output folder>
//
// For each concept it writes the full-bleed 1024 px art (the size AppIcon.icon takes) and the art in
// the macOS icon shape at every icon size, plus one overview sheet.
// Concept 5 is the app icon (owner's choice, 2026-12-19): its art-1024.png is AppIcon.icon/Assets/maestro.png.
import AppKit
import SwiftUI

// MARK: Canvas

/// Art is drawn on a 1024-unit, y-down canvas at twice the size, then scaled to each icon size.
let unit: CGFloat = 1024
let scale: CGFloat = 2
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func context(_ width: Int, _ height: Int) -> CGContext {
    let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    return c
}

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat(hex >> 16 & 255) / 255, CGFloat(hex >> 8 & 255) / 255,
                                            CGFloat(hex & 255) / 255, alpha])!
}

func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

extension CGContext {
    func scoped(_ body: () -> Void) { saveGState(); body(); restoreGState() }

    func linear(_ colors: [CGColor], _ from: CGPoint, _ to: CGPoint, _ stops: [CGFloat]? = nil) {
        let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: stops)!
        drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    func radial(_ colors: [CGColor], _ centre: CGPoint, _ radius: CGFloat) {
        let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
        drawRadialGradient(g, startCenter: centre, startRadius: 0, endCenter: centre, endRadius: radius, options: [])
    }

    func fill(_ path: CGPath, _ color: CGColor) { addPath(path); setFillColor(color); fillPath() }

    func stroke(_ path: CGPath, _ color: CGColor, _ width: CGFloat) {
        addPath(path); setStrokeColor(color); setLineWidth(width)
        setLineCap(.round); setLineJoin(.round); strokePath()
    }

    /// Shadow offsets and blurs ignore the transform, so they are given in art units and y-down here.
    func shadow(_ color: CGColor, dx: CGFloat = 0, dy: CGFloat, blur: CGFloat) {
        setShadow(offset: CGSize(width: dx * scale, height: -dy * scale), blur: blur * scale, color: color)
    }

    /// `under` is the shape's own colour, so no dark fringe shows along its antialiased edge.
    func dropShadow(_ path: CGPath, _ color: CGColor, under: UInt32, dx: CGFloat = 0, dy: CGFloat, blur: CGFloat) {
        scoped { shadow(color, dx: dx, dy: dy, blur: blur); fill(path, rgb(under)) }
    }

    /// A shade or light that falls inside the shape from its edge.
    func innerShadow(_ path: CGPath, _ color: CGColor, dx: CGFloat = 0, dy: CGFloat, blur: CGFloat) {
        scoped {
            addPath(path); clip()
            shadow(color, dx: dx, dy: dy, blur: blur)
            let outside = CGMutablePath()
            outside.addRect(path.boundingBox.insetBy(dx: -300, dy: -300))
            outside.addPath(path)
            addPath(outside); setFillColor(rgb(0x000000)); fillPath(using: .evenOdd)
        }
    }
}

// MARK: Ground

func ground(_ c: CGContext, top: UInt32, bottom: UInt32) {
    c.linear([rgb(top), rgb(bottom)], pt(300, 0), pt(724, 1024))
    c.radial([rgb(0xFF8A70, 0.14), rgb(0xFF8A70, 0)], pt(330, 60), 820)
}

/// A line pressed into the ground: dark groove, light lower lip.
func groove(_ c: CGContext, _ a: CGPoint, _ b: CGPoint, dark: CGColor) {
    let path = CGMutablePath(); path.move(to: a); path.addLine(to: b)
    let vertical = a.x == b.x
    var lip = CGAffineTransform(translationX: vertical ? 4 : 0, y: vertical ? 0 : 4)
    c.stroke(path.copy(using: &lip)!, rgb(0xFFFFFF, 0.17), 4)
    c.stroke(path, dark, 5)
}

func ruled(_ c: CGContext, rows: [CGFloat], margin: CGFloat?, dark: CGColor) {
    for y in rows { groove(c, pt(-20, y), pt(1044, y), dark: dark) }
    if let margin { groove(c, pt(margin, -20), pt(margin, 1044), dark: dark) }
}

// MARK: Pencil

struct PencilStyle {
    var body: [UInt32]      // lit facet, middle facet, shaded facet
    var cap: [UInt32]
    var wood: [UInt32] = [0xFFF3DC, 0xE9C79A]
    var lead: UInt32 = 0x2B2C31
    var shadow: UInt32 = 0x4A0010
    static let cream = PencilStyle(body: [0xFFFDF6, 0xFBEFD6, 0xE6CDA4], cap: [0xFFFFFF, 0xF1DFC2])
    static let red = PencilStyle(body: [0xF25A68, 0xD92B43, 0xA5152C], cap: [0xFFFDF8, 0xDCD5CC],
                                 shadow: 0x2A1014)
}

/// A pencil standing on its tip, leaning right by `angle` degrees.
func pencil(_ c: CGContext, tip: CGPoint, length: CGFloat, width: CGFloat, angle: CGFloat, style: PencilStyle) {
    let w = width / 2, cone = width * 1.12, capHeight = width * 0.62
    let radians = angle * .pi / 180

    // Outline: rounded lead, straight cone, body with a rounded end.
    let outline = CGMutablePath()
    outline.move(to: pt(-w * 0.10, -width * 0.06))
    outline.addQuadCurve(to: pt(w * 0.10, -width * 0.06), control: pt(0, width * 0.03))
    outline.addLine(to: pt(w, -cone))
    outline.addLine(to: pt(w, -length + w * 0.72))
    outline.addCurve(to: pt(0, -length), control1: pt(w, -length + w * 0.22), control2: pt(w * 0.62, -length))
    outline.addCurve(to: pt(-w, -length + w * 0.72), control1: pt(-w * 0.62, -length), control2: pt(-w, -length + w * 0.22))
    outline.addLine(to: pt(-w, -cone))
    outline.closeSubpath()

    // The painted body ends in three scallops, as on a sharpened hexagonal pencil.
    let paint = CGMutablePath()
    let edge = -cone * 0.97, facet = w * 0.44
    paint.move(to: pt(-w - 2, -length - 2))
    paint.addLine(to: pt(-w - 2, edge))
    paint.addQuadCurve(to: pt(-facet, edge), control: pt((-w - facet) / 2, edge + width * 0.16))
    paint.addQuadCurve(to: pt(facet, edge), control: pt(0, edge + width * 0.26))
    paint.addQuadCurve(to: pt(w + 2, edge), control: pt((w + facet) / 2, edge + width * 0.16))
    paint.addLine(to: pt(w + 2, -length - 2))
    paint.closeSubpath()

    c.scoped {
        c.translateBy(x: tip.x, y: tip.y)
        c.rotate(by: radians)
        c.dropShadow(outline, rgb(style.shadow, 0.34), under: style.body[1], dx: 26, dy: 34, blur: 46)
        c.dropShadow(outline, rgb(style.shadow, 0.38), under: style.body[1], dx: 8, dy: 10, blur: 14)

        c.scoped {
            c.addPath(outline); c.clip()
            c.linear([rgb(style.wood[0]), rgb(style.wood[0]), rgb(style.wood[1])], pt(-w * 0.7, 0), pt(w * 0.8, 0))
            // Lead, with a small highlight on its lit side.
            c.scoped {
                c.clip(to: CGRect(x: -w, y: -cone * 0.40, width: width, height: cone))
                c.linear([rgb(0x5A5C64), rgb(style.lead), rgb(0x121216)], pt(-w * 0.34, 0), pt(w * 0.34, 0))
            }
            c.scoped {
                c.addPath(paint); c.clip()
                let b = style.body
                c.linear([rgb(b[0]), rgb(b[0]), rgb(b[1]), rgb(b[1]), rgb(b[2]), rgb(b[2])], pt(-w, 0), pt(w, 0),
                         [0, 0.25, 0.31, 0.68, 0.75, 1])
                // Eraser end, with its seam.
                let seam = -length + capHeight
                c.scoped {
                    c.clip(to: CGRect(x: -w - 2, y: -length - 2, width: width + 4, height: capHeight + 2))
                    c.linear([rgb(style.cap[0]), rgb(style.cap[0]), rgb(style.cap[1])], pt(-w, 0), pt(w, 0))
                }
                c.setFillColor(rgb(style.shadow, 0.20)); c.fill(CGRect(x: -w, y: seam - 3, width: width, height: 5))
                c.setFillColor(rgb(0xFFFFFF, 0.45)); c.fill(CGRect(x: -w, y: seam + 2, width: width, height: 4))
            }
        }
        // Shade where the paint meets the wood.
        c.scoped {
            c.addPath(outline); c.clip()
            let rim = CGMutablePath()
            rim.move(to: pt(-w, edge))
            rim.addQuadCurve(to: pt(-facet, edge), control: pt((-w - facet) / 2, edge + width * 0.16))
            rim.addQuadCurve(to: pt(facet, edge), control: pt(0, edge + width * 0.26))
            rim.addQuadCurve(to: pt(w, edge), control: pt((w + facet) / 2, edge + width * 0.16))
            c.stroke(rim, rgb(style.shadow, 0.16), 4)
        }
        c.innerShadow(outline, rgb(0xFFFFFF, 0.75), dx: 4, dy: 4, blur: 5)
        c.innerShadow(outline, rgb(style.shadow, 0.28), dx: -6, dy: -3, blur: 12)
    }
}

// MARK: Seal

struct SealStyle {
    var top: UInt32, bottom: UInt32
    var ink: UInt32
    var light: CGFloat
    var shade: UInt32
    static let original = SealStyle(top: 0xDE344C, bottom: 0xB81F36, ink: 0xFFFFFF, light: 0.42, shade: 0x5E0616)
    static let ivory = SealStyle(top: 0xFFFDF8, bottom: 0xF1E2CB, ink: 0xC9203A, light: 0.95, shade: 0x8A5A3C)
    static let charcoal = SealStyle(top: 0x4D4F56, bottom: 0x2C2D33, ink: 0xFFFFFF, light: 0.32, shade: 0x08080A)
}

/// The current icon's signature, traced around the seal's centre (seal radius 166).
let signature: CGPath = {
    let p = CGMutablePath()
    p.move(to: pt(-80, 42))
    p.addCurve(to: pt(-26, -16), control1: pt(-89, 29), control2: pt(-50, -1))
    p.addCurve(to: pt(30, -37), control1: pt(-2, -31), control2: pt(22, -42))
    p.addCurve(to: pt(-12, 28), control1: pt(40, -29), control2: pt(-18, 22))
    p.addCurve(to: pt(67, -24), control1: pt(-5, 34), control2: pt(54, -30))
    p.addCurve(to: pt(35, 33), control1: pt(77, -18), control2: pt(28, 27))
    p.addCurve(to: pt(90, 14), control1: pt(44, 39), control2: pt(60, 15))
    return p
}()

func seal(_ c: CGContext, centre: CGPoint, radius: CGFloat, style: SealStyle, signatureScale: CGFloat = 1) {
    let k = radius / 166
    // 18 rounded points, two of them either side of the top, as in the current icon.
    let edge = CGMutablePath()
    for i in 0...1440 {
        let t = CGFloat(i) / 1440 * 2 * .pi
        let wave = cos(18 * (t - .pi / 18))
        let r = (154.5 + 11.5 * (wave + 0.10 * (wave * wave - 1))) * k
        let p = pt(sin(t) * r, -cos(t) * r)
        if i == 0 { edge.move(to: p) } else { edge.addLine(to: p) }
    }
    edge.closeSubpath()

    func disc(_ r: CGFloat) -> CGPath { CGPath(ellipseIn: CGRect(x: -r * k, y: -r * k, width: 2 * r * k, height: 2 * r * k), transform: nil) }

    c.scoped {
        c.translateBy(x: centre.x, y: centre.y)
        c.dropShadow(edge, rgb(style.shade == 0x8A5A3C ? 0x4A0010 : style.shade, 0.38), under: style.bottom, dx: 8 * k, dy: 18 * k, blur: 30 * k)
        c.dropShadow(edge, rgb(style.shade == 0x8A5A3C ? 0x4A0010 : style.shade, 0.35), under: style.bottom, dy: 5 * k, blur: 8 * k)
        c.scoped { c.addPath(edge); c.clip(); c.linear([rgb(style.top), rgb(style.bottom)], pt(0, -radius), pt(0, radius)) }
        c.innerShadow(edge, rgb(0xFFFFFF, style.light), dy: 5 * k, blur: 7 * k)
        c.innerShadow(edge, rgb(style.shade, 0.42), dy: -6 * k, blur: 10 * k)

        // Pressed ring and face.
        c.stroke(disc(114), rgb(style.shade, 0.28), 5 * k)
        c.scoped { c.addPath(disc(111)); c.clip(); c.linear([rgb(style.top), rgb(style.bottom)], pt(0, -120 * k), pt(0, 120 * k)) }
        c.innerShadow(disc(111), rgb(style.shade, 0.30), dy: 4 * k, blur: 8 * k)
        c.stroke(disc(110), rgb(0xFFFFFF, style.light * 0.65), 2.6 * k)

        c.scaleBy(x: k * signatureScale, y: k * signatureScale)
        c.stroke(signature, rgb(style.ink), 13.5)
    }
}

// MARK: Concepts

struct Concept { var slug: String, title: String, draw: (CGContext) -> Void }

func line(_ c: CGContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: CGColor) {
    c.fill(CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: h / 2, cornerHeight: h / 2, transform: nil), color)
}

/// "PDF" in heavy SF, as a path, with its baseline start at `origin`.
func word(_ text: String, size: CGFloat, at origin: CGPoint) -> CGPath {
    let font = NSFont.systemFont(ofSize: size, weight: .heavy)
    let run = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .kern: -size * 0.01]))
    let path = CGMutablePath()
    for run in CTLineGetGlyphRuns(run) as! [CTRun] {
        for i in 0..<CTRunGetGlyphCount(run) {
            var glyph = CGGlyph(), place = CGPoint.zero
            CTRunGetGlyphs(run, CFRange(location: i, length: 1), &glyph)
            CTRunGetPositions(run, CFRange(location: i, length: 1), &place)
            guard let shape = CTFontCreatePathForGlyph(font, glyph, nil) else { continue }
            path.addPath(shape, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: origin.x + place.x, ty: origin.y))
        }
    }
    return path
}

/// A page whose lower right corner rolls up off the ground.
func curledPage(_ c: CGContext) {
    let l: CGFloat = 176, t: CGFloat = 132, r: CGFloat = 756, b: CGFloat = 858, k: CGFloat = 64
    let a = pt(r, 500), z = pt(420, b)          // where the roll leaves the right and bottom edges
    let page = CGMutablePath()
    page.move(to: pt(l + k, t)); page.addLine(to: pt(r - k, t))
    page.addQuadCurve(to: pt(r, t + k), control: pt(r, t))
    page.addLine(to: a)
    page.addCurve(to: z, control1: pt(690, 640), control2: pt(560, 800))
    page.addLine(to: pt(l + k, b))
    page.addQuadCurve(to: pt(l, b - k), control: pt(l, b))
    page.addLine(to: pt(l, t + k))
    page.addQuadCurve(to: pt(l + k, t), control: pt(l, t))
    page.closeSubpath()

    let roll = CGMutablePath()
    roll.move(to: a)
    roll.addCurve(to: pt(546, 534), control1: pt(700, 560), control2: pt(612, 510))
    roll.addCurve(to: pt(494, 610), control1: pt(510, 547), control2: pt(500, 572))
    roll.addCurve(to: z, control1: pt(482, 700), control2: pt(476, 800))
    roll.addCurve(to: a, control1: pt(580, 812), control2: pt(706, 660))
    roll.closeSubpath()

    c.dropShadow(page, rgb(0x4A0010, 0.42), under: 0xF8F4F1, dx: 6, dy: 24, blur: 40)
    c.scoped {
        c.addPath(page); c.clip()
        c.linear([rgb(0xFFFFFF), rgb(0xF6EEEA)], pt(l, t), pt(r, b))
        c.fill(word("PDF", size: 176, at: pt(l + 66, 330)), rgb(0xCB1D36))
        for (y, w) in [(404, 440), (484, 300), (564, 250), (644, 220), (724, 170)] as [(CGFloat, CGFloat)] {
            line(c, l + 72, y, w, 38, rgb(0xCB1D36, 0.20))
        }
        c.dropShadow(roll, rgb(0x4A0010, 0.45), under: 0xF3B9BC, dx: -8, dy: 4, blur: 34)
    }
    c.innerShadow(page, rgb(0xFFFFFF), dy: 4, blur: 4)
    c.dropShadow(roll, rgb(0x4A0010, 0.45), under: 0xE88A92, dx: 14, dy: 20, blur: 26)
    c.scoped {
        c.addPath(roll); c.clip()
        c.linear([rgb(0xFFF4F1), rgb(0xFFE3E0), rgb(0xF08D95), rgb(0xF9C3C5), rgb(0xD9566A)], pt(494, 560), pt(650, 720),
                 [0, 0.2, 0.56, 0.8, 1])
    }
    c.innerShadow(roll, rgb(0xFFFFFF, 0.9), dx: 3, dy: 3, blur: 4)
}

let concepts: [Concept] = [
    // Closest to the reference: ruled ground, cream pencil, seal in ivory so it stands off the red.
    Concept(slug: "1-ruled-ivory-seal", title: "1  Ruled, ivory seal") { c in
        ground(c, top: 0xEC3347, bottom: 0xBE1730)
        ruled(c, rows: [262, 518, 774], margin: 306, dark: rgb(0x8E0D22, 0.55))
        pencil(c, tip: pt(262, 826), length: 800, width: 158, angle: 30, style: .cream)
        seal(c, centre: pt(738, 748), radius: 172, style: .ivory)
    },
    // The seal keeps its own red; the ground goes deeper so it still reads.
    Concept(slug: "2-deep-red-original-seal", title: "2  Deep red, original seal") { c in
        ground(c, top: 0xA3152C, bottom: 0x5E0818)
        ruled(c, rows: [262, 518, 774], margin: 306, dark: rgb(0x3A020C, 0.60))
        pencil(c, tip: pt(262, 826), length: 800, width: 158, angle: 30, style: .cream)
        seal(c, centre: pt(738, 748), radius: 172, style: .original)
    },
    // The seal is the subject and the pencil is finishing the signature.
    Concept(slug: "3-signing-the-seal", title: "3  Signing the seal") { c in
        ground(c, top: 0xEC3347, bottom: 0xBE1730)
        seal(c, centre: pt(446, 590), radius: 326, style: .ivory)
        pencil(c, tip: pt(628, 618), length: 540, width: 128, angle: 34, style: .cream)
    },
    // A signed page: says PDF most directly, and the seal keeps its original colours.
    Concept(slug: "4-signed-page", title: "4  Signed page") { c in
        ground(c, top: 0xEC3347, bottom: 0xBE1730)
        let page = CGPath(roundedRect: CGRect(x: 206, y: 138, width: 612, height: 748), cornerWidth: 54, cornerHeight: 54, transform: nil)
        c.dropShadow(page, rgb(0x4A0010, 0.40), under: 0xF8F4F1, dy: 26, blur: 44)
        c.scoped { c.addPath(page); c.clip(); c.linear([rgb(0xFFFFFF), rgb(0xF4EEE9)], pt(0, 138), pt(0, 886)) }
        c.innerShadow(page, rgb(0xFFFFFF, 1), dy: 4, blur: 4)
        line(c, 282, 224, 210, 44, rgb(0xD92B43))
        for (y, w) in [(312, 300), (382, 236), (452, 270), (662, 160), (732, 190), (802, 130)] as [(CGFloat, CGFloat)] {
            line(c, 282, y, w, 32, rgb(0x3A2A2E, 0.17))
        }
        line(c, 262, 512, 250, 72, rgb(0xD92B43, 0.20))
        line(c, 282, 532, 200, 32, rgb(0xD92B43, 0.55))
        pencil(c, tip: pt(474, 566), length: 560, width: 128, angle: 36, style: .red)
        seal(c, centre: pt(642, 712), radius: 146, style: .original)
    },
    // The current icon's composition on red, with a charcoal seal carried over from its dark ground.
    Concept(slug: "5-text-lines-charcoal-seal", title: "5  Text lines, charcoal seal") { c in
        ground(c, top: 0xEC3347, bottom: 0xBE1730)
        line(c, 168, 178, 290, 58, rgb(0xFFFFFF, 0.95))
        for (y, w, a) in [(282, 400, 0.34), (370, 300, 0.34), (458, 350, 0.34), (634, 400, 0.30), (722, 340, 0.26), (810, 300, 0.22)] as [(CGFloat, CGFloat, CGFloat)] {
            line(c, 168, y, w, 44, rgb(0xFFFFFF, a))
        }
        line(c, 168, 546, 290, 44, rgb(0xFFFFFF, 0.95))
        pencil(c, tip: pt(462, 574), length: 570, width: 140, angle: 36, style: .cream)
        seal(c, centre: pt(738, 758), radius: 168, style: .charcoal)
    },
    // A curling PDF page with our own signature being written beneath it.
    Concept(slug: "6-curled-page", title: "6  Curled page, M signature") { c in
        ground(c, top: 0xEC3347, bottom: 0xBE1730)
        c.scoped {
            c.translateBy(x: 512, y: 512); c.rotate(by: 7 * .pi / 180); c.translateBy(x: -512, y: -512)
            let back = CGPath(roundedRect: CGRect(x: 226, y: 150, width: 600, height: 700), cornerWidth: 64, cornerHeight: 64, transform: nil)
            c.fill(back, rgb(0x8E0D22, 0.55))
        }
        c.scoped {
            c.translateBy(x: 466, y: 495); c.rotate(by: -5 * .pi / 180); c.translateBy(x: -466, y: -495)
            curledPage(c)
        }
        c.scoped {
            c.translateBy(x: 694, y: 800); c.scaleBy(x: 1.45, y: 1.45)
            c.shadow(rgb(0x4A0010, 0.35), dy: 5, blur: 8)
            c.stroke(signature, rgb(0xFFFFFF), 14)
        }
        pencil(c, tip: pt(824, 818), length: 450, width: 100, angle: 12, style: .cream)
    },
]

// MARK: Output

func art(_ concept: Concept) -> CGImage {
    let side = Int(unit * scale)
    let c = context(side, side)
    c.translateBy(x: 0, y: CGFloat(side)); c.scaleBy(x: scale, y: -scale)
    c.clip(to: CGRect(x: 0, y: 0, width: unit, height: unit))
    concept.draw(c)
    return c.makeImage()!
}

/// Apple's macOS icon shape: an 824-unit continuous-corner square centred on the 1024 canvas.
func iconShape(_ rect: CGRect) -> CGPath {
    Path(roundedRect: rect, cornerRadius: rect.width * 0.2237, style: .continuous).cgPath
}

func drawIcon(_ c: CGContext, _ image: CGImage, in rect: CGRect) {
    let body = rect.insetBy(dx: rect.width * 100 / 1024, dy: rect.height * 100 / 1024)
    let shape = iconShape(body)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -rect.width * 0.010), blur: rect.width * 0.022, color: rgb(0x000000, 0.30))
    c.addPath(shape); c.setFillColor(rgb(0xC41C35)); c.fillPath()
    c.restoreGState()
    c.saveGState(); c.addPath(shape); c.clip(); c.draw(image, in: body); c.restoreGState()
}

func write(_ image: CGImage, _ url: URL) throws {
    guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: url)
}

func resized(_ side: Int, _ draw: (CGContext, CGRect) -> Void) -> CGImage {
    let c = context(side, side)
    draw(c, CGRect(x: 0, y: 0, width: side, height: side))
    return c.makeImage()!
}

let out = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Design/icon-concepts")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

let images = concepts.map(art)
for (concept, image) in zip(concepts, images) {
    let folder = out.appendingPathComponent(concept.slug)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try write(resized(1024) { $0.draw(image, in: $1) }, folder.appendingPathComponent("art-1024.png"))
    for side in [16, 32, 64, 128, 256, 512, 1024] {
        try write(resized(side) { drawIcon($0, image, in: $1) }, folder.appendingPathComponent("icon-\(side).png"))
    }
}

// Overview: each concept large on light and dark, then at Dock and list sizes.
let column = 440, sheet = context(column * concepts.count, 1180)
for (band, color) in [(CGRect(x: 0, y: 590, width: column * concepts.count, height: 590), 0xF2F2F4), (CGRect(x: 0, y: 0, width: column * concepts.count, height: 590), 0x1E1E20)] as [(CGRect, UInt32)] {
    sheet.setFillColor(rgb(color)); sheet.fill(band)
    for (i, image) in images.enumerated() {
        let x = CGFloat(i * column)
        drawIcon(sheet, image, in: CGRect(x: x + 20, y: band.minY + 160, width: 400, height: 400))
        var left = x + 72
        for side in [128, 64, 32, 16] as [CGFloat] {
            let small = resized(Int(side)) { drawIcon($0, image, in: $1) }
            sheet.draw(small, in: CGRect(x: left, y: band.minY + 100 - side / 2, width: side, height: side))
            left += side + 20
        }
        let text = NSAttributedString(string: concepts[i].title, attributes: [
            .font: NSFont.systemFont(ofSize: 21, weight: .medium),
            .foregroundColor: color == 0x1E1E20 ? NSColor.white : NSColor.black])
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: sheet, flipped: false)
        text.draw(at: pt(x + (CGFloat(column) - text.size().width) / 2, band.minY + 8))
        NSGraphicsContext.restoreGraphicsState()
    }
}
try write(sheet.makeImage()!, out.appendingPathComponent("overview.png"))
print("Wrote \(concepts.count) concepts to \(out.path)")
