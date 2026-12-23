//! Edit text and images, add content, header/footer, watermark, background, Bates, links.
//!
//! Geometry crosses the boundary in *view space*: points from the displayed page's top-left
//! corner, y down, after `/Rotate` (what `PageSummary.width/height` measure). The engine's own
//! spaces (user space for existing text, images and links; display space, y up, for added
//! content) stay on this side.

use std::sync::Arc;

use pdfcraft_engine::{
    AddedContent, AddedImage, AddedText, ArrangeOrder, Backdrop, BlockStyle, Document, Edit, FontFamily, HeaderFooter, ImageEdit, LinkAction,
    LinkHighlight, LinkStyle, MAX_MOVE_OBJECTS, MarkFile, MarkKind, ObjectKind, ObjectTarget, RangeStyle, TextAlign, Watermark,
};
use pdfcraft_render::PageInfo;

use crate::{BridgeError, DocumentSummary, Engine, RenderedImage, doc};

// MARK: - Shared records

/// A rectangle in view space (points from the page's top-left, y down).
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct EditRect {
    pub x0: f64,
    pub y0: f64,
    pub x1: f64,
    pub y1: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct EditColor {
    pub r: f64,
    pub g: f64,
    pub b: f64,
}

impl EditColor {
    fn from(c: [f64; 3]) -> Self {
        Self { r: c[0], g: c[1], b: c[2] }
    }
    fn array(self) -> [f64; 3] {
        [self.r, self.g, self.b].map(|v| if v.is_finite() { v.clamp(0.0, 1.0) } else { 0.0 })
    }
}

/// The standard families added text, headers and paragraph overrides are drawn in.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum EditFontFamily {
    Helvetica,
    Times,
    Courier,
}

impl EditFontFamily {
    fn engine(self) -> FontFamily {
        match self {
            Self::Helvetica => FontFamily::Helvetica,
            Self::Times => FontFamily::Times,
            Self::Courier => FontFamily::Courier,
        }
    }
    fn from(f: FontFamily) -> Self {
        match f {
            FontFamily::Helvetica => Self::Helvetica,
            FontFamily::Times => Self::Times,
            FontFamily::Courier => Self::Courier,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum EditTextAlign {
    Left,
    Center,
    Right,
    Justify,
}

impl EditTextAlign {
    fn engine(self) -> TextAlign {
        match self {
            Self::Left => TextAlign::Left,
            Self::Center => TextAlign::Center,
            Self::Right => TextAlign::Right,
            Self::Justify => TextAlign::Justify,
        }
    }
    fn from(a: TextAlign) -> Self {
        match a {
            TextAlign::Left => Self::Left,
            TextAlign::Center => Self::Center,
            TextAlign::Right => Self::Right,
            TextAlign::Justify => Self::Justify,
        }
    }
}

fn aligns_in(v: &[Option<EditTextAlign>]) -> Vec<Option<TextAlign>> {
    v.iter().map(|a| a.map(EditTextAlign::engine)).collect()
}

fn aligns_out(v: &[Option<TextAlign>]) -> Vec<Option<EditTextAlign>> {
    v.iter().map(|a| a.map(EditTextAlign::from)).collect()
}

fn page_of(d: &Document, page: u32) -> Result<&PageInfo, BridgeError> {
    d.info.pages.get(page as usize).ok_or_else(|| BridgeError::Edit { message: format!("page {} no longer exists", u64::from(page) + 1) })
}

fn norm(r: [f64; 4]) -> [f64; 4] {
    [r[0].min(r[2]), r[1].min(r[3]), r[0].max(r[2]), r[1].max(r[3])]
}

fn finite(v: EditRect) -> Result<EditRect, BridgeError> {
    if [v.x0, v.y0, v.x1, v.y1].iter().all(|c| c.is_finite()) {
        Ok(v)
    } else {
        Err(BridgeError::Edit { message: "the rectangle must be finite".into() })
    }
}

/// User space → view space (every corner, so a turned page keeps the whole box).
fn user_to_view(p: &PageInfo, r: [f64; 4]) -> EditRect {
    let pts = [(r[0], r[1]), (r[2], r[3]), (r[0], r[3]), (r[2], r[1])].map(|(x, y)| p.user_to_view(x as f32, y as f32));
    let xs = pts.map(|q| f64::from(q[0]));
    let ys = pts.map(|q| f64::from(q[1]));
    EditRect {
        x0: xs.iter().copied().fold(f64::INFINITY, f64::min),
        y0: ys.iter().copied().fold(f64::INFINITY, f64::min),
        x1: xs.iter().copied().fold(f64::NEG_INFINITY, f64::max),
        y1: ys.iter().copied().fold(f64::NEG_INFINITY, f64::max),
    }
}

/// View space → user space.
fn view_to_user(p: &PageInfo, v: EditRect) -> [f64; 4] {
    let a = p.view_to_user(v.x0 as f32, v.y0 as f32);
    let b = p.view_to_user(v.x1 as f32, v.y1 as f32);
    norm([f64::from(a[0]), f64::from(a[1]), f64::from(b[0]), f64::from(b[1])])
}

/// Display space (y up, after `/Rotate`) → view space.
fn display_to_view(p: &PageInfo, r: [f64; 4]) -> EditRect {
    let h = f64::from(p.height);
    let r = norm(r);
    EditRect { x0: r[0], y0: h - r[3], x1: r[2], y1: h - r[1] }
}

fn view_to_display(p: &PageInfo, v: EditRect) -> [f64; 4] {
    let h = f64::from(p.height);
    norm([v.x0, h - v.y1, v.x1, h - v.y0])
}

/// A UTF-16 offset (what AppKit counts) → a UTF-8 byte offset in `text`, clamped to its end.
fn utf16_to_byte(text: &str, offset: u32) -> usize {
    let mut units = 0u32;
    for (byte, c) in text.char_indices() {
        if units >= offset {
            return byte;
        }
        units = units.saturating_add(u32::try_from(c.len_utf16()).unwrap_or(2));
    }
    text.len()
}

fn byte_to_utf16(text: &str, byte: usize) -> u32 {
    let end = byte.min(text.len());
    let mut b = end;
    while b > 0 && !text.is_char_boundary(b) {
        b -= 1;
    }
    text.get(..b).map_or(0, |s| u32::try_from(s.encode_utf16().count()).unwrap_or(u32::MAX))
}

fn utf16_range(text: &str, start: u32, end: u32) -> std::ops::Range<usize> {
    let (a, b) = (utf16_to_byte(text, start.min(end)), utf16_to_byte(text, start.max(end)));
    a..b
}

fn read_file(path: &str) -> Result<(String, Vec<u8>), BridgeError> {
    let bytes = std::fs::read(path).map_err(|e| BridgeError::Io { message: e.to_string() })?;
    let name = std::path::Path::new(path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.to_owned());
    Ok((name, bytes))
}

fn rendered(page: u32, scale: f32, r: pdfcraft_render::RenderedPage) -> RenderedImage {
    // `Pixels` reads as the raster's bytes (R, G, B, A in memory): one copy of them.
    let rgba = r.rgba.to_vec();
    RenderedImage { page, tag: 0, scale, tile_x: None, tile_y: None, width: r.width, height: r.height, rgba, error: r.error }
}

fn edit_error(message: impl Into<String>) -> BridgeError {
    BridgeError::Edit { message: message.into() }
}

impl Engine {
    /// Apply one edit and return the fresh summary.
    fn apply_one(&self, document: u64, edit: Edit) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.apply(doc(document), edit)?;
        self.summary_of(document)
    }

    /// Read something from a document under the lock.
    fn edit_content_with_doc<T>(&self, document: u64, f: impl FnOnce(&Document) -> Result<T, BridgeError>) -> Result<T, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        f(d)
    }

    /// The added item `index` among page `page`'s added items.
    fn added_item(&self, document: u64, page: u32, index: u32) -> Result<AddedContent, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            d.added()
                .iter()
                .filter(|a| a.page == page as usize)
                .nth(index as usize)
                .map(|a| a.content.clone())
                .ok_or_else(|| edit_error("that item is no longer on the page"))
        })
    }
}

// MARK: - Added text and images (Add content)

