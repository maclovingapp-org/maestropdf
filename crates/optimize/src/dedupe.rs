//! Duplicate removal: a font program, image, colour profile or form stored more than once is
//! kept once, and everything that used a copy uses the one kept.
//!
//! `pdfcraft_organize::dedupe_resources` merges objects that are the same byte for byte, a font
//! dictionary once its font file has merged, and so on to a fixpoint. Copies of a stream that were
//! encoded differently (Flate at another level, by another program, with a predictor or without)
//! aren't the same bytes, though they hold the same data; here, first, streams whose dictionaries
//! agree apart from how the data is encoded (`/Filter`, `/DecodeParms`, `/Length`, `/DL`) and whose
//! data decodes to the same bytes are all given the smallest one's encoding, and then are merged as
//! identical. The two take turns, as a merge can make two dictionaries the same (an image whose
//! `/SMask`s merged), a few rounds at most.
//!
//! The data is decoded strictly, within the run's [`ImageBudget`]: a stream that doesn't decode
//! cleanly, or past the allowance, or whose filters or parameters can't be read for certain, or
//! that ends in an image codec (JPEG, JPEG 2000, JBIG2, CCITT), is compared as it is stored.

use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::Arc;

use pdfcraft_cos::{Dict, Document, ImageBudget, ObjRef, Object, Stream, serialize};
use pdfcraft_filters::Filter;

use crate::{OptimizeError, Stage};

/// The dictionary entries that say how the data is encoded, not what it is.
const ENCODING: [&[u8]; 4] = [b"Length", b"Filter", b"DecodeParms", b"DL"];

/// The most rounds of making encodings agree and merging.
const ROUNDS: usize = 4;

/// The most one stream may decode to, to be compared by its data (a page of a scan in RGB at
/// 600 dpi takes about 100 MB).
const MAX_COMPARED: usize = 256 << 20;

/// Removes duplicate streams and the resources that hold them; the number of objects removed.
pub(crate) fn run(doc: &mut Document, progress: &mut dyn FnMut(Stage) -> bool, budget: &mut ImageBudget) -> Result<usize, OptimizeError> {
    let mut removed = 0;
    for _ in 0..ROUNDS {
        if !progress(Stage::Duplicates) {
            return Err(OptimizeError::Cancelled);
        }
        let unified = unify_encodings(doc, budget);
        let all: Vec<ObjRef> = doc.object_numbers().into_iter().map(|n| ObjRef::new(n, doc.generation(n))).collect();
        let merged = pdfcraft_organize::dedupe_resources(doc, &all, false);
        removed += merged;
        if unified == 0 || merged == 0 {
            break;
        }
    }
    Ok(removed)
}

/// What a stream's dictionary says apart from its encoding, with keys in order: streams that agree
/// on it hold the same kind of thing.
fn shape(s: &Stream) -> Vec<u8> {
    let mut entries: Vec<(&Vec<u8>, &Object)> = s.dict.iter().filter(|(k, _)| !ENCODING.contains(&k.as_slice())).collect();
    entries.sort_by(|a, b| a.0.cmp(b.0));
    let mut out = Vec::new();
    for (k, v) in entries {
        out.extend_from_slice(&(k.len() as u64).to_le_bytes());
        out.extend_from_slice(k);
        let mut value = Vec::new();
        serialize(v, &mut value);
        out.extend_from_slice(&(value.len() as u64).to_le_bytes());
        out.extend_from_slice(&value);
    }
    out
}

/// Whether a stream may be given another's encoding: not a cross-reference or object stream, which
/// the writer makes again, nor one whose data is in an external file.
fn eligible(s: &Stream) -> bool {
    !matches!(s.dict.name(b"Type"), Some(b"XRef" | b"ObjStm")) && !s.dict.contains(b"F")
}

/// The data `s` holds: decoded, when its filters are all general ones named directly with direct
/// integer parameters and it decodes cleanly within `budget`; otherwise `None`, and it is compared
/// as stored.
fn decoded(s: &Stream, budget: &mut ImageBudget) -> Option<Vec<u8>> {
    let direct_names = match s.dict.get(b"Filter") {
        None => true,
        Some(Object::Name(_)) => true,
        Some(Object::Array(a)) => a.iter().all(|f| f.as_name().is_some()),
        _ => false,
    };
    let direct_parms = match s.dict.get(b"DecodeParms") {
        None | Some(Object::Null) => true,
        Some(Object::Dict(d)) => d.iter().all(|(_, v)| matches!(v, Object::Int(_))),
        Some(Object::Array(a)) => a.iter().all(|p| match p {
            Object::Null => true,
            Object::Dict(d) => d.iter().all(|(_, v)| matches!(v, Object::Int(_))),
            _ => false,
        }),
        _ => false,
    };
    if !direct_names || !direct_parms {
        return None;
    }
    let names = match s.dict.get(b"Filter") {
        Some(Object::Name(n)) => vec![n.as_slice()],
        Some(Object::Array(a)) => a.iter().filter_map(Object::as_name).collect(),
        _ => Vec::new(),
    };
    if names.contains(&&b"Crypt"[..]) {
        return None;
    }
    let chain = s.filters();
    if chain.iter().any(|(f, _)| !f.is_decodable() || matches!(f, Filter::Unknown(_))) {
        return None;
    }
    if chain.is_empty() {
        return (s.raw.len() <= MAX_COMPARED).then(|| s.raw.to_vec());
    }
    budget.decode_chain(&chain, &s.raw, MAX_COMPARED).ok()
}

