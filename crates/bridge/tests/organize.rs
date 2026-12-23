//! Organize pages: page edits, copy and paste, extract, split, boxes, labels and tab order.

//! Tests that need this area's records and enums (not re-exported from the crate root) live in
//! `src/areas/organize.rs`.

use maestro_core::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

fn temp_dir(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("maestro-organize-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn rotate_delete_move_and_undo() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    assert!(engine.allows_assembly(d.id).unwrap());
    let before = d.pages[0].rotation;
    let s = engine.rotate_pages(d.id, vec![0], 90).unwrap();
    assert_eq!(s.pages[0].rotation, (before + 90) % 360);
    assert!(s.dirty);
    assert!(s.undo_label.is_some());
    let s = engine.rotate_pages(d.id, vec![0], -90).unwrap();
    assert_eq!(s.pages[0].rotation, before);

    let s = engine.delete_pages(d.id, vec![1, 2]).unwrap();
    assert_eq!(s.pages.len(), 11);
    let s = engine.undo(d.id).unwrap();
    assert_eq!(s.pages.len(), 13);

    let first_size = (s.pages[0].width, s.pages[0].height);
    let s = engine.move_pages(d.id, vec![0], 12).unwrap();
    assert_eq!((s.pages[12].width, s.pages[12].height), first_size);
    let s = engine.reverse_pages(d.id, (0..13).collect()).unwrap();
    assert_eq!((s.pages[0].width, s.pages[0].height), first_size);
}

#[test]
fn deleting_every_page_is_refused() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    assert!(engine.delete_pages(d.id, (0..13).collect()).is_err());
    assert!(engine.copy_pages(d.id, (0..13).collect(), true).is_err());
}

#[test]
fn insert_blank_duplicate_and_insert_from_file() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let s = engine.insert_blank_page(d.id, 0).unwrap();
    assert_eq!(s.pages.len(), 14);
    let s = engine.duplicate_pages(d.id, vec![0, 1], None).unwrap();
    assert_eq!(s.pages.len(), 16);
    let s = engine.duplicate_pages(d.id, vec![3], Some(0)).unwrap();
    assert_eq!(s.pages.len(), 17);
    let out = engine.insert_pages_from_files(d.id, vec![fixture(), "/nonexistent.pdf".into()], 1).unwrap();
    assert_eq!(out.first, 1);
    assert_eq!(out.count, 13);
    assert_eq!(out.errors.len(), 1);
    assert_eq!(out.summary.pages.len(), 30);
}

#[test]
fn copy_cut_and_paste_pages() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let clip = engine.copy_pages(d.id, vec![0, 1], false).unwrap();
    assert_eq!(clip.page_count(), 2);
    assert_eq!(clip.source_document(), d.id);
    let s = engine.paste_pages(d.id, clip.clone(), 13).unwrap();
    assert_eq!(s.pages.len(), 15);
    let cut = engine.copy_pages(d.id, vec![14], true).unwrap();
    assert_eq!(engine.summary(d.id).unwrap().pages.len(), 14);
    let other = engine.open_file(fixture(), None).unwrap();
    let s = engine.paste_pages(other.id, cut, 0).unwrap();
    assert_eq!(s.pages.len(), 14);
}

#[test]
fn extract_to_a_tab_and_to_files() {
    let engine = Engine::new();
    let d = engine.open_file(fixture(), None).unwrap();
    let tab = engine.extract_pages_to_new_document(d.id, vec![2, 0], String::new()).unwrap();
    assert_eq!(tab.pages.len(), 2);
    assert_eq!(tab.name, "showcase (extract).pdf");
    assert!(tab.dirty);
    let named = engine.extract_pages_to_new_document(d.id, vec![0], "Chapter.pdf".into()).unwrap();
    assert_eq!(named.name, "Chapter.pdf");
    let dir = temp_dir("extract");
    let written = engine.extract_pages_to_files(d.id, vec![0, 4], "showcase".into(), dir.to_string_lossy().into()).unwrap();
    assert_eq!(written.count, 2);
    assert!(dir.join("showcase (page 1).pdf").exists());
    assert!(dir.join("showcase (page 5).pdf").exists());
    let _ = std::fs::remove_dir_all(dir);
}
