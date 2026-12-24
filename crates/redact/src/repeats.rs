//! Copies of redacted text outside the pages (Maestro PDF): the document information, the XMP
//! packet and the bookmarks often repeat a title or a name that a redaction has just removed from
//! a page. [`removed_text`] reads what the marks are about to remove, and [`clear`] then takes it
//! out of those three places. Anything else hidden in the file is Sanitize Document's work.

use std::collections::HashSet;

use pdfcraft_content::Matrix;
use pdfcraft_cos::{Document, ObjRef, Object, PdfString, Stream};

use crate::interp::{Mode, Removed, Scope, process};
use crate::{Mark, RedactError, Report, page_streams};

/// What a removed phrase leaves in a title.
const BLANK: &str = "[redacted]";
/// Shorter phrases are words and initials that say nothing on their own.
const MIN_LETTERS: usize = 4;
/// A title that stands whole in the removed text goes entirely, unless it is a common short word.
const MIN_WHOLE_TITLE: usize = 8;
/// Phrases looked for (a redacted book would otherwise be compared with every bookmark).
const MAX_PHRASES: usize = 20_000;
const MAX_XMP: usize = 16 << 20;

/// The text the marks on `pages` (all when `None`) will remove, one entry per text operator, in
/// page order. Pages that can't be read are left out: applying refuses those.
pub fn removed_text(doc: &Document, pages: Option<&[usize]>) -> Vec<String> {
    let marks = crate::marks(doc);
    let list = pdfcraft_model::pages(doc);
    let mut wanted: Vec<usize> = marks.iter().map(|m| m.page).filter(|p| pages.is_none_or(|w| w.contains(p))).collect();
    wanted.sort_unstable();
    wanted.dedup();
    let mut images = pdfcraft_cos::ImageBudget::new(doc);
    let mut out: Vec<String> = Vec::new();
    for page_index in wanted {
        let Some(page) = list.get(page_index) else { continue };
        let Ok((_, data)) = page_streams(doc, &page.dict, page_index) else { continue };
        let rects: Vec<[f64; 4]> = marks.iter().filter(|m: &&Mark| m.page == page_index).flat_map(|m| m.rects.iter().copied()).collect();
        let resources = page.dict.get(b"Resources").and_then(|r| doc.resolve(r).as_dict().cloned()).unwrap_or_default();
        let mut scratch = doc.clone();
        let mut sink = Report::default();
        let mut scope = Scope::new(&rects, Mode::Apply, &mut sink, pdfcraft_cos::DecodeBudget::page(), &mut images);
        scope.removed = Some(Vec::new());
        process(&mut scratch, &mut scope, &data, &resources, Matrix::IDENTITY);
        let removed: Vec<Removed> = scope.removed.take().unwrap_or_default();
        let mut last = None;
        for r in removed {
            match out.last_mut() {
                Some(line) if last == Some((page_index, r.op, r.rect)) => line.push_str(&r.text),
                _ => out.push(r.text),
            }
            last = Some((page_index, r.op, r.rect));
        }
    }
    out
}

/// Take `removed` (from [`removed_text`]) out of the document information, the XMP packet and the
/// bookmark titles. Returns how many entries changed.
///
/// # Errors
///
/// When an object can't be updated; the caller then drops the whole redaction.
pub fn clear(doc: &mut Document, removed: &[String]) -> Result<usize, RedactError> {
    let mut phrases: Vec<Vec<char>> = Vec::new();
    let mut seen = HashSet::new();
    for text in removed {
        let phrase = folded(&spaced(text.trim_matches(|c: char| !c.is_alphanumeric())));
        if phrase.iter().filter(|c| c.is_alphanumeric()).count() >= MIN_LETTERS && phrases.len() < MAX_PHRASES && seen.insert(phrase.clone()) {
            phrases.push(phrase);
        }
    }
    if phrases.is_empty() {
        return Ok(0);
    }
    // Longest first, so a phrase inside a longer one doesn't break the longer one up.
    phrases.sort_by_key(|p| std::cmp::Reverse(p.len()));
    let whole = folded(&spaced(&removed.join(" ")));
    let mut changed = clear_info(doc, &mut phrases, &whole)?;
    changed += clear_bookmarks(doc, &phrases, &whole)?;
    changed += clear_xmp(doc, &phrases)?;
    Ok(changed)
}

