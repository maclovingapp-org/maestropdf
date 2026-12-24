//! Pages, bookmarks, layers, attachments, text search, and the canvas's reading interactions
//! (text selection and copy, links, snapshot, word count).
//!
//! Text layers are read on demand with a one-thread `PageRenderer` (as the upstream app's Find and Copy
//! read them) and kept in a small cache keyed by the document's edit generation and layer state,
//! so selection, search and copy reuse one extraction per page. Every geometry crossing the
//! boundary is in page view space: points from the displayed page's top-left, y down, after
//! `/Rotate` (what the page raster shows), before any view rotation.

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::sync::{Arc, Mutex, OnceLock};

use pdfcraft_engine::{Edit, OutlineNode, Session};
use pdfcraft_render::{AttachmentSource, DestView, LinkTarget, OutlineItem, PageRenderer, PageText, RenderRequest, RequestKind, Tile};

use crate::{BridgeError, DocumentSummary, Engine, RenderedImage, doc};

// MARK: - Records

/// A rectangle in page view space (points, y down).
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct NavViewRect {
    pub x0: f32,
    pub y0: f32,
    pub x1: f32,
    pub y1: f32,
}

impl NavViewRect {
    fn from_array(r: [f32; 4]) -> Self {
        Self { x0: r[0].min(r[2]), y0: r[1].min(r[3]), x1: r[0].max(r[2]), y1: r[1].max(r[3]) }
    }
    fn to_array(self) -> [f32; 4] {
        [self.x0.min(self.x1), self.y0.min(self.y1), self.x0.max(self.x1), self.y0.max(self.y1)]
    }
}

/// A page's text layer in outline: how many glyphs, and one box per line (for the I-beam cursor
/// and hit areas).
#[derive(Clone, Debug, uniffi::Record)]
pub struct PageTextLayout {
    pub glyph_count: u32,
    pub lines: Vec<NavViewRect>,
}

/// Glyphs `start..=end` (inclusive, reading order).
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct GlyphSpan {
    pub start: u32,
    pub end: u32,
}

/// A selection's highlight rectangles and the text Copy puts on the clipboard.
#[derive(Clone, Debug, uniffi::Record)]
pub struct TextRun {
    pub rects: Vec<NavViewRect>,
    pub text: String,
    /// The same rectangles as markup quadrilaterals in PDF user space (8 numbers each:
    /// top-left, top-right, bottom-left, bottom-right).
    pub quads: Vec<f64>,
}

/// One search match with its context (the Search panel shows "…before **hit** after…").
#[derive(Clone, Debug, uniffi::Record)]
pub struct FindHit {
    pub page: u32,
    pub start: u32,
    /// Exclusive.
    pub end: u32,
    pub before: String,
    pub hit: String,
    pub after: String,
    pub rects: Vec<NavViewRect>,
}

