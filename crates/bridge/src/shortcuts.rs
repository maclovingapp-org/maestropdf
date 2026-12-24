//! One-shot operations for Shortcuts actions: they take files and return a PDF, in a session of
//! their own, so they never touch the documents open in the window.

use std::sync::Arc;

use pdfcraft_engine::Session;
use pdfcraft_engine::ocr::{EngineChoice, OcrSettings};

use crate::BridgeError;
use crate::document::open_error;

/// A file handed to a Shortcuts action: its name and contents.
#[derive(Clone, Debug, uniffi::Record)]
pub struct ShortcutFile {
    pub name: String,
    pub bytes: Vec<u8>,
}

fn fail(message: impl Into<String>) -> BridgeError {
    BridgeError::Edit { message: message.into() }
}

fn stem(name: &str) -> String {
    std::path::Path::new(name).file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| name.to_string())
}

fn opened(file: ShortcutFile) -> Result<(Session, pdfcraft_engine::DocId), BridgeError> {
    let mut session = Session::new();
    let id = session.open(file.name, None, Arc::new(file.bytes), None).map_err(open_error)?;
    Ok((session, id))
}

/// Combine Files: the files' pages, in order, as one PDF.
#[uniffi::export]
pub fn shortcut_combine(files: Vec<ShortcutFile>) -> Result<Vec<u8>, BridgeError> {
    if files.len() < 2 {
        return Err(fail("Choose at least two files to combine."));
    }
    let sources: Vec<(String, Arc<Vec<u8>>)> = files.into_iter().map(|f| (stem(&f.name), Arc::new(f.bytes))).collect();
    let bytes = Session::new().combine(&sources)?;
    Ok(bytes.as_ref().clone())
}

/// Reduce File Size: the optimizer's default settings; the original back when it can't shrink.
#[uniffi::export]
pub fn shortcut_reduce_size(file: ShortcutFile) -> Result<Vec<u8>, BridgeError> {
    let before = file.bytes.clone();
    let (session, id) = opened(file)?;
    let job = session.optimize_job(id, &pdfcraft_engine::optimize::Settings::default(), &[])?;
    let (bytes, _) = job.run(|_| true)?;
    Ok(if bytes.len() < before.len() { bytes.as_ref().clone() } else { before })
}

/// Make Searchable: recognise the text of the pages that have none (Apple Vision when the app
/// registered it) and add it as an invisible layer. Returns the PDF and the words added.
#[derive(Clone, Debug, uniffi::Record)]
pub struct SearchableResult {
    pub bytes: Vec<u8>,
    pub words: u32,
}

#[uniffi::export]
pub fn shortcut_make_searchable(file: ShortcutFile, language: String) -> Result<SearchableResult, BridgeError> {
    let (mut session, id) = opened(file)?;
    let settings = OcrSettings { language, engine: EngineChoice::Ocrs, ..OcrSettings::default() };
    let recognizers = crate::platform_ocr::recognizers(&settings).map_err(fail)?;
    let job = session.ocr_job(id, &[], settings).ok_or_else(|| fail("The document could not be read."))?;
    let found = job.run(&recognizers, |_, _| true);
    let words = if found.iter().any(|p| !p.words.is_empty()) { session.apply_ocr(id, &found)? } else { 0 };
    let bytes = session.save_bytes(id)?;
    Ok(SearchableResult { bytes: bytes.as_ref().clone(), words: u32::try_from(words).unwrap_or(u32::MAX) })
}

/// "1-3, 5" (1-based, as people type them) as 0-based page indices of a `count`-page
/// document, in the order given. An empty text means every page.
pub(crate) fn parse_pages(text: &str, count: usize) -> Result<Vec<usize>, BridgeError> {
    if text.trim().is_empty() {
        return Ok((0..count).collect());
    }
    let mut out = Vec::new();
    for item in text.split(',').map(str::trim).filter(|t| !t.is_empty()) {
        let number = |t: &str| t.trim().parse::<usize>().ok().filter(|n| (1..=count).contains(n));
        let bad = || fail(format!("“{item}” isn't a page of this document (it has {count})."));
        match item.split_once('-') {
            Some((from, to)) => {
                let (from, to) = (number(from).ok_or_else(bad)?, number(to).ok_or_else(bad)?);
                if to < from {
                    return Err(bad());
                }
                out.extend(from - 1..to);
            }
            None => out.push(number(item).ok_or_else(bad)? - 1),
        }
    }
    Ok(out)
}

