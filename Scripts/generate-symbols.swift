#!/usr/bin/env swift
// Builds the app's line icons: turns the Lucide drawings in assets/icons into custom symbols
// (MaestroPDF/Resources/Assets.xcassets/Icons/lucide.<name>.symbolset), so they follow the text's
// size, weight and colour the way SF Symbols do.
// Usage: swift Scripts/generate-symbols.swift   (from the repository root)
import AppKit
import CoreGraphics
import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let source = root.appendingPathComponent("assets/icons")
let output = root.appendingPathComponent("MaestroPDF/Resources/Assets.xcassets/Icons")

/// Stroke widths in Lucide's 24-unit grid, one drawing per weight.
let weights: [(name: String, stroke: CGFloat, column: CGFloat)] = [
    ("Regular", 1.75, 0), ("Medium", 2.0, 1), ("Semibold", 2.3, 2), ("Bold", 2.6, 3),
]
/// Symbol scales: baseline in the template, and points per Lucide unit at 100 pt.
let scales: [(name: String, baseline: CGFloat, unit: CGFloat)] = [("S", 696, 3.75), ("M", 1126, 4.75), ("L", 1556, 6.1)]
let capHeight: CGFloat = 70.459

// MARK: SVG → CGPath

struct Scanner2 {
    let chars: [Character]
    var i = 0
    init(_ s: String) { chars = Array(s) }
    mutating func skip() { while i < chars.count, chars[i].isWhitespace || chars[i] == "," { i += 1 } }
    mutating func command() -> Character? {
        skip()
        guard i < chars.count, chars[i].isLetter else { return nil }
        defer { i += 1 }
        return chars[i]
    }
    var atEnd: Bool { mutating get { skip(); return i >= chars.count } }
    var atNumber: Bool { mutating get { skip(); return i < chars.count && !chars[i].isLetter } }
    mutating func number() -> CGFloat {
        skip()
        var s = "", dot = false, exp = false
        while i < chars.count {
            let c = chars[i]
            if c == "-" || c == "+" { guard s.isEmpty || s.hasSuffix("e") else { break } }
            else if c == "." { guard !dot, !exp else { break }; dot = true }
            else if c == "e" { exp = true }
            else if !c.isNumber { break }
            s.append(c); i += 1
        }
        return CGFloat(Double(s) ?? 0)
    }
    mutating func flag() -> Bool { skip(); defer { i += 1 }; return chars[i] == "1" }
}

func arc(_ p: CGMutablePath, from a: CGPoint, rx: CGFloat, ry: CGFloat, rotation: CGFloat, large: Bool, sweep: Bool, to b: CGPoint) {
    guard rx != 0, ry != 0, a != b else { p.addLine(to: b); return }
    let phi = rotation * .pi / 180
    let dx = (a.x - b.x) / 2, dy = (a.y - b.y) / 2
    let x1 = cos(phi) * dx + sin(phi) * dy, y1 = -sin(phi) * dx + cos(phi) * dy
    var rx = abs(rx), ry = abs(ry)
    let l = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry)
    if l > 1 { rx *= sqrt(l); ry *= sqrt(l) }
    let n = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
    let k = (large == sweep ? -1 : 1) * sqrt(max(0, n / (rx * rx * y1 * y1 + ry * ry * x1 * x1)))
    let cx1 = k * rx * y1 / ry, cy1 = -k * ry * x1 / rx
    let cx = cos(phi) * cx1 - sin(phi) * cy1 + (a.x + b.x) / 2, cy = sin(phi) * cx1 + cos(phi) * cy1 + (a.y + b.y) / 2
    let t1 = atan2((y1 - cy1) / ry, (x1 - cx1) / rx)
    var dt = atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx) - t1
    if sweep, dt < 0 { dt += 2 * .pi }
    if !sweep, dt > 0 { dt -= 2 * .pi }
    let segments = max(1, Int(ceil(abs(dt) / (.pi / 2) - 1e-6)))
    let step = dt / CGFloat(segments), alpha = 4 / 3 * tan(step / 4)
    func point(_ t: CGFloat) -> CGPoint { CGPoint(x: cx + rx * cos(phi) * cos(t) - ry * sin(phi) * sin(t), y: cy + rx * sin(phi) * cos(t) + ry * cos(phi) * sin(t)) }
    func slope(_ t: CGFloat) -> CGPoint { CGPoint(x: -rx * cos(phi) * sin(t) - ry * sin(phi) * cos(t), y: -rx * sin(phi) * sin(t) + ry * cos(phi) * cos(t)) }
    for s in 0..<segments {
        let u = t1 + CGFloat(s) * step, v = u + step
        let p1 = point(u), p2 = s == segments - 1 ? b : point(v), d1 = slope(u), d2 = slope(v)
        p.addCurve(to: p2, control1: CGPoint(x: p1.x + alpha * d1.x, y: p1.y + alpha * d1.y), control2: CGPoint(x: p2.x - alpha * d2.x, y: p2.y - alpha * d2.y))
    }
}