/// Where a link goes.
#[derive(Clone, Debug, uniffi::Enum)]
pub enum LinkDestination {
    /// A page of this document (0-based) and, when the destination gives one, the view-space
    /// y of the place on it.
    Page { page: u32, top: Option<f32> },
    Uri { url: String },
    /// A set-layer-visibility action; follow it with [`Engine::follow_layer_link`].
    Layers,
    /// Another PDF file: its file specification as written, and the destination in it (a page
    /// with the destination's user-space top, a named destination, or neither for its first page).
    Remote { file: String, page: Option<u32>, user_top: Option<f32>, named: Option<String> },
    /// An action upstream does not run (its name).
    Other { name: String },
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct PageLink {
    /// Position in the document's link list (for [`Engine::follow_layer_link`]).
    pub id: u32,
    pub rect: NavViewRect,
    pub destination: LinkDestination,
}

/// A web or email address a document asks to open, checked as upstream checks it.
#[derive(Clone, Debug, uniffi::Record)]
pub struct CheckedUrl {
    /// The address to open; `None` when it is refused.
    pub url: Option<String>,
    /// Why it is refused.
    pub refusal: Option<String>,
    pub is_email: bool,
    /// The host the browser connects to (punycode for international names).
    pub host: Option<String>,
    pub international: bool,
    pub mixed_scripts: bool,
}

/// Where a link to another PDF leads (upstream `open_remote_link`).
#[derive(Clone, Debug, uniffi::Record)]
pub struct RemoteLinkTarget {
    /// The file to open; `None` when the link is refused.
    pub path: Option<String>,
    /// Why it is refused.
    pub refusal: Option<String>,
    /// The link names an absolute path, so the reader confirms before it opens.
    pub absolute: bool,
}

/// A picture copied from a page: straight (unpremultiplied) RGBA8 pixels.
#[derive(Clone, Debug, uniffi::Record)]
pub struct NavImagePixels {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

/// A picture copied in its original format: a file name and its bytes.
#[derive(Clone, Debug, uniffi::Record)]
pub struct NavImageFile {
    pub name: String,
    pub extension: String,
    pub bytes: Vec<u8>,
}

/// One bookmark of the outline, listed depth first (a parent before its children).
#[derive(Clone, Debug, uniffi::Record)]
pub struct BookmarkRow {
    /// Indices from the top level down.
    pub path: Vec<u32>,
    pub title: String,
    pub page: Option<u32>,
    /// The view-space y the destination puts at the top of the window, when it gives one.
    pub top: Option<f32>,
    pub child_count: u32,
    pub sibling_count: u32,
    /// Opens expanded (a positive `/Count`).
    pub open: bool,
    pub bold: bool,
    pub italic: bool,
    /// `/C` in 0–1 sRGB, or `None` for the default.
    pub color: Option<Vec<f32>>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct OutlineSnapshot {
    pub rows: Vec<BookmarkRow>,
    /// The outline has bookmarks the list leaves out (too many, or nested too deep).
    pub more: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct BookmarkCopy {
    /// Bookmarks nested too deep to list were left out of the copy.
    pub truncated: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct BookmarkPaste {
    pub summary: DocumentSummary,
    /// Pasted bookmarks that point past this document's last page (they have no destination).
    pub unmapped: u32,
}

/// A text style of the document (New bookmarks from text styles).
#[derive(Clone, Debug, uniffi::Record)]
pub struct TextStyleInfo {
    pub font: String,
    pub size: f64,
    pub bold: bool,
    pub italic: bool,
    pub lines: u32,
    pub pages: u32,
    pub sample: String,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct LayerRow {
    pub name: String,
    pub visible: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct AttachmentRow {
    pub name: String,
    /// A file name safe to save under.
    pub file_name: String,
    pub description: Option<String>,
    pub size: Option<u64>,
    /// The label of the page whose file-attachment comment holds it.
    pub page_label: Option<String>,
    pub is_pdf: bool,
    /// The name-tree key, when it is a document attachment this document may delete.
    pub delete_key: Option<String>,
}

/// What the reading panels may change.
#[derive(Clone, Debug, uniffi::Record)]
pub struct ReadingPermissions {
    /// Pages and bookmarks can change (assembly allowed, not read-only).
    pub assemble: bool,
    /// Attachments can be added and deleted.
    pub modify: bool,
    pub annotate: bool,
    pub copy: bool,
}

#[derive(Clone, Copy, Debug, uniffi::Record)]
pub struct WordCounts {
    pub words: u64,
    pub characters: u64,
    pub characters_without_spaces: u64,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct NavWordCountReport {
    pub total: WordCounts,
    pub pages_counted: u64,
    pub pages_without_text: u64,
    pub unclassified_structure: bool,
}


// MARK: - Text layer cache

/// A document in the caches below: its engine's serial number and its id there.
type CachedDocument = (u64, u64);

/// Text layers read lately: (document, generation key, page) → text.
type TextCache = Vec<((CachedDocument, u64, usize), Arc<PageText>)>;
const TEXT_CACHE_PAGES: usize = 64;

/// The document (id and generation key) whose text was read last, and its open reader.
type TextReader = Option<(CachedDocument, u64, PageRenderer)>;

fn text_reader() -> &'static Mutex<TextReader> {
    static READER: OnceLock<Mutex<TextReader>> = OnceLock::new();
    READER.get_or_init(|| Mutex::new(None))
}

/// `document` was closed: let go of its reader and text, which hold the whole file.
pub(crate) fn forget_text(document: CachedDocument) {
    let mut reader = text_reader().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if reader.as_ref().is_some_and(|(d, _, _)| *d == document) {
        *reader = None;
    }
    drop(reader);
    text_cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner).retain(|(k, _)| k.0 != document);
}

fn text_cache() -> &'static Mutex<TextCache> {
    static CACHE: OnceLock<Mutex<TextCache>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(Vec::new()))
}

/// The bookmark clipboard (Copy / Cut / Paste in the Bookmarks panel), shared by every document.
fn bookmark_clipboard() -> &'static Mutex<Option<Vec<OutlineNode>>> {
    static CLIP: OnceLock<Mutex<Option<Vec<OutlineNode>>>> = OnceLock::new();
    CLIP.get_or_init(|| Mutex::new(None))
}

/// The edit generation plus the layer visibility (which changes what the text layer holds).
fn generation_key(d: &pdfcraft_engine::Document) -> u64 {
    let mut h = DefaultHasher::new();
    d.edit_generation().hash(&mut h);
    for l in &d.info.layers {
        l.visible.hash(&mut h);
    }
    h.finish()
}

fn usize_of(n: u32) -> usize {
    usize::try_from(n).unwrap_or(usize::MAX)
}

fn u32_of(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

fn u64_of(n: usize) -> u64 {
    u64::try_from(n).unwrap_or(u64::MAX)
}

const COPY_REFUSED: &str = "The document's security settings don't allow copying text and images";

/// A file name made safe for any file system (upstream `safe_name`).
fn safe_name(s: &str) -> String {
    let cleaned: String = s.chars().map(|c| if c.is_control() || "/\\:*?\"<>|".contains(c) { '_' } else { c }).take(80).collect();
    let cleaned = cleaned.trim().trim_matches('.').to_string();
    if cleaned.is_empty() { "Maestro PDF".into() } else { cleaned }
}

fn edit_error(message: impl Into<String>) -> BridgeError {
    BridgeError::Edit { message: message.into() }
}

fn path_of(path: &[u32]) -> Vec<usize> {
    path.iter().map(|p| usize_of(*p)).collect()
}

/// The user-space top a destination pins, if any.
fn user_top(view: &DestView) -> Option<f32> {
    match view {
        DestView::Xyz { top, .. } | DestView::FitH { top } => *top,
        DestView::FitR { rect } => Some(rect[3]),
        _ => None,
    }
}

fn dest_top(view: &DestView, page: Option<&pdfcraft_render::PageInfo>) -> Option<f32> {
    let page = page?;
    let user_y = user_top(view)?;
    let x = page.crop[0];
    Some(page.user_to_view(x, user_y)[1]).filter(|y| y.is_finite())
}

impl Engine {
    /// The text layer of `page`, from the cache or read now (outside the session lock).
    fn navigation_page_text(&self, document: u64, page: u32) -> Result<Arc<PageText>, BridgeError> {
        let page = usize_of(page);
        let (source, key) = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            if page >= d.info.pages.len() {
                return Err(edit_error("That page doesn't exist."));
            }
            (d.export_source(), ((self.serial, document), generation_key(d), page))
        };
        {
            let cache = text_cache().lock().map_err(|_| BridgeError::Internal)?;
            if let Some((_, text)) = cache.iter().find(|(k, _)| *k == key) {
                return Ok(text.clone());
            }
        }
        let request = RenderRequest { page, kind: RequestKind::Text, scale: 1.0, ..Default::default() };
        // Reading the file (its cross-reference table and page tree) costs far more than one
        // page's text, so Find and Copy All keep the reader of the last document they read. When
        // another call is using it, this one reads the file for itself rather than wait.
        let out = match text_reader().try_lock() {
            Ok(mut reader) => {
                if !matches!(&*reader, Some((d, g, _)) if (*d, *g) == (key.0, key.1)) {
                    *reader = Some((key.0, key.1, PageRenderer::new(source.bytes, source.config)));
                }
                match reader.as_mut() {
                    Some((_, _, renderer)) => renderer.render(request),
                    None => return Err(BridgeError::Internal),
                }
            }
            Err(_) => PageRenderer::new(source.bytes, source.config).render(request),
        };
        let text = match (out.text, out.error) {
            (Some(text), _) => text,
            (None, Some(e)) => return Err(edit_error(e)),
            (None, None) => Arc::new(PageText::default()),
        };
        let mut cache = text_cache().lock().map_err(|_| BridgeError::Internal)?;
        cache.retain(|(k, _)| !(k.0 == key.0 && k.2 == page));
        cache.push((key, text.clone()));
        if cache.len() > TEXT_CACHE_PAGES {
            let extra = cache.len() - TEXT_CACHE_PAGES;
            cache.drain(..extra);
        }
        Ok(text)
    }

    fn run_of(&self, document: u64, page: u32, rects: Vec<[f32; 4]>, copied: String) -> Result<TextRun, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let info = d.info.pages.get(usize_of(page));
        let quads = info.map(|p| rects.iter().flat_map(|r| p.view_rect_to_quad(*r)).collect()).unwrap_or_default();
        Ok(TextRun { rects: rects.into_iter().map(NavViewRect::from_array).collect(), text: copied, quads })
    }

