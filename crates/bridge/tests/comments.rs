//! The Comments area through the crate's public API. The area's records (`ViewPoint`,
//! `CommentKey`…) aren't re-exported from the crate root yet, so calls that take them are
//! covered by the unit tests in `src/areas/comments_tests.rs`.

use maestro_core::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

#[test]
fn lists_hides_exports_imports_summarizes_and_flattens() {
    let engine = Engine::new();
    let id = engine.open_file(fixture(), None).unwrap().id;
    let list = engine.comments(id).unwrap();
    assert!(list.count > 0 && list.allowed && !list.hidden);
    assert!(list.items.iter().filter(|c| c.is_comment).all(|c| !c.kind_label.is_empty() && !c.parts.is_empty()));

    engine.set_comments_hidden(id, true).unwrap();
    assert!(engine.comments(id).unwrap().hidden);
    engine.set_comments_hidden(id, false).unwrap();

    let data = engine.export_comment_data(id, "xfdf".into()).unwrap();
    assert!(String::from_utf8_lossy(&data).contains("xfdf"));
    assert_eq!(engine.comment_summary_sorts(), vec!["Page", "Author", "Date", "Type"]);
    assert!(engine.summarize_comments(id, "Date".into()).unwrap().starts_with(b"%PDF"));

    let flat = engine.flatten_comments(id).unwrap();
    assert!(flat.dirty);
    assert_eq!(engine.comments(id).unwrap().count, 0);
    engine.import_comments(id, "back.xfdf".into(), data).unwrap();
    assert!(engine.comments(id).unwrap().count > 0);
}