/// Format text for added text: what `AddedText` holds besides its box and words.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AddedTextStyle {
    pub family: EditFontFamily,
    pub bold: bool,
    pub italic: bool,
    pub size: f64,
    pub color: EditColor,
    pub align: EditTextAlign,
    pub char_spacing: f64,
    /// Paragraphs aligned other than `align`, by index.
    pub aligns: Vec<Option<EditTextAlign>>,
}

impl AddedTextStyle {
    fn from(t: &AddedText) -> Self {
        Self {
            family: EditFontFamily::from(t.family),
            bold: t.bold,
            italic: t.italic,
            size: t.size,
            color: EditColor::from(t.color),
            align: EditTextAlign::from(t.align),
            char_spacing: t.char_spacing,
            aligns: aligns_out(&t.aligns),
        }
    }

    /// `base` with this style: an ink the new colour no longer shows is dropped.
    fn onto(&self, base: &AddedText) -> AddedText {
        let mut t = base.clone();
        t.family = self.family.engine();
        t.bold = self.bold;
        t.italic = self.italic;
        t.size = if self.size.is_finite() { self.size.clamp(1.0, 1000.0) } else { 12.0 };
        t.set_color(self.color.array());
        t.align = self.align.engine();
        t.char_spacing = if self.char_spacing.is_finite() { self.char_spacing } else { 0.0 };
        t.aligns = aligns_in(&self.aligns);
        t
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AddedImageInfo {
    /// Quarter turns counter-clockwise (0–3).
    pub rotation: u8,
    pub flip_h: bool,
    pub flip_v: bool,
    /// Fraction trimmed from each side: left, bottom, right, top.
    pub crop: Vec<f64>,
}

/// An item added with Add content, by its index among the page's added items.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AddedItem {
    pub index: u32,
    pub rect: EditRect,
    pub text: Option<String>,
    pub style: Option<AddedTextStyle>,
    pub image: Option<AddedImageInfo>,
}

/// The default style for new text (Helvetica 12 pt black, left).
#[uniffi::export]
pub fn default_added_text_style() -> AddedTextStyle {
    AddedTextStyle::from(&AddedText { size: 12.0, ..AddedText::default() })
}

/// The first character of `text` that added text in `style` can't draw, if any.
#[uniffi::export]
pub fn added_text_undrawable(text: String, style: AddedTextStyle) -> Option<String> {
    let t = style.onto(&AddedText { text: text.trim_end().to_owned(), rect: [0.0, 0.0, 200.0, 20.0], ..AddedText::default() });
    pdfcraft_engine::first_undrawable(&t).map(String::from)
}

/// The paragraph indexes a selection (UTF-16 offsets) touches, for the alignment buttons.
#[uniffi::export]
pub fn selected_paragraphs(text: String, start: u32, end: u32) -> Vec<u32> {
    let r = utf16_range(&text, start, end);
    if r.is_empty() {
        return Vec::new();
    }
    pdfcraft_engine::paragraph_align::selected(&text, r).filter_map(|i| u32::try_from(i).ok()).collect()
}

/// Align the paragraphs a selection touches (`aligns` the current per-paragraph list, `base` the
/// box's own alignment when it is known, so a paragraph set to it keeps no entry).
#[uniffi::export]
pub fn set_paragraph_alignment(
    text: String,
    aligns: Vec<Option<EditTextAlign>>,
    start: u32,
    end: u32,
    align: EditTextAlign,
    base: Option<EditTextAlign>,
) -> Vec<Option<EditTextAlign>> {
    let r = utf16_range(&text, start, end);
    if r.is_empty() {
        return aligns;
    }
    let which = pdfcraft_engine::paragraph_align::selected(&text, r);
    let count = pdfcraft_engine::paragraph_align::count(&text);
    aligns_out(&pdfcraft_engine::paragraph_align::set(&aligns_in(&aligns), count, which, align.engine(), base.map(EditTextAlign::engine)))
}

/// Superscript or Subscript applied to `text` between UTF-16 offsets (all of it when the range
/// is empty): the new text and the converted range.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ScriptToggle {
    pub text: String,
    pub start: u32,
    pub end: u32,
}

fn script(superscript: bool) -> pdfcraft_engine::text_script::Script {
    if superscript { pdfcraft_engine::text_script::Script::Super } else { pdfcraft_engine::text_script::Script::Sub }
}

#[uniffi::export]
pub fn toggle_text_script(text: String, start: u32, end: u32, superscript: bool) -> Option<ScriptToggle> {
    let r = utf16_range(&text, start, end);
    let range = (!r.is_empty()).then_some(r);
    let (out, span) = pdfcraft_engine::text_script::toggle(&text, range.as_ref(), script(superscript))?;
    let (s, e) = (byte_to_utf16(&out, span.start), byte_to_utf16(&out, span.end));
    Some(ScriptToggle { text: out, start: s, end: e })
}

#[uniffi::export]
pub fn text_script_is_in(text: String, start: u32, end: u32, superscript: bool) -> bool {
    let r = utf16_range(&text, start, end);
    let range = (!r.is_empty()).then_some(r);
    pdfcraft_engine::text_script::is_in(&text, range.as_ref(), script(superscript))
}

