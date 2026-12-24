//! Comments and markup: the comment tools, the Comments panel and annotation editing.
//!
//! Geometry crosses the boundary in the page's *view space*: points from the displayed page's
//! top-left corner, y down, after `/Rotate` (what `PageSummary.width/height` measure). The app
//! scales them by the zoom; this module turns them into PDF user space for the engine, so the
//! app never deals with crop boxes or page rotation.

// UniFFI calls take their arguments flat (no builder records for one call each).
#![allow(clippy::too_many_arguments)]

use std::sync::{Arc, Mutex, OnceLock};

use pdfcraft_engine::{
    AttachIcon, BorderShape, DataFormat, Edit, LineEnding, Markup, NewAnnotation, NoteIcon, ReviewState, Shape, Style, SummarySort, annot_text,
};
use pdfcraft_render::{Annotation, AttachmentSource, PageInfo, PageText, RenderRequest, RequestKind};

use crate::{BridgeError, DocumentSummary, Engine, doc};

// ── records ────────────────────────────────────────────────────────────────────────────────

/// A point in a page's view space (points from the displayed top-left, y down).
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct ViewPoint {
    pub x: f64,
    pub y: f64,
}

/// A rectangle in a page's view space.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct ViewRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// An sRGB colour, 0–1 per channel.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct CommentColor {
    pub red: f64,
    pub green: f64,
    pub blue: f64,
}

/// A comment's address: its page and its position in that page's `/Annots`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Record)]
pub struct CommentKey {
    pub page: u32,
    pub index: u32,
}

/// The commenting tools (upstream `CommentTool`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum CommentTool {
    Note,
    TextBox,
    Highlight,
    Underline,
    StrikeOut,
    Squiggly,
    FreehandHighlight,
    Ink,
    Line,
    Arrow,
    Rectangle,
    Oval,
    Polygon,
    PolyLine,
    Cloud,
    Callout,
    Caret,
    ReplaceText,
    Attach,
    Eraser,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum CommentBorderShape {
    Rectangle,
    Oval,
    Circle,
}

/// Review states for Set status (ISO 32000-2 Table 172).
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum CommentStatus {
    None,
    Accepted,
    Cancelled,
    Completed,
    Rejected,
}

/// How a comment tool draws new comments (upstream `Style`).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CommentStyle {
    pub color: CommentColor,
    /// 0–1.
    pub opacity: f64,
    /// Border or stroke width in points (0: none).
    pub width: f64,
    pub fill: Option<CommentColor>,
    pub border_color: Option<CommentColor>,
    pub border_shape: CommentBorderShape,
    pub fill_opacity: Option<f64>,
    pub text_opacity: Option<f64>,
}

/// A file attached by a FileAttachment comment.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CommentAttachment {
    pub name: String,
    pub is_pdf: bool,
}

/// One annotation of the document as the comment UI needs it.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CommentItem {
    pub page: u32,
    pub index: u32,
    pub subtype: String,
    pub intent: Option<String>,
    /// The panel's name for the kind ("Note", "Callout", "Replace text"…).
    pub kind_label: String,
    /// The engine (Lucide) icon name for the kind.
    pub icon: String,
    pub author: Option<String>,
    pub contents: Option<String>,
    /// `/M`, readable.
    pub modified: Option<String>,
    pub color: Option<CommentColor>,
    /// `RRGGBB` (empty: no colour), the colour sort and filter key.
    pub color_key: String,
    /// Where the comment is drawn (a sticky note stays upright on a turned page).
    pub frame: ViewRect,
    /// One rectangle per marked line for text markup; otherwise just `frame`.
    pub parts: Vec<ViewRect>,
    /// A line's ends, or the corners of connected lines, a polygon or a cloud.
    pub points: Vec<ViewPoint>,
    pub locked: bool,
    /// The annotation this one replies to (`/IRT`).
    pub parent: Option<CommentKey>,
    /// For a reply at any depth: the comment its thread starts from.
    pub thread_top: Option<CommentKey>,
    /// A status or checkmark reply's state ("Accepted", "Marked"…).
    pub state: Option<String>,
    /// Grouped with its parent (Replace Text's caret) rather than a reply.
    pub grouped: bool,
    pub is_comment: bool,
    pub is_reply: bool,
    pub is_mark: bool,
    /// A Fill & Sign mark (typed text, check, signature…).
    pub fill_sign: bool,
    /// Text markup: lies on its text and never moves.
    pub is_markup: bool,
    /// The Select tool may resize it by its eight handles.
    pub resizable: bool,
    /// Its ends or corners have handles of their own.
    pub reshapable: bool,
    /// Delete would delete it (unlocked, and no locked reply to it).
    pub deletable: bool,
    /// The tool whose defaults Make Current Properties Default sets from it.
    pub default_tool: Option<CommentTool>,
    pub attachment: Option<CommentAttachment>,
}

/// Every annotation of the document and what may be done with them.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CommentListing {
    pub items: Vec<CommentItem>,
    /// Hide all comments is on.
    pub hidden: bool,
    /// The document allows commenting.
    pub allowed: bool,
    /// The document's pages may change (Flatten comments).
    pub can_modify: bool,
    /// Comments, as Acrobat counts them (no replies or status changes).
    pub count: u32,
    /// Replies at any depth, without status changes, checkmarks or Replace Text's caret.
    pub reply_count: u32,
}

/// What Make Current Properties Default gives a tool.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CommentDefault {
    pub tool: CommentTool,
    pub color: Option<CommentColor>,
    pub opacity: f64,
    pub width: Option<f64>,
    /// `Some` when the comment has a fill control: its fill (`None` inside: no fill).
    pub fill: Option<Option<CommentColor>>,
    pub border_color: Option<CommentColor>,
    pub border_shape: Option<CommentBorderShape>,
    pub fill_opacity: Option<f64>,
    pub text_opacity: Option<f64>,
}

/// A file attachment comment's file.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CommentFile {
    pub name: String,
    pub data: Vec<u8>,
}

// ── conversions ────────────────────────────────────────────────────────────────────────────

fn rgb(c: CommentColor) -> [f64; 3] {
    [c.red, c.green, c.blue].map(|v| if v.is_finite() { v.clamp(0.0, 1.0) } else { 0.0 })
}

