//! Mixed raster content (MRC) for scanned pages: a page that is one picture of the whole page (a
//! colour or grey scan) is split into three layers, each stored the way that suits it.
//!
//! - **Mask:** the text and line art, at the scan's resolution (or the black-and-white target when
//!   the scan is finer), one bit a pixel, stored as the black-and-white settings store such an image
//!   (a lossless JBIG2 generic region or CCITT Group 4, the smaller).
//! - **Background:** the page with the text taken out and filled in from the paper around it, at a
//!   low resolution (two thirds of the colour target, or the target where the page has pictures),
//!   as JPEG: paper, pictures and tints, nothing sharp.
//! - **Foreground:** the colour the text is drawn in: one colour when all of it is about the same
//!   (black text), drawn through the mask as an image mask (ISO 32000-2 §8.9.6.2); otherwise a
//!   small image of the colour at about 50 ppi, with the mask as its `/Mask`
//!   (stencil masking, §8.9.6.3, where mask and image needn't have the same size).
//!
//! The scan's image object becomes a form XObject of the unit square that draws the background and
//! then the foreground, so every place that draws it draws the layers instead, under the same
//! matrix. A page qualifies when it draws one image and nothing else that shows (text in render mode
//! 3, an OCR layer, is fine), covering at least 90 % of the page, an 8-bit grey or RGB image of at
//! least 200 ppi with no masks or decode array, used nowhere but in resource dictionaries' XObjects.
//! The layers replace it only when they are smaller than the image as it is and than what the
//! colour or grey settings would make of it.
//!
//! Text is told from pictures block by block (32 pixels a side): a pixel is ink when it is at least
//! [`CONTRAST`] levels darker than the paper around it (the brightest tenth of its block and the
//! eight around it), but a block with many middle tones is a picture, and so are the blocks next to
//! it: its dark pixels stay in the background, so nothing in a photograph turns flat.

use std::collections::HashSet;

use pdfcraft_content::{Matrix, parse};
use pdfcraft_cos::{DecodeBudget, Dict, Document, ImageBudget, ObjRef, Object, Stream};

use crate::images::{components, content_bytes, decodable, jpeg, jpeg_with, page_resources, pixels, resample};
use crate::{Compression, MonoCompression, OptimizeError, Report, Settings, Stage};

/// Levels (of 255) a pixel is darker than its paper to be ink.
const CONTRAST: i32 = 64;
/// The side of a block, in pixels, that text and pictures are told apart by.
const BLOCK: usize = 32;
/// A block with more than this share of middle tones is a picture.
const PICTURE_TONES: f64 = 0.22;
/// The lowest resolution a scan has to be split (text needs it).
const MIN_PPI: f64 = 200.0;
/// The fewest pixels a side of a scan has.
const MIN_SIDE: u32 = 600;
/// How much of the page the picture has to cover.
const MIN_COVER: f64 = 0.9;
/// A foreground colour this close (each channel, of 255) to the mean everywhere is one colour.
const SOLID_SPREAD: i32 = 40;
/// Paper darker than this is a dark ground, which is left to the background.
const MIN_PAPER: i32 = 150;
/// A block more than this much ink is a picture (or light text on a dark ground).
const MAX_BLOCK_INK: f64 = 0.45;
/// A page more than this much pictures isn't split.
const MAX_PICTURES: f64 = 0.6;
/// The most the layers may differ from the scan, in levels of 255: on average over the page, and
/// in any 16 × 16 square, its mean colour.
const MAX_MEAN_ERROR: f64 = 4.0;
const MAX_SQUARE_ERROR: f64 = 24.0;
/// Past this share of the page in ink, splitting saves nothing.
const MAX_INK: f64 = 0.4;

/// Splits each scanned page of `pages` into layers. Returns the layers' images, which the image
/// pass leaves as they are.
pub(crate) fn run(
    doc: &mut Document,
    pages: &[ObjRef],
    settings: &Settings,
    report: &mut Report,
    progress: &mut dyn FnMut(Stage) -> bool,
    budget: &mut ImageBudget,
) -> Result<HashSet<u32>, OptimizeError> {
    let mut made = HashSet::new();
    let usable = xobject_only_refs(doc);
    let mut done = HashSet::new();
    for (i, &page) in pages.iter().enumerate() {
        if !progress(Stage::Scans { done: i, total: pages.len() }) {
            return Err(OptimizeError::Cancelled);
        }
        let Some((image, ppi)) = page_scan(doc, page) else { continue };
        if !usable.contains(&image) || !done.insert(image) {
            continue;
        }
        let object = doc.get(image);
        let Object::Stream(s) = &*object else { continue };
        let Some(layers) = split(doc, s, ppi, settings, budget) else { continue };
        let before = s.raw.len();
        let Some(after) = layers.store(doc, image, &mut made) else { continue };
        report.mrc_pages += 1;
        report.image_bytes_before += before;
        report.image_bytes_after += after;
    }
    Ok(made)
}