#[uniffi::export]
impl Engine {
    /// The text and images added on `page` (Add content), in page order.
    pub fn added_items(&self, document: u64, page: u32) -> Result<Vec<AddedItem>, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            let p = page_of(d, page)?;
            Ok(d.added()
                .iter()
                .filter(|a| a.page == page as usize)
                .enumerate()
                .map(|(i, a)| {
                    let index = u32::try_from(i).unwrap_or(u32::MAX);
                    match &a.content {
                        AddedContent::Text(t) => AddedItem {
                            index,
                            rect: display_to_view(p, pdfcraft_engine::added_text_rect(t)),
                            text: Some(t.text.clone()),
                            style: Some(AddedTextStyle::from(t)),
                            image: None,
                        },
                        AddedContent::Image(img) => AddedItem {
                            index,
                            rect: display_to_view(p, img.rect),
                            text: None,
                            style: None,
                            image: Some(AddedImageInfo { rotation: img.rotation, flip_h: img.flip_h, flip_v: img.flip_v, crop: img.crop.to_vec() }),
                        },
                    }
                })
                .collect())
        })
    }

    /// Add content ▸ Text: new text in the box `rect` (its width wraps the text; its top is the
    /// first line's top). Trailing white space is dropped; empty text adds nothing.
    pub fn add_text(&self, document: u64, page: u32, rect: EditRect, text: String, style: AddedTextStyle) -> Result<DocumentSummary, BridgeError> {
        let rect = finite(rect)?;
        let r = self.edit_content_with_doc(document, |d| Ok(view_to_display(page_of(d, page)?, rect)))?;
        let trimmed = text.trim_end().to_owned();
        if trimmed.trim().is_empty() {
            return self.summary_of(document);
        }
        let mut t = style.onto(&AddedText::default());
        t.aligns = pdfcraft_engine::paragraph_align::remap(&text, &trimmed, &t.aligns);
        t.text = trimmed;
        t.rect = r;
        self.apply_one(document, Edit::AddText { page: page as usize, text: t })
    }

    /// Retype or restyle added text. Emptied text deletes the item; an unchanged one is no edit.
    pub fn update_added_text(
        &self,
        document: u64,
        page: u32,
        index: u32,
        text: String,
        style: AddedTextStyle,
    ) -> Result<DocumentSummary, BridgeError> {
        let AddedContent::Text(old) = self.added_item(document, page, index)? else {
            return Err(edit_error("that item is not text"));
        };
        let trimmed = text.trim_end().to_owned();
        if trimmed.trim().is_empty() {
            return self.apply_one(document, Edit::DeleteContent { page: page as usize, index: index as usize });
        }
        let mut t = style.onto(&old);
        t.aligns = pdfcraft_engine::paragraph_align::remap(&text, &trimmed, &t.aligns);
        t.text = trimmed;
        if t == old {
            return self.summary_of(document);
        }
        self.apply_one(document, Edit::UpdateContent { page: page as usize, index: index as usize, content: AddedContent::Text(t) })
    }

    /// Move or resize an added item to `rect`.
    pub fn move_added(&self, document: u64, page: u32, index: u32, rect: EditRect) -> Result<DocumentSummary, BridgeError> {
        let rect = finite(rect)?;
        let content = self.added_item(document, page, index)?;
        let r = self.edit_content_with_doc(document, |d| Ok(view_to_display(page_of(d, page)?, rect)))?;
        let r = match &content {
            // Text height follows its lines: the box keeps its own top and width.
            AddedContent::Text(t) => {
                let old = norm(t.rect);
                [r[0], r[3] - (old[3] - old[1]), r[2], r[3]]
            }
            AddedContent::Image(_) => r,
        };
        self.apply_one(document, Edit::UpdateContent { page: page as usize, index: index as usize, content: content.with_rect(r) })
    }

    pub fn delete_added(&self, document: u64, page: u32, index: u32) -> Result<DocumentSummary, BridgeError> {
        self.apply_one(document, Edit::DeleteContent { page: page as usize, index: index as usize })
    }

    /// Edit image ▸ Rotate: quarter turns counter-clockwise (3 is clockwise). The box turns with
    /// the picture, around its centre.
    pub fn turn_added_image(&self, document: u64, page: u32, index: u32, quarter_turns_ccw: u8) -> Result<DocumentSummary, BridgeError> {
        let mut img = self.added_image(document, page, index)?;
        let r = img.rect;
        img.rotation = (img.rotation + quarter_turns_ccw % 4) % 4;
        if quarter_turns_ccw % 2 == 1 {
            let (cx, cy, w, h) = ((r[0] + r[2]) / 2.0, (r[1] + r[3]) / 2.0, r[2] - r[0], r[3] - r[1]);
            img.rect = [cx - h / 2.0, cy - w / 2.0, cx + h / 2.0, cy + w / 2.0];
        }
        self.apply_one(document, Edit::UpdateContent { page: page as usize, index: index as usize, content: AddedContent::Image(img) })
    }

    pub fn flip_added_image(&self, document: u64, page: u32, index: u32, horizontal: bool) -> Result<DocumentSummary, BridgeError> {
        let mut img = self.added_image(document, page, index)?;
        if horizontal {
            img.flip_h = !img.flip_h;
        } else {
            img.flip_v = !img.flip_v;
        }
        self.apply_one(document, Edit::UpdateContent { page: page as usize, index: index as usize, content: AddedContent::Image(img) })
    }

    /// Edit image ▸ Crop: the fraction trimmed from each side (left, bottom, right, top).
    pub fn crop_added_image(&self, document: u64, page: u32, index: u32, crop: Vec<f64>) -> Result<DocumentSummary, BridgeError> {
        let mut img = self.added_image(document, page, index)?;
        let c: [f64; 4] = crop.try_into().map_err(|_| edit_error("a crop has four sides"))?;
        if !AddedImage::crop_valid(c) {
            return Err(edit_error("the crop must keep at least 5% of the picture across and down"));
        }
        if img.crop == c {
            return self.summary_of(document);
        }
        img.crop = c;
        self.apply_one(document, Edit::UpdateContent { page: page as usize, index: index as usize, content: AddedContent::Image(img) })
    }

    pub fn replace_added_image(&self, document: u64, page: u32, index: u32, path: String) -> Result<DocumentSummary, BridgeError> {
        let (name, bytes) = read_file(&path)?;
        self.apply_one(document, Edit::ReplaceImage { page: page as usize, index: index as usize, name, bytes: Arc::new(bytes) })
    }

    /// Add content ▸ Image: an image file at `rect`, or at its natural size centred (shrunk to fit).
    pub fn add_image(&self, document: u64, page: u32, path: String, rect: Option<EditRect>) -> Result<DocumentSummary, BridgeError> {
        let (name, bytes) = read_file(&path)?;
        let rect = match rect {
            Some(r) => {
                let r = finite(r)?;
                Some(self.edit_content_with_doc(document, |d| Ok(view_to_display(page_of(d, page)?, r)))?)
            }
            None => None,
        };
        self.apply_one(document, Edit::AddImage { page: page as usize, rect, name, bytes: Arc::new(bytes) })
    }

    /// The page under an added item (the item left out), for showing it while it is retyped.
    pub fn added_content_background(&self, document: u64, page: u32, index: u32, scale: f32) -> Result<RenderedImage, BridgeError> {
        let preview = self.edit_content_with_doc(document, |d| d.added_content_preview(page as usize, index as usize).map_err(edit_error))?;
        let out = preview.render_background(scale).map_err(edit_error)?;
        Ok(rendered(page, scale, out))
    }
}

impl Engine {
    fn added_image(&self, document: u64, page: u32, index: u32) -> Result<AddedImage, BridgeError> {
        match self.added_item(document, page, index)? {
            AddedContent::Image(img) => Ok(img),
            AddedContent::Text(_) => Err(edit_error("that item is not an image")),
        }
    }
}

// MARK: - Existing paragraphs (Edit text & images)

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct TextBlockInfo {
    pub index: u32,
    pub rect: EditRect,
    /// The text for the inline editor (a newline only between visual rows).
    pub text: String,
    /// What a width change reflows.
    pub reflow_text: String,
    /// `/BaseFont` without a subset tag.
    pub font: String,
    /// The standard family the font reads as.
    pub family: EditFontFamily,
    pub size: f64,
    pub bold: bool,
    pub italic: bool,
    pub color: EditColor,
    pub rotation: f64,
    pub rows: u32,
    /// OCR text drawn invisibly over a scan.
    pub invisible: bool,
}

/// A font already on a page (resource name and face), for Format text's font list.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct EditSourceFont {
    pub resource: String,
    pub face: String,
}

/// A standard family picked for a paragraph, with its weight and slant.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct EditFamilyChoice {
    pub family: EditFontFamily,
    pub bold: bool,
    pub italic: bool,
}

/// Format text changes for a paragraph: `None` keeps the paragraph's own.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct BlockFormat {
    pub resource: Option<String>,
    pub family: Option<EditFamilyChoice>,
    pub size: Option<f64>,
    pub color: Option<EditColor>,
    pub align: Option<EditTextAlign>,
    pub aligns: Vec<Option<EditTextAlign>>,
    pub underline: Option<bool>,
    pub line_spacing: Option<f64>,
    pub char_spacing: Option<f64>,
    pub scale: Option<f64>,
    /// Apply the font, size, colour and spacing to this selection only (UTF-16 offsets).
    pub range_start: Option<u32>,
    pub range_end: Option<u32>,
    /// Move the paragraph by this much (view points).
    pub move_x: Option<f64>,
    pub move_y: Option<f64>,
    /// Rewrap to this width (view points).
    pub width: Option<f64>,
}

#[uniffi::export]
pub fn plain_block_format() -> BlockFormat {
    BlockFormat {
        resource: None,
        family: None,
        size: None,
        color: None,
        align: None,
        aligns: Vec::new(),
        underline: None,
        line_spacing: None,
        char_spacing: None,
        scale: None,
        range_start: None,
        range_end: None,
        move_x: None,
        move_y: None,
        width: None,
    }
}

fn family_of(base: &str) -> FontFamily {
    let lower = base.to_ascii_lowercase();
    if lower.contains("times") || lower.contains("roman") || lower.contains("serif") && !lower.contains("sans") {
        FontFamily::Times
    } else if lower.contains("courier") || lower.contains("mono") {
        FontFamily::Courier
    } else {
        FontFamily::Helvetica
    }
}