fn color_of(c: [f64; 3]) -> CommentColor {
    CommentColor { red: c[0], green: c[1], blue: c[2] }
}

fn color_of32(c: [f32; 3]) -> CommentColor {
    color_of(c.map(f64::from))
}

fn finite(v: f64, or: f64) -> f64 {
    if v.is_finite() { v } else { or }
}

fn shape_of(b: CommentBorderShape) -> BorderShape {
    match b {
        CommentBorderShape::Rectangle => BorderShape::Rectangle,
        CommentBorderShape::Oval => BorderShape::Oval,
        CommentBorderShape::Circle => BorderShape::Circle,
    }
}

fn border_of(b: BorderShape) -> CommentBorderShape {
    match b {
        BorderShape::Rectangle => CommentBorderShape::Rectangle,
        BorderShape::Oval => CommentBorderShape::Oval,
        BorderShape::Circle => CommentBorderShape::Circle,
    }
}

fn style_of(s: &CommentStyle) -> Style {
    Style {
        color: rgb(s.color),
        opacity: finite(s.opacity, 1.0).clamp(0.0, 1.0),
        width: finite(s.width, 1.0).clamp(0.0, 100.0),
        fill: s.fill.map(rgb),
        border_color: s.border_color.map(rgb),
        border_shape: shape_of(s.border_shape),
        fill_opacity: s.fill_opacity.filter(|v| v.is_finite()).map(|v| v.clamp(0.0, 1.0)),
        text_opacity: s.text_opacity.filter(|v| v.is_finite()).map(|v| v.clamp(0.0, 1.0)),
    }
}

fn comment_style(s: &Style) -> CommentStyle {
    CommentStyle {
        color: color_of(s.color),
        opacity: s.opacity,
        width: s.width,
        fill: s.fill.map(color_of),
        border_color: s.border_color.map(color_of),
        border_shape: border_of(s.border_shape),
        fill_opacity: s.fill_opacity,
        text_opacity: s.text_opacity,
    }
}

fn state_of(s: CommentStatus) -> ReviewState {
    match s {
        CommentStatus::None => ReviewState::None,
        CommentStatus::Accepted => ReviewState::Accepted,
        CommentStatus::Cancelled => ReviewState::Cancelled,
        CommentStatus::Completed => ReviewState::Completed,
        CommentStatus::Rejected => ReviewState::Rejected,
    }
}

fn markup_of(tool: CommentTool) -> Option<Markup> {
    match tool {
        CommentTool::Highlight => Some(Markup::Highlight),
        CommentTool::Underline => Some(Markup::Underline),
        CommentTool::StrikeOut => Some(Markup::StrikeOut),
        CommentTool::Squiggly => Some(Markup::Squiggly),
        _ => None,
    }
}

/// A placeholder shape of the tool's kind, for its default style (upstream `CommentTool::sample`).
fn sample(tool: CommentTool) -> Shape {
    match tool {
        CommentTool::Note => Shape::Note { at: [0.0; 2], icon: NoteIcon::Comment },
        CommentTool::TextBox => Shape::TextBox { rect: [0.0; 4], font_size: 12.0 },
        CommentTool::Highlight | CommentTool::Underline | CommentTool::StrikeOut | CommentTool::Squiggly => {
            Shape::TextMarkup { kind: markup_of(tool).unwrap_or(Markup::Highlight), quads: Vec::new() }
        }
        CommentTool::FreehandHighlight => Shape::FreehandHighlight { strokes: Vec::new() },
        CommentTool::Ink | CommentTool::Eraser => Shape::Ink { strokes: Vec::new() },
        CommentTool::Line => Shape::Line { from: [0.0; 2], to: [0.0; 2], start: LineEnding::None, end: LineEnding::None },
        CommentTool::Arrow => Shape::Line { from: [0.0; 2], to: [0.0; 2], start: LineEnding::None, end: LineEnding::OpenArrow },
        CommentTool::Rectangle => Shape::Rectangle { rect: [0.0; 4] },
        CommentTool::Oval => Shape::Oval { rect: [0.0; 4] },
        CommentTool::Polygon => Shape::Polygon { vertices: Vec::new(), cloud: false },
        CommentTool::Cloud => Shape::Polygon { vertices: Vec::new(), cloud: true },
        CommentTool::PolyLine => Shape::PolyLine { vertices: Vec::new(), start: LineEnding::None, end: LineEnding::None },
        CommentTool::Callout => {
            Shape::Callout { rect: [0.0; 4], knee: [0.0; 2], point: [0.0; 2], font_size: 10.0, ending: LineEnding::OpenArrow }
        }
        CommentTool::Caret => Shape::Caret { rect: [0.0; 4] },
        CommentTool::ReplaceText => Shape::TextMarkup { kind: Markup::StrikeOut, quads: Vec::new() },
        CommentTool::Attach => Shape::Attachment { at: [0.0; 2], icon: AttachIcon::PushPin, file: String::new(), data: Vec::new() },
    }
}

/// The tool that makes comments like `a` (upstream `comments::tool_for`).
fn tool_for(a: &Annotation) -> Option<CommentTool> {
    Some(match (a.subtype.as_str(), a.intent.as_deref()) {
        ("Text", _) => CommentTool::Note,
        ("FreeText", Some("FreeTextCallout")) => CommentTool::Callout,
        ("FreeText", Some("FreeTextTypeWriter")) => return None,
        ("FreeText", _) => CommentTool::TextBox,
        ("Highlight", _) => CommentTool::Highlight,
        ("Underline", _) => CommentTool::Underline,
        ("StrikeOut", Some("StrikeOutTextEdit")) => CommentTool::ReplaceText,
        ("StrikeOut", _) => CommentTool::StrikeOut,
        ("Squiggly", _) => CommentTool::Squiggly,
        ("Ink", Some("FreehandHighlight")) => CommentTool::FreehandHighlight,
        ("Ink", _) => CommentTool::Ink,
        ("Line", _) => CommentTool::Line,
        ("Square", _) => CommentTool::Rectangle,
        ("Circle", _) => CommentTool::Oval,
        ("Polygon", Some("PolygonCloud")) => CommentTool::Cloud,
        ("Polygon", _) => CommentTool::Polygon,
        ("PolyLine", _) => CommentTool::PolyLine,
        ("Caret", _) => CommentTool::Caret,
        ("FileAttachment", _) => CommentTool::Attach,
        _ => return None,
    })
}

