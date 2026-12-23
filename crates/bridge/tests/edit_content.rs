//! Edit a PDF through the public API: the edit commands are enabled on an editable document.
//! The area's full checks live in `src/areas/edit_content_tests.rs` (its records aren't
//! re-exported from the crate root).

use maestro_core::Engine;

#[test]
fn edit_commands_are_enabled_on_the_showcase() {
    let engine = Engine::new();
    let doc = engine.open_file(format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR")), None).unwrap();
    let enabled = engine.enabled_commands(Some(doc.id)).unwrap();
    for id in ["edit.text", "edit.edit_text", "edit.link", "edit.image", "edit.header_footer", "edit.watermark", "edit.background", "edit.bates", "edit.attach"] {
        assert!(enabled.iter().any(|c| c == id), "{id} should be enabled");
    }
    assert!(!enabled.iter().any(|c| c == "edit.watermark.remove"), "no watermark to remove yet");
}