/// Images used only as values in `/XObject` resource dictionaries (directly in one, or in one that
/// is an object of its own): replaced by a form, nothing else that refers to them changes meaning.
fn xobject_only_refs(doc: &Document) -> HashSet<ObjRef> {
    fn walk(o: &Object, in_xobjects: bool, xdicts: &HashSet<ObjRef>, ok: &mut HashSet<ObjRef>, bad: &mut HashSet<ObjRef>, depth: usize) {
        if depth > 64 {
            return;
        }
        match o {
            Object::Ref(r) => {
                if in_xobjects {
                    ok.insert(*r);
                } else if !xdicts.contains(r) {
                    bad.insert(*r);
                }
            }
            Object::Array(a) => a.iter().for_each(|x| walk(x, false, xdicts, ok, bad, depth + 1)),
            Object::Dict(d) => {
                for (k, v) in d.iter() {
                    match (k.as_slice(), v) {
                        (b"XObject", Object::Dict(x)) => x.iter().for_each(|(_, v)| walk(v, true, xdicts, ok, bad, depth + 1)),
                        _ => walk(v, false, xdicts, ok, bad, depth + 1),
                    }
                }
            }
            Object::Stream(s) => walk(&Object::Dict(s.dict.clone()), false, xdicts, ok, bad, depth + 1),
            _ => {}
        }
    }
    // XObject dictionaries that are objects of their own.
    let mut xdicts = HashSet::new();
    let all: Vec<(ObjRef, std::sync::Arc<Object>)> = doc.scan_objects().collect();
    for (_, o) in &all {
        collect_xdicts(o, &mut xdicts, 0);
    }
    let (mut ok, mut bad) = (HashSet::new(), HashSet::new());
    for (r, o) in &all {
        if xdicts.contains(r) {
            if let Object::Dict(d) = &**o {
                d.iter().for_each(|(_, v)| walk(v, true, &xdicts, &mut ok, &mut bad, 1));
            }
        } else {
            walk(o, false, &xdicts, &mut ok, &mut bad, 0);
        }
    }
    // The trailer's references (catalog, info) are never images drawn by a page.
    ok.retain(|r| !bad.contains(r));
    ok
}

fn collect_xdicts(o: &Object, out: &mut HashSet<ObjRef>, depth: usize) {
    if depth > 64 {
        return;
    }
    match o {
        Object::Dict(d) => {
            for (k, v) in d.iter() {
                if k.as_slice() == b"XObject"
                    && let Object::Ref(r) = v
                {
                    out.insert(*r);
                }
                collect_xdicts(v, out, depth + 1);
            }
        }
        Object::Array(a) => a.iter().for_each(|x| collect_xdicts(x, out, depth + 1)),
        Object::Stream(s) => collect_xdicts(&Object::Dict(s.dict.clone()), out, depth + 1),
        _ => {}
    }
}

/// The page's box: its CropBox, else its MediaBox, inherited from the page tree.
fn page_box(doc: &Document, page: ObjRef) -> Option<[f64; 4]> {
    let read = |key: &[u8]| {
        let mut node = Some(page);
        for _ in 0..64 {
            let d = doc.get(node?).as_dict()?.clone();
            if let Some(v) = d.get(key) {
                let a = doc.resolve(v).as_array()?.iter().map(|x| doc.resolve(x).as_f64()).collect::<Option<Vec<f64>>>()?;
                let [x0, y0, x1, y1] = <[f64; 4]>::try_from(a).ok()?;
                return Some([x0.min(x1), y0.min(y1), x0.max(x1), y0.max(y1)]);
            }
            node = d.reference(b"Parent");
        }
        None
    };
    read(b"CropBox").or_else(|| read(b"MediaBox"))
}

