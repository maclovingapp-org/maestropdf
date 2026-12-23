//! Reduce File Size on whole documents: the showcase fixture and a generated photo album. Each
//! test checks that the copy opens and renders like the original; `measure_sizes` (ignored) prints
//! the sizes the README quotes: `cargo test -p pdfcraft-optimize --test measure -- --ignored --nocapture`.

use std::sync::Arc;

use pdfcraft_cos::{Dict, Document, Object, SaveOptions, Stream, write_full};
use pdfcraft_optimize::{MonoCompression, MonoSettings, Report, Settings, optimize};

pub fn showcase() -> Vec<u8> {
    std::fs::read(format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))).unwrap()
}

/// Smooth value noise, several octaves: closer to a photograph's statistics than a gradient.
fn noise(x: f32, y: f32, seed: u32) -> f32 {
    let hash = |ix: i32, iy: i32| {
        let mut h = (ix as u32).wrapping_mul(374_761_393) ^ (iy as u32).wrapping_mul(668_265_263) ^ seed.wrapping_mul(2_246_822_519);
        h = (h ^ (h >> 13)).wrapping_mul(1_274_126_177);
        ((h ^ (h >> 16)) & 0xFFFF) as f32 / 65535.0
    };
    let mut total = 0.0;
    let mut amp = 1.0;
    let mut freq = 1.0 / 96.0;
    for _ in 0..6 {
        let (fx, fy) = (x * freq, y * freq);
        let (ix, iy) = (fx.floor() as i32, fy.floor() as i32);
        let (tx, ty) = (fx - ix as f32, fy - iy as f32);
        let (sx, sy) = (tx * tx * (3.0 - 2.0 * tx), ty * ty * (3.0 - 2.0 * ty));
        let a = hash(ix, iy) + (hash(ix + 1, iy) - hash(ix, iy)) * sx;
        let b = hash(ix, iy + 1) + (hash(ix + 1, iy + 1) - hash(ix, iy + 1)) * sx;
        total += amp * (a + (b - a) * sy);
        amp *= 0.5;
        freq *= 2.0;
    }
    total / 1.97
}

/// A `w` × `h` RGB "photo": three noise fields, a horizon and some sharp-edged shapes.
pub fn photo(w: u32, h: u32, seed: u32) -> Vec<u8> {
    let mut px = Vec::with_capacity((w * h * 3) as usize);
    for y in 0..h {
        for x in 0..w {
            let (fx, fy) = (x as f32, y as f32);
            let sky = fy < h as f32 * 0.4 + 30.0 * (fx / 150.0).sin();
            let base = if sky { [110.0, 160.0, 230.0] } else { [70.0, 120.0, 50.0] };
            let disc = ((fx - w as f32 * 0.7).powi(2) + (fy - h as f32 * 0.6).powi(2)).sqrt() < h as f32 * 0.15;
            for (c, b) in base.iter().enumerate() {
                let n = noise(fx, fy, seed * 3 + c as u32);
                let v = if disc { 200.0 + 40.0 * n - c as f32 * 60.0 } else { b + 120.0 * (n - 0.5) };
                px.push(v.clamp(0.0, 255.0) as u8);
            }
        }
    }
    px
}

