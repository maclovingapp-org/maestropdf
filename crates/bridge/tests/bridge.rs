//! End-to-end checks of the API the Swift app calls.

use std::time::{Duration, Instant};

use maestro_core::{Engine, RenderJob, commands, tool_groups};

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

#[test]
fn catalogue_and_commands_are_exported() {
    let groups = tool_groups();
    assert!(groups.len() >= 20, "tool groups: {}", groups.len());
    assert_eq!(groups[0].id, "export");
    assert!(commands().iter().any(|c| c.id == "file.save"));
}

#[test]
fn opens_and_summarises_the_showcase() {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    assert_eq!(doc.pages.len(), 13);
    assert_eq!(doc.form_field_count, 13);
    assert!(doc.annotation_count > 0);
    assert!(!doc.dirty);
    let enabled = engine.enabled_commands(Some(doc.id)).unwrap();
    assert!(enabled.iter().any(|c| c == "file.save"));
}

#[test]
fn renders_a_page() {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    let job = RenderJob { page: 0, scale: 0.5, tile_x: None, tile_y: None, tile_width: None, tile_height: None, tag: 7, preview: false };
    engine.request_renders(doc.id, vec![job]).unwrap();
    let start = Instant::now();
    loop {
        let done = engine.take_rendered(doc.id).unwrap();
        if let Some(image) = done.into_iter().find(|r| r.tag == 7) {
            assert!(image.error.is_none(), "{:?}", image.error);
            assert_eq!(image.rgba.len(), (image.width * image.height * 4) as usize);
            assert!(image.width > 100 && image.height > 100);
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "render timed out");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn wrong_file_is_an_error_not_a_crash() {
    let engine = Engine::new();
    assert!(engine.open_file("/nonexistent.pdf".into(), None).is_err());
}

#[test]
fn undo_depth_counts_edits_and_relocate_renames_without_saving() {
    let engine = maestro_core::Engine::new();
    let path = format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"));
    let opened = engine.open_file(path, None).unwrap();
    assert_eq!(opened.undo_depth, 0);
    let rotated = engine.rotate_pages(opened.id, vec![0], 90).unwrap();
    assert_eq!(rotated.undo_depth, 1);
    let again = engine.rotate_pages(opened.id, vec![0], 90).unwrap();
    assert_eq!(again.undo_depth, 2);
    assert_eq!(engine.undo(opened.id).unwrap().undo_depth, 1);

    let moved = engine.relocate(opened.id, "/tmp/elsewhere/Renamed.pdf".into()).unwrap();
    assert_eq!(moved.name, "Renamed.pdf");
    assert_eq!(moved.path.as_deref(), Some("/tmp/elsewhere/Renamed.pdf"));
    // Still unsaved, undo intact.
    assert!(moved.dirty);
    assert_eq!(moved.undo_depth, 1);
}

/// Saves the showcase over `path`.
fn save_over(path: &std::path::Path) -> Result<(), maestro_core::BridgeError> {
    let engine = maestro_core::Engine::new();
    let showcase = std::fs::read(format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))).unwrap();
    let doc = engine.open_bytes("showcase.pdf".into(), showcase).unwrap();
    engine.save(doc.id, path.to_string_lossy().into_owned()).map(|_| ())
}

fn save_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("maestro-save-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// The saved PDF is a complete new file that takes the old one's place. Writing into the old file
/// instead would leave it half-written if the disk filled up or the app stopped.
#[test]
fn a_save_never_writes_into_the_old_file() {
    use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
    let dir = save_dir("replace");
    let path = dir.join("report.pdf");
    std::fs::write(&path, "the old report").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let old_file = dir.join("old-file");
    std::fs::hard_link(&path, &old_file).unwrap();

    save_over(&path).unwrap();

    assert_eq!(std::fs::read(&old_file).unwrap(), b"the old report", "the old contents were not touched");
    assert!(std::fs::read(&path).unwrap().starts_with(b"%PDF"));
    assert_eq!(std::fs::metadata(&path).unwrap().mode() & 0o777, 0o600, "a private file stays private");
    assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 2, "no temporary file is left");
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_save_that_cannot_finish_keeps_the_old_file() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = save_dir("refused");
    let path = dir.join("report.pdf");
    std::fs::write(&path, "the old report").unwrap();
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o500)).unwrap();
    let result = save_over(&path);
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    assert!(result.is_err());
    assert_eq!(std::fs::read(&path).unwrap(), b"the old report");
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn saving_through_a_link_updates_the_real_file() {
    let dir = save_dir("link");
    let (real, link) = (dir.join("real.pdf"), dir.join("link.pdf"));
    std::fs::write(&real, "the old report").unwrap();
    std::os::unix::fs::symlink(&real, &link).unwrap();
    save_over(&link).unwrap();
    assert!(std::fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
    assert!(std::fs::read(&real).unwrap().starts_with(b"%PDF"));
    std::fs::remove_dir_all(&dir).unwrap();
}
