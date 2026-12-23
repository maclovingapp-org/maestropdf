//! Reduce File Size on combined documents: duplicate fonts and images are stored once.

use std::sync::Arc;

use pdfcraft_cos::{Document, Object, ObjRef, SaveOptions, Stream, write_full};
use pdfcraft_engine::{Session, optimize};
use pdfcraft_render::{PageRenderer, RenderRequest};

fn showcase() -> Arc<Vec<u8>> {
    Arc::new(std::fs::read(format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))).unwrap())
}

/// `bytes` with every Flate stream that decodes cleanly stored again at Flate's other extreme
/// (stored, no filter): the same data in other bytes, as another program would have written it.
fn recoded(bytes: &[u8]) -> Arc<Vec<u8>> {
    let mut doc = Document::open(Arc::new(bytes.to_vec())).unwrap();
    for num in doc.object_numbers() {
        let r = ObjRef::new(num, doc.generation(num));
        let Object::Stream(s) = &*doc.get(r) else { continue };
        if s.dict.name(b"Filter") != Some(b"FlateDecode") || s.dict.contains(b"DecodeParms") {
            continue;
        }
        let Ok(data) = s.decoded_strict() else { continue };
        let mut dict = s.dict.clone();
        dict.remove(b"Filter");
        dict.remove(b"Length");
        doc.set(r, Object::Stream(Stream::from_raw(dict, data)));
    }
    Arc::new(write_full(&doc, &SaveOptions::default()).unwrap())
}

fn reduced(bytes: Arc<Vec<u8>>, settings: &optimize::Settings) -> (Arc<Vec<u8>>, usize) {
    let mut session = Session::new();
    let id = session.open("combined.pdf", None, bytes, None).unwrap();
    let (out, report) = session.optimize_job(id, settings, &[]).unwrap().run(|_| true).unwrap();
    (out, report.merged)
}

fn render(bytes: &Arc<Vec<u8>>, page: usize) -> Vec<u8> {
    let mut r = PageRenderer::new(bytes.clone(), Default::default());
    let out = r.render(RenderRequest { page, scale: 0.5, ..Default::default() });
    assert!(out.error.is_none(), "{:?}", out.error);
    out.rgba.to_vec()
}

fn mean_difference(a: &[u8], b: &[u8]) -> f64 {
    assert_eq!(a.len(), b.len());
    a.iter().zip(b).map(|(x, y)| f64::from(x.abs_diff(*y))).sum::<f64>() / a.len() as f64
}

#[test]
fn a_file_combined_with_itself_keeps_one_copy_of_each_font_and_image() {
    let one = showcase();
    let session = Session::new();
    let off = optimize::Settings { dedupe_streams: false, ..optimize::Settings::default() };
    let on = optimize::Settings::default();
    assert!(on.dedupe_streams, "on in Reduce File Size");

    // Combined as it is: Combine Files already shares what is the same byte for byte.
    let twice = session.combine(&[("a.pdf".into(), one.clone()), ("b.pdf".into(), one.clone())]).unwrap();
    let (with, _) = reduced(twice.clone(), &on);
    let (without, _) = reduced(twice.clone(), &off);
    assert!(with.len() <= without.len(), "{} > {}", with.len(), without.len());
    eprintln!("showcase twice, byte for byte: combined {} bytes, reduced {} without duplicate removal, {} with", twice.len(), without.len(), with.len());

    // Combined with a copy another program wrote: the same fonts and images in other bytes.
    let other = recoded(&one);
    let mixed = session.combine(&[("a.pdf".into(), one.clone()), ("b.pdf".into(), other)]).unwrap();
    let (with, merged) = reduced(mixed.clone(), &on);
    let (without, _) = reduced(mixed.clone(), &off);
    assert!(merged > 0);
    assert!(with.len() * 10 < without.len() * 8, "{} vs {}", with.len(), without.len());
    eprintln!(
        "showcase and a recoded copy: combined {} bytes, reduced {} without duplicate removal, {} with ({merged} objects merged)",
        mixed.len(),
        without.len(),
        with.len()
    );
    // Both halves still look like the original.
    let pages = pdfcraft_render::inspect(one.clone(), None).unwrap().pages.len();
    for page in [0, pages - 1, pages, 2 * pages - 1] {
        let reference = render(&one, page % pages);
        let d = mean_difference(&reference, &render(&with, page));
        assert!(d < 2.0, "page {page}: {d}");
    }
}

/// A photo-like `w` × `h` RGB picture: smooth noise with a little texture.
fn photo(w: u32, h: u32, seed: u32) -> Vec<u8> {
    let mut px = Vec::with_capacity((w * h * 3) as usize);
    for y in 0..h {
        for x in 0..w {
            let (fx, fy) = (x as f32, y as f32);
            let t = (((x * 7 + y * 13) ^ (x.wrapping_mul(y).wrapping_add(seed))) % 17) as f32;
            px.push((128.0 + 90.0 * (fx / 41.0 + seed as f32).sin() + t).clamp(0.0, 255.0) as u8);
            px.push((110.0 + 80.0 * (fy / 29.0).cos() + t).clamp(0.0, 255.0) as u8);
            px.push(((x + y) * 255 / (w + h)) as u8);
        }
    }
    px
}