/// The one image page `page` shows, if it is a scan of the whole page, and its resolution.
fn page_scan(doc: &Document, page: ObjRef) -> Option<(ObjRef, f64)> {
    let contents = doc.get(page).as_dict()?.get(b"Contents").cloned()?;
    let data = content_bytes(doc, &contents, &mut DecodeBudget::page())?;
    let parsed = parse(&data);
    if parsed.skipped > 0 || parsed.ambiguous_images > 0 {
        return None;
    }
    let resources = page_resources(doc, page)?;
    let xobjects = resources.get(b"XObject").map(|x| doc.resolve(x)).and_then(|x| x.as_dict().cloned())?;
    let mut stack: Vec<(Matrix, i64)> = Vec::new();
    let (mut ctm, mut mode) = (Matrix::IDENTITY, 0i64);
    let mut found: Option<(ObjRef, Matrix)> = None;
    for op in &parsed.ops {
        match op.op.as_slice() {
            b"q" => stack.push((ctm, mode)),
            b"Q" => (ctm, mode) = stack.pop().unwrap_or((Matrix::IDENTITY, 0)),
            b"cm" => ctm = Matrix::from_operands(&op.operands)?.then(&ctm),
            b"Tr" => mode = op.num(0).map_or(0, |v| v as i64),
            // Shown text only when invisible (an OCR layer).
            b"Tj" | b"TJ" | b"'" | b"\"" if mode != 3 => return None,
            // Anything else painted.
            b"f" | b"F" | b"f*" | b"B" | b"B*" | b"b" | b"b*" | b"S" | b"s" | b"sh" | b"BI" | b"d0" | b"d1" => return None,
            b"Do" => {
                let r = xobjects.get(op.last_name()?)?.as_ref()?;
                let is_image = matches!(&*doc.get(r), Object::Stream(s) if s.dict.name(b"Subtype") == Some(b"Image"));
                if !is_image || found.is_some() {
                    return None;
                }
                found = Some((r, ctm));
            }
            _ => {}
        }
    }
    let (image, m) = found?;
    let page = page_box(doc, page)?;
    let drawn = m.bbox([0.0, 0.0, 1.0, 1.0]);
    let area = |b: [f64; 4]| (b[2] - b[0]).max(0.0) * (b[3] - b[1]).max(0.0);
    let inside = [drawn[0].max(page[0]), drawn[1].max(page[1]), drawn[2].min(page[2]), drawn[3].min(page[3])];
    if area(page) <= 0.0 || area(inside) < MIN_COVER * area(page) {
        return None;
    }
    let Object::Stream(s) = &*doc.get(image) else { return None };
    let w = f64::from(u32::try_from(s.dict.int(b"Width")?).ok()?);
    let h = f64::from(u32::try_from(s.dict.int(b"Height")?).ok()?);
    let [a, b, c, d, _, _] = m.0;
    let (across, down) = ((a * a + b * b).sqrt() / 72.0, (c * c + d * d).sqrt() / 72.0);
    let ppi = (w / across).min(h / down);
    (ppi.is_finite() && ppi > 0.0).then_some((image, ppi))
}

/// A scan split into its layers, ready to store.
struct Layers {
    /// The image's colour space, and its number of components (1 or 3).
    space: Object,
    n: usize,
    /// The mask, as it is stored (filter name, parameters, data).
    mask: Stream,
    background: Stream,
    foreground: Foreground,
    /// What the colour or grey settings would make of the scan, or the scan as it is: the layers
    /// have to come out smaller.
    alternative: usize,
}

enum Foreground {
    Solid(Vec<f64>),
    Image(Stream),
}