fn block_style(d: &Document, page: u32, text: &str, f: &BlockFormat) -> Result<BlockStyle, BridgeError> {
    let scalar = |v: Option<f64>| v.filter(|x| x.is_finite());
    let mut style = BlockStyle {
        resource: f.resource.clone(),
        family: f.family.map(|c| (c.family.engine(), c.bold, c.italic)),
        size: scalar(f.size).map(|s| s.clamp(1.0, 1000.0)),
        color: f.color.map(EditColor::array),
        align: f.align.map(EditTextAlign::engine),
        aligns: aligns_in(&f.aligns),
        underline: f.underline,
        line_spacing: scalar(f.line_spacing).filter(|v| *v > 0.0),
        char_spacing: scalar(f.char_spacing),
        scale: scalar(f.scale),
        ..BlockStyle::default()
    };
    if let (Some(dx), Some(dy)) = (scalar(f.move_x), scalar(f.move_y))
        && (dx != 0.0 || dy != 0.0)
    {
        style.offset = Some(d.object_move_offset(page as usize, [dx, dy]).map_err(edit_error)?);
    }
    if let Some(w) = scalar(f.width).filter(|w| *w > 0.0) {
        let v = d.object_move_offset(page as usize, [w, 0.0]).map_err(edit_error)?;
        style.width = Some(v[0].hypot(v[1]));
    }
    if let (Some(a), Some(b)) = (f.range_start, f.range_end) {
        let range = utf16_range(text, a, b);
        let any = style.family.is_some()
            || style.resource.is_some()
            || style.size.is_some()
            || style.color.is_some()
            || style.underline.is_some()
            || style.char_spacing.is_some()
            || style.scale.is_some();
        if !range.is_empty() && any {
            style.ranges.push(RangeStyle {
                range,
                family: style.family.take(),
                resource: style.resource.take(),
                size: style.size.take(),
                color: style.color.take(),
                underline: style.underline.take(),
                char_spacing: style.char_spacing.take(),
                scale: style.scale.take(),
            });
        }
    }
    Ok(style)
}

/// An openly licensed font installed on this Mac (Format text ▸ Installed fonts…).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct InstalledTextFont {
    pub path: String,
    pub family: String,
    pub face: String,
}

/// The fonts in the system and user font folders a paragraph can be set in. Reads font files:
/// call it off the main thread.
#[uniffi::export]
pub fn installed_text_fonts() -> Vec<InstalledTextFont> {
    let roots = pdfcraft_engine::text_fonts::installed_directories();
    pdfcraft_engine::text_fonts::discover(&roots)
        .into_iter()
        .map(|f| InstalledTextFont { path: f.path.to_string_lossy().into_owned(), family: f.family, face: f.face })
        .collect()
}

#[uniffi::export]
impl Engine {
    /// The paragraphs on `page` (Edit text & images).
    pub fn text_blocks(&self, document: u64, page: u32) -> Result<Vec<TextBlockInfo>, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            let p = page_of(d, page)?;
            Ok(d.text_blocks(page as usize)
                .into_iter()
                .enumerate()
                .map(|(i, b)| {
                    let font = pdfcraft_engine::strip_subset_tag(&b.base_font).to_owned();
                    TextBlockInfo {
                        index: u32::try_from(i).unwrap_or(u32::MAX),
                        rect: user_to_view(p, b.rect),
                        text: b.editor_text.clone(),
                        reflow_text: b.reflow_text.clone(),
                        family: EditFontFamily::from(family_of(&font)),
                        font,
                        size: b.size,
                        bold: b.bold,
                        italic: b.italic,
                        color: EditColor::from(b.color),
                        rotation: b.rotation,
                        rows: u32::try_from(b.rows.len()).unwrap_or(u32::MAX),
                        invisible: b.invisible,
                    }
                })
                .collect())
        })
    }

    /// The fonts already on `page`, for the paragraph font list (the upstream app's approved substitutes
    /// are left out, as the panel does).
    pub fn page_text_fonts(&self, document: u64, page: u32) -> Result<Vec<EditSourceFont>, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            Ok(d.text_editor_fonts(page as usize)
                .into_iter()
                .filter(|f| !f.resource.starts_with("PCApproved"))
                .map(|f| EditSourceFont { resource: f.resource, face: f.face })
                .collect())
        })
    }

    /// Replace paragraph `block` with `text`, with Format text's changes (one undo step). Empty
    /// text deletes the paragraph.
    pub fn edit_text_block(&self, document: u64, page: u32, block: u32, text: String, format: BlockFormat) -> Result<DocumentSummary, BridgeError> {
        let style = self.edit_content_with_doc(document, |d| block_style(d, page, &text, &format))?;
        self.apply_one(document, Edit::EditTextBlock { page: page as usize, block: block as usize, text, style })
    }

    /// Register a font file for a paragraph (Format text ▸ Load font…).
    pub fn register_text_font(&self, document: u64, page: u32, path: String) -> Result<DocumentSummary, BridgeError> {
        let (_, bytes) = read_file(&path)?;
        self.apply_one(document, Edit::RegisterTextFont { page: page as usize, bytes: Arc::new(bytes) })
    }

    /// The page with paragraph `block` taken away, for showing it while it is edited.
    pub fn text_edit_background(&self, document: u64, page: u32, block: u32, scale: f32) -> Result<RenderedImage, BridgeError> {
        let preview = self.edit_content_with_doc(document, |d| d.text_edit_preview(page as usize, block as usize).map_err(edit_error))?;
        let out = preview.render_background(scale).map_err(edit_error)?;
        Ok(rendered(page, scale, out))
    }
}

// MARK: - Existing images

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PageImageInfo {
    pub index: u32,
    pub rect: EditRect,
    /// Grouped Form artwork, edited as a whole.
    pub is_form: bool,
    pub width: u32,
    pub height: u32,
    pub has_crop: bool,
    /// The whole picture, crop included (what Crop can widen the box back to).
    pub frame: EditRect,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum EditArrange {
    BringToFront,
    SendToBack,
    BringForward,
    SendBackward,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum PageImageChange {
    /// Move and resize to this box.
    MoveTo { rect: EditRect },
    /// Quarter turns clockwise.
    Rotate { quarter_turns: i32 },
    /// Degrees clockwise.
    RotateBy { degrees: f64 },
    Flip { horizontal: bool },
    /// Show only this box of it.
    Crop { rect: EditRect },
    RemoveCrop,
    Delete,
    Arrange { order: EditArrange },
    Replace { path: String },
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct EditImageFile {
    pub extension: String,
    pub bytes: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct EditRgbaImage {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

#[uniffi::export]
impl Engine {
    pub fn page_image_list(&self, document: u64, page: u32) -> Result<Vec<PageImageInfo>, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            let p = page_of(d, page)?;
            Ok(d.page_images(page as usize)
                .into_iter()
                .enumerate()
                .map(|(i, img)| PageImageInfo {
                    index: u32::try_from(i).unwrap_or(u32::MAX),
                    rect: user_to_view(p, img.visible_rect.unwrap_or(img.rect)),
                    is_form: img.is_form,
                    width: img.width,
                    height: img.height,
                    has_crop: img.has_editor_crop(),
                    frame: user_to_view(p, img.rect),
                })
                .collect())
        })
    }

    pub fn edit_page_image(&self, document: u64, page: u32, index: u32, change: PageImageChange) -> Result<DocumentSummary, BridgeError> {
        let change = match change {
            PageImageChange::MoveTo { rect } => {
                let rect = finite(rect)?;
                ImageEdit::Move(self.edit_content_with_doc(document, |d| Ok(view_to_user(page_of(d, page)?, rect)))?)
            }
            PageImageChange::Rotate { quarter_turns } => ImageEdit::Rotate(quarter_turns),
            PageImageChange::RotateBy { degrees } if degrees.is_finite() => ImageEdit::RotateBy(degrees),
            PageImageChange::RotateBy { .. } => return Err(edit_error("the angle must be finite")),
            // Named for the direction the picture moves on screen: on a page turned a quarter,
            // that is the other user-space axis.
            PageImageChange::Flip { horizontal } => {
                let turned = self.edit_content_with_doc(document, |d| Ok(page_of(d, page)?.rotation % 180 == 90))?;
                ImageEdit::Flip { horizontal: horizontal ^ turned }
            }
            PageImageChange::Crop { rect } => {
                let rect = finite(rect)?;
                ImageEdit::Crop(self.edit_content_with_doc(document, |d| Ok(view_to_user(page_of(d, page)?, rect)))?)
            }
            PageImageChange::RemoveCrop => ImageEdit::RemoveCrop,
            PageImageChange::Delete => ImageEdit::Delete,
            PageImageChange::Arrange { order } => ImageEdit::Arrange(match order {
                EditArrange::BringToFront => ArrangeOrder::BringToFront,
                EditArrange::SendToBack => ArrangeOrder::SendToBack,
                EditArrange::BringForward => ArrangeOrder::BringForward,
                EditArrange::SendBackward => ArrangeOrder::SendBackward,
            }),
            PageImageChange::Replace { path } => {
                let (name, bytes) = read_file(&path)?;
                ImageEdit::Replace { name, bytes: Arc::new(bytes) }
            }
        };
        self.apply_one(document, Edit::EditPageImage { page: page as usize, index: index as usize, change })
    }

    /// Redact Image: a redaction mark (black fill, red outline) over the whole picture, applied
    /// later from Redact a PDF.
    pub fn redact_page_image(&self, document: u64, page: u32, index: u32, author: String) -> Result<DocumentSummary, BridgeError> {
        let rect = self.edit_content_with_doc(document, |d| {
            let img = d.page_images(page as usize).into_iter().nth(index as usize).ok_or_else(|| edit_error("that image is no longer on the page"))?;
            Ok(img.visible_rect.unwrap_or(img.rect))
        })?;
        let shape = pdfcraft_engine::Shape::Redact { quads: vec![pdfcraft_engine::rect_quad(rect)], overlay: String::new(), look: Default::default() };
        let mut style = pdfcraft_engine::Style::default_for(&shape);
        style.fill = Some([0.0, 0.0, 0.0]);
        style.color = [0.89, 0.13, 0.13];
        style.opacity = 1.0;
        self.apply_one(document, Edit::AddAnnotation(pdfcraft_engine::NewAnnotation { page: page as usize, shape, style, contents: String::new(), author }))
    }

    /// Save Image As: the image as a file (its extension and bytes).
    pub fn page_image_for_saving(&self, document: u64, page: u32, index: u32) -> Result<EditImageFile, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            let (ext, bytes) = d.page_image_file(page as usize, index as usize).map_err(edit_error)?;
            Ok(EditImageFile { extension: ext.to_owned(), bytes })
        })
    }

    /// Copy Image: the decoded pixels (straight RGBA8).
    pub fn page_image_pixels(&self, document: u64, page: u32, index: u32) -> Result<EditRgbaImage, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            let (width, height, rgba) = d.page_image_rgba(page as usize, index as usize).map_err(edit_error)?;
            Ok(EditRgbaImage { width, height, rgba })
        })
    }
}