fn has_fill(tool: CommentTool) -> bool {
    matches!(tool, CommentTool::Rectangle | CommentTool::Oval | CommentTool::Polygon | CommentTool::Cloud | CommentTool::TextBox | CommentTool::Callout)
}

/// Reader-friendly names for annotation subtypes (upstream `comments_panel::subtype_label`).
fn subtype_label(s: &str) -> &str {
    match s {
        "Text" => "Note",
        "FreeText" => "Text box",
        "StrikeOut" => "Strikethrough",
        "Square" => "Rectangle",
        "Circle" => "Oval",
        "Ink" => "Drawing",
        "PolyLine" => "Polyline",
        "FileAttachment" => "Attachment",
        "Caret" => "Insert text",
        other => other,
    }
}

/// The comment type as the panel names it (upstream `comments_panel::kind_label`).
fn kind_label(a: &Annotation) -> String {
    match a.intent.as_deref() {
        Some("StrikeOutTextEdit") => "Replace text",
        Some("FreeTextCallout") => "Callout",
        Some("PolygonCloud") => "Cloud",
        Some("FreeTextTypeWriter") => "Typewriter",
        _ => subtype_label(&a.subtype),
    }
    .to_string()
}

fn subtype_icon(s: &str) -> &'static str {
    match s {
        "Highlight" => "highlighter",
        "Underline" => "underline",
        "StrikeOut" => "strikethrough",
        "Squiggly" => "spline",
        "FreeText" => "type",
        "Ink" => "pencil",
        "Square" => "square",
        "Circle" => "circle",
        "Line" => "move-right",
        "Polygon" | "PolyLine" => "pen-tool",
        "Stamp" => "stamp",
        "FileAttachment" => "paperclip",
        "Caret" => "text-select",
        "Redact" => "rectangle-horizontal",
        _ => "message-square-text",
    }
}

fn is_markup(subtype: &str) -> bool {
    matches!(subtype, "Highlight" | "Underline" | "StrikeOut" | "Squiggly")
}

fn resizable(a: &Annotation) -> bool {
    matches!(a.subtype.as_str(), "Square" | "Circle" | "FreeText" | "Stamp" | "Ink") && a.intent.as_deref() != Some("FreeTextCallout") && !a.locked
}

fn reshapable(a: &Annotation) -> bool {
    matches!(a.subtype.as_str(), "Line" | "PolyLine" | "Polygon")
        && !a.points.is_empty()
        && !a.locked
        && !a.intent.as_deref().is_some_and(|i| i.ends_with("Dimension"))
}

fn color_key(a: &Annotation) -> String {
    a.color
        .map(|c| {
            let b = |v: f32| (v.clamp(0.0, 1.0) * 255.0) as u8;
            format!("{:02X}{:02X}{:02X}", b(c[0]), b(c[1]), b(c[2]))
        })
        .unwrap_or_default()
}

fn to_view(p: &PageInfo, x: f64, y: f64) -> ViewPoint {
    let v = p.user_to_view(x as f32, y as f32);
    ViewPoint { x: f64::from(v[0]), y: f64::from(v[1]) }
}

fn to_user(p: &PageInfo, v: ViewPoint) -> [f64; 2] {
    let u = p.view_to_user(finite(v.x, 0.0) as f32, finite(v.y, 0.0) as f32);
    [f64::from(u[0]), f64::from(u[1])]
}

fn view_rect(p: &PageInfo, r: [f32; 4]) -> ViewRect {
    let a = p.user_to_view(r[0], r[1]);
    let b = p.user_to_view(r[2], r[3]);
    let (x0, x1) = (a[0].min(b[0]), a[0].max(b[0]));
    let (y0, y1) = (a[1].min(b[1]), a[1].max(b[1]));
    ViewRect { x: f64::from(x0), y: f64::from(y0), width: f64::from(x1 - x0), height: f64::from(y1 - y0) }
}

fn quad_rect(q: &[f32; 8]) -> [f32; 4] {
    let xs = [q[0], q[2], q[4], q[6]];
    let ys = [q[1], q[3], q[5], q[7]];
    [xs.iter().copied().fold(f32::MAX, f32::min), ys.iter().copied().fold(f32::MAX, f32::min), xs.iter().copied().fold(f32::MIN, f32::max), ys
        .iter()
        .copied()
        .fold(f32::MIN, f32::max)]
}

/// A view rectangle as a user-space box `[x0, y0, x1, y1]`.
fn user_box(p: &PageInfo, r: ViewRect) -> [f64; 4] {
    let a = to_user(p, ViewPoint { x: r.x, y: r.y });
    let b = to_user(p, ViewPoint { x: r.x + r.width, y: r.y + r.height });
    [a[0].min(b[0]), a[1].min(b[1]), a[0].max(b[0]), a[1].max(b[1])]
}

fn usize_of(v: u32) -> usize {
    usize::try_from(v).unwrap_or(usize::MAX)
}

fn u32_of(v: usize) -> u32 {
    u32::try_from(v).unwrap_or(u32::MAX)
}

fn key_of(page: usize, index: usize) -> CommentKey {
    CommentKey { page: u32_of(page), index: u32_of(index) }
}

fn page_info(d: &pdfcraft_engine::Document, page: u32) -> Result<PageInfo, BridgeError> {
    d.info.pages.get(usize_of(page)).cloned().ok_or_else(|| BridgeError::Edit { message: "That page is not in the document.".into() })
}

fn too_small() -> BridgeError {
    BridgeError::Edit { message: "Nothing to add there.".into() }
}

// ── the page's text, for markup and the caret ──────────────────────────────────────────────

type TextKey = (u64, u64, usize);
type TextCache = Mutex<Vec<(TextKey, Arc<PageText>)>>;

/// Text layers read for markup, by document, edit generation and page (a few at most).
fn text_cache() -> &'static TextCache {
    static CACHE: OnceLock<TextCache> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(Vec::new()))
}

/// The selection a drag from `from` to `to` makes on the page's text: the glyphs nearest each
/// end and every one between them in reading order, as one rectangle per line (view space).
fn selection_rects(text: &PageText, from: ViewPoint, to: ViewPoint) -> Vec<[f32; 4]> {
    let (Some(a), Some(b)) = (text.nearest(from.x as f32, from.y as f32), text.nearest(to.x as f32, to.y as f32)) else { return Vec::new() };
    let (lo, hi) = (a.min(b), a.max(b));
    text.line_rects(lo..hi.saturating_add(1))
}

