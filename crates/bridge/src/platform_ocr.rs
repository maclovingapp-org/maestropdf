//! Apple Vision text recognition. The app registers a Swift recogniser at launch
//! ([`set_platform_ocr`]); it then takes the built-in engine's place (the dialog's "Apple Vision"
//! choice, and the primary engine of "Automatic"), so the engine's whole OCR flow (clean-up,
//! review, searchable layer, batches) runs unchanged on its words. Without one registered, the
//! upstream engines answer as before.

use std::sync::{Arc, Mutex};

use pdfcraft_engine::ocr::{EngineChoice, OcrSettings, Recognizers};
use pdfcraft_ocr::{Line, OcrError, OcrImage, RecognizeOptions, Recognizer, Word};

/// A word the platform read, in image pixels with a top-left origin.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PlatformOcrWord {
    pub text: String,
    pub left: f32,
    pub top: f32,
    pub right: f32,
    pub bottom: f32,
    /// 0–100; negative when the platform reports none.
    pub confidence: f32,
}

/// One line of words, in reading order.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PlatformOcrLine {
    pub words: Vec<PlatformOcrWord>,
}

/// What a recognition returned: the lines, or why it failed.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PlatformOcrResult {
    pub lines: Vec<PlatformOcrLine>,
    pub error: Option<String>,
}

/// The app's recogniser (Apple Vision). Called on engine worker threads, never the main thread.
#[uniffi::export(with_foreign)]
pub trait PlatformOcr: Send + Sync {
    /// Read the text in an RGBA8 image (`width` × `height`, row-major, top-left origin).
    /// `language` is the dialog's choice: `"auto"` to detect, or a language identifier.
    fn recognize(&self, width: u32, height: u32, rgba: Vec<u8>, language: String) -> PlatformOcrResult;
}

static PLATFORM: Mutex<Option<Arc<dyn PlatformOcr>>> = Mutex::new(None);

/// Register the platform recogniser (once, at launch).
#[uniffi::export]
pub fn set_platform_ocr(engine: Arc<dyn PlatformOcr>) {
    *PLATFORM.lock().unwrap_or_else(|e| e.into_inner()) = Some(engine);
}

pub(crate) fn platform() -> Option<Arc<dyn PlatformOcr>> {
    PLATFORM.lock().unwrap_or_else(|e| e.into_inner()).clone()
}

/// The platform recogniser as one of the engine's recognisers.
struct PlatformRecognizer(Arc<dyn PlatformOcr>);

impl Recognizer for PlatformRecognizer {
    fn id(&self) -> &'static str {
        "vision"
    }

    fn available(&self) -> bool {
        true
    }

    fn languages(&self) -> Vec<(String, String)> {
        Vec::new()
    }

    fn recognize(&self, image: &OcrImage, options: &RecognizeOptions) -> Result<Vec<Line>, OcrError> {
        let result = self.0.recognize(image.width(), image.height(), image.rgba().to_vec(), options.language.clone());
        if let Some(error) = result.error {
            return Err(OcrError::Recognize(error));
        }
        Ok(lines_in(result.lines, image.width() as f32, image.height() as f32))
    }
}

/// The platform's words as engine lines: boxes clamped to the image, empty or degenerate words
/// and non-finite numbers dropped (the platform's output is treated like any other input).
fn lines_in(lines: Vec<PlatformOcrLine>, width: f32, height: f32) -> Vec<Line> {
    lines
        .into_iter()
        .map(|line| Line {
            words: line
                .words
                .into_iter()
                .filter_map(|w| {
                    let text = w.text.trim();
                    let finite = [w.left, w.top, w.right, w.bottom].iter().all(|v| v.is_finite());
                    if text.is_empty() || !finite {
                        return None;
                    }
                    let (left, right) = (w.left.min(w.right).clamp(0.0, width), w.left.max(w.right).clamp(0.0, width));
                    let (top, bottom) = (w.top.min(w.bottom).clamp(0.0, height), w.top.max(w.bottom).clamp(0.0, height));
                    if right - left < 0.5 || bottom - top < 0.5 {
                        return None;
                    }
                    let word = Word::new(text, [left, top, right, bottom], "vision");
                    Some(if w.confidence.is_finite() && w.confidence >= 0.0 { word.with_confidence(w.confidence) } else { word })
                })
                .collect(),
        })
        .filter(|l| !l.words.is_empty())
        .collect()
}