/// What two streams of one shape are compared by: their data, decoded or as stored with its
/// encoding.
#[derive(PartialEq, Eq, Hash)]
enum Content {
    Decoded(u64, usize),
    Stored(u64, usize),
}

fn content_key(s: &Stream, budget: &mut ImageBudget) -> Content {
    let hash = |bytes: &[u8], extra: &[u8]| {
        let mut h = DefaultHasher::new();
        bytes.hash(&mut h);
        extra.hash(&mut h);
        h.finish()
    };
    match decoded(s, budget) {
        Some(data) => Content::Decoded(hash(&data, &[]), data.len()),
        None => {
            let mut encoding = Vec::new();
            for k in [&b"Filter"[..], b"DecodeParms"] {
                if let Some(v) = s.dict.get(k) {
                    serialize(v, &mut encoding);
                }
                encoding.push(0);
            }
            Content::Stored(hash(&s.raw, &encoding), s.raw.len())
        }
    }
}

/// Gives each set of streams of one shape and the same data the encoding of the smallest of them
/// (the same bytes, so that they then merge); how many streams changed.
fn unify_encodings(doc: &mut Document, budget: &mut ImageBudget) -> usize {
    let mut shapes: HashMap<Vec<u8>, Vec<(ObjRef, Arc<Object>)>> = HashMap::new();
    for num in doc.object_numbers() {
        let r = ObjRef::new(num, doc.generation(num));
        let object = doc.get(r);
        if let Object::Stream(s) = &*object
            && eligible(s)
        {
            shapes.entry(shape(s)).or_default().push((r, object.clone()));
        }
    }
    let mut changed = 0;
    let mut groups: Vec<Vec<(ObjRef, Arc<Object>)>> = shapes.into_values().filter(|g| g.len() > 1).collect();
    groups.sort_by_key(|g| g.first().map(|(r, _)| r.num));
    for group in groups {
        // All stored alike already: identical, and merged as they are.
        let first_raw = group.first().and_then(|(_, o)| if let Object::Stream(s) = &**o { Some(s.raw.clone()) } else { None });
        if group.iter().all(|(_, o)| matches!(&**o, Object::Stream(s) if Some(&s.raw) == first_raw.as_ref())) {
            continue;
        }
        let mut by_content: HashMap<Content, Vec<(ObjRef, Arc<Object>)>> = HashMap::new();
        for (r, o) in group {
            let Object::Stream(s) = &*o else { continue };
            let key = content_key(s, budget);
            by_content.entry(key).or_default().push((r, o));
        }
        for (key, members) in by_content {
            if members.len() < 2 {
                continue;
            }
            changed += unify(doc, &key, &members, budget);
        }
    }
    changed
}

/// Gives the members of one shape and one content key the smallest member's encoding, those whose
/// data really is the same as its (a hash isn't proof).
fn unify(doc: &mut Document, key: &Content, members: &[(ObjRef, Arc<Object>)], budget: &mut ImageBudget) -> usize {
    let stored = |o: &Object| match o {
        Object::Stream(s) => crate::stored_len(s).unwrap_or(usize::MAX),
        _ => usize::MAX,
    };
    let Some((_, smallest)) = members.iter().min_by_key(|(r, o)| (stored(o), r.num)) else { return 0 };
    let Object::Stream(kept) = &**smallest else { return 0 };
    let reference = match key {
        Content::Decoded(..) => decoded(kept, budget),
        Content::Stored(..) => None,
    };
    let mut changed = 0;
    for (r, o) in members {
        let Object::Stream(s) = &**o else { continue };
        if s.raw == kept.raw && same_encoding(&s.dict, &kept.dict) {
            continue;
        }
        let same = match key {
            Content::Decoded(..) => reference.is_some() && decoded(s, budget) == reference,
            Content::Stored(..) => s.raw == kept.raw && same_encoding(&s.dict, &kept.dict),
        };
        if same {
            let mut copy = kept.clone();
            // The kept stream's encoding, under this one's own dictionary otherwise (which is the
            // same, key order aside).
            let mut dict = s.dict.clone();
            for k in ENCODING {
                dict.remove(k);
                if let Some(v) = kept.dict.get(k) {
                    dict.set(k.to_vec(), v.clone());
                }
            }
            copy.dict = dict;
            doc.set(*r, Object::Stream(copy));
            changed += 1;
        }
    }
    changed
}

