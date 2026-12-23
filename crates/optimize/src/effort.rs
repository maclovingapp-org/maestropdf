//! The Maximum preset's extra work, after the clean-up.
//!
//! - **Harder Flate** (`max_effort`): every Flate stream is inflated (strictly, its predictor
//!   left applied, so its parameters stay true) and deflated again by Zopfli, kept when smaller.
//!   Zopfli takes about a hundred times zlib's time, so past [`MAX_ZOPFLI_BYTES`] in a run the rest
//!   get zlib's level 9.
//! - **Rounded numbers** (`round_numbers`): the numbers in page content and form XObjects are
//!   written with five significant digits, and at least two decimals (0.01 pt is a seven-
//!   thousandth of an inch), at most eight: `612.34567` becomes `612.35`, `0.0123456` `0.012346`.
//!   Each number keeps its own precision, so nothing drawn under a large scale moves more than its
//!   neighbours. A stream is rewritten only when that makes it smaller, and only when it reads back
//!   whole.

use pdfcraft_content::{Op, parse, serialize_ops};
use pdfcraft_cos::{DecodeBudget, Dict, Document, ImageBudget, ObjRef, Object, Stream};
use pdfcraft_filters::{Filter, Params};

use crate::images::content_bytes;
use crate::{OptimizeError, Stage};

/// The most bytes (inflated) Zopfli compresses in one run; past it, level 9.
pub(crate) const MAX_ZOPFLI_BYTES: usize = 48 << 20;
/// The largest stream (inflated) deflated again at all.
const MAX_INFLATED: usize = 256 << 20;

/// Zopfli's rounds for an input of `len` bytes: more for small ones, where they pay, fewer for
/// large ones, where each round takes long.
fn iterations(len: usize) -> u64 {
    match len {
        0..=0x3_FFFF => 10,
        0x4_0000..=0x1F_FFFF => 4,
        _ => 2,
    }
}

/// A stream to deflate again: its object, its inflated data, its stored size, and Zopfli's rounds
/// (0 for zlib's level 9).
type Job = (ObjRef, Vec<u8>, usize, u64);

/// Deflates every Flate stream again as hard as Zopfli can, on every core; how many came out
/// smaller. `progress` is asked between batches of streams.
pub(crate) fn deflate_harder(doc: &mut Document, progress: &mut dyn FnMut(Stage) -> bool, budget: &mut ImageBudget) -> Result<usize, OptimizeError> {
    let threads = std::thread::available_parallelism().map_or(1, std::num::NonZeroUsize::get).clamp(1, 16);
    let mut zopflied = 0usize;
    let mut changed = 0;
    let mut batch: Vec<Job> = Vec::new();
    let mut batch_bytes = 0usize;
    let mut flush = |doc: &mut Document, batch: &mut Vec<Job>| {
        let jobs = std::mem::take(batch);
        let coded = deflate_all(&jobs, threads);
        for ((r, _, before, _), raw) in jobs.into_iter().zip(coded) {
            let Some(raw) = raw.filter(|raw| raw.len() < before) else { continue };
            let Object::Stream(s) = &*doc.get(r) else { continue };
            let mut dict = s.dict.clone();
            dict.remove(b"Length");
            doc.set(r, Object::Stream(Stream::from_raw(dict, raw)));
            changed += 1;
        }
    };
    for num in doc.object_numbers() {
        let r = ObjRef::new(num, doc.generation(num));
        let object = doc.get(r);
        let Object::Stream(s) = &*object else { continue };
        let flate = match s.dict.get(b"Filter") {
            Some(Object::Name(n)) => n == b"FlateDecode",
            Some(Object::Array(a)) => matches!(a.as_slice(), [Object::Name(n)] if n == b"FlateDecode"),
            _ => false,
        };
        // Cross-reference and object streams are written again on save; metadata stays as it is.
        if !flate || s.dict.contains(b"F") || matches!(s.dict.name(b"Type"), Some(b"XRef" | b"ObjStm" | b"Metadata")) || s.raw.len() < 64 {
            continue;
        }
        // Inflated only: a predictor's rows stay as they are, and so do its parameters.
        let Ok(inflated) = budget.decode_chain(&[(Filter::Flate, Params::default())], &s.raw, MAX_INFLATED) else { continue };
        let rounds = if zopflied.saturating_add(inflated.len()) <= MAX_ZOPFLI_BYTES {
            zopflied += inflated.len();
            iterations(inflated.len())
        } else {
            0
        };
        batch_bytes += inflated.len();
        batch.push((r, inflated, s.raw.len(), rounds));
        if batch.len() >= threads * 8 || batch_bytes >= 8 << 20 {
            if !progress(Stage::CleanUp) {
                return Err(OptimizeError::Cancelled);
            }
            flush(doc, &mut batch);
            batch_bytes = 0;
        }
    }
    if !progress(Stage::CleanUp) {
        return Err(OptimizeError::Cancelled);
    }
    flush(doc, &mut batch);
    Ok(changed)
}

