//! Review tools through the bridge on the showcase fixture: the Engine calls that take plain
//! values. The calls that take the module's records are tested inside the module
//! (`tests/review_tools/unit.rs`), since those types are not re-exported at the crate root.

use maestro_core::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

#[test]
fn tags_are_created_and_read() {
    let engine = Engine::new();
    let id = engine.open_file(fixture(), None).unwrap().id;
    assert!(engine.tags_editable(id).unwrap());
    if engine.tags(id).unwrap().is_empty() {
        assert!(engine.autotag(id).unwrap().dirty);
    }
    let tags = engine.tags(id).unwrap();
    assert!(!tags.is_empty());
    assert!(tags.iter().all(|t| !t.kind.is_empty()));
    let first = &tags[0];
    let _ = engine.tag_content(id, first.num, first.generation).unwrap();
    assert!(engine.tag_content(id, 999_999, 0).is_err());
    let _ = engine.autotag_form_fields(id);
}

#[test]
fn measurements_list_and_export_on_a_fresh_document() {
    let engine = Engine::new();
    let id = engine.open_file(fixture(), None).unwrap().id;
    assert!(engine.measure_allowed(id).unwrap());
    let listing = engine.measurements(id).unwrap();
    let csv = engine.measurements_csv(id).unwrap();
    assert_eq!(csv.csv.lines().count(), listing.measurements.len() + 1);
    let seed = engine.measure_seed(id, 0, 1.0 / 72.0, "in".into(), "in".into()).unwrap();
    assert_eq!(seed.unit, "in");
    assert!((seed.real_distance - 1.0).abs() < 1e-9, "{}", seed.real_distance);
    assert!(engine.measurements(424_242).is_err());
}

#[test]
fn compare_report_and_marks_for_identical_files() {
    let engine = Engine::new();
    let old = engine.open_file(fixture(), None).unwrap().id;
    let new = engine.open_bytes("copy.pdf".into(), std::fs::read(fixture()).unwrap()).unwrap().id;
    let c = engine.compare_documents(old, new, Vec::new()).unwrap();
    assert!(c.identical);
    assert!(c.changes.is_empty());
    assert_eq!(engine.mark_differences(old, new, Vec::new()).unwrap().added, 0);
    assert!(engine.compare_report(old, new, Vec::new()).unwrap().starts_with(b"%PDF"));
    assert!(engine.compare_documents(old, 999, Vec::new()).is_err());
}

#[test]
fn document_javascripts_round_trip() {
    let engine = Engine::new();
    let id = engine.open_file(fixture(), None).unwrap().id;
    engine.set_document_script(id, "init".into(), Some("var x = 1;".into())).unwrap();
    assert!(engine.document_scripts(id).unwrap().iter().any(|s| s.name == "init"));
    engine.set_document_script(id, "init".into(), None).unwrap();
    assert!(!engine.document_scripts(id).unwrap().iter().any(|s| s.name == "init"));
    if engine.review_javascript_enabled().unwrap() {
        let run = engine.run_console_script(id, "6 * 7".into()).unwrap();
        assert!(run.lines.iter().any(|l| l == "42"), "{:?}", run.lines);
    }
}

#[test]
fn the_title_fix_and_figures() {
    let engine = Engine::new();
    let id = engine.open_file(fixture(), None).unwrap().id;
    engine.accessibility_fix(id, "title".into()).unwrap();
    assert!(engine.accessibility_fix(id, "nope".into()).is_err());
    let _ = engine.figures(id).unwrap();
}