// MARK: - Mixed object selection

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum EditableKind {
    Added,
    Text,
    Image,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Record)]
pub struct EditObjectRef {
    pub kind: EditableKind,
    pub index: u32,
}

impl EditObjectRef {
    fn engine(self) -> ObjectTarget {
        let kind = match self.kind {
            EditableKind::Added => ObjectKind::Added,
            EditableKind::Text => ObjectKind::Text,
            EditableKind::Image => ObjectKind::Image,
        };
        ObjectTarget { kind, index: self.index as usize }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct EditableObjectInfo {
    pub object: EditObjectRef,
    pub rect: EditRect,
    pub content_type: String,
    pub text: Option<String>,
}

/// The most objects that move together.
#[uniffi::export]
pub fn max_move_objects() -> u32 {
    u32::try_from(MAX_MOVE_OBJECTS).unwrap_or(u32::MAX)
}

#[uniffi::export]
impl Engine {
    /// Every item Edit a PDF can select on `page`: added items, paragraphs and images.
    pub fn editable_objects(&self, document: u64, page: u32) -> Result<Vec<EditableObjectInfo>, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            let p = page_of(d, page)?;
            let list = d.editable_objects(page as usize).map_err(edit_error)?;
            Ok(list
                .into_iter()
                .map(|o| {
                    let kind = match o.target.kind {
                        ObjectKind::Added => EditableKind::Added,
                        ObjectKind::Text => EditableKind::Text,
                        ObjectKind::Image => EditableKind::Image,
                    };
                    EditableObjectInfo {
                        object: EditObjectRef { kind, index: u32::try_from(o.target.index).unwrap_or(u32::MAX) },
                        rect: user_to_view(p, o.rect),
                        content_type: o.content_type.to_owned(),
                        text: o.text,
                    }
                })
                .collect())
        })
    }

    /// Move several objects together by (dx, dy) view points (one undo step).
    pub fn move_objects(&self, document: u64, page: u32, objects: Vec<EditObjectRef>, dx: f64, dy: f64) -> Result<DocumentSummary, BridgeError> {
        if objects.len() > MAX_MOVE_OBJECTS {
            return Err(edit_error("Select at most 1000 objects at a time."));
        }
        if objects.is_empty() {
            return self.summary_of(document);
        }
        let offset = self.edit_content_with_doc(document, |d| d.object_move_offset(page as usize, [dx, dy]).map_err(edit_error))?;
        let objects = objects.into_iter().map(EditObjectRef::engine).collect();
        self.apply_one(document, Edit::MoveObjects { page: page as usize, objects, offset })
    }

    /// Delete several objects (one undo step, "Delete content").
    pub fn delete_objects(&self, document: u64, page: u32, objects: Vec<EditObjectRef>) -> Result<DocumentSummary, BridgeError> {
        let page = page as usize;
        let mut targets: Vec<ObjectTarget> = objects.into_iter().map(EditObjectRef::engine).collect();
        // Later indexes first within each inventory, added content last, so earlier deletions
        // don't shift the ones still to come.
        targets.sort_by_key(|t| (t.kind == ObjectKind::Added, std::cmp::Reverse(t.index)));
        targets.dedup();
        let mut edits: Vec<Edit> = targets
            .into_iter()
            .map(|t| match t.kind {
                ObjectKind::Text => Edit::EditTextBlock { page, block: t.index, text: String::new(), style: BlockStyle::default() },
                ObjectKind::Image => Edit::EditPageImage { page, index: t.index, change: ImageEdit::Delete },
                ObjectKind::Added => Edit::DeleteContent { page, index: t.index },
            })
            .collect();
        let edit = match edits.len() {
            0 => return self.summary_of(document),
            1 => edits.pop().ok_or(BridgeError::Internal)?,
            _ => Edit::Batch { label: "Delete content".into(), edits },
        };
        self.apply_one(document, edit)
    }
}