/// The scan `s` (`ppi`) split into layers, if it is one to split.
fn split(doc: &Document, s: &Stream, ppi: f64, settings: &Settings, budget: &mut ImageBudget) -> Option<Layers> {
    let d = &s.dict;
    if d.int(b"BitsPerComponent") != Some(8) || d.contains(b"SMask") || d.contains(b"Mask") || d.contains(b"Decode") || d.contains(b"ImageMask") {
        return None;
    }
    let space = d.get(b"ColorSpace")?.clone();
    let n = components(doc, &space)?;
    if !matches!(n, 1 | 3) || decodable(doc, s) != Some(true) || ppi < MIN_PPI {
        return None;
    }
    let (w, h) = (u32::try_from(d.int(b"Width")?).ok()?, u32::try_from(d.int(b"Height")?).ok()?);
    if w < MIN_SIDE || h < MIN_SIDE {
        return None;
    }
    let image_settings = if n == 1 { &settings.gray } else { &settings.color };
    let quality = match image_settings.compression {
        Compression::Jpeg(q) => q,
        _ => 60,
    };
    let original = pixels(doc, s, n, budget)?;
    let (scan_w, scan_h, scan_ppi) = (w, h, ppi);
    // The mask's resolution: the scan's, or the black-and-white target when the scan is finer.
    let mono = &settings.mono;
    let (resized, w, h, ppi) = if mono.downsample && ppi > mono.above_ppi && mono.target_ppi >= MIN_PPI {
        let k = mono.target_ppi / ppi;
        let (nw, nh) = (((f64::from(w) * k).round() as u32).max(1), ((f64::from(h) * k).round() as u32).max(1));
        (Some(resample(&original, n, w, h, nw, nh)?), nw, nh, mono.target_ppi)
    } else {
        (None, w, h, ppi)
    };
    let px: &[u8] = resized.as_deref().unwrap_or(&original);
    let (wu, hu) = (w as usize, h as usize);
    let luma: Vec<u8> = if n == 1 {
        px.to_vec()
    } else {
        px.as_chunks::<3>().0.iter().map(|p| ((299 * u32::from(p[0]) + 587 * u32::from(p[1]) + 114 * u32::from(p[2])) / 1000) as u8).collect()
    };
    let (ink, pictures) = segment(&luma, wu, hu)?;
    let inked = ink.iter().filter(|&&v| v).count();
    if inked == 0 || inked as f64 > MAX_INK * (wu * hu) as f64 {
        return None;
    }
    // The background, at two thirds of the target (pictures keep the target).
    let target = if image_settings.target_ppi > 0.0 { image_settings.target_ppi } else { 150.0 };
    let bg_ppi = if pictures { target } else { target * 2.0 / 3.0 };
    let bf = ((ppi / bg_ppi).round() as usize).clamp(1, 16);
    let around = dilated(&ink, wu, hu);
    let (bg, bw, bh) = cells(px, n, wu, hu, bf, |i| !around.get(i).copied().unwrap_or(true), None);
    let mut bg_dict = Dict::new();
    bg_dict.set(b"Type".to_vec(), Object::name("XObject"));
    bg_dict.set(b"Subtype".to_vec(), Object::name("Image"));
    bg_dict.set(b"Width".to_vec(), Object::Int(bw as i64));
    bg_dict.set(b"Height".to_vec(), Object::Int(bh as i64));
    bg_dict.set(b"ColorSpace".to_vec(), space.clone());
    bg_dict.set(b"BitsPerComponent".to_vec(), Object::Int(8));
    let background = match image_settings.compression {
        Compression::Jpeg(_) | Compression::Retain => {
            let data = jpeg_with(&bg, n, (bw as u32, bh as u32), quality, settings.max_effort)?;
            let mut dd = bg_dict.clone();
            dd.set(b"Filter".to_vec(), Object::name("DCTDecode"));
            Stream::from_raw(dd, data)
        }
        Compression::Flate => Stream::flate(bg_dict.clone(), &bg),
    };
    // The foreground: the ink's colour, at about 50 ppi, or one colour.
    let ff = ((ppi / 50.0).round() as usize).clamp(2, 32);
    let (fg, fw, fh, counts) = ink_colours(px, n, wu, hu, ff, &ink);
    let foreground = match solid(&fg, n, &counts) {
        Some(c) => Foreground::Solid(c),
        None => {
            let mut fd = Dict::new();
            fd.set(b"Type".to_vec(), Object::name("XObject"));
            fd.set(b"Subtype".to_vec(), Object::name("Image"));
            fd.set(b"Width".to_vec(), Object::Int(fw as i64));
            fd.set(b"Height".to_vec(), Object::Int(fh as i64));
            fd.set(b"ColorSpace".to_vec(), space.clone());
            fd.set(b"BitsPerComponent".to_vec(), Object::Int(8));
            let flate = Stream::flate(fd.clone(), &fg);
            // Full chroma: halved, a red heading's colour would run into the black text by it.
            let options = pdfcraft_filters::DctOptions { quality: 90, progressive: false, subsample_chroma: false };
            let jpeg = pdfcraft_filters::encode_dct(&fg, n, fw as u32, fh as u32, &options).ok().map(|data| {
                let mut dd = fd.clone();
                dd.set(b"Filter".to_vec(), Object::name("DCTDecode"));
                Stream::from_raw(dd, data)
            });
            Foreground::Image(match jpeg {
                Some(j) if j.raw.len() < flate.raw.len() => j,
                _ => flate,
            })
        }
    };
    let fg_of = |i: usize| -> Vec<u8> {
        match &foreground {
            Foreground::Solid(c) => c.iter().map(|v| (v * 255.0).round() as u8).collect(),
            Foreground::Image(_) => {
                let (x, y) = (i % wu, i / wu);
                let c = (y / ff) * fw + x / ff;
                (0..n).map(|j| fg.get(c * n + j).copied().unwrap_or(0)).collect()
            }
        }
    };
    if !faithful(px, n, wu, hu, |i| {
        if ink.get(i).copied().unwrap_or(false) {
            fg_of(i)
        } else {
            let (x, y) = (i % wu, i / wu);
            let c = (y / bf) * bw + x / bf;
            (0..n).map(|j| bg.get(c * n + j).copied().unwrap_or(255)).collect()
        }
    }) {
        return None;
    }
    let mask = mask_stream(&ink, w, h, mono.compression)?;
    // What the image settings would store instead: the layers have to beat it.
    let plain = {
        let resize = image_settings.downsample && scan_ppi > image_settings.above_ppi && image_settings.target_ppi > 0.0;
        let k = if resize { image_settings.target_ppi / scan_ppi } else { 1.0 };
        let (nw, nh) = (((f64::from(scan_w) * k).round() as u32).max(1), ((f64::from(scan_h) * k).round() as u32).max(1));
        let small = if (nw, nh) == (scan_w, scan_h) { None } else { resample(&original, n, scan_w, scan_h, nw, nh) };
        let coded = match image_settings.compression {
            Compression::Jpeg(q) => jpeg(small.as_deref().unwrap_or(&original), n, nw, nh, q),
            _ => None,
        };
        coded.map_or(s.raw.len(), |c| c.len()).min(s.raw.len())
    };
    Some(Layers { space, n, mask, background, foreground, alternative: plain })
}