func path(d: String) -> CGPath {
    let p = CGMutablePath()
    var s = Scanner2(d)
    var cur = CGPoint.zero, start = CGPoint.zero, lastC: CGPoint?, lastQ: CGPoint?
    var cmd: Character = "M"
    while !s.atEnd {
        if let c = s.command() { cmd = c }
        let rel = cmd.isLowercase
        func abs(_ x: CGFloat, _ y: CGFloat) -> CGPoint { rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y) }
        var c: CGPoint?, q: CGPoint?
        switch Character(cmd.uppercased()) {
        case "M":
            cur = abs(s.number(), s.number()); start = cur; p.move(to: cur)
            cmd = rel ? "l" : "L"
        case "L": cur = abs(s.number(), s.number()); p.addLine(to: cur)
        case "H": let x = s.number(); cur.x = rel ? cur.x + x : x; p.addLine(to: cur)
        case "V": let y = s.number(); cur.y = rel ? cur.y + y : y; p.addLine(to: cur)
        case "C":
            let a = abs(s.number(), s.number()), b = abs(s.number(), s.number()), e = abs(s.number(), s.number())
            p.addCurve(to: e, control1: a, control2: b); c = b; cur = e
        case "S":
            let a = lastC.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
            let b = abs(s.number(), s.number()), e = abs(s.number(), s.number())
            p.addCurve(to: e, control1: a, control2: b); c = b; cur = e
        case "Q":
            let a = abs(s.number(), s.number()), e = abs(s.number(), s.number())
            p.addQuadCurve(to: e, control: a); q = a; cur = e
        case "T":
            let a = lastQ.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
            let e = abs(s.number(), s.number())
            p.addQuadCurve(to: e, control: a); q = a; cur = e
        case "A":
            let rx = s.number(), ry = s.number(), r = s.number(), large = s.flag(), sweep = s.flag(), e = abs(s.number(), s.number())
            arc(p, from: cur, rx: rx, ry: ry, rotation: r, large: large, sweep: sweep, to: e); cur = e
        case "Z": p.closeSubpath(); cur = start
        default: fatalError("unsupported path command \(cmd) in \(d)")
        }
        lastC = c; lastQ = q
    }
    return p
}

func drawing(_ url: URL) throws -> CGPath {
    let doc = try XMLDocument(contentsOf: url)
    let p = CGMutablePath()
    for case let e as XMLElement in doc.rootElement()?.children ?? [] {
        func n(_ key: String) -> CGFloat { CGFloat(Double(e.attribute(forName: key)?.stringValue ?? "") ?? 0) }
        switch e.name {
        case "path": p.addPath(path(d: e.attribute(forName: "d")?.stringValue ?? ""))
        case "circle": p.addEllipse(in: CGRect(x: n("cx") - n("r"), y: n("cy") - n("r"), width: 2 * n("r"), height: 2 * n("r")))
        case "ellipse": p.addEllipse(in: CGRect(x: n("cx") - n("rx"), y: n("cy") - n("ry"), width: 2 * n("rx"), height: 2 * n("ry")))
        case "rect":
            let r = min(max(n("rx"), n("ry")), n("width") / 2, n("height") / 2)
            p.addRoundedRect(in: CGRect(x: n("x"), y: n("y"), width: n("width"), height: n("height")), cornerWidth: r, cornerHeight: r)
        case "line": p.move(to: CGPoint(x: n("x1"), y: n("y1"))); p.addLine(to: CGPoint(x: n("x2"), y: n("y2")))
        case "polyline", "polygon":
            p.addPath(path(d: "M" + (e.attribute(forName: "points")?.stringValue ?? "") + (e.name == "polygon" ? "Z" : "")))
        default: fatalError("unsupported element \(e.name ?? "?") in \(url.lastPathComponent)")
        }
    }
    return p
}