fn page_count(session: &Session, id: pdfcraft_engine::DocId) -> usize {
    session.get(id).map(|d| d.info.pages.len()).unwrap_or(0)
}

/// Extract Pages: the chosen pages ("1-3, 5"), in that order, as a new PDF.
#[uniffi::export]
pub fn shortcut_extract_pages(file: ShortcutFile, pages: String) -> Result<Vec<u8>, BridgeError> {
    let (session, id) = opened(file)?;
    let pages = parse_pages(&pages, page_count(&session, id))?;
    Ok(session.extract(id, &pages)?.as_ref().clone())
}

/// Split: every `every` pages (at least 1) become a PDF of their own, named
/// "<name> (pages a-b).pdf" or "<name> (page a).pdf".
#[uniffi::export]
pub fn shortcut_split(file: ShortcutFile, every: u32) -> Result<Vec<ShortcutFile>, BridgeError> {
    let base = stem(&file.name);
    let base = if base.is_empty() { "Document".to_owned() } else { base };
    let (session, id) = opened(file)?;
    let every = usize::try_from(every.max(1)).unwrap_or(1);
    let parts = session.split(id, &pdfcraft_engine::SplitBy::PageCount(every))?;
    Ok(parts
        .into_iter()
        .map(|(a, b, bytes)| {
            let name = if a == b { format!("{base} (page {a}).pdf") } else { format!("{base} (pages {a}-{b}).pdf") };
            ShortcutFile { name, bytes: bytes.as_ref().clone() }
        })
        .collect())
}

/// Rotate Pages: by `degrees` (a multiple of 90) clockwise; empty `pages` means all.
#[uniffi::export]
pub fn shortcut_rotate(file: ShortcutFile, degrees: i32, pages: String) -> Result<Vec<u8>, BridgeError> {
    if degrees % 90 != 0 {
        return Err(fail("Pages turn by a multiple of 90 degrees."));
    }
    let (mut session, id) = opened(file)?;
    let pages = parse_pages(&pages, page_count(&session, id))?;
    session.apply(id, pdfcraft_engine::Edit::RotatePages { pages, degrees: i64::from(degrees) })?;
    Ok(session.save_bytes(id)?.as_ref().clone())
}

/// Password-Protect: AES-256, the password needed to open the document.
#[uniffi::export]
pub fn shortcut_protect(file: ShortcutFile, password: String) -> Result<Vec<u8>, BridgeError> {
    if password.is_empty() {
        return Err(fail("Type a password."));
    }
    let (mut session, id) = opened(file)?;
    let protection = pdfcraft_engine::Protection { open_password: Some(password), ..pdfcraft_engine::Protection::default() };
    session.apply(id, pdfcraft_engine::Edit::Protect(protection))?;
    Ok(session.save_bytes(id)?.as_ref().clone())
}

/// Export Text: the document's text in reading order, pages separated by blank lines.
#[uniffi::export]
pub fn shortcut_text(file: ShortcutFile) -> Result<String, BridgeError> {
    let engine = crate::Engine::new();
    let summary = engine.open_bytes(file.name, file.bytes)?;
    let pages = summary.pages.len();
    let mut out = Vec::new();
    for page in 0..pages {
        let text = engine.page_plain_text(summary.id, u32::try_from(page).unwrap_or(u32::MAX)).unwrap_or_default();
        if !text.trim().is_empty() {
            out.push(text);
        }
    }
    engine.close(summary.id)?;
    Ok(out.join("\n\n"))
}