/// Whether the layers, `composite` giving each pixel's colour as they draw it (before their own
/// compression), stay close to the scan `px`: in mean colour over the page and over every 16 × 16
/// square.
fn faithful(px: &[u8], n: usize, w: usize, h: usize, composite: impl Fn(usize) -> Vec<u8>) -> bool {
    const SQUARE: usize = 16;
    let (sw, sh) = (w.div_ceil(SQUARE), h.div_ceil(SQUARE));
    let mut diff = vec![0i64; sw * sh * n];
    let mut counts = vec![0i64; sw * sh];
    let mut total = 0f64;
    for y in 0..h {
        for x in 0..w {
            let i = y * w + x;
            let c = composite(i);
            let sq = (y / SQUARE) * sw + x / SQUARE;
            if let Some(k) = counts.get_mut(sq) {
                *k += 1;
            }
            for (j, v) in c.iter().enumerate() {
                let o = i64::from(px.get(i * n + j).copied().unwrap_or(0));
                let d = i64::from(*v) - o;
                total += d.unsigned_abs() as f64;
                if let Some(s) = diff.get_mut(sq * n + j) {
                    *s += d;
                }
            }
        }
    }
    let mean = total / (w * h * n).max(1) as f64;
    let worst = diff.iter().enumerate().map(|(k, d)| (*d as f64 / counts.get(k / n).copied().unwrap_or(1).max(1) as f64).abs()).fold(0.0, f64::max);
    mean <= MAX_MEAN_ERROR && worst <= MAX_SQUARE_ERROR
}

/// Which pixels are ink, and whether the page has pictures (see the module's notes); `None` for
/// a page that is mostly pictures.
fn segment(luma: &[u8], w: usize, h: usize) -> Option<(Vec<bool>, bool)> {
    let (bw, bh) = (w.div_ceil(BLOCK), h.div_ceil(BLOCK));
    // Each block's paper: the brightest tenth of it.
    let mut paper = vec![255u8; bw * bh];
    for by in 0..bh {
        for bx in 0..bw {
            let mut hist = [0u32; 256];
            let mut count = 0u32;
            for y in by * BLOCK..((by + 1) * BLOCK).min(h) {
                let row = luma.get(y * w..y * w + w).unwrap_or_default();
                for &v in row.get(bx * BLOCK..((bx + 1) * BLOCK).min(w)).unwrap_or_default() {
                    hist[usize::from(v)] += 1;
                    count += 1;
                }
            }
            let mut seen = 0;
            let mut level = 255;
            for v in (0..256).rev() {
                seen += hist[v];
                if seen * 10 >= count {
                    level = v as u8;
                    break;
                }
            }
            if let Some(p) = paper.get_mut(by * bw + bx) {
                *p = level;
            }
        }
    }
    // A block full of ink takes its paper from the blocks around it.
    let around = |b: &[u8], bx: usize, by: usize| {
        let mut m = 0u8;
        for y in by.saturating_sub(1)..=(by + 1).min(bh - 1) {
            for x in bx.saturating_sub(1)..=(bx + 1).min(bw - 1) {
                m = m.max(b.get(y * bw + x).copied().unwrap_or(0));
            }
        }
        m
    };
    let paper: Vec<u8> = (0..bw * bh).map(|i| around(&paper, i % bw, i / bw)).collect();
    // Pictures: blocks of many middle tones, and the blocks next to them.
    let mut picture = vec![false; bw * bh];
    for by in 0..bh {
        for bx in 0..bw {
            let p = i32::from(paper.get(by * bw + bx).copied().unwrap_or(255));
            let (mut mid, mut dark, mut count) = (0u32, 0u32, 0u32);
            for y in by * BLOCK..((by + 1) * BLOCK).min(h) {
                let row = luma.get(y * w..y * w + w).unwrap_or_default();
                for &v in row.get(bx * BLOCK..((bx + 1) * BLOCK).min(w)).unwrap_or_default() {
                    let v = i32::from(v);
                    mid += u32::from(v < p - 16 && v > p - CONTRAST - 48 && v > 40);
                    dark += u32::from(v < p - CONTRAST);
                    count += 1;
                }
            }
            // Also a picture: no paper (a dark ground), or more ink than paper (light text on a
            // dark ground, which would read the ground as ink).
            let count = f64::from(count.max(1));
            if let Some(b) = picture.get_mut(by * bw + bx) {
                *b = f64::from(mid) > PICTURE_TONES * count || p < MIN_PAPER || f64::from(dark) > MAX_BLOCK_INK * count;
            }
        }
    }
    let grown: Vec<bool> = (0..bw * bh)
        .map(|i| {
            let (bx, by) = (i % bw, i / bw);
            (by.saturating_sub(1)..=(by + 1).min(bh - 1)).any(|y| (bx.saturating_sub(1)..=(bx + 1).min(bw - 1)).any(|x| picture.get(y * bw + x).copied().unwrap_or(false)))
        })
        .collect();
    let pictured = grown.iter().filter(|&&b| b).count();
    // Mostly pictures: not a page of text on paper.
    if pictured as f64 > MAX_PICTURES * (bw * bh) as f64 {
        return None;
    }
    let pictures = pictured > 0;
    let ink = luma
        .iter()
        .enumerate()
        .map(|(i, &v)| {
            let b = (i / w / BLOCK) * bw + (i % w) / BLOCK;
            !grown.get(b).copied().unwrap_or(true) && i32::from(v) < i32::from(paper.get(b).copied().unwrap_or(255)) - CONTRAST
        })
        .collect();
    Some((ink, pictures))
}

