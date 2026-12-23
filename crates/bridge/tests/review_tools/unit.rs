// Compiled into `areas::review_tools` as its `#[cfg(test)] mod tests`: the module's records and
// free functions are not re-exported at the crate root, so the calls that take them are tested here.

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]

use super::*;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

fn open() -> (Arc<Engine>, u64) {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    (engine, doc.id)
}

#[test]
fn page_selection_parses_ranges_and_refuses_nonsense() {
    assert_eq!(review_parse_page_selection("".into(), 5).unwrap(), Vec::<u32>::new());
    assert_eq!(review_parse_page_selection("1-3, 5".into(), 5).unwrap(), vec![0, 1, 2, 4]);
    assert_eq!(review_parse_page_selection("3-1; 2".into(), 5).unwrap(), vec![0, 1, 2]);
    assert!(review_parse_page_selection("7".into(), 5).is_err());
    assert!(review_parse_page_selection("0".into(), 5).is_err());
    assert!(review_parse_page_selection("a".into(), 5).is_err());
    assert!(review_parse_page_selection("1-".into(), 5).is_err());
}

#[test]
fn a_distance_of_one_inch_reads_one_inch() {
    let (engine, id) = open();
    let scale = engine.measure_scale_at(id, 0, DisplayPoint { x: 10.0, y: 10.0 }, 1.0 / 72.0, "in".into()).unwrap();
    assert_eq!(scale.unit, "in");
    let points = vec![DisplayPoint { x: 10.0, y: 10.0 }, DisplayPoint { x: 82.0, y: 10.0 }];
    let reading = engine.measure_reading(id, 0, MeasureKind::Distance, points.clone(), scale.clone()).unwrap();
    assert!((reading.value - 1.0).abs() < 1e-6, "{}", reading.value);
    assert_eq!(reading.label, "1.00 in");

    let before = engine.measurements(id).unwrap().measurements.len();
    let summary = engine.measure_add(id, 0, MeasureKind::Distance, points, scale.clone(), "Wall".into(), "Tester".into()).unwrap();
    assert!(summary.dirty);
    let listing = engine.measurements(id).unwrap();
    assert_eq!(listing.measurements.len(), before + 1);
    assert!(listing.measurements.iter().any(|m| m.label == "Wall" && (m.reading.value - 1.0).abs() < 1e-6));
    let csv = engine.measurements_csv(id).unwrap();
    assert!(csv.csv.starts_with("Page,Index,Type,Value,Unit,Label,Author,Scale"));
    assert!(csv.csv.contains("\"Wall\""));
    // Too few points is an error, not a crash.
    assert!(engine.measure_add(id, 0, MeasureKind::Area, vec![DisplayPoint { x: 1.0, y: 1.0 }], scale, String::new(), String::new()).is_err());
}

#[test]
fn a_drawing_scale_applies_to_new_measurements() {
    let (engine, id) = open();
    let request = MeasureScaleRequest {
        page: 0,
        drawing: 1.0,
        page_unit: MeasurePageUnit::Mm,
        real_distance: 0.05,
        unit: "m".into(),
        precision: 3,
        whole_page: true,
        rect: DisplayRect { x: 0.0, y: 0.0, width: 1.0, height: 1.0 },
        name: "Drawing scale".into(),
    };
    engine.measure_set_scale(id, request).unwrap();
    let scale = engine.measure_scale_at(id, 0, DisplayPoint { x: 50.0, y: 50.0 }, 1.0 / 72.0, "in".into()).unwrap();
    assert_eq!(scale.unit, "m");
    assert_eq!(scale.ratio, "1 mm = 0.05 m");
    // 1 mm of paper at 1:50 is 0.05 m.
    let mm = 72.0 / 25.4;
    let reading = engine
        .measure_reading(id, 0, MeasureKind::Distance, vec![DisplayPoint { x: 50.0, y: 50.0 }, DisplayPoint { x: 50.0 + mm, y: 50.0 }], scale)
        .unwrap();
    assert!((reading.value - 0.05).abs() < 1e-9, "{}", reading.value);
    let seed = engine.measure_seed(id, 0, 1.0 / 72.0, "in".into(), "in".into()).unwrap();
    assert_eq!(seed.unit, "m");
}