// MARK: - Links

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum LinkHighlightStyle {
    None,
    Invert,
    Outline,
    Inset,
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct EditLinkAppearance {
    pub visible: bool,
    pub color: EditColor,
    /// 1 thin, 2 medium, 3 thick.
    pub width: f64,
    pub dashed: bool,
    pub underline: bool,
    pub highlight: LinkHighlightStyle,
}

impl EditLinkAppearance {
    fn from(s: LinkStyle) -> Self {
        Self {
            visible: s.visible,
            color: EditColor::from(s.color),
            width: s.width,
            dashed: s.dashed,
            underline: s.underline,
            highlight: match s.highlight {
                LinkHighlight::None => LinkHighlightStyle::None,
                LinkHighlight::Invert => LinkHighlightStyle::Invert,
                LinkHighlight::Outline => LinkHighlightStyle::Outline,
                LinkHighlight::Inset => LinkHighlightStyle::Inset,
            },
        }
    }
    fn engine(self) -> LinkStyle {
        LinkStyle {
            visible: self.visible,
            color: self.color.array(),
            width: if self.width.is_finite() { self.width.clamp(1.0, 3.0) } else { 1.0 },
            dashed: self.dashed,
            underline: self.underline,
            highlight: match self.highlight {
                LinkHighlightStyle::None => LinkHighlight::None,
                LinkHighlightStyle::Invert => LinkHighlight::Invert,
                LinkHighlightStyle::Outline => LinkHighlight::Outline,
                LinkHighlightStyle::Inset => LinkHighlight::Inset,
            },
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum EditLinkTarget {
    /// A page of this document (0-based).
    Page { page: u32 },
    Web { url: String },
    /// An action Link Properties doesn't edit (kept as it is).
    Other { description: String },
}

impl EditLinkTarget {
    fn engine(self) -> Result<LinkAction, BridgeError> {
        match self {
            Self::Page { page } => Ok(LinkAction::Page(page as usize)),
            Self::Web { url } => {
                let url = url.trim().to_owned();
                if url.len() <= 3 || url == "https://" {
                    return Err(edit_error("Type the web address."));
                }
                Ok(LinkAction::Uri(url))
            }
            Self::Other { .. } => Err(edit_error("that action can't be set here")),
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct EditLinkInfo {
    pub page: u32,
    /// Index in the page's `/Annots`.
    pub index: u32,
    pub rect: EditRect,
    pub target: EditLinkTarget,
    pub appearance: EditLinkAppearance,
}

/// What Create links from URLs or Remove all links did.
#[derive(Clone, Debug, uniffi::Record)]
pub struct LinkBatchResult {
    pub count: u32,
    pub summary: DocumentSummary,
}

/// Acrobat's defaults for a new link: invisible, blue, thin, Invert.
#[uniffi::export]
pub fn default_edit_link_appearance() -> EditLinkAppearance {
    EditLinkAppearance::from(LinkStyle::default())
}

#[uniffi::export]
impl Engine {
    /// The links on `page`, in `/Annots` order (the last is drawn on top).
    pub fn edit_page_links(&self, document: u64, page: u32) -> Result<Vec<EditLinkInfo>, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            let p = page_of(d, page)?;
            Ok(d.links()
                .iter()
                .filter(|l| l.page == page as usize)
                .map(|l| EditLinkInfo {
                    page,
                    index: u32::try_from(l.index).unwrap_or(u32::MAX),
                    rect: user_to_view(p, l.rect),
                    target: match &l.action {
                        LinkAction::Page(n) => EditLinkTarget::Page { page: u32::try_from(*n).unwrap_or(u32::MAX) },
                        LinkAction::Uri(u) => EditLinkTarget::Web { url: u.clone() },
                        LinkAction::Other(s) => EditLinkTarget::Other { description: s.clone() },
                    },
                    appearance: EditLinkAppearance::from(l.style),
                })
                .collect())
        })
    }

    /// Create Link: a new link over `rect`.
    pub fn add_link(&self, document: u64, page: u32, rect: EditRect, target: EditLinkTarget, appearance: EditLinkAppearance) -> Result<DocumentSummary, BridgeError> {
        let rect = finite(rect)?;
        let r = self.edit_content_with_doc(document, |d| Ok(view_to_user(page_of(d, page)?, rect)))?;
        self.apply_one(document, Edit::AddLink { page: page as usize, rect: r, action: target.engine()?, style: appearance.engine() })
    }

    /// Link Properties: a new action (`None` keeps the existing one) and appearance.
    pub fn set_link(
        &self,
        document: u64,
        page: u32,
        index: u32,
        target: Option<EditLinkTarget>,
        appearance: EditLinkAppearance,
    ) -> Result<DocumentSummary, BridgeError> {
        let action = target.map(EditLinkTarget::engine).transpose()?;
        self.apply_one(document, Edit::SetLink { page: page as usize, index: index as usize, rect: None, action, style: Some(appearance.engine()) })
    }

    pub fn delete_link(&self, document: u64, page: u32, index: u32) -> Result<DocumentSummary, BridgeError> {
        self.apply_one(document, Edit::DeleteLink { page: page as usize, index: index as usize })
    }

    /// Create links from URLs: links over every unlinked web address in the text.
    pub fn create_links_from_urls(&self, document: u64) -> Result<LinkBatchResult, BridgeError> {
        let found = self.lock()?.find_urls(doc(document));
        let count = u32::try_from(found.len()).unwrap_or(u32::MAX);
        if count > 0 {
            self.lock()?.apply(doc(document), Edit::AddLinks { links: found, style: LinkStyle::default() })?;
        }
        Ok(LinkBatchResult { count, summary: self.summary_of(document)? })
    }

    /// Remove all links in the document.
    pub fn remove_all_links(&self, document: u64) -> Result<LinkBatchResult, BridgeError> {
        let count = self.edit_content_with_doc(document, |d| Ok(u32::try_from(d.links().len()).unwrap_or(u32::MAX)))?;
        if count > 0 {
            self.lock()?.apply(doc(document), Edit::RemoveLinks { pages: None })?;
        }
        Ok(LinkBatchResult { count, summary: self.summary_of(document)? })
    }

    /// Edit ▸ Attach a file: a document-level attachment.
    pub fn attach_document_file(&self, document: u64, path: String) -> Result<DocumentSummary, BridgeError> {
        let (name, bytes) = read_file(&path)?;
        let mime = pdfcraft_engine::mime_for_name(&name).map(str::to_owned);
        self.apply_one(document, Edit::AddAttachment { name, bytes, description: None, mime })
    }
}

// MARK: - Header & footer, watermark, background, Bates

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PageMarkKind {
    HeaderFooter,
    Watermark,
    Background,
}

impl PageMarkKind {
    fn engine(self) -> MarkKind {
        match self {
            Self::HeaderFooter => MarkKind::HeaderFooter,
            Self::Watermark => MarkKind::Watermark,
            Self::Background => MarkKind::Background,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct HeaderFooterSettings {
    /// Left, centre and right header text, then left, centre and right footer text.
    pub text: Vec<String>,
    pub font: EditFontFamily,
    pub font_size: f64,
    pub color: EditColor,
    pub underline: bool,
    /// Top, bottom, left, right, in points.
    pub margins: Vec<f64>,
    pub start_number: u32,
    pub shrink: bool,
}

impl HeaderFooterSettings {
    fn engine(&self) -> HeaderFooter {
        let mut text: [String; 6] = Default::default();
        for (slot, t) in text.iter_mut().zip(&self.text) {
            slot.clone_from(t);
        }
        let mut margins = [36.0, 36.0, 72.0, 72.0];
        for (slot, m) in margins.iter_mut().zip(&self.margins) {
            if m.is_finite() {
                *slot = m.clamp(0.0, 720.0);
            }
        }
        HeaderFooter {
            text,
            font: self.font.engine(),
            font_size: if self.font_size.is_finite() { self.font_size.clamp(4.0, 72.0) } else { 8.0 },
            color: self.color.array(),
            underline: self.underline,
            margins,
            start_number: self.start_number.clamp(1, 999_999),
            shrink: self.shrink,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct WatermarkSettings {
    pub text: String,
    /// Pictures: size relative to the page (1.0 fits it).
    pub scale: f64,
    /// 0 fits the text to the page.
    pub font_size: f64,
    pub color: EditColor,
    pub opacity: f64,
    /// Degrees counter-clockwise.
    pub rotation: f64,
    pub behind: bool,
    pub offset_x: f64,
    pub offset_y: f64,
}

impl WatermarkSettings {
    fn engine(&self) -> Watermark {
        let f = |v: f64, lo: f64, hi: f64, d: f64| if v.is_finite() { v.clamp(lo, hi) } else { d };
        Watermark {
            text: self.text.clone(),
            source: None,
            scale: f(self.scale, 0.01, 10.0, 0.5),
            font_size: f(self.font_size, 0.0, 300.0, 0.0),
            color: self.color.array(),
            opacity: f(self.opacity, 0.0, 1.0, 0.5),
            rotation: f(self.rotation, -180.0, 180.0, 45.0),
            behind: self.behind,
            offset: [f(self.offset_x, -20_000.0, 20_000.0, 0.0), f(self.offset_y, -20_000.0, 20_000.0, 0.0)],
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct BackgroundSettings {
    pub color: EditColor,
    pub opacity: f64,
    pub scale: f64,
    pub replace_backdrop: bool,
}

/// Source ▸ File: an image, or `page` (0-based) of a PDF.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MarkFileSource {
    pub path: String,
    pub page: u32,
}

impl MarkFileSource {
    fn engine(&self) -> Result<MarkFile, BridgeError> {
        let (name, bytes) = read_file(&self.path)?;
        Ok(MarkFile { name, bytes: Arc::new(bytes), page: self.page as usize })
    }
}

/// What a page paints behind its content that would hide a background.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PageBackdrop {
    None,
    /// An opaque white fill: replaceable.
    Fill,
    /// A picture covering the page (a scan).
    Image,
}

#[uniffi::export]
pub fn default_header_footer() -> HeaderFooterSettings {
    let d = HeaderFooter::default();
    HeaderFooterSettings {
        text: d.text.to_vec(),
        font: EditFontFamily::from(d.font),
        font_size: d.font_size,
        color: EditColor::from(d.color),
        underline: d.underline,
        margins: d.margins.to_vec(),
        start_number: d.start_number,
        shrink: d.shrink,
    }
}

#[uniffi::export]
pub fn default_watermark() -> WatermarkSettings {
    let d = Watermark::default();
    WatermarkSettings {
        text: d.text,
        scale: d.scale,
        font_size: d.font_size,
        color: EditColor::from(d.color),
        opacity: d.opacity,
        rotation: d.rotation,
        behind: d.behind,
        offset_x: d.offset[0],
        offset_y: d.offset[1],
    }
}

#[uniffi::export]
pub fn default_background() -> BackgroundSettings {
    let d = pdfcraft_engine::Background::default();
    BackgroundSettings { color: EditColor::from(d.color), opacity: d.opacity, scale: d.scale, replace_backdrop: d.replace_backdrop }
}

/// The first character of the header and footer text the standard fonts can't draw.
#[uniffi::export]
pub fn header_footer_undrawable(settings: HeaderFooterSettings) -> Option<String> {
    settings.engine().first_undrawable().map(String::from)
}

/// The first character of a text watermark the standard fonts can't draw.
#[uniffi::export]
pub fn watermark_undrawable(settings: WatermarkSettings) -> Option<String> {
    settings.engine().first_undrawable().map(String::from)
}

#[uniffi::export]
impl Engine {
    /// The kinds of page marks the document has (for Update and Remove).
    pub fn page_marks(&self, document: u64) -> Result<Vec<PageMarkKind>, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            Ok(d.marks()
                .iter()
                .map(|k| match k {
                    MarkKind::HeaderFooter => PageMarkKind::HeaderFooter,
                    MarkKind::Watermark => PageMarkKind::Watermark,
                    MarkKind::Background => PageMarkKind::Background,
                })
                .collect())
        })
    }

    /// Add (or with `replace`, update) a header and footer on `pages` (0-based).
    pub fn add_header_footer(&self, document: u64, pages: Vec<u32>, settings: HeaderFooterSettings, replace: bool) -> Result<DocumentSummary, BridgeError> {
        let pages = pages.into_iter().map(|p| p as usize).collect();
        self.apply_one(document, Edit::AddHeaderFooter { pages, settings: settings.engine(), replace })
    }

    pub fn add_watermark(
        &self,
        document: u64,
        pages: Vec<u32>,
        settings: WatermarkSettings,
        replace: bool,
        file: Option<MarkFileSource>,
    ) -> Result<DocumentSummary, BridgeError> {
        let pages = pages.into_iter().map(|p| p as usize).collect();
        let file = file.as_ref().map(MarkFileSource::engine).transpose()?;
        self.apply_one(document, Edit::AddWatermark { pages, settings: settings.engine(), replace, file })
    }

    pub fn add_background(
        &self,
        document: u64,
        pages: Vec<u32>,
        settings: BackgroundSettings,
        replace: bool,
        file: Option<MarkFileSource>,
    ) -> Result<DocumentSummary, BridgeError> {
        let pages = pages.into_iter().map(|p| p as usize).collect();
        let file = file.as_ref().map(MarkFileSource::engine).transpose()?;
        let f = |v: f64, lo: f64, hi: f64, d: f64| if v.is_finite() { v.clamp(lo, hi) } else { d };
        let bg = pdfcraft_engine::Background {
            color: settings.color.array(),
            opacity: f(settings.opacity, 0.0, 1.0, 1.0),
            source: None,
            scale: f(settings.scale, 0.01, 10.0, 1.0),
            replace_backdrop: settings.replace_backdrop,
        };
        self.apply_one(document, Edit::AddBackground { pages, settings: bg, replace, file })
    }

    /// Remove every mark of a kind from every page.
    pub fn remove_marks(&self, document: u64, kind: PageMarkKind) -> Result<DocumentSummary, BridgeError> {
        self.apply_one(document, Edit::RemoveMarks { kind: kind.engine() })
    }

    /// The backdrop each of `pages` paints itself (Add Background's check).
    pub fn page_backdrops(&self, document: u64, pages: Vec<u32>) -> Result<Vec<PageBackdrop>, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            let pages: Vec<usize> = pages.into_iter().map(|p| p as usize).collect();
            Ok(d.page_backdrops(&pages)
                .into_iter()
                .map(|b| match b {
                    None => PageBackdrop::None,
                    Some(Backdrop::Fill) => PageBackdrop::Fill,
                    Some(Backdrop::Image) => PageBackdrop::Image,
                })
                .collect())
        })
    }

    /// Update's preview: `page` drawn without the marks of `kind` (none when the document has
    /// no such marks).
    pub fn render_without_marks(&self, document: u64, kind: PageMarkKind, page: u32, scale: f32) -> Result<Option<RenderedImage>, BridgeError> {
        let pages = self.edit_content_with_doc(document, |d| d.without_marks(kind.engine()).map_err(edit_error))?;
        let Some(mut pages) = pages else { return Ok(None) };
        let out = pages.render_page(page as usize, scale).map_err(edit_error)?;
        Ok(Some(rendered(page, scale, out)))
    }
}

// MARK: - Format text for a selection in a paragraph

/// What the text selected in an open paragraph is formatted with (upstream
/// `SelectionFormatting`): `None` where the selected runs differ ("Mixed").
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ParagraphSelectionLook {
    /// The face Format text names (a page font's face, a standard family, or the font's name).
    pub font: Option<String>,
    pub size: Option<f64>,
    pub family: Option<EditFontFamily>,
    pub bold: Option<bool>,
    pub italic: Option<bool>,
    pub color: Option<EditColor>,
}

/// The standard family a source font's name reads as, with weight and slant (upstream
/// `source_look`).
fn source_look(base_font: &str, bold: bool, italic: bool) -> (FontFamily, bool, bool) {
    let name = base_font.to_ascii_lowercase();
    let family = if ["courier", "mono", "consolas", "menlo", "monaco", "lucida console"].iter().any(|s| name.contains(s)) {
        FontFamily::Courier
    } else if !name.contains("sans") && ["times", "serif", "roman", "cambria", "georgia", "palatino", "garamond"].iter().any(|s| name.contains(s)) {
        FontFamily::Times
    } else {
        FontFamily::Helvetica
    };
    (
        family,
        bold || ["bold", "black", "heavy", "semibold", "demi"].iter().any(|s| name.contains(s)),
        italic || ["italic", "oblique", "slanted"].iter().any(|s| name.contains(s)),
    )
}

#[uniffi::export]
impl Engine {
    /// Format text for paragraph `block` being retyped as `text`, with UTF-16 `start..end`
    /// selected (nothing selected: the whole paragraph): each attribute its runs share.
    pub fn paragraph_selection_look(&self, document: u64, page: u32, block: u32, text: String, start: u32, end: u32) -> Result<ParagraphSelectionLook, BridgeError> {
        self.edit_content_with_doc(document, |d| {
            let blocks = d.text_blocks(page as usize);
            let b = blocks.get(block as usize).ok_or_else(|| edit_error("that paragraph is no longer on the page"))?;
            let lines = d.text_lines(page as usize);
            let sources: Vec<(String, String)> = d.text_editor_fonts(page as usize).into_iter().map(|f| (f.resource, f.face)).collect();
            let range = utf16_to_byte(&text, start.min(end))..utf16_to_byte(&text, start.max(end));
            let spans = b.edited_spans(&text);
            let chosen: Vec<&pdfcraft_engine::TextLine> = spans
                .iter()
                .filter(|(span, _)| range.start >= range.end || (span.start < range.end && span.end > range.start))
                .filter_map(|(_, i)| lines.get(*i))
                .collect();
            let Some(first) = chosen.first().copied() else {
                return Ok(ParagraphSelectionLook {
                    font: Some(pdfcraft_engine::strip_subset_tag(&b.base_font).to_owned()),
                    size: Some((b.size * 10.0).round() / 10.0),
                    family: Some(EditFontFamily::from(family_of(&b.base_font))),
                    bold: Some(b.bold),
                    italic: Some(b.italic),
                    color: Some(EditColor::from(b.color)),
                });
            };
            let face = |l: &pdfcraft_engine::TextLine| -> String {
                if let Some((_, face)) = sources.iter().find(|(res, _)| res == &l.font) {
                    return face.clone();
                }
                let name = pdfcraft_engine::strip_subset_tag(&l.base_font);
                if let Some((_, face)) = sources.iter().find(|(_, face)| face.as_str() == name) {
                    return face.clone();
                }
                let lower = name.to_ascii_lowercase();
                if ["times", "serif", "roman", "courier", "helvetica", "arial"].iter().any(|s| lower.contains(s)) {
                    return match source_look(name, l.bold, l.italic).0 {
                        FontFamily::Times => "Times",
                        FontFamily::Courier => "Courier",
                        FontFamily::Helvetica => "Helvetica",
                    }
                    .to_owned();
                }
                name.to_owned()
            };
            let all = |same: &dyn Fn(&pdfcraft_engine::TextLine) -> bool| chosen.iter().skip(1).all(|l| same(l));
            let first_face = face(first);
            let size = (first.size * 10.0).round() / 10.0;
            let look = source_look(&first.base_font, first.bold, first.italic);
            Ok(ParagraphSelectionLook {
                font: all(&|l| face(l) == first_face).then(|| first_face.clone()),
                size: all(&|l| ((l.size * 10.0).round() / 10.0 - size).abs() < 0.05).then_some(size),
                family: all(&|l| source_look(&l.base_font, l.bold, l.italic).0 == look.0).then(|| EditFontFamily::from(look.0)),
                bold: all(&|l| l.bold == first.bold).then_some(first.bold),
                italic: all(&|l| l.italic == first.italic).then_some(first.italic),
                color: all(&|l| l.color == first.color).then(|| EditColor::from(first.color)),
            })
        })
    }
}

// MARK: - Drag previews, the content clipboard, and redaction with the user's look

/// Added content copied with Edit ▸ Copy or Cut, for Edit ▸ Paste in any open document: the
/// item as it was, and an image's picture as a file (upstream `Edit::PasteContent`).
struct ContentClip {
    content: AddedContent,
    file: Option<(String, Arc<Vec<u8>>)>,
}

fn content_clip() -> &'static std::sync::Mutex<Option<ContentClip>> {
    static CLIP: std::sync::OnceLock<std::sync::Mutex<Option<ContentClip>>> = std::sync::OnceLock::new();
    CLIP.get_or_init(|| std::sync::Mutex::new(None))
}

/// Whether added content has been copied (Edit ▸ Paste can place it).
#[uniffi::export]
pub fn has_copied_content() -> bool {
    content_clip().lock().map(|c| c.is_some()).unwrap_or(false)
}

/// Forget copied added content (another kind of copy replaced it on the pasteboard).
#[uniffi::export]
pub fn forget_copied_content() {
    if let Ok(mut c) = content_clip().lock() {
        *c = None;
    }
}

#[uniffi::export]
impl Engine {
    /// The added item alone on a transparent page: the pixels that follow the pointer while it is
    /// dragged (upstream `added_content_alone`).
    pub fn added_content_alone(&self, document: u64, page: u32, index: u32, scale: f32) -> Result<RenderedImage, BridgeError> {
        let preview = self.edit_content_with_doc(document, |d| d.added_content_alone(page as usize, index as usize).map_err(edit_error))?;
        let out = preview.render_background(scale).map_err(edit_error)?;
        Ok(rendered(page, scale, out))
    }

    /// Edit ▸ Copy of an added item: kept for Edit ▸ Paste. Refused when the document doesn't
    /// allow copying.
    pub fn copy_added(&self, document: u64, page: u32, index: u32) -> Result<(), BridgeError> {
        let content = self.added_item(document, page, index)?;
        let file = self.edit_content_with_doc(document, |d| {
            d.check_copying()?;
            match &content {
                AddedContent::Text(_) => Ok(None),
                AddedContent::Image(_) => {
                    let (ext, bytes) = d.added_image_file(page as usize, index as usize).map_err(edit_error)?;
                    Ok(Some((format!("Pasted image.{ext}"), Arc::new(bytes))))
                }
            }
        })?;
        let mut clip = content_clip().lock().map_err(|_| edit_error("the clipboard is unavailable"))?;
        *clip = Some(ContentClip { content, file });
        Ok(())
    }

    /// Edit ▸ Paste of copied added content onto `page`: where it was, stepped down and to the
    /// right past copies already there. The pasted item is the page's last added item.
    pub fn paste_added(&self, document: u64, page: u32) -> Result<DocumentSummary, BridgeError> {
        let (content, file) = {
            let clip = content_clip().lock().map_err(|_| edit_error("the clipboard is unavailable"))?;
            let c = clip.as_ref().ok_or_else(|| edit_error("nothing has been copied"))?;
            (c.content.clone(), c.file.clone())
        };
        let rect = self.edit_content_with_doc(document, |d| {
            let p = page_of(d, page)?;
            let on_page = d.added().iter().filter(|a| a.page == page as usize).map(|a| &a.content);
            Ok(pdfcraft_engine::added_paste_place(on_page, &content, [f64::from(p.width), f64::from(p.height)]))
        })?;
        self.apply_one(document, Edit::PasteContent { page: page as usize, content: content.with_rect(rect), file })
    }

    /// Redact Image with the Redaction Tool Properties: a mark over the whole picture, applied
    /// later from Redact a PDF (upstream `redact_prefs.mark`).
    pub fn redact_page_image_with(
        &self,
        document: u64,
        page: u32,
        index: u32,
        look: super::convert_protect::RedactLook,
    ) -> Result<DocumentSummary, BridgeError> {
        let rect = self.edit_content_with_doc(document, |d| {
            let img = d.page_images(page as usize).into_iter().nth(index as usize).ok_or_else(|| edit_error("that image is no longer on the page"))?;
            Ok(img.visible_rect.unwrap_or(img.rect))
        })?;
        let rgb = |v: &[f64]| match v {
            [r, g, b] => Some([*r, *g, *b].map(|c| if c.is_finite() { c.clamp(0.0, 1.0) } else { 0.0 })),
            _ => None,
        };
        let defaults = pdfcraft_engine::OverlayLook::default();
        let overlay = pdfcraft_engine::OverlayLook {
            font: match look.font.as_str() {
                "times" => pdfcraft_engine::OverlayFont::Times,
                "courier" => pdfcraft_engine::OverlayFont::Courier,
                _ => pdfcraft_engine::OverlayFont::Helvetica,
            },
            size: if look.size.is_finite() { look.size.clamp(0.0, 144.0) } else { 0.0 },
            color: rgb(&look.color).unwrap_or(defaults.color),
            align: look.align.min(2),
            repeat: look.repeat,
        };
        let shape = pdfcraft_engine::Shape::Redact { quads: vec![pdfcraft_engine::rect_quad(rect)], overlay: look.overlay.clone(), look: overlay };
        let mut style = pdfcraft_engine::Style::default_for(&shape);
        style.fill = look.fill.as_deref().and_then(rgb);
        style.color = rgb(&look.outline).unwrap_or([0.89, 0.13, 0.13]);
        style.opacity = if look.opacity.is_finite() { look.opacity.clamp(0.0, 1.0) } else { 1.0 };
        self.apply_one(
            document,
            Edit::AddAnnotation(pdfcraft_engine::NewAnnotation { page: page as usize, shape, style, contents: String::new(), author: look.author }),
        )
    }
}

#[cfg(test)]
#[path = "edit_content_tests.rs"]
mod showcase;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utf16_offsets_map_to_bytes() {
        let text = "a€😀b";
        assert_eq!(utf16_to_byte(text, 0), 0);
        assert_eq!(utf16_to_byte(text, 1), 1);
        assert_eq!(utf16_to_byte(text, 2), 4);
        assert_eq!(utf16_to_byte(text, 4), 8);
        assert_eq!(utf16_to_byte(text, 99), text.len());
        assert_eq!(byte_to_utf16(text, 8), 4);
    }

    #[test]
    fn display_and_view_round_trip() {
        let p = PageInfo { width: 600.0, height: 800.0, label: "1".into(), crop: [0.0, 0.0, 600.0, 800.0], rotation: 0 };
        let v = display_to_view(&p, [10.0, 700.0, 110.0, 780.0]);
        assert_eq!(v, EditRect { x0: 10.0, y0: 20.0, x1: 110.0, y1: 100.0 });
        assert_eq!(view_to_display(&p, v), [10.0, 700.0, 110.0, 780.0]);
    }
}