    fn apply(&self, document: u64, edit: Edit) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.apply(doc(document), edit)?;
        self.summary_of(document)
    }

    fn navigation_with_doc<T>(&self, document: u64, f: impl FnOnce(&Session, &pdfcraft_engine::Document) -> T) -> Result<T, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(f(&session, d))
    }
}

// MARK: - Text selection, copy and search

#[uniffi::export]
impl Engine {
    /// The page's text layer in outline (glyph count and line boxes).
    pub fn page_text_layout(&self, document: u64, page: u32) -> Result<PageTextLayout, BridgeError> {
        let text = self.navigation_page_text(document, page)?;
        let count = text.glyphs.len();
        let lines = if count == 0 { Vec::new() } else { text.line_rects(0..count) };
        Ok(PageTextLayout { glyph_count: u32_of(count), lines: lines.into_iter().map(NavViewRect::from_array).collect() })
    }

    /// The glyph under a view-space point, or with `nearest` the closest one (a drag that starts
    /// beside the text).
    pub fn text_glyph_at(&self, document: u64, page: u32, x: f32, y: f32, nearest: bool) -> Result<Option<u32>, BridgeError> {
        let text = self.navigation_page_text(document, page)?;
        let hit = if nearest { text.nearest(x, y) } else { text.glyph_at(x, y) };
        Ok(hit.map(u32_of))
    }

    /// What `clicks` quick clicks select around `glyph`: two the word, three the line, more the
    /// page (upstream `click_unit`).
    pub fn text_click_unit(&self, document: u64, page: u32, glyph: u32, clicks: u32) -> Result<Option<GlyphSpan>, BridgeError> {
        let text = self.navigation_page_text(document, page)?;
        let a = usize_of(glyph);
        let span = match clicks {
            2 => text.word_at(a),
            3 => text.line_at(a),
            _ => text.glyphs.len().checked_sub(1).map(|last| (0, last)),
        };
        Ok(span.map(|(s, e)| GlyphSpan { start: u32_of(s), end: u32_of(e) }))
    }

    /// A reading-order selection from glyph `anchor` to glyph `head` (either order, inclusive).
    pub fn text_run(&self, document: u64, page: u32, anchor: u32, head: u32) -> Result<TextRun, BridgeError> {
        let text = self.navigation_page_text(document, page)?;
        let n = text.glyphs.len();
        if n == 0 {
            return Ok(TextRun { rects: Vec::new(), text: String::new(), quads: Vec::new() });
        }
        let (a, b) = (usize_of(anchor).min(n - 1), usize_of(head).min(n - 1));
        let range = a.min(b)..a.max(b).saturating_add(1);
        let rects = text.line_rects(range.clone());
        let copied = text.text_of(range);
        self.run_of(document, page, rects, copied)
    }

    /// A column selection: the glyphs inside `rect` (Column select, Option-drag).
    pub fn text_column(&self, document: u64, page: u32, rect: NavViewRect) -> Result<TextRun, BridgeError> {
        let text = self.navigation_page_text(document, page)?;
        let glyphs = text.glyphs_in(rect.to_array());
        let rects = text.glyph_rects(&glyphs);
        let copied = text.column_text(&glyphs);
        self.run_of(document, page, rects, copied)
    }

    /// The whole document's text, page after page (Select All while scrolling continuously).
    /// One page's text in reading order (empty for a page with none): what VoiceOver reads.
    pub fn page_plain_text(&self, document: u64, page: u32) -> Result<String, BridgeError> {
        let text = self.navigation_page_text(document, page)?;
        Ok(text.text_of(0..text.glyphs.len()))
    }

