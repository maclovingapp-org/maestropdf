import CoreGraphics
import Foundation
import Vision

/// Apple Vision text recognition, registered with the engine at launch (`VisionOCR.register()`).
/// The engine hands it each page raster and applies the words as usual (searchable layer, review,
/// batches), so nothing leaves the Mac.
final class VisionTextRecognizer: PlatformOcr, @unchecked Sendable {
    func recognize(width: UInt32, height: UInt32, rgba: Data, language: String) -> PlatformOcrResult {
        let w = Int(width), h = Int(height)
        guard w > 0, h > 0, rgba.count == w * h * 4,
              let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(
                  width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return PlatformOcrResult(lines: [], error: "the page image could not be read") }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if let languages = VisionOCR.recognitionLanguages(for: language) {
            request.recognitionLanguages = languages
        } else {
            request.automaticallyDetectsLanguage = true
        }
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        } catch {
            return PlatformOcrResult(lines: [], error: error.localizedDescription)
        }
        let size = CGSize(width: w, height: h)
        let lines = (request.results ?? []).compactMap { observation -> PlatformOcrLine? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let words = VisionOCR.wordRanges(in: candidate.string).compactMap { range -> PlatformOcrWord? in
                guard let box = try? candidate.boundingBox(for: range)?.boundingBox else { return nil }
                // Vision boxes are normalized with a bottom-left origin; the engine wants pixels, top-left.
                return PlatformOcrWord(
                    text: String(candidate.string[range]),
                    left: Float(box.minX * size.width), top: Float((1 - box.maxY) * size.height),
                    right: Float(box.maxX * size.width), bottom: Float((1 - box.minY) * size.height),
                    confidence: candidate.confidence * 100)
            }
            return words.isEmpty ? nil : PlatformOcrLine(words: words)
        }
        return PlatformOcrResult(lines: lines, error: nil)
    }
}

enum VisionOCR {
    /// Register Apple Vision as the engine's text recogniser.
    static func register() {
        setPlatformOcr(engine: VisionTextRecognizer())
    }

    /// "Document language" choices: Automatic first, then the languages Vision reads.
    static let languageChoices: [NamedChoice] = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let codes = (try? request.supportedRecognitionLanguages()) ?? ["en-US"]
        let named = codes.map { code in
            NamedChoice(id: code, label: Locale.current.localizedString(forIdentifier: code) ?? code)
        }
        return [NamedChoice(id: "auto", label: String(localized: "Automatic"))] + named
    }()

    /// The language menu for an engine: Vision's for Apple Vision and Automatic, the engine's own
    /// list for Tesseract.
    static func languages(for engine: OcrEngineKind) -> [NamedChoice] {
        engine == .tesseract ? ocrLanguages() : languageChoices
    }

    /// Keep the chosen language valid when the engine changes.
    static func fitLanguage(_ language: inout String, to engine: OcrEngineKind) {
        let ids = languages(for: engine).map(\.id)
        guard !ids.contains(language) else { return }
        let base = language.split(separator: "-").first.map(String.init) ?? language
        language = ids.first(where: { $0 == base || $0.hasPrefix(base + "-") }) ?? ids.first ?? "auto"
    }

    /// The Vision languages for a stored choice; `nil` means detect automatically. Older saved
    /// choices ("en", "de") map to the matching Vision language.
    static func recognitionLanguages(for choice: String) -> [String]? {
        guard !choice.isEmpty, choice != "auto" else { return nil }
        let ids = languageChoices.map(\.id)
        if ids.contains(choice) { return [choice] }
        if let match = ids.first(where: { $0.hasPrefix(choice + "-") }) { return [match] }
        return nil
    }

    /// Runs of non-whitespace: the words the engine places one by one. Scripts written without
    /// spaces (Chinese, Japanese) come back as one word per run, which search still finds.
    static func wordRanges(in text: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var start: String.Index?
        var i = text.startIndex
        while i < text.endIndex {
            if text[i].isWhitespace {
                if let s = start { out.append(s..<i); start = nil }
            } else if start == nil {
                start = i
            }
            i = text.index(after: i)
        }
        if let s = start { out.append(s..<text.endIndex) }
        return out
    }
}
