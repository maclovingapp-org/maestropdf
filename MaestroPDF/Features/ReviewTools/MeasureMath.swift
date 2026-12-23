import Foundation

/// The drawing-scale arithmetic of the upstream app's Measure panel (`measure_ui.rs`): the "1:N" field,
/// the common scales and the page unit of the scale's page side.
enum MeasureMath {
    /// Drawing scales an architect's rule offers, as the N of 1:N.
    static let ratios: [Double] = [1, 5, 10, 20, 25, 50, 100, 200, 500, 1000]
    /// The N of 1:N the panel accepts (keeps the real distance, N / 1000 m, within its field).
    static let ratioRange: ClosedRange<Double> = 1e-3...1e9

    static let pageUnits: [MeasurePageUnit] = [.pt, .in, .mm, .cm]

    static func label(_ u: MeasurePageUnit) -> String {
        switch u {
        case .pt: "pt"
        case .in: "in"
        case .mm: "mm"
        case .cm: "cm"
        }
    }

    static func points(_ u: MeasurePageUnit) -> Double {
        switch u {
        case .pt: 1
        case .in: 72
        case .mm: 72 / 25.4
        case .cm: 72 / 2.54
        }
    }

    static func pageUnit(from label: String) -> MeasurePageUnit? {
        let t = label.trimmingCharacters(in: .whitespaces)
        return pageUnits.first { Self.label($0) == t }
    }

    /// The page side's unit: the one picked, else the real-world unit when it is pt, in, mm or cm,
    /// else the display unit.
    static func pageUnit(picked: MeasurePageUnit?, unit: String, display: String) -> MeasurePageUnit {
        picked ?? pageUnit(from: unit) ?? pageUnit(from: display) ?? .pt
    }

    /// "1:200", "1/200", "1 : 200" or a bare "200" (a comma works as the decimal mark), as the N of
    /// 1:N; `nil` for anything else, zero, negative or absurd values.
    static func parseRatio(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let n: Double
        if let sep = t.firstIndex(where: { $0 == ":" || $0 == "/" }) {
            let one = t[..<sep].trimmingCharacters(in: .whitespaces)
            let rest = t[t.index(after: sep)...].trimmingCharacters(in: .whitespaces)
            guard let a = number(one), let b = number(rest) else { return nil }
            n = b / a
        } else {
            guard let v = number(t) else { return nil }
            n = v
        }
        return n.isFinite && ratioRange.contains(n) ? n : nil
    }

    /// A plain decimal number (Rust `f64::from_str` without the words it also accepts).
    private static func number(_ s: String) -> Double? {
        guard !s.isEmpty, s.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" || $0 == "+" || $0 == "e" || $0 == "E" }) else { return nil }
        return Double(s)
    }

    /// "1:200", or "1:2.5": the number as it is.
    static func formatRatio(_ n: Double) -> String {
        if n == n.rounded(), abs(n) < 1e15 { return "1:\(Int64(n))" }
        return "1:\(n)"
    }

    /// The N of 1:N the scale fields stand for, when they are a plain drawing scale (real distance
    /// in m or mm).
    @MainActor
    static func ratioOfFields(_ s: MeasureState, display: String) -> Double? {
        let realMM: Double
        switch s.unit.trimmingCharacters(in: .whitespaces) {
        case "m": realMM = s.realDistance * 1000
        case "mm": realMM = s.realDistance
        default: return nil
        }
        let paperMM = s.drawingPoints * points(pageUnit(picked: s.pageUnit, unit: s.unit, display: display)) * 25.4 / 72
        let n = realMM / paperMM
        let clean = (n * 1e6).rounded() / 1e6
        return clean.isFinite && ratioRange.contains(clean) && abs(clean - n) <= 1e-9 * n ? clean : nil
    }

    /// Make the "1:N" field say what the scale fields now hold: the ratio, or nothing.
    @MainActor
    static func syncRatioText(_ s: MeasureState, display: String) {
        s.ratioText = ratioOfFields(s, display: display).map(formatRatio) ?? ""
        s.ratioDirty = false
    }

    /// Fill the scale fields for 1:N (1 mm on the page is N mm, shown in metres). `false`,
    /// changing nothing, when `n` is not a usable ratio.
    @MainActor
    @discardableResult
    static func setRatio(_ s: MeasureState, _ n: Double) -> Bool {
        guard n.isFinite, ratioRange.contains(n) else { return false }
        s.unit = "m"
        s.pageUnit = .mm
        s.drawingPoints = 1
        s.realDistance = n / 1000
        s.ratioText = formatRatio(n)
        return true
    }
}
