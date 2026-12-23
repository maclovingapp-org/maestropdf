//! Unit tests of the Dialogs bridge (its records are crate-private until `areas` re-exports them).
//! Document Properties, Print, Word count, engine preferences, notices and recovery.

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]

use super::*;
use crate::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

fn print_options() -> PrintOptions {
    PrintOptions {
        grayscale: false,
        duplex: PrintDuplex::PrinterDefault,
        which: PrintWhich::All,
        range: String::new(),
        selected: Vec::new(),
        current_page: 0,
        subset: PrintSubset::All,
        reverse: false,
        handling: PrintHandling::Size,
        size: PrintSizeMode::Fit,
        custom_scale: 100.0,
        per_sheet: 2,
        order: PrintPageOrder::Horizontal,
        border: false,
        auto_rotate: true,
        booklet_subset: PrintBookletSubset::BothSides,
        right_binding: false,
        poster_scale: 200.0,
        overlap: 18.0,
        cut_marks: true,
        label_flip: false,
        orientation: PrintOrientation::Auto,
        content: PrintContent::DocumentAndMarkups,
        as_image: false,
        dpi: 300.0,
        paper: 0,
    }
}

fn draft_of(p: &DocumentProperties) -> PropertiesDraft {
    PropertiesDraft {
        title: p.title.clone(),
        author: p.author.clone(),
        subject: p.subject.clone(),
        keywords: p.keywords.clone(),
        initial_view: p.initial_view.clone(),
        custom: p.custom.clone(),
    }
}

#[test]
fn properties_describe_the_showcase() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let p = engine.document_properties(d.id).unwrap();
    assert_eq!(p.file, "showcase.pdf");
    assert_eq!(p.page_count, 13);
    assert_eq!(p.form_fields, 13);
    assert!(p.comments > 0);
    assert!(p.allows_modification);
    assert!(p.security.is_none());
    assert!(!p.pdf_version.is_empty());
    assert!(p.page_width > 0.0 && p.page_height > 0.0);
    assert!(p.revisions >= 1);
    // Nothing changed yet: the footer shows Close.
    assert_eq!(engine.properties_change_count(d.id, draft_of(&p)).unwrap(), 0);
}

#[test]
fn properties_apply_as_one_undo_step() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let p = engine.document_properties(d.id).unwrap();
    let mut draft = draft_of(&p);
    draft.title = "A new title".into();
    draft.initial_view.layout = OpeningLayout::TwoUp;
    draft.initial_view.magnification = OpeningMagnification::Percent { percent: 150.0 };
    draft.initial_view.page = 2;
    draft.custom.push(CustomProperty { name: "Project".into(), value: "Maestro".into() });
    assert_eq!(engine.properties_change_count(d.id, draft.clone()).unwrap(), 3);
    let summary = engine.apply_document_properties(d.id, draft).unwrap();
    assert!(summary.dirty);
    assert_eq!(summary.title.as_deref(), Some("A new title"));
    assert_eq!(summary.undo_label.as_deref(), Some("Change document properties"));
    let after = engine.document_properties(d.id).unwrap();
    assert_eq!(after.initial_view.layout, OpeningLayout::TwoUp);
    assert_eq!(after.initial_view.magnification, OpeningMagnification::Percent { percent: 150.0 });
    assert_eq!(after.initial_view.page, 2);
    assert!(after.custom.iter().any(|c| c.name == "Project" && c.value == "Maestro"));
    // Deleting the custom property is one more change.
    let mut draft = draft_of(&after);
    draft.custom.retain(|c| c.name != "Project");
    assert_eq!(engine.properties_change_count(d.id, draft).unwrap(), 1);
    engine.undo(d.id).unwrap();
    assert_ne!(engine.document_properties(d.id).unwrap().title, "A new title");
}

#[test]
fn custom_keys_are_checked() {
    let engine = Engine::new();
    assert!(engine.custom_key_problem("Project".into()).is_none());
    assert!(engine.custom_key_problem("Title".into()).is_some());
    assert!(engine.custom_key_problem("has space".into()).is_some());
}

#[test]
fn space_audit_adds_up() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let rows = engine.dialogs_space_audit(d.id).unwrap();
    assert!(!rows.is_empty());
    let total: f64 = rows.iter().map(|r| r.percent).sum();
    assert!((total - 100.0).abs() < 1.0, "{total}");
}

