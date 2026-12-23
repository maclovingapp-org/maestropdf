//! End-to-end checks of the Dialogs calls that need none of the area's own records by name
//! (the records are crate-private until `areas` is re-exported; the full set of checks is in
//! `src/areas/dialogs/tests.rs`).

use maestro_core::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

#[test]
fn properties_audit_and_word_count() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let p = engine.document_properties(d.id).unwrap();
    assert_eq!(p.page_count, 13);
    assert_eq!(p.form_fields, 13);
    assert!(p.security.is_none());
    assert!(!engine.dialogs_space_audit(d.id).unwrap().is_empty());
    assert!(engine.custom_key_problem("Title".into()).is_some());
    let words = engine.word_count(d.id, None, false, false, false).unwrap();
    assert_eq!(words.pages_counted, 13);
    assert!(words.words > 0);
}

#[test]
fn engine_preferences() {
    let engine = Engine::new();
    engine.set_javascript_enabled(false).unwrap();
    assert!(!engine.javascript_enabled().unwrap());
    engine.set_date_format("dd.mm.yyyy".into()).unwrap();
    assert_eq!(engine.date_format().unwrap(), "dd.mm.yyyy");
    assert!(engine.set_date_format("tt".into()).is_err());
    assert_eq!(engine.today_text(None, None).unwrap().len(), 10);
}

#[test]
fn unchanged_file_is_not_a_disk_change() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    assert!(!engine.disk_differs(d.id).unwrap());
    assert!(engine.autosave_snapshots().unwrap().is_empty());
    assert!(!engine.document_notices(d.id).unwrap().warnings.iter().any(String::is_empty));
}