/// `pages` pages, each a `w` × `h` photo over 8 × 6 inches, stored as JPEG quality 95.
fn album(pages: u32, w: u32, h: u32) -> Arc<Vec<u8>> {
    use pdfcraft_cos::Dict;
    let mut doc = Document::new_empty();
    let tree = doc.root().and_then(|r| doc.get(r).as_dict().and_then(|d| d.reference(b"Pages"))).unwrap();
    let mut kids = Vec::new();
    for i in 0..pages {
        let mut jpeg = Vec::new();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 95).encode(&photo(w, h, i), w, h, image::ExtendedColorType::Rgb8).unwrap();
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
        p.set(b"Parent".to_vec(), Object::Ref(tree));
        p.set(b"MediaBox".to_vec(), Object::Array(vec![0.into(), 0.into(), 612.into(), 792.into()]));
        p.set(b"Resources".to_vec(), Object::Dict(res));
        p.set(b"Contents".to_vec(), Object::Ref(c));
        kids.push(Object::Ref(doc.add(Object::Dict(p))));
    }
    doc.update_dict(tree, |d| {
        d.set(b"Count".to_vec(), Object::Int(kids.len() as i64));
        d.set(b"Kids".to_vec(), Object::Array(kids));
    })
    .unwrap();
    Arc::new(write_full(&doc, &SaveOptions::default()).unwrap())
}

#[test]
fn a_target_size_is_met_with_the_finest_copy_that_fits() {
    use pdfcraft_engine::optimizer::{TARGET_ATTEMPTS, target_settings};
    let original = album(3, 2400, 1800);
    let mut session = Session::new();
    let id = session.open("album.pdf", None, original.clone(), None).unwrap();
    let base = optimize::Settings::default();
    let (reduced, _) = session.optimize_job(id, &base, &[]).unwrap().run(|_| true).unwrap();

    // Half of what Reduce File Size makes.
    let budget = reduced.len() as u64 / 2;
    let mut fractions = Vec::new();
    let ((bytes, _), found) = session
        .target_size_job(id, &base, &[], budget)
        .unwrap()
        .run(|stage| {
            fractions.push(stage.fraction());
            true
        })
        .unwrap();
    eprintln!("album {} bytes, Reduce {} bytes, target {budget}: {} bytes, {found:?}", original.len(), reduced.len(), bytes.len());
    assert!(found.reached && bytes.len() as u64 <= budget, "{found:?}");
    assert!(found.attempts <= TARGET_ATTEMPTS && found.level > 0.0 && found.level < 1.0, "{found:?}");
    assert!(fractions.iter().all(|f| (0.0..=1.0).contains(f)));
    // Coarser than the level found is smaller, finer doesn't fit: the search narrowed it down.
    let finer = target_settings(&base, (found.level - 1.0 / 16.0).max(0.0));
    let (finer_bytes, _) = session.optimize_job(id, &finer, &[]).unwrap().run(|_| true).unwrap();
    assert!(finer_bytes.len() as u64 > budget || found.level <= 1.0 / 16.0, "{} ≤ {budget}", finer_bytes.len());
    let page = render(&bytes, 0);
    assert_eq!(page.len(), render(&original, 0).len());

    // Out of reach: the coarsest copy, said to be over.
    let ((bytes, _), found) = session.target_size_job(id, &base, &[], 2_000).unwrap().run(|_| true).unwrap();
    assert!(!found.reached && found.level == 1.0 && found.attempts == 2 && bytes.len() > 2_000, "{found:?}");
    // Already within: the finest copy, in one try.
    let ((_, _), found) = session.target_size_job(id, &base, &[], original.len() as u64).unwrap().run(|_| true).unwrap();
    assert!(found.reached && found.level == 0.0 && found.attempts == 1, "{found:?}");
    // Cancelled.
    let r = session.target_size_job(id, &base, &[], budget).unwrap().run(|_| false);
    assert!(matches!(r, Err(pdfcraft_engine::EditError::Cancelled)));
}

#[test]
fn a_size_estimate_is_exact_for_a_short_document_and_close_for_a_long_one() {
    let mut session = Session::new().with_clock(|| 1_700_000_000); // The same modification date in every copy.
    let settings = optimize::Settings::default();
    let short = session.open("album.pdf", None, album(2, 1200, 900), None).unwrap();
    let (estimate, exact) = session.estimate_optimized_size(short, &settings, &[]).unwrap();
    let (bytes, _) = session.optimize_job(short, &settings, &[]).unwrap().run(|_| true).unwrap();
    assert!(exact);
    assert_eq!(estimate, bytes.len() as u64);

    // Twelve pages, sampled as a document past the size optimized whole would be.
    let long = session.open("long.pdf", None, album(12, 1200, 900), None).unwrap();
    let (estimate, exact) = session.estimate_optimized_size_within(long, &settings, &[], 0).unwrap();
    let (bytes, _) = session.optimize_job(long, &settings, &[]).unwrap().run(|_| true).unwrap();
    eprintln!("12-page album: estimated {estimate} bytes from 8 pages, optimized {}", bytes.len());
    assert!(!exact);
    let ratio = estimate as f64 / bytes.len() as f64;
    assert!((0.8..1.25).contains(&ratio), "estimated {estimate}, optimized {}", bytes.len());
    // The showcase is small enough to optimize whole.
    let showcase = session.open("showcase.pdf", None, showcase(), None).unwrap();
    let (estimate, exact) = session.estimate_optimized_size(showcase, &settings, &[]).unwrap();
    assert!(exact);
    let (bytes, _) = session.optimize_job(showcase, &settings, &[]).unwrap().run(|_| true).unwrap();
    assert_eq!(estimate, bytes.len() as u64);
}