    pub fn document_text(&self, document: u64) -> Result<String, BridgeError> {
        let pages = self.navigation_with_doc(document, |_, d| d.info.pages.len())?;
        let mut out = String::new();
        for p in 0..pages {
            let Ok(text) = self.navigation_page_text(document, u32_of(p)) else { continue };
            let s = text.text_of(0..text.glyphs.len());
            if s.is_empty() {
                continue;
            }
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str(&s);
        }
        Ok(out)
    }

    /// Copy with formatting: the run from `anchor` to `head` as an HTML fragment with the page's
    /// fonts, sizes and styles, for the clipboard beside the plain text. `None` when there is
    /// nothing to copy that way or a cap left part of the run out (the plain text then goes alone).
    pub fn text_rich_copy(&self, document: u64, page: u32, anchor: u32, head: u32) -> Result<Option<String>, BridgeError> {
        let text = self.navigation_page_text(document, page)?;
        let n = text.glyphs.len();
        if n == 0 {
            return Ok(None);
        }
        let (a, b) = (usize_of(anchor).min(n - 1), usize_of(head).min(n - 1));
        let glyphs: Vec<usize> = (a.min(b)..=a.max(b)).collect();
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let copy = d.rich_copy(usize_of(page), &text, &glyphs)?;
        Ok((!copy.truncated && !copy.html.is_empty()).then_some(copy.html))
    }

    /// The topmost picture under view-space point (`x`, `y`) of `page` (Copy Image in the page
    /// menu), as its index among the page's images.
    pub fn navigation_image_at(&self, document: u64, page: u32, x: f32, y: f32) -> Result<Option<u32>, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            let p = usize_of(page);
            let info = d.info.pages.get(p)?;
            let [ux, uy] = info.view_to_user(x, y);
            d.page_image_at(p, [f64::from(ux), f64::from(uy)]).map(u32_of)
        })
    }

    /// Copy Image: picture `index` of `page` at its own resolution. Refused when the document
    /// doesn't allow copying.
    pub fn navigation_copy_image(&self, document: u64, page: u32, index: u32) -> Result<NavImagePixels, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            if !d.allows_copying() {
                return Err(edit_error(COPY_REFUSED));
            }
            let (width, height, rgba) = d.page_image_rgba(usize_of(page), usize_of(index)).map_err(edit_error)?;
            Ok(NavImagePixels { width, height, rgba })
        })?
    }

    /// Copy Image in Original Format: picture `index` of `page` as a file (a JPEG as stored,
    /// otherwise PNG), named "<document> p<page> img<index>.<ext>" as upstream names it.
    pub fn navigation_copy_image_file(&self, document: u64, page: u32, index: u32) -> Result<NavImageFile, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            if !d.allows_copying() {
                return Err(edit_error(COPY_REFUSED));
            }
            let (ext, bytes) = d.page_image_copy_file(usize_of(page), usize_of(index)).map_err(edit_error)?;
            let stem = safe_name(d.name.rsplit_once('.').map_or(d.name.as_str(), |(s, _)| s));
            let name = format!("{stem} p{} img{}.{ext}", page.saturating_add(1), index.saturating_add(1));
            Ok(NavImageFile { name, extension: ext.to_owned(), bytes })
        })?
    }

    /// Whether the document lets text and images be copied.
    pub fn can_copy(&self, document: u64) -> Result<bool, BridgeError> {
        self.navigation_with_doc(document, |_, d| d.allows_copying())
    }

    /// Every match of `query` on `page` with Acrobat's options, in reading order, each with up to
    /// 36 glyphs of context on either side (the Search panel's excerpts).
    pub fn find_on_page(&self, document: u64, page: u32, query: String, case_sensitive: bool, whole_words: bool) -> Result<Vec<FindHit>, BridgeError> {
        const CONTEXT: usize = 36;
        const LIMIT: usize = 2000;
        if query.trim().is_empty() {
            return Ok(Vec::new());
        }
        let text = self.navigation_page_text(document, page)?;
        let n = text.glyphs.len();
        let flat = |s: String| s.split_whitespace().collect::<Vec<_>>().join(" ");
        Ok(text
            .find_opts_limited(&query, case_sensitive, whole_words, LIMIT)
            .into_iter()
            .map(|r| {
                let (s, e) = (r.start.min(n), r.end.min(n));
                FindHit {
                    page,
                    start: u32_of(s),
                    end: u32_of(e),
                    before: flat(text.text_of(s.saturating_sub(CONTEXT)..s)),
                    hit: flat(text.text_of(s..e)),
                    after: flat(text.text_of(e..(e + CONTEXT).min(n))),
                    rects: text.line_rects(s..e).into_iter().map(NavViewRect::from_array).collect(),
                }
            })
            .collect())
    }

    /// Add a text markup comment (Highlight, Underline, Strikethrough) over a selection's quads,
    /// in `style` (the Comments area's saved style for the tool) or else the tool's default style.
    /// `kind` is "highlight", "underline" or "strikeout".
    pub fn selection_add_text_markup(
        &self,
        document: u64,
        page: u32,
        kind: String,
        quads: Vec<f64>,
        style: Option<super::comments::CommentStyle>,
        author: String,
    ) -> Result<DocumentSummary, BridgeError> {
        let quads: Vec<[f64; 8]> = quads.chunks_exact(8).filter_map(|c| <[f64; 8]>::try_from(c).ok()).collect();
        if quads.is_empty() {
            return Err(edit_error("Select some text first."));
        }
        let kind = match kind.as_str() {
            "highlight" => pdfcraft_engine::Markup::Highlight,
            "underline" => pdfcraft_engine::Markup::Underline,
            "strikeout" => pdfcraft_engine::Markup::StrikeOut,
            other => return Err(edit_error(format!("Unknown markup {other}."))),
        };
        let shape = pdfcraft_engine::Shape::TextMarkup { kind, quads };
        let mut look = pdfcraft_engine::Style::default_for(&shape);
        if let Some(s) = style {
            let unit = |v: f64| if v.is_finite() { v.clamp(0.0, 1.0) } else { 0.0 };
            look.color = [unit(s.color.red), unit(s.color.green), unit(s.color.blue)];
            if s.opacity.is_finite() {
                look.opacity = s.opacity.clamp(0.0, 1.0);
            }
        }
        let annotation = pdfcraft_engine::NewAnnotation { page: usize_of(page), shape, style: look, contents: String::new(), author };
        self.apply(document, Edit::AddAnnotation(annotation))
    }
}