/// `pages` pages each showing one `w` × `h` photo across 8 × 6 inches, stored as a camera would
/// store it (JPEG quality 95).
pub fn album(pages: u32, w: u32, h: u32) -> Document {
    let mut doc = Document::new_empty();
    let pages_ref = doc.root().and_then(|r| doc.get(r).as_dict().and_then(|d| d.reference(b"Pages"))).unwrap();
    let mut kids = Vec::new();
    for i in 0..pages {
        let px = photo(w, h, i + 1);
        let mut jpeg = Vec::new();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 95).encode(&px, w, h, image::ExtendedColorType::Rgb8).unwrap();
        let mut d = Dict::new();
        d.set(b"Type".to_vec(), Object::name("XObject"));
        d.set(b"Subtype".to_vec(), Object::name("Image"));
        d.set(b"Width".to_vec(), Object::Int(w.into()));
        d.set(b"Height".to_vec(), Object::Int(h.into()));
        d.set(b"BitsPerComponent".to_vec(), Object::Int(8));
        d.set(b"ColorSpace".to_vec(), Object::name("DeviceRGB"));
        d.set(b"Filter".to_vec(), Object::name("DCTDecode"));
        let img = doc.add(Object::Stream(Stream::from_raw(d, jpeg)));
        let mut x = Dict::new();
        x.set(b"Im".to_vec(), Object::Ref(img));
        let mut res = Dict::new();
        res.set(b"XObject".to_vec(), Object::Dict(x));
        let c = doc.add(Object::Stream(Stream::from_raw(Dict::new(), b"q 576 0 0 432 18 180 cm /Im Do Q".to_vec())));
        let mut p = Dict::new();
        p.set(b"Type".to_vec(), Object::name("Page"));
        p.set(b"Parent".to_vec(), Object::Ref(pages_ref));
        p.set(b"MediaBox".to_vec(), Object::Array(vec![0.into(), 0.into(), 612.into(), 792.into()]));
        p.set(b"Resources".to_vec(), Object::Dict(res));
        p.set(b"Contents".to_vec(), Object::Ref(c));
        kids.push(Object::Ref(doc.add(Object::Dict(p))));
    }
    doc.update_dict(pages_ref, |d| {
        d.set(b"Count".to_vec(), Object::Int(kids.len() as i64));
        d.set(b"Kids".to_vec(), Object::Array(kids));
    })
    .unwrap();
    doc
}

/// How [`scan`] stores each page.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Scan {
    /// Black and white (a threshold of the page's lightness), CCITT Group 4, as a fax or an office
    /// scanner stores it.
    Mono,
    /// Colour, JPEG quality 90, as a scanner stores a colour page.
    Colour,
}

/// Pages `pages` of `bytes` rendered at `dpi` into an image-only PDF of the same page size: what
/// scanning the printed pages would make.
pub fn scan(bytes: &[u8], pages: &[usize], dpi: f32, kind: Scan) -> Vec<u8> {
    let mut renderer = pdfcraft_render::PageRenderer::new(Arc::new(bytes.to_vec()), pdfcraft_render::RenderConfig::default());
    let mut doc = Document::new_empty();
    let pages_ref = doc.root().and_then(|r| doc.get(r).as_dict().and_then(|d| d.reference(b"Pages"))).unwrap();
    let mut kids = Vec::new();
    for &page in pages {
        let out = renderer.render(pdfcraft_render::RenderRequest { page, scale: dpi / 72.0, ..Default::default() });
        assert!(out.error.is_none(), "{:?}", out.error);
        let (w, h) = (out.width, out.height);
        let rgb: Vec<u8> = out.rgba.as_chunks::<4>().0.iter().flat_map(|p| [p[0], p[1], p[2]]).collect();
        let mut d = Dict::new();
        d.set(b"Type".to_vec(), Object::name("XObject"));
        d.set(b"Subtype".to_vec(), Object::name("Image"));
        d.set(b"Width".to_vec(), Object::Int(w.into()));
        d.set(b"Height".to_vec(), Object::Int(h.into()));
        let image = match kind {
            Scan::Mono => {
                let stride = (w as usize).div_ceil(8);
                let mut bits = vec![0xFFu8; stride * h as usize];
                for (i, p) in rgb.as_chunks::<3>().0.iter().enumerate() {
                    let l = (299 * u32::from(p[0]) + 587 * u32::from(p[1]) + 114 * u32::from(p[2])) / 1000;
                    if l < 160 {
                        let (x, y) = (i % w as usize, i / w as usize);
                        bits[y * stride + x / 8] &= !(0x80 >> (x % 8));
                    }
                }
                let g4 = pdfcraft_filters::encode_g4(&bits, w, h).unwrap();
                d.set(b"BitsPerComponent".to_vec(), Object::Int(1));
                d.set(b"ColorSpace".to_vec(), Object::name("DeviceGray"));
                d.set(b"Filter".to_vec(), Object::name("CCITTFaxDecode"));
                let mut parms = Dict::new();
                parms.set(b"K".to_vec(), Object::Int(-1));
                parms.set(b"Columns".to_vec(), Object::Int(w.into()));
                parms.set(b"Rows".to_vec(), Object::Int(h.into()));
                d.set(b"DecodeParms".to_vec(), Object::Dict(parms));
                Stream::from_raw(d, g4)
            }
            Scan::Colour => {
                let mut jpeg = Vec::new();
                image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 90).encode(&rgb, w, h, image::ExtendedColorType::Rgb8).unwrap();
                d.set(b"BitsPerComponent".to_vec(), Object::Int(8));
                d.set(b"ColorSpace".to_vec(), Object::name("DeviceRGB"));
                d.set(b"Filter".to_vec(), Object::name("DCTDecode"));
                Stream::from_raw(d, jpeg)
            }
        };
        let img = doc.add(Object::Stream(image));
        let (pw, ph) = (w as f32 * 72.0 / dpi, h as f32 * 72.0 / dpi);
        let mut x = Dict::new();
        x.set(b"Im".to_vec(), Object::Ref(img));
        let mut res = Dict::new();
        res.set(b"XObject".to_vec(), Object::Dict(x));
        let c = doc.add(Object::Stream(Stream::from_raw(Dict::new(), format!("q {pw:.3} 0 0 {ph:.3} 0 0 cm /Im Do Q").into_bytes())));
        let mut p = Dict::new();
        p.set(b"Type".to_vec(), Object::name("Page"));
        p.set(b"Parent".to_vec(), Object::Ref(pages_ref));
        p.set(b"MediaBox".to_vec(), Object::Array(vec![0.into(), 0.into(), Object::Real(f64::from(pw)), Object::Real(f64::from(ph))]));
        p.set(b"Resources".to_vec(), Object::Dict(res));
        p.set(b"Contents".to_vec(), Object::Ref(c));
        kids.push(Object::Ref(doc.add(Object::Dict(p))));
    }
    doc.update_dict(pages_ref, |d| {
        d.set(b"Count".to_vec(), Object::Int(kids.len() as i64));
        d.set(b"Kids".to_vec(), Object::Array(kids));
    })
    .unwrap();
    save(&doc, &Settings::default())
}