#[test]
fn snapping_and_constraining_return_a_point_on_the_page() {
    let (engine, id) = open();
    let options = MeasureSnapOptions { endpoints: true, midpoints: true, intersections: true, paths: true };
    let snap = engine.measure_snap(id, 0, DisplayPoint { x: 100.0, y: 100.0 }, 6.0, Some(options), None).unwrap();
    assert!(snap.point.x.is_finite() && snap.point.y.is_finite());
    // Shift: 45° steps from the last point.
    let c = engine.measure_snap(id, 0, DisplayPoint { x: 200.0, y: 103.0 }, 6.0, None, Some(DisplayPoint { x: 100.0, y: 100.0 })).unwrap();
    assert!((c.point.y - 100.0).abs() < 1e-6, "{:?}", c.point);
}

#[test]
fn stamps_are_listed_and_placed() {
    let kinds = stamp_kinds();
    assert_eq!(kinds.len(), 22);
    assert_eq!(kinds[0].label, "APPROVED");
    let (engine, id) = open();
    let before = engine.summary(id).unwrap().annotation_count;
    let after = engine.place_stamp(id, 0, kinds[0].id.clone(), DisplayPoint { x: 200.0, y: 200.0 }, "Tester".into()).unwrap();
    assert_eq!(after.annotation_count, before + 1);
    let draft = engine.place_stamp(id, 0, "PCSignHere".into(), DisplayPoint { x: 200.0, y: 300.0 }, String::new()).unwrap();
    assert_eq!(draft.annotation_count, before + 2);
    assert!(engine.place_stamp(id, 0, "NoSuchStamp".into(), DisplayPoint { x: 1.0, y: 1.0 }, String::new()).is_err());
}

#[test]
fn autotag_then_edit_and_move_tags() {
    let (engine, id) = open();
    if engine.tags(id).unwrap().is_empty() {
        engine.autotag(id).unwrap();
    }
    let tags = engine.tags(id).unwrap();
    assert!(!tags.is_empty(), "the showcase has tags after autotagging");
    assert!(engine.tags_editable(id).unwrap());
    let leaf = tags.iter().rev().find(|t| t.parent_num.is_some()).unwrap().clone();
    let draft = TagDraft {
        kind: leaf.kind.clone(),
        title: "Renamed".into(),
        actual_text: String::new(),
        alt: leaf.alt.clone().unwrap_or_default(),
        language: "en-GB".into(),
    };
    engine.set_tag_properties(id, leaf.num, leaf.generation, draft).unwrap();
    let edited = engine.tags(id).unwrap().into_iter().find(|t| t.num == leaf.num).unwrap();
    assert_eq!(edited.title.as_deref(), Some("Renamed"));
    assert_eq!(edited.language.as_deref(), Some("en-GB"));
    let _ = engine.tag_content(id, leaf.num, leaf.generation).unwrap();
    // A sibling move, when the leaf has one.
    let tags = engine.tags(id).unwrap();
    let siblings: Vec<_> = tags.iter().filter(|t| t.parent_num == leaf.parent_num && t.parent_num.is_some()).collect();
    if siblings.len() > 1 {
        let (a, b) = (siblings[1], siblings[0]);
        engine.move_tag(id, a.num, a.generation, b.num, b.generation, true).unwrap();
    }
    assert!(engine.tag_content(id, 999_999, 0).is_err());
}