// MARK: - Links

#[uniffi::export]
impl Engine {
    /// The links on `page`, in view space.
    pub fn page_links(&self, document: u64, page: u32) -> Result<Vec<PageLink>, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            let info = &d.info;
            let p = usize_of(page);
            let Some(pi) = info.pages.get(p) else { return Vec::new() };
            info.links
                .iter()
                .enumerate()
                .filter(|(_, l)| l.page == p)
                .map(|(i, l)| {
                    let a = pi.user_to_view(l.rect[0], l.rect[1]);
                    let b = pi.user_to_view(l.rect[2], l.rect[3]);
                    let destination = match &l.target {
                        LinkTarget::Page(page, view) => {
                            LinkDestination::Page { page: u32_of(*page), top: dest_top(view, info.pages.get(*page)) }
                        }
                        LinkTarget::Uri(u) => LinkDestination::Uri { url: u.clone() },
                        LinkTarget::SetLayers { .. } => LinkDestination::Layers,
                        LinkTarget::RemoteGoTo { file, destination, .. } => {
                            let (page, top, named) = match destination {
                                pdfcraft_render::RemoteDestination::Default => (None, None, None),
                                pdfcraft_render::RemoteDestination::Page { page, view } => (Some(u32_of(*page)), user_top(view), None),
                                pdfcraft_render::RemoteDestination::Named(name) => (None, None, Some(name.clone())),
                            };
                            LinkDestination::Remote { file: file.clone(), page, user_top: top, named }
                        }
                        LinkTarget::Other(s) => LinkDestination::Other { name: s.clone() },
                    };
                    PageLink { id: u32_of(i), rect: NavViewRect::from_array([a[0], a[1], b[0], b[1]]), destination }
                })
                .collect()
        })
    }

    /// Resolve a link's file specification against this document's folder, as upstream does
    /// before it opens a linked PDF.
    pub fn resolve_remote_link(&self, document: u64, file: String) -> Result<RemoteLinkTarget, BridgeError> {
        let source = self.navigation_with_doc(document, |_, d| d.path.clone())?;
        let absolute = pdfcraft_engine::links::remote_document_path_is_absolute(&file);
        Ok(match pdfcraft_engine::links::resolve_remote_document_path(source.as_deref().map(std::path::Path::new), &file) {
            Ok(path) => RemoteLinkTarget { path: Some(path.to_string_lossy().into_owned()), refusal: None, absolute },
            Err(e) => RemoteLinkTarget { path: None, refusal: Some(e.to_string()), absolute },
        })
    }

    /// The view-space y of user-space `user_y` on `page` (a linked PDF's destination top).
    pub fn destination_view_top(&self, document: u64, page: u32, user_y: f32) -> Result<Option<f32>, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            d.info.pages.get(usize_of(page)).and_then(|p| Some(p.user_to_view(p.crop[0], user_y)[1]).filter(|y| y.is_finite()))
        })
    }

    /// Run a link's set-layer-visibility action.
    pub fn follow_layer_link(&self, document: u64, link: u32) -> Result<DocumentSummary, BridgeError> {
        {
            let mut session = self.lock()?;
            let target = session.get(doc(document)).ok_or(BridgeError::NoDocument)?.info.links.get(usize_of(link)).map(|l| l.target.clone());
            if let Some(LinkTarget::SetLayers { changes, preserve_rb }) = target {
                session.set_layer_state(doc(document), &changes, preserve_rb);
            }
        }
        self.summary_of(document)
    }
}

/// Check an address a document asks to open: only web (http, https) and email (mailto) links
/// open, and the host is shown as the browser will reach it.
#[uniffi::export]
impl Engine {
    pub fn check_document_url(&self, raw: String) -> CheckedUrl {
    match pdfcraft_engine::links::document_url(&raw) {
        Ok(url) => {
            let host = pdfcraft_engine::links::display_host(&url);
            CheckedUrl {
                is_email: url.get(..7).is_some_and(|s| s.eq_ignore_ascii_case("mailto:")),
                host: host.as_ref().map(|h| h.ascii.clone()),
                international: host.as_ref().is_some_and(|h| h.international),
                mixed_scripts: host.as_ref().is_some_and(|h| h.mixed_scripts),
                url: Some(url),
                refusal: None,
            }
        }
        Err(e) => CheckedUrl { url: None, refusal: Some(e.to_string()), is_email: false, host: None, international: false, mixed_scripts: false },
    }
}
}

// MARK: - Bookmarks

fn flatten_outline(items: &[OutlineItem], info: &pdfcraft_render::DocInfo, prefix: &mut Vec<u32>, out: &mut Vec<BookmarkRow>) {
    for (i, item) in items.iter().enumerate() {
        prefix.push(u32_of(i));
        out.push(BookmarkRow {
            path: prefix.clone(),
            title: item.title.clone(),
            page: item.page.map(u32_of),
            top: item.page.and_then(|p| dest_top(&item.view, info.pages.get(p))),
            child_count: u32_of(item.children.len()),
            sibling_count: u32_of(items.len()),
            open: item.open,
            bold: item.bold,
            italic: item.italic,
            color: item.color.map(|c| c.to_vec()),
        });
        flatten_outline(&item.children, info, prefix, out);
        prefix.pop();
    }
}

