import AppIntents
import AppKit
import Foundation
import Testing
@testable import MaestroPDF

struct VisionOCRTests {
    /// Words are runs of non-whitespace, punctuation kept with them.
    @Test func wordRangesSplitOnWhitespace() {
        let text = "  Hello,  Vision\t2026! "
        #expect(VisionOCR.wordRanges(in: text).map { String(text[$0]) } == ["Hello,", "Vision", "2026!"])
        #expect(VisionOCR.wordRanges(in: "   ").isEmpty)
    }

    /// "auto" detects; saved two-letter choices map to a Vision language; Automatic leads the menu.
    @Test func languageChoicesMapToVision() {
        #expect(VisionOCR.recognitionLanguages(for: "auto") == nil)
        #expect(VisionOCR.recognitionLanguages(for: "en")?.first?.hasPrefix("en-") == true)
        #expect(VisionOCR.languageChoices.first?.id == "auto")
        var language = "en"
        VisionOCR.fitLanguage(&language, to: .ocrs)
        #expect(language.hasPrefix("en-"))
        VisionOCR.fitLanguage(&language, to: .tesseract)
        #expect(language == "en")
    }

    /// Real recognition on rendered text: the words come back with boxes inside the image, in pixels
    /// with a top-left origin.
    @Test func recognizesRenderedText() throws {
        let (w, h) = (900, 200)
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        try pixels.withUnsafeMutableBytes { raw in
            let context = try #require(CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let previous = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            NSAttributedString(string: "Maestro reads scans", attributes: [.font: NSFont.systemFont(ofSize: 64), .foregroundColor: NSColor.black])
                .draw(at: NSPoint(x: 40, y: 60))
            NSGraphicsContext.current = previous
        }
        let result = VisionTextRecognizer().recognize(width: UInt32(w), height: UInt32(h), rgba: Data(pixels), language: "auto")
        #expect(result.error == nil)
        let words = result.lines.flatMap(\.words)
        #expect(words.map(\.text).joined(separator: " ").localizedCaseInsensitiveContains("Maestro reads scans"))
        for word in words {
            #expect(word.left >= 0 && word.right <= Float(w) && word.left < word.right)
            #expect(word.top >= 0 && word.bottom <= Float(h) && word.top < word.bottom)
        }
        // The text was drawn in the lower half of a bottom-up context, so it sits in the top half here.
        #expect((words.first?.top ?? 0) < Float(h) / 2 + 40)
    }

    /// A buffer of the wrong size is an error, not a crash.
    @Test func badBufferIsAnError() {
        let result = VisionTextRecognizer().recognize(width: 10, height: 10, rgba: Data(count: 7), language: "auto")
        #expect(result.error != nil)
        #expect(result.lines.isEmpty)
    }
}

struct ShareDocumentTests {
    @Test func sharedFileNamesArePDFNames() {
        #expect(SharedDocument.fileName("report.pdf") == "report.pdf")
        #expect(SharedDocument.fileName("Q3: draft/2") == "Q3- draft-2.pdf")
        #expect(SharedDocument.fileName("  ") == "Document.pdf")
    }
}

struct ShortcutsTests {
    private var showcase: IntentFile {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf")
        return IntentFile(data: (try? Data(contentsOf: url)) ?? Data(), filename: "showcase.pdf", type: .pdf)
    }

    @Test func combineJoinsFilesAndRefusesOne() async throws {
        var intent = CombinePDFsIntent()
        intent.files = [showcase]
        await #expect(throws: ShortcutError.self) { _ = try await intent.perform() }
        intent.files = [showcase, showcase]
        _ = try await intent.perform()
        let bytes = try shortcutCombine(files: [ShortcutFiles.input(showcase), ShortcutFiles.input(showcase)])
        #expect(bytes.starts(with: Data("%PDF".utf8)))
    }

    @Test func reduceAndSearchableReturnPDFs() async throws {
        var reduce = ReducePDFSizeIntent()
        reduce.file = showcase
        _ = try await reduce.perform()
        VisionOCR.register()
        let result = try shortcutMakeSearchable(file: ShortcutFiles.input(showcase), language: "auto")
        #expect(result.bytes.starts(with: Data("%PDF".utf8)))
    }

    @Test func outputNamesKeepTheInputName() {
        #expect(ShortcutFiles.output(Data(), from: "Report.pdf", suffix: "reduced").filename == "Report (reduced).pdf")
        #expect(ShortcutFiles.output(Data(), from: "", suffix: "searchable").filename == "Document (searchable).pdf")
    }
}

struct AcknowledgementsTests {
    /// Every licence listed ships in the app, with the copyright line it names.
    @Test func fontLicencesShipInTheApp() throws {
        for entry in AcknowledgementsView.entries {
            guard let file = entry.licenceFile else { continue }
            let text = try #require(AcknowledgementsView.licenceText(file), "\(file).txt is in the bundle")
            if entry.id == "zopfli" {
                #expect(text.contains("Apache License"))
            } else if entry.id == "lucide" {
                #expect(text.contains("ISC License") && text.contains("Lucide Icons and Contributors"))
            } else {
                #expect(text.contains("SIL Open Font License"))
                #expect(text.hasPrefix(entry.notice.prefix(20)))
            }
        }
        #expect(AcknowledgementsView.entries.contains { $0.id == "uniffi" })
    }
}