#[test]
fn print_plans_and_renders_sheets() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let plan = engine.print_plan(d.id, print_options()).unwrap();
    assert!(plan.error.is_none(), "{:?}", plan.error);
    assert_eq!(plan.sheets.len(), 13);
    assert!(plan.sheets[0].first_scale.is_some());

    let mut multiple = print_options();
    multiple.handling = PrintHandling::Multiple;
    multiple.per_sheet = 4;
    assert_eq!(engine.print_plan(d.id, multiple).unwrap().sheets.len(), 4);

    let mut range = print_options();
    range.which = PrintWhich::Range;
    range.range = "2-3".into();
    assert_eq!(engine.print_plan(d.id, range.clone()).unwrap().sheets.len(), 2);
    range.range = "99".into();
    assert!(engine.print_plan(d.id, range).unwrap().error.is_some());

    let mut cut = print_options();
    cut.handling = PrintHandling::Multiple;
    cut.order = PrintPageOrder::CutStack;
    cut.duplex = PrintDuplex::LongEdge;
    assert!(engine.print_plan(d.id, cut).unwrap().error.unwrap().contains("Cut and stack"));

    let mut current = print_options();
    current.which = PrintWhich::Current;
    current.current_page = 1;
    let bytes = engine.print_document(d.id, current).unwrap();
    assert!(bytes.starts_with(b"%PDF"));
    let printed = engine.open_bytes("print.pdf".into(), bytes).unwrap();
    assert_eq!(printed.pages.len(), 1);
}

#[test]
fn ink_bounds_finds_the_marked_area() {
    let (w, h) = (10, 20);
    let mut px = vec![255u8; w * h * 4];
    for (x, y) in [(2, 5), (7, 15)] {
        px[(y * w + x) * 4] = 0;
    }
    assert_eq!(ink_bounds(w, h, &px), Some([0.2, 0.25, 0.8, 0.8]));
    assert_eq!(ink_bounds(w, h, &vec![255u8; w * h * 4]), None);
    assert_eq!(ink_bounds(w, h, &px[..10]), None);
}

#[test]
fn label_printing_crops_pages_to_their_printed_area() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let crops = engine.label_crops(d.id, &[1, 0]).unwrap();
    assert_eq!(crops.len(), 13, "one entry per page");
    assert!(crops[2..].iter().all(Option::is_none), "only the printed pages are read");
    let page = &d.pages[0];
    let c = crops[0].expect("page 1 has ink");
    let [x0, y0, x1, y1] = c.rect;
    assert!(x0 >= -2.0 && y0 >= -2.0 && x1 <= f64::from(page.width) + 2.0 && y1 <= f64::from(page.height) + 2.0, "{:?}", c.rect);
    assert!(x1 > x0 && y1 > y0);
    // The same pages again come from the cache.
    assert_eq!(engine.label_crops(d.id, &[0, 1]).unwrap()[0].map(|c| c.rect), Some(c.rect));

    let mut label = print_options();
    label.handling = PrintHandling::Label;
    label.paper = print_label_paper();
    label.which = PrintWhich::Range;
    label.range = "1-2".into();
    let plan = engine.print_plan(d.id, label.clone()).unwrap();
    assert!(plan.error.is_none(), "{:?}", plan.error);
    assert_eq!(plan.sheets.len(), 2, "one label per sheet");
    // Cropped to the printed area, the page is scaled up more than the whole page would be.
    let sizes: Vec<(f64, f64)> = d.pages.iter().map(|p| (f64::from(p.width), f64::from(p.height))).collect();
    let labels: Vec<String> = d.pages.iter().map(|_| String::new()).collect();
    let whole = print_settings(&label, sizes.len(), &labels).unwrap();
    assert!(whole.crops.is_empty());
    let whole_scale = print::layout(&sizes, &whole).unwrap()[0].placed[0].matrix.0[0].hypot(print::layout(&sizes, &whole).unwrap()[0].placed[0].matrix.0[1]);
    let cropped = engine.print_settings_for(d.id, &label).unwrap().unwrap();
    let cropped_scale = print::layout(&sizes, &cropped).unwrap()[0].placed[0].matrix.0[0].hypot(print::layout(&sizes, &cropped).unwrap()[0].placed[0].matrix.0[1]);
    assert!(cropped_scale > whole_scale, "{cropped_scale} vs {whole_scale}");
    let bytes = engine.print_document(d.id, label).unwrap();
    let printed = engine.open_bytes("labels.pdf".into(), bytes).unwrap();
    assert_eq!(printed.pages.len(), 2);
    assert!((f64::from(printed.pages[0].width) - 288.0).abs() < 1.0 || (f64::from(printed.pages[0].height) - 288.0).abs() < 1.0);
}

#[test]
fn papers_and_matching() {
    let papers = print_papers();
    assert_eq!(papers[0].name, "US Letter");
    assert_eq!(print_matching_paper(612.0, 792.0), Some(0));
    assert_eq!(print_matching_paper(792.0, 612.0), Some(0));
    assert_eq!(papers[print_label_paper() as usize].width, 288.0);
}

#[test]
fn word_count_counts() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    assert!(engine.word_count_blocked(d.id).unwrap().is_none());
    let all = engine.word_count(d.id, None, false, false, false).unwrap();
    assert_eq!(all.pages_counted, 13);
    assert!(all.words > 0);
    assert!(all.characters >= all.characters_without_spaces);
    let one = engine.word_count(d.id, Some(0), false, false, false).unwrap();
    assert_eq!(one.pages_counted, 1);
    assert!(one.words <= all.words);
}

struct Progress {
    seen: std::sync::Mutex<Vec<u32>>,
    stop_after: u32,
}