fn same_encoding(a: &Dict, b: &Dict) -> bool {
    [&b"Filter"[..], b"DecodeParms"].iter().all(|k| a.get(k) == b.get(k))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stream(dict: Dict, data: &[u8], flate: bool) -> Object {
        Object::Stream(if flate { Stream::flate(dict, data) } else { Stream::from_raw(dict, data.to_vec()) })
    }

    #[test]
    fn streams_with_the_same_data_encoded_differently_merge() {
        let mut doc = Document::new_empty();
        let program = b"%!PS-AdobeFont-1.0 a font program".repeat(40);
        let mut d = Dict::new();
        d.set(b"Length1".to_vec(), Object::Int(program.len() as i64));
        let plain = doc.add(stream(d.clone(), &program, false));
        let packed = doc.add(stream(d.clone(), &program, true));
        let other = doc.add(stream(d, b"another program", true));
        let font = |doc: &mut Document, file: ObjRef| {
            let mut fd = Dict::new();
            fd.set(b"Type".to_vec(), Object::name("FontDescriptor"));
            fd.set(b"FontFile".to_vec(), Object::Ref(file));
            doc.add(Object::Dict(fd))
        };
        let (a, b, c) = (font(&mut doc, plain), font(&mut doc, packed), font(&mut doc, other));
        let mut holder = Dict::new();
        holder.set(b"Fonts".to_vec(), Object::Array(vec![Object::Ref(a), Object::Ref(b), Object::Ref(c)]));
        let h = doc.add(Object::Dict(holder));
        let mut budget = ImageBudget::with_work(u64::MAX);
        let removed = run(&mut doc, &mut |_| true, &mut budget).unwrap();
        assert_eq!(removed, 2, "the font file and then its descriptor");
        let fonts = doc.get(h).as_dict().unwrap().get(b"Fonts").unwrap().as_array().unwrap().clone();
        assert_eq!(fonts[0], fonts[1]);
        assert_ne!(fonts[0], fonts[2]);
        // The kept copy is the compressed one, and still holds the program.
        let Object::Ref(kept) = fonts[0] else { panic!() };
        let file = doc.get(kept).as_dict().unwrap().reference(b"FontFile").unwrap();
        let Object::Stream(s) = &*doc.get(file) else { panic!() };
        assert_eq!(s.dict.name(b"Filter"), Some(&b"FlateDecode"[..]));
        assert_eq!(s.decoded_strict().unwrap(), program);
    }

    #[test]
    fn different_dictionaries_or_data_stay_apart() {
        let mut doc = Document::new_empty();
        let mut a = Dict::new();
        a.set(b"Subtype".to_vec(), Object::name("Image"));
        a.set(b"Width".to_vec(), Object::Int(4));
        let mut b = a.clone();
        b.set(b"Width".to_vec(), Object::Int(2));
        let x = doc.add(stream(a.clone(), &[1; 64], false));
        let y = doc.add(stream(b, &[1; 64], true));
        let z = doc.add(stream(a, &[2; 64], true));
        let mut budget = ImageBudget::with_work(u64::MAX);
        assert_eq!(run(&mut doc, &mut |_| true, &mut budget).unwrap(), 0);
        for r in [x, y, z] {
            assert!(doc.object_numbers().contains(&r.num));
        }
    }

    #[test]
    fn damaged_or_codec_data_is_compared_as_stored() {
        let mut doc = Document::new_empty();
        let mut d = Dict::new();
        d.set(b"Filter".to_vec(), Object::name("FlateDecode"));
        // Truncated Flate: a tolerant decoder reads the same start from both, but they differ.
        let full = pdfcraft_filters::encode_flate(&b"0 0 m 10 10 l S\n".repeat(50));
        let a = doc.add(Object::Stream(Stream::from_raw(d.clone(), full[..full.len() / 2].to_vec())));
        let b = doc.add(Object::Stream(Stream::from_raw(d, full[..full.len() / 2 + 1].to_vec())));
        let mut jpeg = Dict::new();
        jpeg.set(b"Filter".to_vec(), Object::name("DCTDecode"));
        let j1 = doc.add(Object::Stream(Stream::from_raw(jpeg.clone(), vec![0xFF, 0xD8, 1])));
        let j2 = doc.add(Object::Stream(Stream::from_raw(jpeg, vec![0xFF, 0xD8, 1])));
        let mut budget = ImageBudget::with_work(u64::MAX);
        assert_eq!(run(&mut doc, &mut |_| true, &mut budget).unwrap(), 1, "only the identical JPEGs");
        let nums = doc.object_numbers();
        assert!(nums.contains(&a.num) && nums.contains(&b.num));
        assert_eq!(nums.contains(&j1.num) as u8 + nums.contains(&j2.num) as u8, 1);
    }

    #[test]
    fn cancelling_stops_the_pass() {
        let mut doc = Document::new_empty();
        let mut budget = ImageBudget::with_work(u64::MAX);
        assert!(matches!(run(&mut doc, &mut |_| false, &mut budget), Err(OptimizeError::Cancelled)));
    }
}