impl Engine {
    fn comments_page_text(&self, document: u64, page: usize) -> Result<Arc<PageText>, BridgeError> {
        let (bytes, config, generation) = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let config = session.render_config(doc(document)).unwrap_or_default();
            (d.display.clone(), config, d.edit_generation())
        };
        let key = (document, generation, page);
        if let Ok(cache) = text_cache().lock()
            && let Some((_, t)) = cache.iter().find(|(k, _)| *k == key)
        {
            return Ok(t.clone());
        }
        let mut renderer = pdfcraft_render::PageRenderer::new(bytes, config);
        let request = RenderRequest { page, kind: RequestKind::Text, scale: 1.0, ..Default::default() };
        let text = renderer.render(request).text.unwrap_or_default();
        if let Ok(mut cache) = text_cache().lock() {
            cache.retain(|(k, _)| k.0 != document || k.1 == generation);
            if cache.len() >= 8 {
                cache.remove(0);
            }
            cache.push((key, text.clone()));
        }
        Ok(text)
    }

    fn comments_apply_edit(&self, document: u64, edit: Edit) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.apply(doc(document), edit)?;
        self.summary_of(document)
    }

    fn new_comment(&self, document: u64, page: u32, shape: Shape, style: &CommentStyle, text: String, author: String) -> Result<DocumentSummary, BridgeError> {
        let edit = Edit::AddAnnotation(NewAnnotation { page: usize_of(page), shape, style: style_of(style), contents: text, author });
        self.comments_apply_edit(document, edit)
    }

    fn page_of(&self, document: u64, page: u32) -> Result<PageInfo, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        page_info(d, page)
    }
}

// ── tool defaults ──────────────────────────────────────────────────────────────────────────

/// The default look of a commenting tool (`Style::default_for`).
#[uniffi::export]
pub fn comment_tool_default_style(tool: CommentTool) -> CommentStyle {
    comment_style(&Style::default_for(&sample(tool)))
}

/// The default comment author: the login name, or "Guest".
#[uniffi::export]
pub fn comment_default_author() -> String {
    for var in ["USER", "USERNAME", "LOGNAME"] {
        if let Ok(v) = std::env::var(var)
            && !v.trim().is_empty()
        {
            return v;
        }
    }
    "Guest".into()
}

/// How many comments copied comments (XFDF) hold.
#[uniffi::export]
pub fn copied_comment_count(xfdf: String) -> u32 {
    u32_of(pdfcraft_engine::comment_count(&xfdf))
}

// ── reading ────────────────────────────────────────────────────────────────────────────────

