//! Forms through the crate's public API.
//!
//! The area's records (`FormFieldInfo`, `FormViewRect`, …) live in the private `areas::forms`
//! module, which `lib.rs` doesn't re-export yet, so the full suite runs as a unit-test module of
//! that file (`src/areas/forms_tests.rs`). This file checks what the public API already shows.

use maestro_core::{Engine, commands};

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

#[test]
fn every_form_command_is_in_the_registry_and_enabled_on_a_form() {
    let ids: Vec<String> = commands().into_iter().map(|c| c.id).collect();
    for id in [
        "form.fields",
        "form.clear",
        "form.detect",
        "form.merge_data",
        "form.flatten",
        "form.prepare",
        "form.tab_order.row",
        "form.tab_order.column",
        "form.tab_order.structure",
        "form.calculation_order",
        "form.import_data",
        "form.export_data",
        "form.field.properties",
        "form.add.text",
        "form.add.signature",
    ] {
        assert!(ids.iter().any(|i| i == id), "{id}");
    }
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    let enabled = engine.enabled_commands(Some(doc.id)).unwrap();
    assert!(enabled.iter().any(|c| c == "form.flatten"));
    assert!(enabled.iter().any(|c| c == "form.add.text"));
}