impl WordCountProgress for Progress {
    fn pages_read(&self, pages: u32) -> bool {
        self.seen.lock().unwrap().push(pages);
        pages < self.stop_after
    }
}

#[test]
fn word_count_reports_progress_and_stops() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let progress = Arc::new(Progress { seen: std::sync::Mutex::new(Vec::new()), stop_after: u32::MAX });
    let all = engine.word_count_with_progress(d.id, None, false, false, false, progress.clone()).unwrap();
    assert_eq!(all.words, engine.word_count(d.id, None, false, false, false).unwrap().words);
    let seen = progress.seen.lock().unwrap().clone();
    assert_eq!(seen.first(), Some(&0));
    assert_eq!(seen.iter().max(), Some(&13), "{seen:?}");
    assert!(seen.windows(2).all(|w| w[0] <= w[1]), "{seen:?}");

    let stop = Arc::new(Progress { seen: std::sync::Mutex::new(Vec::new()), stop_after: 2 });
    assert!(engine.word_count_with_progress(d.id, None, false, false, false, stop.clone()).is_err(), "a stopped count has no result");
    assert!(stop.seen.lock().unwrap().iter().all(|&n| n <= 2));
}

#[test]
fn engine_preferences_round_trip() {
    let engine = Engine::new();
    assert!(engine.javascript_enabled().unwrap());
    engine.set_javascript_enabled(false).unwrap();
    assert!(!engine.javascript_enabled().unwrap());

    assert_eq!(engine.date_format().unwrap(), "m/d/yyyy");
    engine.set_date_format("yyyy-mm-dd".into()).unwrap();
    assert_eq!(engine.date_format().unwrap(), "yyyy-mm-dd");
    assert!(engine.set_date_format("hh".into()).is_err());
    assert_eq!(engine.date_format().unwrap(), "yyyy-mm-dd");
    let today = engine.today_text(None, None).unwrap();
    assert_eq!(today.len(), 10);

    assert!(date_languages().iter().any(|l| l.code == "en"));
    engine.set_date_language(Some("de".into())).unwrap();
    assert_eq!(engine.date_language().unwrap().as_deref(), Some("de"));
    assert!(engine.set_date_language(Some("xx".into())).is_err());
    assert_eq!(date_format_presets().len(), 14);
    assert_eq!(date_unwritable("abc".into()), "");
}

#[test]
fn reading_colors_change_the_document() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let white_on_black = ReadingColorsInfo { text: 0xffffff, background: 0x000000, only_black: false, line_art: true };
    assert!(engine.set_reading_colors(d.id, Some(white_on_black)).unwrap());
    assert!(!engine.set_reading_colors(d.id, Some(white_on_black)).unwrap());
    assert!(engine.set_reading_colors(d.id, None).unwrap());
}

#[test]
fn notices_and_disk_changes() {
    let engine = Engine::new();
    let dir = std::env::temp_dir().join(format!("maestro-dialogs-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("copy.pdf");
    std::fs::copy(fixture(), &path).unwrap();
    let d = engine.open_file(path.to_string_lossy().into_owned(), None).unwrap();
    let notices = engine.document_notices(d.id).unwrap();
    assert!(notices.has_fields_or_security);
    assert!(!engine.disk_differs(d.id).unwrap());

    // Our own save is not a change on disk.
    let p = engine.document_properties(d.id).unwrap();
    let mut draft = draft_of(&p);
    draft.title = "Saved here".into();
    engine.apply_document_properties(d.id, draft).unwrap();
    engine.save(d.id, path.to_string_lossy().into_owned()).unwrap();
    assert!(!engine.disk_differs(d.id).unwrap());

    // Another program writes the file: it differs, and Reload shows it.
    std::fs::copy(fixture(), &path).unwrap();
    assert!(engine.disk_differs(d.id).unwrap());
    let reloaded = engine.reload_from_disk(d.id).unwrap();
    assert_eq!(reloaded.id, d.id);
    assert!(!reloaded.dirty);
    assert_ne!(reloaded.title.as_deref(), Some("Saved here"));
    assert!(!engine.disk_differs(d.id).unwrap());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn recovery_snapshots_and_reopen() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    assert!(engine.autosave_snapshots().unwrap().is_empty());
    let p = engine.document_properties(d.id).unwrap();
    let mut draft = draft_of(&p);
    draft.title = "Unsaved".into();
    engine.apply_document_properties(d.id, draft).unwrap();
    let snaps = engine.autosave_snapshots().unwrap();
    assert_eq!(snaps.len(), 1);
    assert_eq!(snaps[0].document, d.id);
    // Only changes since the last call.
    assert!(engine.autosave_snapshots().unwrap().is_empty());
    let s = &snaps[0];
    let recovered = engine.open_recovered(s.name.clone(), s.bytes.clone(), s.path.clone(), None).unwrap();
    assert!(recovered.dirty);
    assert_eq!(recovered.title.as_deref(), Some("Unsaved"));
    assert_eq!(recovered.path, s.path);
}