#[uniffi::export]
impl Engine {
    /// Every annotation of the document, in `/Annots` order per page, with view-space geometry.
    pub fn comments(&self, document: u64) -> Result<CommentListing, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let info = &d.info;
        let tops = pdfcraft_render::thread_tops(&info.annotations);
        let items = info
            .annotations
            .iter()
            .filter_map(|a| {
                let p = info.pages.get(a.page)?;
                let shown = a.shown_rect(p.rotation);
                let frame = view_rect(p, shown);
                let parts = if is_markup(&a.subtype) && !a.quads.is_empty() { a.quads.iter().map(|q| view_rect(p, quad_rect(q))).collect() } else { vec![frame] };
                let attachment = info.attachments.iter().find(|f| f.source == AttachmentSource::Annotation { page: a.page, index: a.index }).map(|f| CommentAttachment {
                    name: f.name.clone(),
                    is_pdf: f.name.to_lowercase().ends_with(".pdf"),
                });
                let typed = a.subtype == "FreeText" && a.intent.as_deref() == Some("FreeTextTypeWriter");
                Some(CommentItem {
                    page: u32_of(a.page),
                    index: u32_of(a.index),
                    subtype: a.subtype.clone(),
                    intent: a.intent.clone(),
                    kind_label: kind_label(a),
                    icon: subtype_icon(&a.subtype).to_string(),
                    author: a.author.clone(),
                    contents: a.contents.clone(),
                    modified: a.modified.clone(),
                    color: a.color.map(color_of32),
                    color_key: color_key(a),
                    frame,
                    parts,
                    points: a.points.iter().map(|q| to_view(p, f64::from(q[0]), f64::from(q[1]))).collect(),
                    locked: a.locked,
                    parent: a.parent.map(|(pg, i)| key_of(pg, i)),
                    thread_top: tops.get(&(a.page, a.index)).map(|(pg, i)| key_of(*pg, *i)),
                    state: a.state.clone(),
                    grouped: a.grouped,
                    is_comment: a.is_comment(),
                    is_reply: a.is_reply(),
                    is_mark: a.is_mark(),
                    fill_sign: a.fill_sign,
                    is_markup: is_markup(&a.subtype),
                    resizable: resizable(a),
                    reshapable: reshapable(a),
                    deletable: d.annotation_deletable(a.page, a.index),
                    default_tool: if typed { None } else { tool_for(a) },
                    attachment,
                })
            })
            .collect();
        Ok(CommentListing {
            items,
            hidden: d.comments_hidden(),
            allowed: d.allows_annotation(),
            can_modify: d.allows_modification(),
            count: u32_of(info.annotations.iter().filter(|a| a.is_comment()).count()),
            reply_count: u32_of(info.annotations.iter().filter(|a| a.is_reply() && a.state.is_none() && !a.grouped).count()),
        })
    }

    /// What a text drag from `from` to `to` selects on `page`: one rectangle per line (view space).
    pub fn comment_text_selection(&self, document: u64, page: u32, from: ViewPoint, to: ViewPoint) -> Result<Vec<ViewRect>, BridgeError> {
        let text = self.comments_page_text(document, usize_of(page))?;
        Ok(selection_rects(&text, from, to)
            .into_iter()
            .map(|r| ViewRect { x: f64::from(r[0]), y: f64::from(r[1]), width: f64::from(r[2] - r[0]), height: f64::from(r[3] - r[1]) })
            .collect())
    }

    /// The copied comments' box on `page`, in view space (its size, for aiming a paste).
    pub fn copied_comment_bounds(&self, document: u64, page: u32, xfdf: String) -> Result<Option<ViewRect>, BridgeError> {
        let p = self.page_of(document, page)?;
        Ok(pdfcraft_engine::comments_bounds(&xfdf).map(|b| view_rect(&p, [b[0] as f32, b[1] as f32, b[2] as f32, b[3] as f32])))
    }

    /// Make Current Properties Default: what the comment at `key` gives its tool, or `None` when
    /// no comment tool makes comments like it.
    pub fn comment_default_from(&self, document: u64, key: CommentKey) -> Result<Option<CommentDefault>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let (page, index) = (usize_of(key.page), usize_of(key.index));
        let Some(a) = d.info.annotations.iter().find(|a| a.page == page && a.index == index && !a.is_reply()) else { return Ok(None) };
        let Some(p) = d.comment_props(page, index) else { return Ok(None) };
        let tool = match tool_for(a) {
            Some(CommentTool::Line) if p.endings.as_deref().is_some_and(|e| e.iter().any(|e| matches!(e, LineEnding::OpenArrow | LineEnding::ClosedArrow | LineEnding::ROpenArrow | LineEnding::RClosedArrow))) => {
                CommentTool::Arrow
            }
            Some(t) if !(a.subtype == "FreeText" && a.intent.as_deref() == Some("FreeTextTypeWriter")) => t,
            _ => return Ok(None),
        };
        Ok(Some(CommentDefault {
            tool,
            color: p.color.map(color_of),
            opacity: p.opacity,
            width: p.width,
            fill: (p.fillable && has_fill(tool)).then(|| p.fill.map(color_of)),
            border_color: p.border_color.map(color_of),
            border_shape: p.border_shape.map(border_of),
            fill_opacity: p.fill_opacity,
            text_opacity: p.text_opacity,
        }))
    }

    /// A file attachment comment's file (Save attachment…, Open in a new tab).
    pub fn comment_attachment_file(&self, document: u64, key: CommentKey) -> Result<CommentFile, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let source = AttachmentSource::Annotation { page: usize_of(key.page), index: usize_of(key.index) };
        let att = d.info.attachments.iter().find(|f| f.source == source).ok_or_else(|| BridgeError::Edit { message: "That comment has no file.".into() })?;
        let data = pdfcraft_render::attachment_data(&d.bytes, d.password.as_deref(), att).map_err(|message| BridgeError::Io { message })?;
        Ok(CommentFile { name: super::navigation::attachment_file_name(&att.name), data })
    }

    /// Copy comments as XFDF, each with its replies (for Paste comments in any document).
    pub fn copy_comments(&self, document: u64, keys: Vec<CommentKey>) -> Result<String, BridgeError> {
        let which: Vec<(usize, usize)> = keys.iter().map(|k| (usize_of(k.page), usize_of(k.index))).collect();
        Ok(self.lock()?.export_comments(doc(document), &which)?)
    }

    /// Export all comments to a data file; `extension` picks the format (xfdf, fdf…).
    pub fn export_comment_data(&self, document: u64, extension: String) -> Result<Vec<u8>, BridgeError> {
        let format = DataFormat::from_extension(&extension).unwrap_or(DataFormat::Xfdf);
        Ok(self.lock()?.export_data(doc(document), format, true, false)?)
    }

    /// Summarize comments: a new PDF listing them, sorted by "Page", "Author", "Date" or "Type".
    pub fn summarize_comments(&self, document: u64, sort: String) -> Result<Vec<u8>, BridgeError> {
        let sort = SummarySort::parse(&sort).unwrap_or_default();
        let bytes = self.lock()?.summarize_comments(doc(document), sort)?;
        Ok(bytes.as_ref().clone())
    }

    /// The sort orders Summarize comments offers, by name.
    pub fn comment_summary_sorts(&self) -> Vec<String> {
        SummarySort::ALL.iter().map(|s| s.name().to_string()).collect()
    }
}

// ── adding ─────────────────────────────────────────────────────────────────────────────────

#[uniffi::export]
impl Engine {
    /// A drawing tool's comment from its points (view space): Draw and Freehand-Highlight take
    /// the stroke, Line, Arrow, Rectangle and Oval the press and release points, Polygon,
    /// Connected lines and Cloud their corners. `None` when it is too small to mean anything.
    pub fn add_drawn_comment(
        &self,
        document: u64,
        page: u32,
        tool: CommentTool,
        points: Vec<ViewPoint>,
        style: CommentStyle,
        author: String,
    ) -> Result<Option<DocumentSummary>, BridgeError> {
        let p = self.page_of(document, page)?;
        let pts: Vec<[f64; 2]> = points.iter().map(|v| to_user(&p, *v)).collect();
        let (Some(first), Some(last)) = (pts.first().copied(), pts.last().copied()) else { return Ok(None) };
        let far = (first[0] - last[0]).hypot(first[1] - last[1]) >= 2.0;
        let rect = [first[0].min(last[0]), first[1].min(last[1]), first[0].max(last[0]), first[1].max(last[1])];
        let big = rect[2] - rect[0] >= 2.0 && rect[3] - rect[1] >= 2.0;
        let shape = match tool {
            CommentTool::FreehandHighlight => Some(Shape::FreehandHighlight { strokes: vec![pts] }),
            CommentTool::Ink => Some(Shape::Ink { strokes: vec![pts] }),
            CommentTool::Line | CommentTool::Arrow if far => Some(Shape::Line {
                from: first,
                to: last,
                start: LineEnding::None,
                end: if tool == CommentTool::Arrow { LineEnding::OpenArrow } else { LineEnding::None },
            }),
            CommentTool::Rectangle if big => Some(Shape::Rectangle { rect }),
            CommentTool::Oval if big => Some(Shape::Oval { rect }),
            CommentTool::Polygon | CommentTool::Cloud if pts.len() >= 3 => Some(Shape::Polygon { vertices: pts, cloud: tool == CommentTool::Cloud }),
            CommentTool::PolyLine if pts.len() >= 2 => Some(Shape::PolyLine { vertices: pts, start: LineEnding::None, end: LineEnding::None }),
            _ => None,
        };
        match shape {
            Some(shape) => self.new_comment(document, page, shape, &style, String::new(), author).map(Some),
            None => Ok(None),
        }
    }