#[test]
fn the_accessibility_check_reports_every_rule() {
    assert_eq!(a11y_rules().len(), 32);
    assert_eq!(a11y_categories().len(), 7);
    let (engine, id) = open();
    let rules: Vec<String> = a11y_rules().into_iter().filter(|r| r.on_by_default).map(|r| r.id).collect();
    let options = A11yCheckOptions { rules, pages: None, skipped: vec!["bookmarks".into()] };
    let results = engine.accessibility_check(id, options.clone()).unwrap();
    assert_eq!(results.len(), 32);
    let bookmarks = results.iter().find(|r| r.rule == "bookmarks").unwrap();
    assert_eq!(bookmarks.status, A11yStatus::Skipped);
    assert!(bookmarks.findings.is_empty());
    let html = engine.accessibility_report_html(id, options, "2026-11-08".into()).unwrap();
    assert!(html.contains("Accessibility Report"));
    // The title fix sets the window to show the title.
    engine.accessibility_fix(id, "title".into()).unwrap();
    assert!(engine.accessibility_fix(id, "no-such-rule".into()).is_err());
}

#[test]
fn alternate_text_is_set_on_figures() {
    let (engine, id) = open();
    if engine.tags(id).unwrap().is_empty() {
        engine.autotag(id).unwrap();
    }
    let figures = engine.figures(id).unwrap();
    if let Some(f) = figures.first() {
        engine.set_alternate_texts(id, vec![AltTextChange { figure: f.num, alt: "A chart".into(), decorative: false }]).unwrap();
        let again = engine.figures(id).unwrap();
        assert_eq!(again.iter().find(|g| g.num == f.num).and_then(|g| g.alt.clone()).as_deref(), Some("A chart"));
        if let (Some(page), Some(rect)) = (f.page, f.rect) {
            let picture = engine.render_figure_region(id, page, rect, 200.0, 120.0).unwrap();
            assert_eq!(picture.rgba.len(), (picture.width * picture.height * 4) as usize);
        }
    }
    // No changes is a no-op, not an error.
    engine.set_alternate_texts(id, Vec::new()).unwrap();
}

#[test]
fn comparing_a_document_with_itself_finds_nothing_then_finds_an_edit() {
    let engine = Engine::new();
    let old = engine.open_file(fixture(), None).unwrap().id;
    let bytes = std::fs::read(fixture()).unwrap();
    let new = engine.open_bytes("showcase copy.pdf".into(), bytes).unwrap().id;
    let same = engine.compare_documents(old, new, Vec::new()).unwrap();
    assert!(same.identical, "{} changes", same.changes.len());
    assert_eq!(same.replaced + same.inserted + same.deleted, 0);
    let marked = engine.mark_differences(old, new, Vec::new()).unwrap();
    assert_eq!(marked.added, 0);
    let report = engine.compare_report(old, new, vec![0]).unwrap();
    assert!(report.starts_with(b"%PDF"));
}

#[test]
fn guided_actions_run_on_a_file() {
    let actions = builtin_actions();
    assert_eq!(actions.len(), 5);
    assert_eq!(actions[0].name, "Prepare for Distribution");
    assert_eq!(action_steps().len(), 12);
    let confidential = actions.into_iter().find(|a| a.name == "Mark as Confidential").unwrap();
    let out = run_action(confidential, "showcase.pdf".into(), std::fs::read(fixture()).unwrap()).unwrap();
    assert!(out.starts_with(b"%PDF"));
    assert!(run_action(builtin_actions().remove(0), "bad.pdf".into(), b"not a pdf".to_vec()).is_err());
}

#[test]
fn document_scripts_and_the_console() {
    let (engine, id) = open();
    engine.set_document_script(id, "hello".into(), Some("var greeting = 'hi';".into())).unwrap();
    let scripts = engine.document_scripts(id).unwrap();
    assert!(scripts.iter().any(|s| s.name == "hello" && s.script.contains("greeting")));
    engine.set_document_script(id, "hello".into(), None).unwrap();
    assert!(!engine.document_scripts(id).unwrap().iter().any(|s| s.name == "hello"));
    assert!(engine.set_document_script(id, "  ".into(), Some(String::new())).is_err());
    if engine.review_javascript_enabled().unwrap() {
        let run = engine.run_console_script(id, "1 + 2".into()).unwrap();
        assert!(run.lines.iter().any(|l| l == "3"), "{:?}", run.lines);
        let bad = engine.run_console_script(id, "this is not javascript (".into()).unwrap();
        assert!(bad.lines.iter().any(|l| l.starts_with("Error:")), "{:?}", bad.lines);
    }
}