/// The engines a job reads with. With a platform recogniser registered, it replaces the built-in
/// engine: alone for the built-in choice, first (with Tesseract as the second opinion when
/// installed) for Automatic. Tesseract alone, or no platform recogniser, is the engine's choice.
pub(crate) fn recognizers(settings: &OcrSettings) -> Result<Recognizers, String> {
    let Some(platform) = platform() else { return pdfcraft_engine::ocr::recognizers(settings) };
    let primary: Arc<dyn Recognizer> = Arc::new(PlatformRecognizer(platform));
    match settings.engine {
        EngineChoice::Ocrs => Ok(Recognizers { primary, secondary: None }),
        EngineChoice::Auto => {
            let tesseract = OcrSettings { engine: EngineChoice::Tesseract, ..settings.clone() };
            let secondary = pdfcraft_engine::ocr::recognizers(&tesseract).ok().map(|r| r.primary);
            Ok(Recognizers { primary, secondary })
        }
        EngineChoice::Tesseract => pdfcraft_engine::ocr::recognizers(settings),
    }
}

/// Why `engine` can't run, or `None`. The platform recogniser makes the built-in choice and
/// Automatic always available.
pub(crate) fn unavailable_reason(engine: EngineChoice) -> Option<String> {
    match engine {
        EngineChoice::Ocrs | EngineChoice::Auto if platform().is_some() => None,
        _ => pdfcraft_engine::ocr::engine_unavailable_reason(engine),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn word(text: &str, rect: [f32; 4], confidence: f32) -> PlatformOcrWord {
        PlatformOcrWord { text: text.into(), left: rect[0], top: rect[1], right: rect[2], bottom: rect[3], confidence }
    }

    #[test]
    fn platform_words_are_clamped_and_cleaned() {
        let lines = lines_in(
            vec![
                PlatformOcrLine {
                    words: vec![
                        word("Hello", [10.0, 5.0, 60.0, 20.0], 95.0),
                        word("  ", [0.0, 0.0, 10.0, 10.0], 50.0),
                        word("edge", [90.0, -4.0, 140.0, 12.0], -1.0),
                        word("nan", [f32::NAN, 0.0, 5.0, 5.0], 80.0),
                        word("flat", [5.0, 5.0, 5.2, 9.0], 80.0),
                    ],
                },
                PlatformOcrLine { words: vec![word("", [1.0, 1.0, 2.0, 2.0], 1.0)] },
            ],
            100.0,
            50.0,
        );
        assert_eq!(lines.len(), 1);
        let words = &lines[0].words;
        assert_eq!(words.len(), 2);
        assert_eq!(words[0].text, "Hello");
        assert_eq!(words[0].confidence, Some(95.0));
        assert_eq!(words[0].source, "vision");
        assert_eq!(words[1].rect, [90.0, 0.0, 100.0, 12.0]);
        assert_eq!(words[1].confidence, None);
    }

    struct Fake;
    impl PlatformOcr for Fake {
        fn recognize(&self, width: u32, height: u32, rgba: Vec<u8>, language: String) -> PlatformOcrResult {
            assert_eq!(rgba.len(), (width * height * 4) as usize);
            assert_eq!(language, "auto");
            PlatformOcrResult { lines: vec![PlatformOcrLine { words: vec![word("Scan", [1.0, 1.0, 9.0, 5.0], 99.0)] }], error: None }
        }
    }

    #[test]
    fn a_registered_platform_recognizer_replaces_the_built_in_engine() {
        set_platform_ocr(Arc::new(Fake));
        assert_eq!(unavailable_reason(EngineChoice::Ocrs), None);
        let settings = OcrSettings { language: "auto".into(), ..OcrSettings::default() };
        let rec = recognizers(&settings).expect("platform engine");
        assert_eq!(rec.primary.id(), "vision");
        let image = OcrImage::new(10, 6, vec![255; 10 * 6 * 4]).expect("image");
        let lines = rec.primary.recognize(&image, &RecognizeOptions { language: "auto".into() }).expect("lines");
        assert_eq!(lines[0].words[0].text, "Scan");
    }
}