    /// A comment holding text: a sticky note at `at` (its icon's top-left); a text box at `at`
    /// (top-left), sized to its text, or to the box dragged to `to`; a callout pointing at `at`
    /// with its box's top-left at `to`; a caret at `at`, snapped to the text there.
    pub fn add_text_comment(
        &self,
        document: u64,
        page: u32,
        tool: CommentTool,
        at: ViewPoint,
        to: Option<ViewPoint>,
        text: String,
        style: CommentStyle,
        author: String,
    ) -> Result<DocumentSummary, BridgeError> {
        let p = self.page_of(document, page)?;
        let rotation = i64::from(p.rotation);
        let shape = match tool {
            CommentTool::Note => Shape::Note { at: to_user(&p, at), icon: NoteIcon::Comment },
            CommentTool::TextBox => {
                let rect = match to {
                    Some(to) => {
                        let (x0, y0) = (at.x.min(to.x), at.y.min(to.y));
                        let size = [(at.x - to.x).abs(), (at.y - to.y).abs()];
                        drawn_text_box_rect(&p, ViewPoint { x: x0, y: y0 }, size, &text, 12.0, style.width)
                    }
                    None => text_box_rect(to_user(&p, at), &text, 12.0, rotation),
                };
                Shape::TextBox { rect, font_size: 12.0 }
            }
            CommentTool::Callout => {
                let point = to_user(&p, at);
                let corner = to_user(&p, to.ok_or_else(too_small)?);
                let rect = text_box_rect(corner, &text, 10.0, 0);
                let side = if point[0] < rect[0] {
                    rect[0]
                } else if point[0] > rect[2] {
                    rect[2]
                } else {
                    (rect[0] + rect[2]) / 2.0
                };
                let knee = [(point[0] + side) / 2.0, (rect[1] + rect[3]) / 2.0];
                Shape::Callout { rect, knee, point, font_size: 10.0, ending: LineEnding::OpenArrow }
            }
            CommentTool::Caret => {
                let snapped = if p.rotation % 360 == 0 { self.comments_page_text(document, usize_of(page)).ok().and_then(|t| caret_snap(&t, at)) } else { None };
                let (tip, size) = match snapped {
                    Some((tip, size)) => {
                        let u = to_user(&p, tip);
                        let foot = to_user(&p, ViewPoint { x: tip.x, y: tip.y + size });
                        let side = u[1] - foot[1];
                        (u, if side.is_finite() && side > 0.0 { side } else { 8.0 })
                    }
                    None => (to_user(&p, at), 8.0),
                };
                let half = size / 2.0;
                Shape::Caret { rect: [tip[0] - half, tip[1] - size, tip[0] + half, tip[1]] }
            }
            _ => return Err(BridgeError::Edit { message: "That tool doesn't add text.".into() }),
        };
        let text = text.trim_end().to_string();
        self.new_comment(document, page, shape, &style, text, author)
    }

    /// Highlight, underline, strike out or squiggle the text a drag from `from` to `to` selects.
    /// `None` when there is no text there.
    pub fn add_text_markup(
        &self,
        document: u64,
        page: u32,
        tool: CommentTool,
        from: ViewPoint,
        to: ViewPoint,
        style: CommentStyle,
        author: String,
    ) -> Result<Option<DocumentSummary>, BridgeError> {
        let kind = markup_of(tool).ok_or_else(|| BridgeError::Edit { message: "That tool doesn't mark text.".into() })?;
        let p = self.page_of(document, page)?;
        let text = self.comments_page_text(document, usize_of(page))?;
        let quads: Vec<[f64; 8]> = selection_rects(&text, from, to).into_iter().map(|r| p.view_rect_to_quad(r)).collect();
        if quads.is_empty() {
            return Ok(None);
        }
        self.new_comment(document, page, Shape::TextMarkup { kind, quads }, &style, String::new(), author).map(Some)
    }

    /// Mark an existing text selection with a markup tool (upstream: picking Highlight,
    /// Underline, Strikethrough or Squiggly with words selected marks them right away). `quads`
    /// are the selection's PDF quads, eight numbers each. `None` when there are none.
    pub fn add_quads_markup(
        &self,
        document: u64,
        page: u32,
        tool: CommentTool,
        quads: Vec<f64>,
        style: CommentStyle,
        author: String,
    ) -> Result<Option<DocumentSummary>, BridgeError> {
        let kind = markup_of(tool).ok_or_else(|| BridgeError::Edit { message: "That tool doesn't mark text.".into() })?;
        self.page_of(document, page)?;
        let quads: Vec<[f64; 8]> = quads.as_chunks::<8>().0.iter().copied().filter(|q| q.iter().all(|v| v.is_finite())).collect();
        if quads.is_empty() {
            return Ok(None);
        }
        self.new_comment(document, page, Shape::TextMarkup { kind, quads }, &style, String::new(), author).map(Some)
    }

    /// Replace Text: strike out the text a drag from `from` to `to` selects and add a grouped
    /// caret holding `text`. `None` when there is no text there.
    pub fn replace_text(
        &self,
        document: u64,
        page: u32,
        from: ViewPoint,
        to: ViewPoint,
        text: String,
        strike: CommentStyle,
        caret: CommentStyle,
        author: String,
    ) -> Result<Option<DocumentSummary>, BridgeError> {
        let p = self.page_of(document, page)?;
        let layer = self.comments_page_text(document, usize_of(page))?;
        let quads: Vec<[f64; 8]> = selection_rects(&layer, from, to).into_iter().map(|r| p.view_rect_to_quad(r)).collect();
        if quads.is_empty() {
            return Ok(None);
        }
        let text = text.trim_end().to_string();
        let edit = Edit::ReplaceText { page: usize_of(page), quads, text, author, strike: style_of(&strike), caret: style_of(&caret) };
        self.comments_apply_edit(document, edit).map(Some)
    }

    /// Attach file: a file attachment comment whose icon's top-left is at `at`.
    pub fn add_attachment_comment(
        &self,
        document: u64,
        page: u32,
        at: ViewPoint,
        name: String,
        data: Vec<u8>,
        style: CommentStyle,
        author: String,
    ) -> Result<DocumentSummary, BridgeError> {
        let p = self.page_of(document, page)?;
        let shape = Shape::Attachment { at: to_user(&p, at), icon: AttachIcon::PushPin, file: name, data };
        self.new_comment(document, page, shape, &style, String::new(), author)
    }