pub fn save(doc: &Document, settings: &Settings) -> Vec<u8> {
    write_full(doc, &SaveOptions { object_streams: settings.effective_object_streams(), ..SaveOptions::default() }).unwrap()
}

/// The file optimized with `settings` and saved as the engine saves it, and the report.
pub fn reduced(bytes: &[u8], settings: &Settings) -> (Vec<u8>, Report) {
    let mut doc = Document::open(Arc::new(bytes.to_vec())).unwrap();
    let report = optimize(&mut doc, settings).unwrap();
    (save(&doc, settings), report)
}

/// Page `page` rendered at `scale`, RGBA.
pub fn render(bytes: &[u8], page: usize, scale: f32) -> (Vec<u8>, u32, u32) {
    let mut r = pdfcraft_render::PageRenderer::new(Arc::new(bytes.to_vec()), pdfcraft_render::RenderConfig::default());
    let out = r.render(pdfcraft_render::RenderRequest { page, scale, ..Default::default() });
    assert!(out.error.is_none(), "{:?}", out.error);
    (out.rgba.to_vec(), out.width, out.height)
}

/// Mean absolute difference of two renders' colour samples, 0 to 255.
pub fn mean_difference(a: &[u8], b: &[u8]) -> f64 {
    assert_eq!(a.len(), b.len());
    let (sum, n) = a.as_chunks::<4>().0.iter().zip(b.as_chunks::<4>().0).fold((0u64, 0u64), |(s, n), (p, q)| {
        (s + (0..3).map(|i| u64::from(p[i].abs_diff(q[i]))).sum::<u64>(), n + 3)
    });
    sum as f64 / n.max(1) as f64
}

fn pages(bytes: &[u8]) -> usize {
    pdfcraft_annot::page_refs(&Document::open(Arc::new(bytes.to_vec())).unwrap()).unwrap().len()
}

#[test]
fn the_reduced_album_renders_like_the_original() {
    let original = save(&album(2, 2400, 1800), &Settings::default());
    let (copy, report) = reduced(&original, &Settings::default());
    assert_eq!(report.images_resampled, 2, "{report:?}");
    assert!(copy.len() * 2 < original.len(), "{} → {}", original.len(), copy.len());
    for page in 0..2 {
        let (a, ..) = render(&original, page, 1.0);
        let (b, ..) = render(&copy, page, 1.0);
        let d = mean_difference(&a, &b);
        assert!(d < 4.0, "page {page}: {d}");
    }
}