/// `ink` grown by a pixel each way: the pixels the background leaves out, its edges being a blend of
/// ink and paper.
fn dilated(ink: &[bool], w: usize, h: usize) -> Vec<bool> {
    let mut rows = vec![false; w * h];
    for (y, row) in ink.chunks(w).enumerate() {
        for (x, &v) in row.iter().enumerate() {
            if v {
                for xx in x.saturating_sub(1)..=(x + 1).min(w - 1) {
                    if let Some(o) = rows.get_mut(y * w + xx) {
                        *o = true;
                    }
                }
            }
        }
    }
    let mut out = vec![false; w * h];
    for y in 0..h {
        for yy in y.saturating_sub(1)..=(y + 1).min(h - 1) {
            for x in 0..w {
                if rows.get(yy * w + x).copied().unwrap_or(false)
                    && let Some(o) = out.get_mut(y * w + x)
                {
                    *o = true;
                }
            }
        }
    }
    out
}

/// `px` (`w` × `h`, `n` components) in cells of `f` × `f`: each the mean of the pixels `keep`
/// takes; a cell with none is `blank`, or with no `blank`, filled in from the nearest cells that
/// have some (along its row, then its column), or white when none has. Returns the samples and the cells across and down.
fn cells(px: &[u8], n: usize, w: usize, h: usize, f: usize, keep: impl Fn(usize) -> bool, blank: Option<u8>) -> (Vec<u8>, usize, usize) {
    let (cw, ch) = (w.div_ceil(f), h.div_ceil(f));
    let mut sums = vec![0u64; cw * ch * n];
    let mut counts = vec![0u32; cw * ch];
    for y in 0..h {
        for x in 0..w {
            let i = y * w + x;
            if !keep(i) {
                continue;
            }
            let c = (y / f) * cw + x / f;
            if let Some(k) = counts.get_mut(c) {
                *k += 1;
            }
            for k in 0..n {
                if let (Some(s), Some(&v)) = (sums.get_mut(c * n + k), px.get(i * n + k)) {
                    *s += u64::from(v);
                }
            }
        }
    }
    let mut out = vec![blank.unwrap_or(255); cw * ch * n];
    let mut filled = vec![false; cw * ch];
    for c in 0..cw * ch {
        let k = counts.get(c).copied().unwrap_or(0);
        if k > 0 {
            for j in 0..n {
                if let (Some(o), Some(&s)) = (out.get_mut(c * n + j), sums.get(c * n + j)) {
                    *o = ((s + u64::from(k) / 2) / u64::from(k)) as u8;
                }
            }
            if let Some(f) = filled.get_mut(c) {
                *f = true;
            }
        }
    }
    if blank.is_none() {
        fill(&mut out, &mut filled, n, cw, ch);
    }
    (out, cw, ch)
}

/// Fills the cells `filled` says are empty from the nearest filled ones: along each row, from the
/// left and the right, then down each column for rows with none.
fn fill(out: &mut [u8], filled: &mut [bool], n: usize, cw: usize, ch: usize) {
    let copy = |out: &mut [u8], from: usize, to: usize| {
        for j in 0..n {
            if let Some(&v) = out.get(from * n + j)
                && let Some(o) = out.get_mut(to * n + j)
            {
                *o = v;
            }
        }
    };
    let mut row_has = vec![false; ch];
    for y in 0..ch {
        let row: Vec<usize> = (0..cw).filter(|&x| filled.get(y * cw + x).copied().unwrap_or(false)).collect();
        if row.is_empty() {
            continue;
        }
        if let Some(r) = row_has.get_mut(y) {
            *r = true;
        }
        // `k`: the first filled cell at or after `x`.
        let mut k = 0;
        for x in 0..cw {
            while row.get(k).is_some_and(|&r| r < x) {
                k += 1;
            }
            let next = row.get(k).copied();
            if next == Some(x) {
                continue;
            }
            let prev = k.checked_sub(1).and_then(|p| row.get(p).copied());
            let from = match (prev, next) {
                (Some(p), Some(nx)) if nx - x < x - p => nx,
                (Some(p), _) => p,
                (None, Some(nx)) => nx,
                (None, None) => continue,
            };
            copy(out, y * cw + from, y * cw + x);
        }
        for x in 0..cw {
            if let Some(f) = filled.get_mut(y * cw + x) {
                *f = true;
            }
        }
    }
    let rows: Vec<usize> = (0..ch).filter(|&y| row_has.get(y).copied().unwrap_or(false)).collect();
    if rows.is_empty() {
        return;
    }
    for y in 0..ch {
        if row_has.get(y).copied().unwrap_or(false) {
            continue;
        }
        let from = rows.iter().min_by_key(|&&r| r.abs_diff(y)).copied().unwrap_or(0);
        for x in 0..cw {
            copy(out, from * cw + x, y * cw + x);
        }
    }
}