#[uniffi::export]
impl Engine {
    /// The bookmarks, depth first.
    pub fn outline(&self, document: u64) -> Result<OutlineSnapshot, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            let mut rows = Vec::new();
            flatten_outline(&d.info.outline, &d.info, &mut Vec::new(), &mut rows);
            OutlineSnapshot { rows, more: d.info.outline_more }
        })
    }

    pub fn reading_permissions(&self, document: u64) -> Result<ReadingPermissions, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            let writable = d.read_only_reason.is_none();
            ReadingPermissions {
                assemble: d.allows_assembly() && writable,
                modify: d.allows_modification() && writable,
                annotate: d.allows_annotation(),
                copy: d.allows_copying(),
            }
        })
    }

    /// New "Untitled" bookmark at the end of the top level, for `page` at the view-space point
    /// (`x`, `y`) when given (the reader's place), else the page's top.
    pub fn bookmark_add(&self, document: u64, page: u32, x: Option<f32>, y: Option<f32>) -> Result<DocumentSummary, BridgeError> {
        let (index, left, top) = self.navigation_with_doc(document, |_, d| {
            let n = d.info.outline.len();
            let [left, top] = d.info.pages.get(usize_of(page)).map_or([None, None], |p| p.xyz_for_view(x, y));
            (n, left.map(f64::from), top.map(f64::from))
        })?;
        self.apply(document, Edit::AddBookmark { parent: Vec::new(), index, title: "Untitled".into(), page: usize_of(page), left, top })
    }

    pub fn bookmark_rename(&self, document: u64, path: Vec<u32>, title: String) -> Result<DocumentSummary, BridgeError> {
        self.apply(document, Edit::RenameBookmark { path: path_of(&path), title })
    }

    pub fn bookmark_set_page(&self, document: u64, path: Vec<u32>, page: u32) -> Result<DocumentSummary, BridgeError> {
        self.apply(document, Edit::SetBookmarkPage { path: path_of(&path), page: usize_of(page) })
    }

    pub fn bookmark_set_style(&self, document: u64, path: Vec<u32>, bold: Option<bool>, italic: Option<bool>) -> Result<DocumentSummary, BridgeError> {
        self.apply(document, Edit::SetBookmarkStyle { path: path_of(&path), bold, italic })
    }

    /// Colour the title (0–1 sRGB); black is the default.
    pub fn bookmark_set_color(&self, document: u64, path: Vec<u32>, red: f64, green: f64, blue: f64) -> Result<DocumentSummary, BridgeError> {
        self.apply(document, Edit::SetBookmarkColor { path: path_of(&path), color: Some([red, green, blue]) })
    }

    pub fn bookmark_delete(&self, document: u64, path: Vec<u32>) -> Result<DocumentSummary, BridgeError> {
        self.apply(document, Edit::DeleteBookmark { path: path_of(&path) })
    }

    /// Move a bookmark to child `index` of `to_parent` (indices after removing it; past the end
    /// appends).
    pub fn bookmark_move(&self, document: u64, from: Vec<u32>, to_parent: Vec<u32>, index: u32) -> Result<DocumentSummary, BridgeError> {
        let index = if index == u32::MAX { usize::MAX } else { usize_of(index) };
        self.apply(document, Edit::MoveBookmark { from: path_of(&from), to_parent: path_of(&to_parent), index })
    }

    /// Put the bookmark at `path` and everything under it on the bookmark clipboard.
    pub fn bookmark_copy(&self, document: u64, path: Vec<u32>) -> Result<BookmarkCopy, BridgeError> {
        let tree = {
            let session = self.lock()?;
            session.outline_tree(doc(document), &path_of(&path)).ok_or(BridgeError::NoDocument)?
        };
        let tree = tree.map_err(|e| edit_error(e.to_string()))?;
        let truncated = tree.truncated;
        *bookmark_clipboard().lock().map_err(|_| BridgeError::Internal)? = Some(tree.nodes);
        Ok(BookmarkCopy { truncated })
    }

    /// Whether the bookmark clipboard holds something to paste.
    pub fn bookmark_can_paste(&self) -> bool {
        bookmark_clipboard().lock().map(|c| c.is_some()).unwrap_or(false)
    }

    /// Paste the bookmark clipboard under `parent` at `index` (`u32::MAX` appends).
    pub fn bookmark_paste(&self, document: u64, parent: Vec<u32>, index: u32) -> Result<BookmarkPaste, BridgeError> {
        let bookmarks = bookmark_clipboard().lock().map_err(|_| BridgeError::Internal)?.clone().ok_or_else(|| edit_error("There are no bookmarks to paste."))?;
        let pages = self.navigation_with_doc(document, |_, d| d.info.pages.len())?;
        let unmapped = pdfcraft_engine::outline_unmapped(&bookmarks, pages).len();
        let index = if index == u32::MAX { usize::MAX } else { usize_of(index) };
        let summary = self.apply(document, Edit::ImportBookmarks { parent: path_of(&parent), index, bookmarks, replace: false })?;
        Ok(BookmarkPaste { summary, unmapped: u32_of(unmapped) })
    }

    /// New bookmarks from the tagged headings, under a new first "Untitled" bookmark.
    pub fn bookmarks_from_structure(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.apply(document, Edit::BookmarksFromStructure)
    }

    /// The document's text styles, the largest first (empty when copying is not allowed).
    pub fn text_styles(&self, document: u64) -> Result<Vec<TextStyleInfo>, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            if d.permissions().is_some_and(|p| !p.copy()) {
                return Vec::new();
            }
            d.text_styles()
                .into_iter()
                .map(|u| TextStyleInfo {
                    font: u.style.font,
                    size: u.style.size,
                    bold: u.style.bold,
                    italic: u.style.italic,
                    lines: u32_of(u.lines),
                    pages: u32_of(u.pages),
                    sample: u.sample,
                })
                .collect()
        })
    }

    /// Bookmarks for the lines set in the chosen styles (indices into [`Engine::text_styles`]),
    /// level 1 first.
    pub fn bookmarks_from_text_styles(&self, document: u64, levels: Vec<u32>) -> Result<DocumentSummary, BridgeError> {
        let styles = self.navigation_with_doc(document, |_, d| d.text_styles())?;
        let levels: Vec<_> = levels.iter().filter_map(|i| styles.get(usize_of(*i)).map(|u| u.style.clone())).collect();
        if levels.is_empty() {
            return Err(edit_error("Choose a style for level 1."));
        }
        self.apply(document, Edit::BookmarksFromTextStyles { levels })
    }
}