#[test]
fn the_reduced_showcase_renders_like_the_original() {
    let original = showcase();
    let (copy, _) = reduced(&original, &Settings::default());
    assert!(copy.len() < original.len());
    assert_eq!(pages(&copy), pages(&original));
    for page in [0, 3, 7] {
        let (a, ..) = render(&original, page, 0.5);
        let (b, ..) = render(&copy, page, 0.5);
        let d = mean_difference(&a, &b);
        assert!(d < 3.0, "page {page}: {d}");
    }
}

#[test]
fn a_black_and_white_scan_becomes_jbig2_and_looks_the_same() {
    let original = scan(&showcase(), &[0], 200.0, Scan::Mono);
    let (copy, report) = reduced(&original, &Settings::default());
    assert_eq!(report.images_recompressed, 1, "{report:?}");
    assert!(copy.len() < original.len());
    let (a, ..) = render(&original, 0, 1.0);
    let (b, ..) = render(&copy, 0, 1.0);
    assert_eq!(mean_difference(&a, &b), 0.0, "lossless");
}

/// Lightness of an RGBA pixel.
fn lightness(p: &[u8]) -> u32 {
    (299 * u32::from(p[0]) + 587 * u32::from(p[1]) + 114 * u32::from(p[2])) / 1000
}

/// A colour scan split into layers renders like the scan: a small mean difference, and the text
/// (what is dark in the scan) dark still.
fn check_layers(original: &[u8], copy: &[u8], page: usize) -> (f64, f64) {
    let (a, ..) = render(original, page, 1.5);
    let (b, ..) = render(copy, page, 1.5);
    let d = mean_difference(&a, &b);
    let (mut dark, mut kept) = (0u32, 0u32);
    for (p, q) in a.as_chunks::<4>().0.iter().zip(b.as_chunks::<4>().0) {
        if lightness(p) < 80 {
            dark += 1;
            kept += u32::from(lightness(q) < 128);
        }
    }
    (d, f64::from(kept) / f64::from(dark.max(1)))
}

#[test]
fn a_colour_scan_is_split_into_layers_and_looks_the_same() {
    // The showcase's page of two columns of text, a drop cap and a pull quote in colour.
    let original = scan(&showcase(), &[3], 300.0, Scan::Colour);
    let (copy, report) = reduced(&original, &Settings::default());
    assert_eq!(report.mrc_pages, 1, "{report:?}");
    let (plain, _) = reduced(&original, &Settings { mrc_scans: false, ..Settings::default() });
    assert!(copy.len() < plain.len(), "layers {} bytes, the image resampled {}", copy.len(), plain.len());
    let (d, kept) = check_layers(&original, &copy, 0);
    assert!(d < 4.0, "mean difference {d}");
    assert!(kept > 0.97, "{:.1} % of the text stays dark", kept * 100.0);
    // The image is now a form of the layers.
    let doc = Document::open(Arc::new(copy)).unwrap();
    let forms = doc.scan_objects().filter(|(_, o)| matches!(&**o, Object::Stream(s) if s.dict.name(b"Subtype") == Some(b"Form"))).count();
    assert_eq!(forms, 1);

    // The cover, light type on a dark gradient, isn't text on paper: it stays one image.
    let cover = scan(&showcase(), &[0], 300.0, Scan::Colour);
    let (_, report) = reduced(&cover, &Settings::default());
    assert_eq!((report.mrc_pages, report.images_resampled), (0, 1), "{report:?}");
}

#[test]
fn the_maximum_preset_is_smaller_and_looks_the_same() {
    let original = showcase();
    let standard = Settings::default();
    let maximum = pdfcraft_optimize::Preset::Maximum.settings();
    assert!(maximum.max_effort && maximum.round_numbers);
    let (a, _) = reduced(&original, &standard);
    let (b, report) = reduced(&original, &maximum);
    assert!(report.streams_deflated_harder > 0 && report.content_streams_rounded > 0, "{report:?}");
    assert!(b.len() < a.len(), "maximum {} bytes, standard {}", b.len(), a.len());
    for page in [1, 3, 6] {
        let (x, ..) = render(&a, page, 1.0);
        let (y, ..) = render(&b, page, 1.0);
        let d = mean_difference(&x, &y);
        assert!(d < 0.05, "page {page}: {d}");
    }
}

