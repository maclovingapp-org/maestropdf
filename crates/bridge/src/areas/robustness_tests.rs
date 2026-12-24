//! What must hold for any file: redaction leaves nothing behind in the saved file, a failed call
//! never locks the user out of their documents, and long documents stay quick.

use std::fmt::Write as _;
use std::sync::Arc;
use std::time::{Duration, Instant};

use super::convert_protect::{ExportImageFormat, ExportKind, ExportOptions, RedactLook, RedactSearch, RedactSearchMode};
use crate::Engine;

/// Objects (1-based, in order) as a PDF file with a classic cross-reference table.
fn pdf(objects: &[String], trailer: &str) -> Vec<u8> {
    let mut out = String::from("%PDF-1.7\n");
    let mut offsets = Vec::new();
    for (i, body) in objects.iter().enumerate() {
        offsets.push(out.len());
        let _ = write!(out, "{} 0 obj\n{body}\nendobj\n", i + 1);
    }
    let xref = out.len();
    let _ = write!(out, "xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1);
    for o in offsets {
        let _ = write!(out, "{o:010} 00000 n \n");
    }
    let _ = write!(out, "trailer\n<< /Size {} /Root 1 0 R {trailer} >>\nstartxref\n{xref}\n%%EOF\n", objects.len() + 1);
    out.into_bytes()
}

fn stream(dict: &str, data: &str) -> String {
    format!("<< {dict} /Length {} >>\nstream\n{data}\nendstream", data.len())
}

fn long_document(pages: usize) -> Vec<u8> {
    let mut objects = vec![
        "<< /Type /Catalog /Pages 2 0 R >>".to_owned(),
        format!("<< /Type /Pages /Count {pages} /Kids [{}] >>", (0..pages).map(|i| format!("{} 0 R", 4 + 2 * i)).collect::<Vec<_>>().join(" ")),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".to_owned(),
    ];
    for i in 0..pages {
        objects.push(format!(
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents {} 0 R >>",
            5 + 2 * i
        ));
        let lines: String = (0..40).map(|l| format!("(Line {l} of page {i}, the quick brown fox jumps over it) Tj 0 -16 Td ")).collect();
        objects.push(stream("", &format!("BT /F1 11 Tf 50 740 Td {lines} ET")));
    }
    pdf(&objects, "")
}

fn look() -> RedactLook {
    RedactLook {
        fill: Some(vec![0.0; 3]),
        overlay: String::new(),
        font: "helvetica".into(),
        size: 0.0,
        color: vec![1.0, 0.0, 0.0],
        align: 1,
        repeat: false,
        outline: vec![0.9, 0.1, 0.1],
        opacity: 1.0,
        author: "Tester".into(),
    }
}

/// Every place `needle` is found in `bytes`: the raw file, and each object with its stream decoded
/// (as Latin-1/UTF-8 and as UTF-16BE).
fn places(bytes: &[u8], needle: &str) -> Vec<String> {
    let utf16: Vec<u8> = needle.encode_utf16().flat_map(u16::to_be_bytes).collect();
    let has = |hay: &[u8]| hay.windows(needle.len()).any(|w| w.eq_ignore_ascii_case(needle.as_bytes())) || hay.windows(utf16.len()).any(|w| w == utf16);
    let mut out = Vec::new();
    if has(bytes) {
        out.push("the raw file".to_owned());
    }
    for (i, start) in bytes.windows(6).enumerate().filter(|(_, w)| *w == b"stream").map(|(i, _)| (i, i + 6)) {
        if i >= 3 && &bytes[i - 3..i] == b"end" {
            continue;
        }
        let start = start + usize::from(bytes.get(start) == Some(&b'\r'));
        let start = start + usize::from(bytes.get(start) == Some(&b'\n'));
        let mut data = Vec::new();
        let _ = std::io::Read::read_to_end(&mut flate2::read::ZlibDecoder::new(&bytes[start..]), &mut data);
        if has(&data) {
            out.push(format!("the stream at {i}: {}", String::from_utf8_lossy(&data).chars().take(200).collect::<String>()));
        }
    }
    out
}

#[test]
fn applied_redactions_leave_nothing_in_the_saved_file() {
    let secret = "Zanzibar4711";
    let xmp = format!(
        "<?xpacket begin='' id='W5M0MpCehiHzreSzNTczkc9d'?><x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'><rdf:Description rdf:about='' xmlns:dc='http://purl.org/dc/elements/1.1/'><dc:title><rdf:Alt><rdf:li xml:lang='x-default'>About {secret}</rdf:li></rdf:Alt></dc:title></rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end='w'?>"
    );
    let file = pdf(
        &[
            "<< /Type /Catalog /Pages 2 0 R /Outlines 8 0 R /Metadata 10 0 R /AcroForm << /Fields [7 0 R] /DR << /Font << /F1 3 0 R >> >> /DA (/F1 11 Tf 0 g) >> >>".to_owned(),
            "<< /Type /Pages /Count 1 /Kids [4 0 R] >>".to_owned(),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".to_owned(),
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents 5 0 R /Annots [6 0 R 7 0 R] >>".to_owned(),
            stream("", &format!("BT /F1 11 Tf 50 700 Td (Agent {secret} arrives) Tj 0 -100 Td (Nothing here) Tj ET")),
            format!("<< /Type /Annot /Subtype /Link /Rect [80 695 200 712] /A << /S /URI /URI (https://example.com/{secret}) >> >>"),
            format!("<< /Type /Annot /Subtype /Widget /FT /Tx /T (agent) /V ({secret}) /DA (/F1 11 Tf 0 g) /Rect [50 690 200 715] /P 4 0 R /F 4 >>"),
            "<< /Type /Outlines /First 9 0 R /Last 9 0 R /Count 1 >>".to_owned(),
            format!("<< /Title (Chapter {secret}) /Parent 8 0 R /Dest [4 0 R /Fit] >>"),
            stream("/Type /Metadata /Subtype /XML", &xmp),
            format!("<< /Title (Report on {secret}) /Author (Jane) /Keywords ({secret}, travel) >>"),
        ],
        "/Info 11 0 R",
    );
    let engine = Engine::new();
    let doc = engine.open_bytes("secret.pdf".into(), file).unwrap();
    let search = RedactSearch {
        mode: RedactSearchMode::Phrase,
        text: secret.into(),
        words: String::new(),
        case_sensitive: false,
        whole_words: false,
        pattern: String::new(),
    };
    assert!(engine.redact_search(doc.id, search, look()).unwrap().found >= 1);
    engine.apply_redactions(doc.id).unwrap();
    let saved = engine.document_bytes(doc.id).unwrap();
    let left = places(&saved, secret);
    assert!(left.is_empty(), "still in the file: {left:#?}");
    assert_eq!(engine.summary(doc.id).unwrap().author.as_deref(), Some("Jane"), "properties that don't repeat it stay");
    assert!(engine.page_plain_text(doc.id, 0).unwrap().contains("Nothing here"));
}

/// Searching reads every page once; the file itself is read once, not once per page.
#[test]
fn searching_a_long_document_is_quick() {
    let engine = Engine::new();
    let t = Instant::now();
    let doc = engine.open_bytes("long.pdf".into(), long_document(3000)).unwrap();
    let opened = t.elapsed();
    println!("open 3,000 pages: {opened:?}");
    let t = Instant::now();
    let mut hits = 0;
    for page in 0..3000 {
        hits += engine.find_on_page(doc.id, page, format!("page {page},"), false, false).unwrap().len();
    }
    println!("find on 3,000 pages: {:?}", t.elapsed());
    // Reading the file again for every page took 300 times as long as opening it; about 40 now.
    assert!(t.elapsed() < opened * 150, "took {:?}, opening {opened:?}", t.elapsed());
    assert_eq!(hits, 3000 * 40);
    let t = Instant::now();
    engine.thumbnail_move_pages(doc.id, vec![2999], 0).unwrap();
    println!("move a page: {:?}", t.elapsed());
    let t = Instant::now();
    engine.summary(doc.id).unwrap();
    println!("summary: {:?}", t.elapsed());
    let t = Instant::now();
    let thumbs = engine.render_thumbnails(doc.id, (0..40).collect(), 120).unwrap();
    println!("40 thumbnails: {:?}", t.elapsed());
    assert_eq!(thumbs.len(), 40);
    let t = Instant::now();
    engine.document_bytes(doc.id).unwrap();
    println!("save: {:?}", t.elapsed());
}

/// While one file is being read, calls about the others (many come from the app's main thread)
/// don't wait for it.
#[test]
fn opening_a_file_does_not_block_the_others() {
    let engine = Engine::new();
    let small = engine.open_bytes("small.pdf".into(), long_document(1)).unwrap();
    let path = std::env::temp_dir().join(format!("maestro-long-{}.pdf", std::process::id()));
    std::fs::write(&path, long_document(20_000)).unwrap();
    let (opener, file) = (engine.clone(), path.to_string_lossy().into_owned());
    let opening = std::thread::spawn(move || {
        let t = Instant::now();
        opener.open_file(file, None).unwrap();
        t.elapsed()
    });
    let mut worst = Duration::ZERO;
    while !opening.is_finished() {
        let t = Instant::now();
        engine.summary(small.id).unwrap();
        worst = worst.max(t.elapsed());
        std::thread::sleep(Duration::from_millis(1));
    }
    let took = opening.join().unwrap();
    std::fs::remove_file(&path).unwrap();
    println!("opening 20,000 pages took {took:?}; the longest wait meanwhile was {worst:?}");
    assert!(worst < took / 4, "waited {worst:?} of {took:?}");
}

/// A panic inside one call (a bug the engine's guards missed) must not make every later call
/// fail, saving included: that would lose the unsaved changes of all open documents.
#[test]
fn a_panic_in_one_call_does_not_lock_the_documents() {
    let engine = Engine::new();
    let doc = engine.open_bytes("small.pdf".into(), long_document(1)).unwrap();
    let other: Arc<Engine> = engine.clone();
    let crashed = std::thread::spawn(move || {
        let _session = other.lock();
        panic!("simulated");
    });
    assert!(crashed.join().is_err());
    assert_eq!(engine.summary(doc.id).unwrap().pages.len(), 1);
    assert!(engine.document_bytes(doc.id).is_ok());
}

/// Every engine numbers its documents from 1, and Shortcuts actions use an engine of their own:
/// their text must never come from the document open in the window.
#[test]
fn engines_do_not_share_cached_text() {
    let window = Engine::new();
    let open = window.open_bytes("open.pdf".into(), long_document(1)).unwrap();
    assert!(window.page_plain_text(open.id, 0).unwrap().contains("quick brown fox"));
    let file = pdf(
        &[
            "<< /Type /Catalog /Pages 2 0 R >>".to_owned(),
            "<< /Type /Pages /Count 1 /Kids [4 0 R] >>".to_owned(),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".to_owned(),
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents 5 0 R >>".to_owned(),
            stream("", "BT /F1 11 Tf 50 700 Td (Another file) Tj ET"),
        ],
        "",
    );
    let text = crate::shortcuts::shortcut_text(crate::shortcuts::ShortcutFile { name: "other.pdf".into(), bytes: file }).unwrap();
    assert!(text.contains("Another file") && !text.contains("fox"), "{text}");
}

/// A recovery snapshot that could not be written is offered again.
#[test]
fn a_failed_autosave_is_offered_again() {
    let engine = Engine::new();
    let doc = engine.open_bytes("long.pdf".into(), long_document(3)).unwrap();
    engine.thumbnail_move_pages(doc.id, vec![2], 0).unwrap();
    assert_eq!(engine.autosave_snapshots().unwrap().len(), 1);
    assert_eq!(engine.autosave_snapshots().unwrap().len(), 0);
    engine.autosave_failed(doc.id).unwrap();
    assert_eq!(engine.autosave_snapshots().unwrap().len(), 1);
}

/// An export stays in the chosen folder whatever the document is called (an attachment opened from
/// a PDF brings its own name), and never replaces a file that is already there.
#[test]
fn exports_stay_in_their_folder_and_replace_nothing() {
    let base = std::env::temp_dir().join(format!("maestro-export-{}", std::process::id()));
    let folder = base.join("chosen");
    std::fs::create_dir_all(&folder).unwrap();
    let engine = Engine::new();
    let outside = base.join("outside.pdf");
    let export = |name: String| {
        let doc = engine.open_bytes(name, long_document(1)).unwrap();
        let options = ExportOptions { kind: ExportKind::Text, pages: vec![0], dpi: 72.0, format: ExportImageFormat::Png, quality: 80, min_side: 0 };
        let job = engine.start_export(doc.id, options, folder.to_string_lossy().into_owned()).unwrap();
        let started = Instant::now();
        while !engine.job_status(job).unwrap().finished {
            assert!(started.elapsed() < Duration::from_secs(20));
            std::thread::sleep(Duration::from_millis(5));
        }
    };
    export(outside.to_string_lossy().into_owned());
    export("../outside.pdf".into());
    assert!(!base.join("outside.txt").exists());
    assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 2);
    std::fs::write(folder.join("notes.txt"), "mine").unwrap();
    export("notes.pdf".into());
    assert_eq!(std::fs::read_to_string(folder.join("notes.txt")).unwrap(), "mine");
    assert!(std::fs::read_to_string(folder.join("notes (2).txt")).unwrap().contains("quick brown fox"));
    std::fs::remove_dir_all(&base).unwrap();
}