/// The ink's colour in cells of `f` × `f`, the cells across and down, and how many ink pixels each
/// cell has.
fn ink_colours(px: &[u8], n: usize, w: usize, h: usize, f: usize, ink: &[bool]) -> (Vec<u8>, usize, usize, Vec<u32>) {
    let (cw, ch) = (w.div_ceil(f), h.div_ceil(f));
    let mut counts = vec![0u32; cw * ch];
    for (i, _) in ink.iter().enumerate().filter(|(_, v)| **v) {
        let (x, y) = (i % w, i / w);
        if let Some(c) = counts.get_mut((y / f) * cw + x / f) {
            *c += 1;
        }
    }
    let (mut out, cw, ch) = cells(px, n, w, h, f, |i| ink.get(i).copied().unwrap_or(false), Some(0));
    // A cell without ink shows nothing: it takes the ink's usual colour, which costs least to store
    // next to the cells that have it.
    let mut sum = vec![0u64; n];
    let mut total = 0u64;
    for (c, &k) in counts.iter().enumerate().filter(|(_, k)| **k > 0) {
        for (j, s) in sum.iter_mut().enumerate() {
            *s += u64::from(out.get(c * n + j).copied().unwrap_or(0)) * u64::from(k);
        }
        total += u64::from(k);
    }
    let usual: Vec<u8> = sum.iter().map(|s| (s / total.max(1)) as u8).collect();
    // So does one whose ink is about that colour: black text then stores as one flat colour, and
    // only coloured ink costs anything.
    for (c, &k) in counts.iter().enumerate() {
        let near = usual.iter().enumerate().all(|(j, &u)| out.get(c * n + j).is_some_and(|&v| i32::from(v).abs_diff(i32::from(u)) <= SOLID_SPREAD as u32));
        if k == 0 || near {
            for (j, &v) in usual.iter().enumerate() {
                if let Some(o) = out.get_mut(c * n + j) {
                    *o = v;
                }
            }
        }
    }
    (out, cw, ch, counts)
}

/// The one colour of `fg` (in 0 to 1, a value a component), when every cell with ink is within
/// [`SOLID_SPREAD`] of their mean.
fn solid(fg: &[u8], n: usize, counts: &[u32]) -> Option<Vec<f64>> {
    let mut sum = vec![0f64; n];
    let mut total = 0f64;
    for (c, &k) in counts.iter().enumerate().filter(|(_, k)| **k > 0) {
        for (j, s) in sum.iter_mut().enumerate() {
            *s += f64::from(fg.get(c * n + j).copied().unwrap_or(0)) * f64::from(k);
        }
        total += f64::from(k);
    }
    if total == 0.0 {
        return None;
    }
    let mean: Vec<f64> = sum.iter().map(|s| s / total).collect();
    let near = counts.iter().enumerate().filter(|(_, k)| **k >= 4).all(|(c, _)| {
        mean.iter().enumerate().all(|(j, m)| (f64::from(fg.get(c * n + j).copied().unwrap_or(0)) - m).abs() <= f64::from(SOLID_SPREAD))
    });
    near.then(|| mean.iter().map(|m| (m / 255.0 * 1000.0).round() / 1000.0).collect())
}

/// The mask as an image mask (`/ImageMask true`; 0, ink, is painted), stored as the smaller of a
/// JBIG2 generic region and Group 4, or Group 4 alone when that is what the black-and-white
/// settings ask for.
fn mask_stream(ink: &[bool], w: u32, h: u32, compression: MonoCompression) -> Option<Stream> {
    let (wu, hu) = (w as usize, h as usize);
    let stride = wu.div_ceil(8);
    let mut bits = vec![0xFFu8; stride * hu];
    for (y, row) in ink.chunks(wu).enumerate() {
        for (x, &v) in row.iter().enumerate() {
            if v && let Some(b) = bits.get_mut(y * stride + x / 8) {
                *b &= !(0x80 >> (x % 8));
            }
        }
    }
    let mut d = Dict::new();
    d.set(b"Type".to_vec(), Object::name("XObject"));
    d.set(b"Subtype".to_vec(), Object::name("Image"));
    d.set(b"Width".to_vec(), Object::Int(i64::from(w)));
    d.set(b"Height".to_vec(), Object::Int(i64::from(h)));
    d.set(b"ImageMask".to_vec(), Object::Bool(true));
    d.set(b"BitsPerComponent".to_vec(), Object::Int(1));
    let g4 = pdfcraft_filters::encode_g4(&bits, w, h).ok().map(|coded| {
        let mut d = d.clone();
        let mut parms = Dict::new();
        parms.set(b"K".to_vec(), Object::Int(-1));
        parms.set(b"Columns".to_vec(), Object::Int(i64::from(w)));
        parms.set(b"Rows".to_vec(), Object::Int(i64::from(h)));
        d.set(b"Filter".to_vec(), Object::name("CCITTFaxDecode"));
        d.set(b"DecodeParms".to_vec(), Object::Dict(parms));
        Stream::from_raw(d, coded)
    });
    let jbig2 = (compression != MonoCompression::CcittG4)
        .then(|| pdfcraft_filters::encode_jbig2_generic(&bits, w, h).ok())
        .flatten()
        .map(|coded| {
            let mut d = d.clone();
            d.set(b"Filter".to_vec(), Object::name("JBIG2Decode"));
            Stream::from_raw(d, coded)
        });
    [g4, jbig2].into_iter().flatten().min_by_key(|s| s.raw.len()).or_else(|| Some(Stream::flate(d, &bits)))
}