/// Sizes for the README (run with `--ignored --nocapture`).
#[test]
#[ignore]
fn measure_sizes() {
    let settings = Settings::default();
    for (name, original) in [("showcase.pdf", showcase()), ("album (6 photos, 2400 × 1800)", save(&album(6, 2400, 1800), &settings))] {
        let t = std::time::Instant::now();
        let (copy, report) = reduced(&original, &settings);
        let mut diff = 0.0f64;
        let n = pages(&original).min(4);
        for page in 0..n {
            let (a, ..) = render(&original, page, 1.0);
            let (b, ..) = render(&copy, page, 1.0);
            diff += mean_difference(&a, &b) / n as f64;
        }
        println!(
            "{name}: {} → {} bytes ({:.1} %), images {} → {} bytes, mean render difference {diff:.2}, {:.1} s",
            original.len(),
            copy.len(),
            100.0 * copy.len() as f64 / original.len() as f64,
            report.image_bytes_before,
            report.image_bytes_after,
            t.elapsed().as_secs_f64()
        );
    }
    // The Maximum preset against Reduce File Size.
    let maximum = pdfcraft_optimize::Preset::Maximum.settings();
    for (name, original) in [("showcase.pdf", showcase()), ("album", save(&album(6, 2400, 1800), &settings))] {
        let t = std::time::Instant::now();
        let (a, _) = reduced(&original, &settings);
        let ta = t.elapsed().as_secs_f64();
        let t = std::time::Instant::now();
        let (b, report) = reduced(&original, &maximum);
        let (x, ..) = render(&a, 1, 1.0);
        let (y, ..) = render(&b, 1, 1.0);
        println!(
            "{name}: Reduce {} bytes ({ta:.1} s), Maximum {} bytes ({:.1} s, {} streams deflated again, {} rounded), render difference {:.3}",
            a.len(),
            b.len(),
            t.elapsed().as_secs_f64(),
            report.streams_deflated_harder,
            report.content_streams_rounded,
            mean_difference(&x, &y)
        );
    }
    for (name, s) in [
        ("rounded numbers alone", Settings { round_numbers: true, ..settings.clone() }),
        ("Zopfli alone", Settings { max_effort: true, ..settings.clone() }),
    ] {
        let (b, _) = reduced(&showcase(), &s);
        println!("showcase.pdf, {name}: {} bytes", b.len());
    }
    // Black-and-white scans of the showcase's first four pages at 300 dpi, stored as Group 4.
    let mono = scan(&showcase(), &[0, 1, 2, 3], 300.0, Scan::Mono);
    let g4 = Settings { mono: MonoSettings { compression: MonoCompression::CcittG4, ..MonoSettings::REDUCE }, ..settings.clone() };
    for (name, s) in [("Group 4", &g4), ("Group 4 or JBIG2 generic (Reduce)", &settings)] {
        let (copy, report) = reduced(&mono, s);
        println!(
            "mono scan, 4 pages at 300 dpi, {name}: {} → {} bytes, images {} → {} bytes",
            mono.len(),
            copy.len(),
            report.image_bytes_before,
            report.image_bytes_after
        );
    }
    // Colour scans of the same pages at 300 dpi, JPEG quality 90, as a scanner stores them.
    let colour = scan(&showcase(), &[0, 1, 2, 3], 300.0, Scan::Colour);
    let plain = Settings { mrc_scans: false, ..settings.clone() };
    for (name, s) in [("resampled to 150 ppi, JPEG 60", &plain), ("split into layers (Reduce)", &settings)] {
        let (copy, report) = reduced(&colour, s);
        let (mut d, mut kept) = (0.0, 0.0);
        for page in 0..4 {
            let (dp, kp) = check_layers(&colour, &copy, page);
            d += dp / 4.0;
            kept += kp / 4.0;
        }
        println!(
            "colour scan, 4 pages at 300 dpi, {name}: {} → {} bytes ({} pages split), mean render difference {d:.2}, text dark {:.1} %",
            colour.len(),
            copy.len(),
            report.mrc_pages,
            kept * 100.0
        );
        if let Ok(dir) = std::env::var("MRC_RENDERS") {
            for page in 0..4 {
                let (px, w, h) = render(&copy, page, 1.5);
                let name = if s.mrc_scans { "layers" } else { "plain" };
                image::save_buffer(format!("{dir}/{name}-{page}.png"), &px, w, h, image::ExtendedColorType::Rgba8).unwrap();
            }
        }
    }
}