// MARK: - Layers and attachments

#[uniffi::export]
impl Engine {
    pub fn layers(&self, document: u64) -> Result<Vec<LayerRow>, BridgeError> {
        self.navigation_with_doc(document, |_, d| d.info.layers.iter().map(|l| LayerRow { name: l.name.clone(), visible: l.visible }).collect())
    }

    /// Show or hide a layer (a view change: no undo step, the document stays unchanged).
    pub fn set_layer_visible(&self, document: u64, layer: u32, visible: bool) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.set_layer_visible(doc(document), usize_of(layer), visible);
        self.summary_of(document)
    }

    /// Layer options ▸ Reset to Initial Visibility.
    pub fn reset_layers(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.reset_layers(doc(document));
        self.summary_of(document)
    }

    pub fn attachments(&self, document: u64) -> Result<Vec<AttachmentRow>, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            let attachable = d.allows_modification() && d.read_only_reason.is_none();
            d.info
                .attachments
                .iter()
                .map(|a| AttachmentRow {
                    name: a.name.clone(),
                    file_name: attachment_file_name(&a.name),
                    description: a.description.clone(),
                    size: a.size.map(u64_of),
                    page_label: match a.source {
                        AttachmentSource::Annotation { page, .. } => Some(d.info.pages.get(page).map_or_else(|| "?".to_owned(), |p| p.label.clone())),
                        AttachmentSource::Document { .. } => None,
                    },
                    is_pdf: a.name.to_lowercase().ends_with(".pdf"),
                    delete_key: match &a.source {
                        AttachmentSource::Document { key } if attachable => Some(key.clone()),
                        _ => None,
                    },
                })
                .collect()
        })
    }

    /// The bytes of attachment `index`.
    pub fn attachment_bytes(&self, document: u64, index: u32) -> Result<Vec<u8>, BridgeError> {
        let (bytes, password, att) = self.navigation_with_doc(document, |_, d| (d.bytes.clone(), d.password.clone(), d.info.attachments.get(usize_of(index)).cloned()))?;
        let att = att.ok_or_else(|| edit_error("That attachment is no longer in the document."))?;
        pdfcraft_render::attachment_data(&bytes, password.as_deref(), &att).map_err(|e| BridgeError::Io { message: format!("Couldn't read {}: {e}", att.name) })
    }

    pub fn delete_attachment(&self, document: u64, key: String) -> Result<DocumentSummary, BridgeError> {
        self.apply(document, Edit::DeleteAttachment { key })
    }

    /// Edit ▸ Attach a file: attach the file at `path` to the document.
    pub fn attach_file(&self, document: u64, path: String) -> Result<DocumentSummary, BridgeError> {
        let p = std::path::Path::new(&path);
        let name = p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let bytes = std::fs::read(p).map_err(|e| BridgeError::Io { message: format!("Couldn't read {name}: {e}") })?;
        let mime = pdfcraft_engine::mime_for_name(&name).map(str::to_string);
        self.apply(document, Edit::AddAttachment { name, bytes, description: None, mime })
    }
}

