//! Home, Combine files and Create a PDF through the bridge.

use std::sync::Arc;

use maestro_core::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

fn temp_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("maestro-home-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn creates_a_blank_untitled_document() {
    let engine = Engine::new();
    let doc = engine.create_blank(612.0, 792.0).unwrap();
    assert_eq!(doc.name, "Untitled.pdf");
    assert_eq!(doc.pages.len(), 1);
    assert!((doc.pages[0].width - 612.0).abs() < 0.5);
    assert!(doc.dirty, "a created document is unsaved");
}

#[test]
fn creates_from_clipboard_text_and_converts_text_files() {
    let engine = Engine::new();
    let doc = engine.create_from_clipboard_text("Hello from the clipboard".into()).unwrap();
    assert_eq!(doc.name, "Clipboard.pdf");
    assert_eq!(doc.pages.len(), 1);
    let doc = engine.open_converted("notes.txt".into(), b"Line one\nLine two".to_vec()).unwrap();
    assert_eq!(doc.name, "notes.pdf");
}

#[test]
fn creates_one_pdf_from_many_files_and_leaves_out_what_cannot_be_converted() {
    let engine = Engine::new();
    let dir = temp_dir("many");
    let txt = dir.join("a.txt");
    std::fs::write(&txt, "Some text").unwrap();
    let bad = dir.join("b.xyz");
    std::fs::write(&bad, "nope").unwrap();
    let made = engine.create_from_many(vec![fixture(), txt.to_string_lossy().into(), bad.to_string_lossy().into()]).unwrap();
    assert_eq!(made.converted, 2);
    assert_eq!(made.left_out, vec!["b.xyz".to_string()]);
    assert_eq!(made.document.name, "showcase merged.pdf");
    assert_eq!(made.document.pages.len(), 14);
}

#[test]
fn separate_pdfs_refuse_pdfs_and_never_overwrite() {
    let engine = Engine::new();
    let dir = temp_dir("separate");
    let out = temp_dir("separate-out");
    let txt = dir.join("note.txt");
    std::fs::write(&txt, "Hello").unwrap();
    std::fs::write(out.join("note.pdf"), "existing").unwrap();
    let report = engine.create_separate(vec![txt.to_string_lossy().into(), fixture()], out.to_string_lossy().into()).unwrap();
    assert_eq!(report.written, 1);
    assert!(out.join("note (2).pdf").exists());
    assert_eq!(std::fs::read(out.join("note.pdf")).unwrap(), b"existing");
    assert!(report.left_out.iter().any(|l| l.contains("already a PDF")));
}

#[test]
fn combine_list_orders_undoes_and_combines() {
    let engine = Engine::new();
    let list = engine.new_combine_list();
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert_eq!(state.blocker.as_deref(), Some("Add at least two files"));

    let toasts = list.add_paths(Arc::clone(&engine), vec![fixture(), fixture()]).unwrap();
    assert!(toasts.is_empty(), "{toasts:?}");
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert_eq!(state.rows.len(), 2);
    assert_eq!(state.rows[0].pages, 13);
    assert!(state.rows[0].modified.is_some());
    // The same file twice is flagged, and so are the form fields it renames.
    assert!(state.rows[0].twice);
    assert!(state.rows[1].warnings.iter().any(|w| w.contains("will be renamed")), "{:?}", state.rows[1].warnings);
    assert_eq!(state.blocker, None);
    assert_eq!(state.page_total, 26);
    assert_eq!(state.file_count, 2);

    // A page range, then a bad one.
    let first = state.rows[0].id;
    list.begin_range_edit(first).unwrap();
    list.set_range(first, "1-3, 6".into()).unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert_eq!(state.rows[0].taken, Some(4));
    assert_eq!(state.page_total, 17);
    list.end_range_edit().unwrap();
    list.set_range(first, "40".into()).unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert!(state.rows[0].range_error.is_some());
    assert!(state.blocker.as_deref().is_some_and(|b| b.starts_with("Check the pages of showcase.pdf")), "{:?}", state.blocker);
    list.undo().unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert_eq!(state.rows[0].range, "1-3, 6");

    // Move the second file first, then undo and redo it.
    let second = state.rows[1].id;
    list.set_selection(vec![second]).unwrap();
    list.move_selection(true).unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert_eq!(state.rows[0].id, second);
    list.undo().unwrap();
    assert_eq!(list.state(Arc::clone(&engine)).unwrap().rows[0].id, first);
    list.redo().unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert_eq!(state.rows[0].id, second);

    // Drop it back after the first file through the grid gap.
    list.drop_at(second, state.revision, 2).unwrap();
    assert_eq!(list.state(Arc::clone(&engine)).unwrap().rows[1].id, second);

    let result = list.combine(Arc::clone(&engine)).unwrap();
    assert_eq!(result.files, 2);
    assert_eq!(result.document.name, "showcase merged.pdf");
    assert_eq!(result.document.pages.len(), 17);
    assert!(list.is_empty().unwrap(), "the list is cleared after combining");
}

#[test]
fn combine_list_expands_files_and_moves_single_pages() {
    let engine = Engine::new();
    let list = engine.new_combine_list();
    let dir = temp_dir("expand");
    let txt = dir.join("b.txt");
    std::fs::write(&txt, "one").unwrap();
    list.add_paths(Arc::clone(&engine), vec![fixture(), txt.to_string_lossy().into()]).unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    let (a, b) = (state.rows[0].id, state.rows[1].id);
    list.expand(a, true).unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert_eq!(state.cells.len(), 14, "13 page cards and the text file's card");
    // Move the text file between pages 1 and 2 of the showcase (page gap 1).
    list.drop_at(b, state.revision, 0).unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert_eq!(state.rows[0].id, b);
    let state = list.state(Arc::clone(&engine)).unwrap();
    // Page 13 of the showcase dragged before everything.
    list.move_pages(a, 12, state.revision, 0).unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    let names: Vec<(String, String)> = state.rows.iter().map(|r| (r.name.clone(), r.range.clone())).collect();
    assert_eq!(names[0], ("showcase.pdf".to_string(), "13".to_string()), "{names:?}");
    assert_eq!(names[1].0, "b.txt");
    assert_eq!(names[2], ("showcase.pdf".to_string(), "1-12".to_string()));
    assert_eq!(state.file_count, 2, "a file split into parts counts once");
}

#[test]
fn a_thumbnail_renders() {
    let engine = Engine::new();
    let list = engine.new_combine_list();
    list.add_paths(Arc::clone(&engine), vec![fixture()]).unwrap();
    let id = list.state(Arc::clone(&engine)).unwrap().rows[0].id;
    let image = list.thumbnail(id, 0, 200).unwrap().unwrap();
    assert!(image.error.is_none(), "{:?}", image.error);
    assert!(image.width.max(image.height) <= 201 && image.width.max(image.height) >= 150);
    assert_eq!(image.rgba.len(), (image.width * image.height * 4) as usize);
}

#[test]
fn unreadable_files_stay_listed_with_why() {
    let engine = Engine::new();
    let list = engine.new_combine_list();
    let dir = temp_dir("broken");
    let bad = dir.join("broken.pdf");
    std::fs::write(&bad, "%PDF-1.7 garbage").unwrap();
    list.add_paths(Arc::clone(&engine), vec![bad.to_string_lossy().into()]).unwrap();
    let state = list.state(Arc::clone(&engine)).unwrap();
    assert!(state.rows[0].unreadable);
    assert!(state.blocker.unwrap().starts_with("broken.pdf can't be combined"));
    assert_eq!(list.unreadable_files().unwrap().len(), 1);
}