// MARK: CGPath → SVG path data

func data(_ path: CGPath) -> String {
    var out = ""
    func f(_ v: CGFloat) -> String {
        let r = (v * 100).rounded() / 100
        return r == r.rounded() ? String(Int(r)) : String(format: "%g", Double(r))
    }
    path.applyWithBlock { ptr in
        let e = ptr.pointee, p = e.points
        switch e.type {
        case .moveToPoint: out += "M\(f(p[0].x)) \(f(p[0].y))"
        case .addLineToPoint: out += "L\(f(p[0].x)) \(f(p[0].y))"
        case .addQuadCurveToPoint: out += "Q\(f(p[0].x)) \(f(p[0].y)) \(f(p[1].x)) \(f(p[1].y))"
        case .addCurveToPoint: out += "C\(f(p[0].x)) \(f(p[0].y)) \(f(p[1].x)) \(f(p[1].y)) \(f(p[2].x)) \(f(p[2].y))"
        case .closeSubpath: out += "Z"
        @unknown default: break
        }
    }
    return out
}

func template(_ icon: CGPath) -> String {
    var guides = "", symbols = ""
    for scale in scales {
        guides += "  <line id=\"Baseline-\(scale.name)\" x1=\"263\" x2=\"3036\" y1=\"\(scale.baseline)\" y2=\"\(scale.baseline)\" style=\"fill:none;stroke:#27AAE1;stroke-width:0.5;\"/>\n"
        guides += "  <line id=\"Capline-\(scale.name)\" x1=\"263\" x2=\"3036\" y1=\"\(scale.baseline - capHeight)\" y2=\"\(scale.baseline - capHeight)\" style=\"fill:none;stroke:#27AAE1;stroke-width:0.5;\"/>\n"
        for weight in weights {
            // The 24-unit square, centred on the cap height: every icon shares one width, so rows align.
            let left = 500 + weight.column * 400, side = 24 * scale.unit
            let top = scale.baseline - capHeight / 2 - side / 2
            for (edge, x) in [("left", left), ("right", left + side)] {
                guides += "  <line id=\"\(edge)-margin-\(weight.name)-\(scale.name)\" x1=\"\(x)\" x2=\"\(x)\" y1=\"\(scale.baseline - 95)\" y2=\"\(scale.baseline + 24)\" style=\"fill:none;stroke:#00AEEF;stroke-width:0.5;\"/>\n"
            }
            let stroked = icon.copy(strokingWithWidth: weight.stroke, lineCap: .round, lineJoin: .round, miterLimit: 4).normalized(using: .winding)
            var t = CGAffineTransform(scaleX: scale.unit, y: scale.unit)
            let placed = stroked.copy(using: &t) ?? stroked
            symbols += "  <g id=\"\(weight.name)-\(scale.name)\" transform=\"matrix(1 0 0 1 \(left) \(top))\">\n   <path class=\"monochrome-0 multicolor-0:tintColor hierarchical-0:primary SFSymbolsPreviewWireframe\" d=\"\(data(placed))\"/>\n  </g>\n"
        }
    }
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
    <svg version="1.1" xmlns="http://www.w3.org/2000/svg" width="3300" height="2200">
     <style>.monochrome-0 {fill:#000000}
    .multicolor-0\\:tintColor {fill:#007AFF}
    .hierarchical-0\\:primary {fill:#212121}</style>
     <g id="Notes">
      <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1933)">Template v.4.0</text>
     </g>
     <g id="Guides">
    \(guides) </g>
     <g id="Symbols">
    \(symbols) </g>
    </svg>

    """
}

try? FileManager.default.removeItem(at: output)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
let info = "{\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 }\n}\n"
try info.write(to: output.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
let files = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).filter { $0.pathExtension == "svg" }.sorted { $0.path < $1.path }
for file in files {
    let name = "lucide." + file.deletingPathExtension().lastPathComponent
    let set = output.appendingPathComponent("\(name).symbolset")
    try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
    try template(try drawing(file)).write(to: set.appendingPathComponent("\(name).svg"), atomically: true, encoding: .utf8)
    try "{\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 },\n  \"symbols\" : [ { \"filename\" : \"\(name).svg\", \"idiom\" : \"universal\" } ]\n}\n"
        .write(to: set.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
}
print("\(files.count) symbols written to \(output.path)")