/// A file name for saving an attachment: without control and direction characters or path
/// separators, and never a reserved device name.
pub(super) fn attachment_file_name(name: &str) -> String {
    let cleaned: String = name
        .chars()
        .filter(|c| !c.is_control() && !matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
        .map(|c| if matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|') { '_' } else { c })
        .collect();
    let name = cleaned.trim_start().trim_end_matches(|c: char| c == '.' || c.is_whitespace());
    if name.is_empty() {
        return "attachment".into();
    }
    let device = name.split('.').next().unwrap_or_default().trim_end().to_ascii_uppercase();
    let reserved = matches!(device.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        || device.strip_prefix("COM").or_else(|| device.strip_prefix("LPT")).is_some_and(|n| matches!(n, "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"));
    if reserved { format!("_{name}") } else { name.to_string() }
}

// MARK: - Pages panel, snapshot, word count

#[uniffi::export]
impl Engine {
    /// Thumbnails of `pages`, rendered now on the calling thread (one renderer for the batch), so
    /// they never compete with the canvas's render queue. `width` is in device pixels.
    pub fn render_thumbnails(&self, document: u64, pages: Vec<u32>, width: u32) -> Result<Vec<RenderedImage>, BridgeError> {
        let (source, sizes) = self.navigation_with_doc(document, |_, d| (d.export_source(), d.info.pages.iter().map(|p| p.width).collect::<Vec<_>>()))?;
        let mut renderer = PageRenderer::new(source.bytes, source.config);
        let mut out = Vec::with_capacity(pages.len());
        for page in pages {
            let Some(w) = sizes.get(usize_of(page)) else { continue };
            let scale = (width.max(16) as f32 / w.max(1.0)).clamp(0.02, 4.0);
            let r = renderer.render(RenderRequest { page: usize_of(page), kind: RequestKind::Pixels, tile: None, scale, tag: u64::from(page), preview: true });
            out.push(rendered(r));
        }
        Ok(out)
    }

    /// Render `rect` (view space) of `page` at `scale` device pixels per point (Take a snapshot).
    pub fn render_region(&self, document: u64, page: u32, rect: NavViewRect, scale: f32) -> Result<RenderedImage, BridgeError> {
        let source = self.navigation_with_doc(document, |_, d| d.export_source())?;
        let scale = scale.clamp(0.5, 8.0);
        let r = rect.to_array();
        let tile = Tile {
            x: (r[0] * scale).floor().max(0.0) as u32,
            y: (r[1] * scale).floor().max(0.0) as u32,
            w: ((r[2] - r[0]) * scale).ceil().max(1.0) as u32,
            h: ((r[3] - r[1]) * scale).ceil().max(1.0) as u32,
        };
        if u64::from(tile.w) * u64::from(tile.h) > 64_000_000 {
            return Err(edit_error("the area is too large at this zoom"));
        }
        let mut renderer = PageRenderer::new(source.bytes, source.config);
        let out = renderer.render(RenderRequest { page: usize_of(page), kind: RequestKind::Pixels, tile: Some(tile), scale, tag: 0, preview: false });
        if let Some(e) = out.error {
            return Err(edit_error(e));
        }
        Ok(rendered(out))
    }

    /// Delete `pages` (never every page) as one undo step.
    pub fn thumbnail_delete_pages(&self, document: u64, pages: Vec<u32>) -> Result<DocumentSummary, BridgeError> {
        let mut pages = path_of(&pages);
        pages.sort_unstable();
        pages.dedup();
        let n = self.navigation_with_doc(document, |_, d| d.info.pages.len())?;
        if pages.is_empty() || pages.len() >= n {
            return Err(edit_error("A document keeps at least one page."));
        }
        self.apply(document, Edit::DeletePages { pages })
    }

    /// Insert the file at `path` (a PDF, or an image or text file, converted) before page `at`
    /// (`u32::MAX`: after the last page), as dropping a file between thumbnails does.
    pub fn thumbnail_insert_file(&self, document: u64, path: String, at: u32) -> Result<DocumentSummary, BridgeError> {
        let p = std::path::Path::new(&path);
        let name = p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let bytes = Arc::new(std::fs::read(p).map_err(|e| BridgeError::Io { message: format!("Couldn't read {name}: {e}") })?);
        let (bytes, at) = {
            let session = self.lock()?;
            let n = session.get(doc(document)).ok_or(BridgeError::NoDocument)?.info.pages.len();
            (session.as_pdf(&name, &bytes)?, usize_of(at).min(n))
        };
        self.apply(document, Edit::InsertPagesFrom { name, bytes, pages: None, at, field_conflicts: Default::default() })
    }

    /// The comments' boxes on `page`, in view space (the canvas leaves clicks there to them).
    pub fn page_annotation_rects(&self, document: u64, page: u32) -> Result<Vec<NavViewRect>, BridgeError> {
        self.navigation_with_doc(document, |_, d| {
            let p = usize_of(page);
            let Some(pi) = d.info.pages.get(p) else { return Vec::new() };
            d.info
                .annotations
                .iter()
                .filter(|a| a.page == p && a.subtype != "Link" && a.subtype != "Widget" && a.subtype != "Popup")
                .map(|a| {
                    let (u, v) = (pi.user_to_view(a.rect[0], a.rect[1]), pi.user_to_view(a.rect[2], a.rect[3]));
                    NavViewRect::from_array([u[0], u[1], v[0], v[1]])
                })
                .collect()
        })
    }

    /// Move `pages` to `to` (counted without them), as dragging thumbnails does.
    pub fn thumbnail_move_pages(&self, document: u64, pages: Vec<u32>, to: u32) -> Result<DocumentSummary, BridgeError> {
        let mut pages = path_of(&pages);
        pages.sort_unstable();
        pages.dedup();
        self.apply(document, Edit::MovePages { pages, to: usize_of(to) })
    }

    /// File ▸ Word count: words and characters of the whole document, or of `page` only, with
    /// the tagged exclusions. Runs on the calling thread.
    pub fn navigation_word_count(&self, document: u64, page: Option<u32>, exclude_tables: bool, exclude_code: bool, exclude_images: bool) -> Result<NavWordCountReport, BridgeError> {
        let source = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            d.check_copying()?;
            d.export_source()
        };
        let pages: Vec<usize> = page.map_or_else(|| (0..source.pages).collect(), |p| vec![usize_of(p)]);
        let options = pdfcraft_engine::word_count::Options { exclude_tables, exclude_code, exclude_images };
        let report = pdfcraft_engine::word_count::count(source, &pages, options, |_| true).map_err(edit_error)?;
        let counts = |c: pdfcraft_engine::word_count::Counts| WordCounts {
            words: u64_of(c.words),
            characters: u64_of(c.characters),
            characters_without_spaces: u64_of(c.characters_without_spaces),
        };
        Ok(NavWordCountReport {
            total: counts(report.total),
            pages_counted: u64_of(report.pages.len()),
            pages_without_text: u64_of(report.pages_without_text),
            unclassified_structure: report.unclassified_structure,
        })
    }
}

fn rendered(r: pdfcraft_render::RenderedPage) -> RenderedImage {
    // `Pixels` reads as the raster's bytes (R, G, B, A in memory): one copy of them.
    let rgba = r.rgba.to_vec();
    RenderedImage {
        page: u32_of(r.request.page),
        tag: r.request.tag,
        scale: r.request.scale,
        tile_x: r.request.tile.map(|t| t.x),
        tile_y: r.request.tile.map(|t| t.y),
        width: r.width,
        height: r.height,
        rgba,
        error: r.error,
    }
}