impl Layers {
    /// Stores the layers and puts the form drawing them in place of `image`, when they come out
    /// smaller; the bytes they take. The new images go in `made`.
    fn store(self, doc: &mut Document, image: ObjRef, made: &mut HashSet<u32>) -> Option<usize> {
        let fg_len = match &self.foreground {
            Foreground::Image(s) => crate::stored_len(s)?,
            Foreground::Solid(_) => 0,
        };
        let total = crate::stored_len(&self.mask)? + crate::stored_len(&self.background)? + fg_len + 160;
        if total >= self.alternative {
            return None;
        }
        let mask = doc.add(Object::Stream(self.mask));
        let background = doc.add(Object::Stream(self.background));
        made.extend([mask.num, background.num]);
        let mut xobjects = Dict::new();
        xobjects.set(b"B".to_vec(), Object::Ref(background));
        let mut resources = Dict::new();
        let content = match self.foreground {
            Foreground::Solid(colour) => {
                xobjects.set(b"M".to_vec(), Object::Ref(mask));
                let values: Vec<String> = colour.iter().map(|v| format!("{v}")).collect();
                let set = match (&self.space, self.n) {
                    (Object::Name(n), _) if n == b"DeviceGray" || n == b"G" => format!("{} g", values.join(" ")),
                    (Object::Name(n), _) if n == b"DeviceRGB" || n == b"RGB" => format!("{} rg", values.join(" ")),
                    (space, _) => {
                        let mut cs = Dict::new();
                        cs.set(b"C0".to_vec(), space.clone());
                        resources.set(b"ColorSpace".to_vec(), Object::Dict(cs));
                        format!("/C0 cs {} sc", values.join(" "))
                    }
                };
                format!("/B Do q {set} /M Do Q")
            }
            Foreground::Image(mut fg) => {
                fg.dict.set(b"Mask".to_vec(), Object::Ref(mask));
                let fg = doc.add(Object::Stream(fg));
                made.insert(fg.num);
                xobjects.set(b"F".to_vec(), Object::Ref(fg));
                "/B Do /F Do".to_string()
            }
        };
        resources.set(b"XObject".to_vec(), Object::Dict(xobjects));
        let mut form = Dict::new();
        form.set(b"Type".to_vec(), Object::name("XObject"));
        form.set(b"Subtype".to_vec(), Object::name("Form"));
        form.set(b"BBox".to_vec(), Object::Array(vec![0.into(), 0.into(), 1.into(), 1.into()]));
        form.set(b"Resources".to_vec(), Object::Dict(resources));
        doc.set(image, Object::Stream(Stream::from_raw(form, content.into_bytes())));
        Some(total)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_cells_are_filled_from_their_neighbours() {
        // 3 × 2 cells of one component; only (0, 0) and (2, 0) have samples.
        let mut out = vec![10, 0, 30, 0, 0, 0];
        let mut filled = vec![true, false, true, false, false, false];
        fill(&mut out, &mut filled, 1, 3, 2);
        assert_eq!(out, [10, 10, 30, 10, 10, 30]);
        // Nothing at all: left as it was.
        let mut out = vec![7, 7];
        let mut filled = vec![false, false];
        fill(&mut out, &mut filled, 1, 2, 1);
        assert_eq!(out, [7, 7]);
    }

    #[test]
    fn text_is_ink_and_a_photo_is_not() {
        // 256 × 64: text-like strokes on paper on the left, a noisy picture on the right.
        let (w, h) = (256usize, 64usize);
        let mut luma = vec![235u8; w * h];
        let mut seed = 7u32;
        for y in 0..h {
            for x in 0..w {
                let i = y * w + x;
                if x < 48 {
                    if (x % 8 < 2) && (y % 16 < 12) {
                        luma[i] = 20;
                    }
                } else if x >= 192 {
                    seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12345);
                    luma[i] = (40 + (seed >> 16) % 180) as u8;
                }
            }
        }
        let (ink, pictures) = segment(&luma, w, h).unwrap();
        assert!(pictures);
        assert!(ink[2 * w + 1], "a stroke");
        assert!(!ink[2 * w + 3], "paper");
        assert!((0..h).all(|y| (192..w).all(|x| !ink[y * w + x])), "nothing in the picture");
        // All picture: not split.
        let noise: Vec<u8> = (0..w * h).map(|i| (40 + (i * 7919) % 180) as u8).collect();
        assert!(segment(&noise, w, h).is_none());
    }

    #[test]
    fn one_colour_or_many() {
        let counts = [10, 10, 0];
        assert!(solid(&[20, 20, 20, 30, 25, 20, 255, 255, 255], 3, &counts).is_some());
        assert!(solid(&[20, 20, 20, 200, 20, 20, 255, 255, 255], 3, &counts).is_none(), "red and black");
    }
}