    /// The Eraser: rub out the drawings on `page` near `path` (view space), `radius` view
    /// points either side; one undo step. `None` when nothing was under it.
    pub fn erase_drawings(&self, document: u64, page: u32, path: Vec<ViewPoint>, radius: f64) -> Result<Option<DocumentSummary>, BridgeError> {
        let edit = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let p = page_info(d, page)?;
            let pts: Vec<[f64; 2]> = path.iter().map(|v| to_user(&p, *v)).collect();
            // View points to user space: the page's scale along x.
            let a = to_user(&p, ViewPoint { x: 0.0, y: 0.0 });
            let b = to_user(&p, ViewPoint { x: 1.0, y: 0.0 });
            let per = (a[0] - b[0]).hypot(a[1] - b[1]);
            let radius = finite(radius, 6.0).max(0.1) * if per.is_finite() && per > 0.0 { per } else { 1.0 };
            let bounds = pts.iter().fold([f64::MAX, f64::MAX, f64::MIN, f64::MIN], |r, q| [r[0].min(q[0]), r[1].min(q[1]), r[2].max(q[0]), r[3].max(q[1])]);
            let page = usize_of(page);
            let mut hits: Vec<usize> = d
                .info
                .annotations
                .iter()
                .filter(|a| a.page == page && a.is_comment() && a.subtype == "Ink" && !a.locked)
                .filter(|a| {
                    let r = a.rect.map(f64::from);
                    r[0] <= bounds[2] + radius && r[2] >= bounds[0] - radius && r[1] <= bounds[3] + radius && r[3] >= bounds[1] - radius
                })
                .map(|a| a.index)
                .collect();
            if hits.is_empty() || pts.is_empty() {
                return Ok(None);
            }
            hits.sort_unstable_by(|a, b| b.cmp(a));
            let edits = hits.into_iter().map(|index| Edit::EraseInk { page, index, path: pts.clone(), radius }).collect();
            Edit::Batch { label: "Erase".into(), edits }
        };
        self.comments_apply_edit(document, edit).map(Some)
    }

    /// Paste copied comments (XFDF) onto `page`, centred at `at` (view space).
    pub fn paste_comments(&self, document: u64, xfdf: String, page: u32, at: ViewPoint) -> Result<DocumentSummary, BridgeError> {
        let p = self.page_of(document, page)?;
        let bounds = pdfcraft_engine::comments_bounds(&xfdf).ok_or_else(|| BridgeError::Edit { message: "The clipboard holds no comments".into() })?;
        let [x, y] = to_user(&p, at);
        let offset = [x - (bounds[0] + bounds[2]) / 2.0, y - (bounds[1] + bounds[3]) / 2.0];
        self.comments_apply_edit(document, Edit::PasteComments { xfdf, page: usize_of(page), offset: Some(offset) })
    }

    /// Import comments: an XFDF, FDF, XML, XDP, CSV or text data file, or another PDF.
    pub fn import_comments(&self, document: u64, name: String, bytes: Vec<u8>) -> Result<DocumentSummary, BridgeError> {
        self.comments_apply_edit(document, Edit::ImportData { name, bytes: Arc::new(bytes) })
    }
}

// ── changing ───────────────────────────────────────────────────────────────────────────────

#[uniffi::export]
impl Engine {
    /// Delete comments (with their replies and pop-ups) as one undo step.
    pub fn delete_comments(&self, document: u64, keys: Vec<CommentKey>) -> Result<DocumentSummary, BridgeError> {
        let mut keys: Vec<(usize, usize)> = keys.iter().map(|k| (usize_of(k.page), usize_of(k.index))).collect();
        // Later positions first, so each deletion leaves the earlier ones where they are.
        keys.sort_unstable_by(|a, b| b.cmp(a));
        keys.dedup();
        let edit = match keys.as_slice() {
            [] => return self.summary_of(document),
            [(page, index)] => Edit::DeleteAnnotation { page: *page, index: *index },
            _ => Edit::Batch { label: "Delete comments".into(), edits: keys.into_iter().map(|(page, index)| Edit::DeleteAnnotation { page, index }).collect() },
        };
        self.comments_apply_edit(document, edit)
    }

    pub fn set_comment_contents(&self, document: u64, key: CommentKey, text: String) -> Result<DocumentSummary, BridgeError> {
        self.comments_apply_edit(document, Edit::SetAnnotationContents { page: usize_of(key.page), index: usize_of(key.index), text })
    }

    pub fn reply_to_comment(&self, document: u64, key: CommentKey, text: String, author: String) -> Result<DocumentSummary, BridgeError> {
        self.comments_apply_edit(document, Edit::ReplyToAnnotation { page: usize_of(key.page), index: usize_of(key.index), text, author })
    }

    pub fn set_comment_status(&self, document: u64, key: CommentKey, status: CommentStatus, author: String) -> Result<DocumentSummary, BridgeError> {
        self.comments_apply_edit(document, Edit::SetAnnotationStatus { page: usize_of(key.page), index: usize_of(key.index), state: state_of(status), author })
    }

    /// Mark with checkmark / Remove checkmark.
    pub fn mark_comment(&self, document: u64, key: CommentKey, marked: bool, author: String) -> Result<DocumentSummary, BridgeError> {
        self.comments_apply_edit(document, Edit::MarkAnnotation { page: usize_of(key.page), index: usize_of(key.index), marked, author })
    }