/// Export Page Images: each chosen page as a PNG (or JPEG) at `dpi`, named "<name> p<N>".
#[uniffi::export]
pub fn shortcut_page_images(file: ShortcutFile, dpi: u32, jpeg: bool, pages: String) -> Result<Vec<ShortcutFile>, BridgeError> {
    let dpi = dpi.clamp(36, 600);
    let stem = stem(&file.name);
    let bytes = Arc::new(file.bytes);
    let (session, id) = {
        let mut session = Session::new();
        let id = session.open(file.name.clone(), None, bytes.clone(), None).map_err(open_error)?;
        (session, id)
    };
    let pages = parse_pages(&pages, page_count(&session, id))?;
    let display = session.get(id).map(|d| d.display.clone()).unwrap_or(bytes);
    let mut renderer = pdfcraft_render::PageRenderer::new(display, pdfcraft_render::RenderConfig { reject_oversize: true, ..Default::default() });
    let format = if jpeg { pdfcraft_engine::export::ImageFormat::Jpeg { quality: 85 } } else { pdfcraft_engine::export::ImageFormat::Png };
    let ext = if jpeg { "jpg" } else { "png" };
    let mut out = Vec::with_capacity(pages.len());
    for page in pages {
        let r = renderer.render(pdfcraft_render::RenderRequest {
            page,
            kind: pdfcraft_render::RequestKind::Pixels,
            tile: None,
            scale: dpi as f32 / 72.0,
            tag: 0,
            preview: false,
        });
        if let Some(e) = r.error {
            return Err(fail(e));
        }
        let encoded = pdfcraft_engine::export::encode_image(r.width, r.height, &r.rgba, format, f64::from(dpi)).map_err(fail)?;
        out.push(ShortcutFile { name: format!("{stem} p{}.{ext}", page + 1), bytes: encoded });
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> ShortcutFile {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../Fixtures/showcase.pdf");
        ShortcutFile { name: "showcase.pdf".into(), bytes: std::fs::read(path).expect("fixture") }
    }

    #[test]
    fn combine_needs_two_files_and_joins_their_pages() {
        assert!(shortcut_combine(vec![fixture()]).is_err());
        let combined = shortcut_combine(vec![fixture(), fixture()]).expect("combined");
        let (session, id) = opened(ShortcutFile { name: "c.pdf".into(), bytes: combined }).expect("opens");
        assert_eq!(session.get(id).map(|d| d.info.pages.len()), Some(26));
    }

    #[test]
    fn split_makes_one_pdf_per_group_of_pages() {
        let parts = shortcut_split(fixture(), 5).expect("split");
        let names: Vec<&str> = parts.iter().map(|p| p.name.as_str()).collect();
        assert_eq!(names, ["showcase (pages 1-5).pdf", "showcase (pages 6-10).pdf", "showcase (pages 11-13).pdf"]);
        let single = shortcut_split(fixture(), 0).expect("split by page");
        assert_eq!(single.len(), 13);
        assert_eq!(single[0].name, "showcase (page 1).pdf");
    }

    #[test]
    fn reduce_size_returns_a_pdf_no_larger_than_the_original() {
        let original = fixture();
        let size = original.bytes.len();
        let reduced = shortcut_reduce_size(original).expect("reduced");
        assert!(reduced.len() <= size && reduced.starts_with(b"%PDF"));
    }

    #[test]
    fn page_lists_parse_and_refuse_pages_out_of_range() {
        assert_eq!(parse_pages("", 3).unwrap(), vec![0, 1, 2]);
        assert_eq!(parse_pages("1-2, 3", 3).unwrap(), vec![0, 1, 2]);
        assert_eq!(parse_pages("3,1", 3).unwrap(), vec![2, 0]);
        assert!(parse_pages("4", 3).is_err());
        assert!(parse_pages("3-1", 3).is_err());
        assert!(parse_pages("x", 3).is_err());
    }

    #[test]
    fn extract_rotate_protect_text_and_images() {
        let extracted = shortcut_extract_pages(fixture(), "2-3".into()).expect("extract");
        let (s, id) = opened(ShortcutFile { name: "e.pdf".into(), bytes: extracted }).expect("opens");
        assert_eq!(s.get(id).map(|d| d.info.pages.len()), Some(2));
        let rotated = shortcut_rotate(fixture(), 90, "1".into()).expect("rotate");
        assert!(rotated.starts_with(b"%PDF"));
        assert!(shortcut_rotate(fixture(), 45, String::new()).is_err());
        let locked = shortcut_protect(fixture(), "secret".into()).expect("protect");
        let mut session = Session::new();
        assert!(session.open("l.pdf", None, Arc::new(locked), None).is_err(), "needs the password");
        assert!(!shortcut_text(fixture()).expect("text").trim().is_empty());
        let images = shortcut_page_images(fixture(), 72, false, "1".into()).expect("images");
        assert_eq!(images.len(), 1);
        assert!(images[0].bytes.starts_with(&[0x89, b'P', b'N', b'G']));
        assert_eq!(images[0].name, "showcase p1.png");
    }
}