/// Each job's data deflated again, spread over `threads`; a job whose thread failed has `None`.
fn deflate_all(jobs: &[Job], threads: usize) -> Vec<Option<Vec<u8>>> {
    let code = |data: &[u8], rounds: u64| if rounds == 0 { pdfcraft_filters::encode_flate_best(data) } else { pdfcraft_filters::encode_flate_max(data, rounds) };
    if threads <= 1 || jobs.len() <= 1 {
        return jobs.iter().map(|(_, data, _, rounds)| Some(code(data, *rounds))).collect();
    }
    // Largest first, each thread taking the next job left.
    let mut order: Vec<usize> = (0..jobs.len()).collect();
    order.sort_by_key(|&i| std::cmp::Reverse(jobs.get(i).map_or(0, |j| j.1.len())));
    let next = std::sync::atomic::AtomicUsize::new(0);
    let results: Vec<std::sync::Mutex<Option<Vec<u8>>>> = (0..jobs.len()).map(|_| std::sync::Mutex::new(None)).collect();
    std::thread::scope(|scope| {
        for _ in 0..threads.min(jobs.len()) {
            scope.spawn(|| {
                loop {
                    let k = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    let Some(&i) = order.get(k) else { break };
                    let (Some((_, data, _, rounds)), Some(slot)) = (jobs.get(i), results.get(i)) else { break };
                    let coded = code(data, *rounds);
                    if let Ok(mut slot) = slot.lock() {
                        *slot = Some(coded);
                    }
                }
            });
        }
    });
    results.into_iter().map(|m| m.into_inner().ok().flatten()).collect()
}

/// `v` with five significant digits, at least two decimals and at most eight.
pub(crate) fn rounded(v: f64) -> f64 {
    if !v.is_finite() || v.fract() == 0.0 {
        return v;
    }
    let magnitude = v.abs();
    let decimals = if magnitude >= 1.0 {
        let digits = magnitude.log10().floor() as i32 + 1;
        (5 - digits).max(2)
    } else {
        let zeros = (-magnitude.log10()).floor() as i32;
        zeros + 5
    }
    .clamp(2, 8);
    let k = 10f64.powi(decimals);
    let r = (v * k).round() / k;
    if r.is_finite() { r } else { v }
}

fn round_object(o: &mut Object) {
    match o {
        Object::Real(v) => {
            let r = rounded(*v);
            *o = if r.fract() == 0.0 && r.abs() < 1e15 { Object::Int(r as i64) } else { Object::Real(r) };
        }
        Object::Array(a) => a.iter_mut().for_each(round_object),
        _ => {}
    }
}

/// `data`'s operators with their numbers rounded, written again; `None` when it doesn't read
/// back whole.
fn rounded_content(data: &[u8]) -> Option<Vec<u8>> {
    let parsed = parse(data);
    if parsed.skipped > 0 || parsed.ambiguous_images > 0 {
        return None;
    }
    let ops: Vec<Op> = parsed
        .ops
        .into_iter()
        .map(|mut op| {
            op.operands.iter_mut().for_each(round_object);
            op
        })
        .collect();
    let out = serialize_ops(&ops);
    // What was written reads back as the same operators.
    let again = parse(&out);
    (again.skipped == 0 && again.ops.len() == ops.len()).then_some(out)
}