    /// Move comments by (dx, dy) view points; several move as one undo step ("Move comments").
    pub fn move_comments(&self, document: u64, keys: Vec<CommentKey>, dx: f64, dy: f64) -> Result<DocumentSummary, BridgeError> {
        let edits = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let mut edits = Vec::new();
            for k in &keys {
                let p = page_info(d, k.page)?;
                let a = to_user(&p, ViewPoint { x: 0.0, y: 0.0 });
                let b = to_user(&p, ViewPoint { x: dx, y: dy });
                let (ux, uy) = (b[0] - a[0], b[1] - a[1]);
                if ux.is_finite() && uy.is_finite() && (ux != 0.0 || uy != 0.0) {
                    edits.push(Edit::MoveAnnotation { page: usize_of(k.page), index: usize_of(k.index), dx: ux, dy: uy });
                }
            }
            edits
        };
        match edits.len() {
            0 => self.summary_of(document),
            1 => self.comments_apply_edit(document, edits.into_iter().next().ok_or(BridgeError::Internal)?),
            _ => self.comments_apply_edit(document, Edit::Batch { label: "Move comments".into(), edits }),
        }
    }

    /// Resize a rectangle, oval, text box, stamp or drawing to `frame` (view space, as drawn).
    pub fn resize_comment(&self, document: u64, key: CommentKey, frame: ViewRect) -> Result<DocumentSummary, BridgeError> {
        let edit = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let p = page_info(d, key.page)?;
            let (page, index) = (usize_of(key.page), usize_of(key.index));
            let a = d.info.annotations.iter().find(|a| a.page == page && a.index == index).ok_or(BridgeError::NoDocument)?;
            let rect = a.rect_for_shown(user_box(&p, frame), p.rotation);
            Edit::ResizeAnnotation { page, index, rect }
        };
        self.comments_apply_edit(document, edit)
    }

    /// Reshape a line, connected lines, a polygon or a cloud: its points (view space).
    pub fn reshape_comment(&self, document: u64, key: CommentKey, points: Vec<ViewPoint>) -> Result<DocumentSummary, BridgeError> {
        let p = self.page_of(document, key.page)?;
        let points = points.iter().map(|v| to_user(&p, *v)).collect();
        self.comments_apply_edit(document, Edit::ReshapeAnnotation { page: usize_of(key.page), index: usize_of(key.index), points })
    }

    /// Give comments a colour (one undo step for several).
    pub fn color_comments(&self, document: u64, keys: Vec<CommentKey>, color: CommentColor) -> Result<DocumentSummary, BridgeError> {
        let mut edits: Vec<Edit> = keys
            .iter()
            .map(|k| Edit::StyleAnnotation { page: usize_of(k.page), index: usize_of(k.index), color: Some(rgb(color)), opacity: None, width: None, endings: None })
            .collect();
        match edits.len() {
            0 => self.summary_of(document),
            1 => self.comments_apply_edit(document, edits.remove(0)),
            _ => self.comments_apply_edit(document, Edit::Batch { label: "Colour comments".into(), edits }),
        }
    }

    /// A text box's or callout's own border colour (`None`: the text's again).
    pub fn set_comment_border_color(&self, document: u64, key: CommentKey, color: Option<CommentColor>) -> Result<DocumentSummary, BridgeError> {
        self.comments_apply_edit(document, Edit::BorderColorAnnotation { page: usize_of(key.page), index: usize_of(key.index), color: color.map(rgb) })
    }

    /// Flatten comments into the page content.
    pub fn flatten_comments(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.comments_apply_edit(document, Edit::Flatten { comments: true, fields: false })
    }

    /// Hide all comments / Show all comments (a view setting: no undo step).
    pub fn set_comments_hidden(&self, document: u64, hidden: bool) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.set_hide_comments(doc(document), hidden);
        if let Ok(mut cache) = text_cache().lock() {
            cache.retain(|(k, _)| k.0 != document);
        }
        self.summary_of(document)
    }
}

// ── text geometry (upstream `comments/geometry.rs`) ───────────────────────────────────────

/// A text box sized to its text (at most 300 pt wide), hanging from its top-left corner `at`.
fn text_box_rect(at: [f64; 2], text: &str, size: f64, rotation: i64) -> [f64; 4] {
    let pad = 2.0;
    let longest = text.lines().map(|l| annot_text::text_width(l, size)).fold(0.0, f64::max);
    let w = (longest + 2.0 * pad + 4.0).clamp(40.0, 300.0);
    let lines = annot_text::wrap(text, size, w - 2.0 * pad).len().max(1);
    let h = lines as f64 * size * 1.2 + 2.0 * pad + 2.0;
    pdfcraft_engine::text_box_at(rotation, at, w, h).unwrap_or([at[0], at[1] - h, at[0] + w, at[1]])
}

/// A text box dragged out `size` (view width and height) from its view top-left `at`.
fn drawn_text_box_rect(page: &PageInfo, at: ViewPoint, size: [f64; 2], text: &str, font_size: f64, border: f64) -> [f64; 4] {
    let pad = 2.0 + border.max(0.0);
    let [w, drawn] = size;
    let lines = annot_text::wrap(text, font_size, (w - 2.0 * pad).max(1.0)).len().max(1);
    let needed = lines as f64 * font_size * 1.2 + 2.0 * pad + 2.0;
    let bottom = f64::from(page.height);
    let (top, h) = if needed <= drawn || needed > bottom { (at.y, drawn) } else { (at.y.min(bottom - needed).max(0.0), needed) };
    let corner = to_user(page, ViewPoint { x: at.x, y: top });
    pdfcraft_engine::text_box_at(i64::from(page.rotation), corner, w, h).unwrap_or([corner[0], corner[1] - h, corner[0] + w, corner[1]])
}

/// Insert text: where a click puts the caret's tip (view space) and how tall the caret is
/// (upstream `caret_snap`): the nearer edge of the character there, on its baseline.
fn caret_snap(text: &PageText, at: ViewPoint) -> Option<(ViewPoint, f64)> {
    let (vx, vy) = (at.x as f32, at.y as f32);
    let g = text.glyphs.get(text.nearest(vx, vy)?)?;
    if !(g.direction[0] > 0.0 && g.direction[1].abs() <= 0.02) {
        return None;
    }
    let [x0, y0, x1, y1] = g.rect;
    let slack = (y1 - y0) / 2.0;
    if !(slack.is_finite() && slack > 0.0) || vx < x0 - slack || vx > x1 + slack || vy < y0 - slack || vy > y1 + slack {
        return None;
    }
    let [q0, q1, q2, q3] = g.quad;
    let (foot, head) = if vx < (q0[0] + q1[0]) / 2.0 { (q0, q3) } else { (q1, q2) };
    let em = (head[0] - foot[0]).hypot(head[1] - foot[1]);
    if !(em.is_finite() && em > 0.0) {
        return None;
    }
    let baseline = ViewPoint { x: f64::from(foot[0] + 0.2 * (head[0] - foot[0])), y: f64::from(foot[1] + 0.2 * (head[1] - foot[1])) };
    Some((baseline, f64::from((em / 2.0).clamp(4.0, 36.0))))
}

#[cfg(test)]
#[path = "comments_tests.rs"]
mod tests;