fn spaced(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// One lower-case character per character, so positions in the two agree.
fn folded(s: &str) -> Vec<char> {
    s.chars().map(|c| c.to_lowercase().next().unwrap_or(c)).collect()
}

/// Where `needle` stands in `hay` from `from` on, as whole words.
fn find_words(hay: &[char], needle: &[char], from: usize) -> Option<usize> {
    let first = *needle.first()?;
    let edge = |i: Option<&char>| i.is_none_or(|c| !c.is_alphanumeric());
    let last_start = hay.len().checked_sub(needle.len())?;
    (from..=last_start).find(|&i| {
        hay.get(i) == Some(&first)
            && hay.get(i..i + needle.len()) == Some(needle)
            && edge(i.checked_sub(1).and_then(|p| hay.get(p)))
            && edge(hay.get(i + needle.len()))
    })
}

/// `value` with every phrase replaced by [`BLANK`], or `None` when it holds none.
fn without(value: &str, phrases: &[Vec<char>]) -> Option<String> {
    let mut chars: Vec<char> = value.chars().collect();
    let mut hit = false;
    for phrase in phrases {
        let mut from = 0;
        loop {
            let fold: Vec<char> = chars.iter().map(|c| c.to_lowercase().next().unwrap_or(*c)).collect();
            let Some(at) = find_words(&fold, phrase, from) else { break };
            chars.splice(at..at + phrase.len(), BLANK.chars());
            from = at + BLANK.len();
            hit = true;
        }
    }
    hit.then(|| chars.into_iter().collect())
}

/// A title's new wording: [`BLANK`] alone when the removed text holds the whole title.
fn retitled(value: &str, phrases: &[Vec<char>], whole: &[char]) -> Option<String> {
    let value = spaced(value);
    let title = folded(&value);
    if title.len() >= MIN_WHOLE_TITLE && find_words(whole, &title, 0).is_some() {
        return Some(BLANK.to_owned());
    }
    without(&value, phrases)
}

/// The document information. A value that goes entirely is looked for in the XMP packet too, which
/// repeats it.
fn clear_info(doc: &mut Document, phrases: &mut Vec<Vec<char>>, whole: &[char]) -> Result<usize, RedactError> {
    let Some(entry) = doc.trailer().get(b"Info").cloned() else { return Ok(0) };
    let Some(mut info) = doc.resolve(&entry).as_dict().cloned() else { return Ok(0) };
    let mut updates = Vec::new();
    for (key, value) in info.iter() {
        let Some(text) = doc.resolve(value).as_string().map(PdfString::to_text) else { continue };
        if let Some(new) = retitled(&text, phrases, whole) {
            updates.push((key.clone(), new, folded(&spaced(&text))));
        }
    }
    let changed = updates.len();
    for (key, new, old) in updates {
        if new == BLANK {
            info.remove(&key);
            phrases.push(old);
        } else {
            info.set(key, Object::String(PdfString::text(&new)));
        }
    }
    if changed > 0 {
        match entry.as_ref() {
            Some(r) => doc.set(r, Object::Dict(info)),
            None => doc.trailer_mut().set(b"Info".to_vec(), Object::Dict(info)),
        }
        phrases.sort_by_key(|p| std::cmp::Reverse(p.len()));
    }
    Ok(changed)
}

fn clear_bookmarks(doc: &mut Document, phrases: &[Vec<char>], whole: &[char]) -> Result<usize, RedactError> {
    let first = |d: Option<&Object>, key: &[u8]| d.and_then(|o| o.as_dict().and_then(|d| d.get(key)).and_then(Object::as_ref));
    let Some(root) = doc.root() else { return Ok(0) };
    let Some(outlines) = doc.get(root).as_dict().and_then(|c| c.get(b"Outlines").cloned()) else { return Ok(0) };
    let mut open: Vec<ObjRef> = first(Some(&doc.resolve(&outlines)), b"First").into_iter().collect();
    let mut seen = HashSet::new();
    let mut updates = Vec::new();
    while let Some(item) = open.pop() {
        if !seen.insert(item) {
            continue;
        }
        let object = doc.get(item);
        open.extend(first(Some(&object), b"Next"));
        open.extend(first(Some(&object), b"First"));
        let Some(title) = object.as_dict().and_then(|d| d.get(b"Title")).and_then(|t| doc.resolve(t).as_string().map(PdfString::to_text)) else {
            continue;
        };
        if let Some(new) = retitled(&title, phrases, whole) {
            updates.push((item, new));
        }
    }
    let changed = updates.len();
    for (item, new) in updates {
        doc.update_dict(item, |d| d.set(b"Title".to_vec(), Object::String(PdfString::text(&new))))?;
    }
    Ok(changed)
}

/// The catalog's XMP packet. One that can't be read as text goes entirely: what it repeats can't
/// be told.
fn clear_xmp(doc: &mut Document, phrases: &[Vec<char>]) -> Result<usize, RedactError> {
    let Some(root) = doc.root() else { return Ok(0) };
    let Some(entry) = doc.get(root).as_dict().and_then(|c| c.get(b"Metadata").cloned()) else { return Ok(0) };
    let object = doc.resolve(&entry);
    let Object::Stream(stream) = &*object else { return Ok(0) };
    let text = stream.decoded_within(MAX_XMP).ok().and_then(|b| String::from_utf8(b).ok());
    let (Some(text), Some(reference)) = (text, entry.as_ref()) else {
        doc.update_dict(root, |c| {
            c.remove(b"Metadata");
        })?;
        return Ok(1);
    };
    // As the packet writes them.
    let escaped: Vec<Vec<char>> =
        phrases.iter().map(|p| p.iter().collect::<String>().replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").chars().collect()).collect();
    let Some(new) = without(&text, &escaped) else { return Ok(0) };
    let mut dict = stream.dict.clone();
    dict.remove(b"Filter");
    dict.remove(b"DecodeParms");
    doc.set(reference, Object::Stream(Stream::from_raw(dict, new.into_bytes())));
    Ok(1)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn phrases(list: &[&str]) -> Vec<Vec<char>> {
        list.iter().map(|p| folded(p)).collect()
    }

    #[test]
    fn phrases_go_as_whole_words_in_any_case() {
        let p = phrases(&["jane doe"]);
        assert_eq!(without("Letter to JANE DOE, 2024", &p).as_deref(), Some("Letter to [redacted], 2024"));
        assert_eq!(without("Jane Doer", &p), None);
        assert_eq!(without("Jane Doe and Jane Doe", &p).as_deref(), Some("[redacted] and [redacted]"));
        assert_eq!(without("", &p), None);
    }

    #[test]
    fn a_title_inside_the_removed_text_goes_entirely_unless_short() {
        let whole = folded("The quarterly results for Acme are index");
        assert_eq!(retitled("Quarterly results", &[], &whole).as_deref(), Some(BLANK));
        assert_eq!(retitled("Index", &[], &whole), None);
        assert_eq!(retitled("Yearly results", &[], &whole), None);
    }
}