/// Rounds the numbers of the pages' content and of every form XObject; the streams rewritten.
pub(crate) fn round_numbers(doc: &mut Document, pages: &[ObjRef], progress: &mut dyn FnMut(Stage) -> bool) -> Result<usize, OptimizeError> {
    let mut changed = 0;
    for &page in pages {
        if !progress(Stage::CleanUp) {
            return Err(OptimizeError::Cancelled);
        }
        let Some(contents) = doc.get(page).as_dict().and_then(|d| d.get(b"Contents").cloned()) else { continue };
        let Some(data) = content_bytes(doc, &contents, &mut DecodeBudget::page()) else { continue };
        let Some(out) = rounded_content(&data) else { continue };
        let stored = |o: &Object| -> usize {
            match &*doc.resolve(o) {
                Object::Stream(s) => s.raw.len(),
                Object::Array(a) => a.iter().map(|p| if let Object::Stream(s) = &*doc.resolve(p) { s.raw.len() } else { 0 }).sum(),
                _ => usize::MAX,
            }
        };
        let before = stored(&contents);
        match &contents {
            Object::Ref(r) => {
                let Object::Stream(s) = &*doc.get(*r) else { continue };
                let new = restored(&s.dict, &out);
                if new.raw.len() < before {
                    doc.set(*r, Object::Stream(new));
                    changed += 1;
                }
            }
            _ => {
                let new = Stream::flate(Dict::new(), &out);
                if new.raw.len() < before {
                    let new = doc.add(Object::Stream(new));
                    doc.update_dict(page, |p| p.set(b"Contents".to_vec(), Object::Ref(new)))?;
                    changed += 1;
                }
            }
        }
    }
    for num in doc.object_numbers() {
        let r = ObjRef::new(num, doc.generation(num));
        let object = doc.get(r);
        let Object::Stream(s) = &*object else { continue };
        if s.dict.name(b"Subtype") != Some(b"Form") || s.dict.contains(b"F") {
            continue;
        }
        if !progress(Stage::CleanUp) {
            return Err(OptimizeError::Cancelled);
        }
        let Some(data) = content_bytes(doc, &Object::Ref(r), &mut DecodeBudget::page()) else { continue };
        let Some(out) = rounded_content(&data) else { continue };
        let new = restored(&s.dict, &out);
        if new.raw.len() < s.raw.len() {
            doc.set(r, Object::Stream(new));
            changed += 1;
        }
    }
    Ok(changed)
}

/// A content stream with `data`, Flate compressed, under `dict` otherwise.
fn restored(dict: &Dict, data: &[u8]) -> Stream {
    let mut d = dict.clone();
    for k in [&b"Filter"[..], b"DecodeParms", b"Length", b"DL"] {
        d.remove(k);
    }
    Stream::flate(d, data)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_keep_five_significant_digits() {
        assert_eq!(rounded(612.34567), 612.35);
        assert_eq!(rounded(12.345678), 12.346);
        assert_eq!(rounded(0.0123456), 0.012346);
        assert_eq!(rounded(-0.5), -0.5);
        assert_eq!(rounded(14_400.123_45), 14_400.12, "two decimals at least");
        assert_eq!(rounded(3.0), 3.0);
        assert_eq!(rounded(1e-12), 0.0, "at most eight decimals");
        assert!(rounded(f64::NAN).is_nan());
    }

    #[test]
    fn content_reads_back_the_same_but_for_its_numbers() {
        let data = b"q 0.333333333 0 0 0.333333333 12.3456789 700.0000001 cm BT /F1 9.87654 Tf [(A) -120.5 (B)] TJ ET 0.5 0.25 0.125 rg 1 2 m 3.14159265 4 l S Q";
        let out = rounded_content(data).unwrap();
        let text = String::from_utf8(out.clone()).unwrap();
        assert!(text.contains("0.33333 0 0 0.33333 12.346 700 cm"), "{text}");
        assert!(text.contains("3.1416 4 l"), "{text}");
        assert!(text.contains("[(A) -120.5 (B)] TJ"), "{text}");
        assert_eq!(parse(&out).ops.len(), parse(data).ops.len());
    }
}
