//! Convert & protect through the public Engine surface. The area's option records are not
//! re-exported from the crate root (a shared-file change), so the checks that build them live in
//! `src/areas/convert_protect.rs`'s test module.

use maestro_core::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

#[test]
fn security_redaction_and_standards_from_outside() {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    let sec = engine.security_info(doc.id).unwrap();
    assert!(!sec.secured && !sec.restricted && sec.allows_security_change);
    assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), 0);
    let hidden = engine.hidden_info(doc.id).unwrap();
    assert_eq!(hidden.len(), 9);
    assert!(hidden.iter().any(|h| h.id == "comments" && h.count > 0));
    assert!(!engine.space_audit(doc.id).unwrap().is_empty());
    assert_eq!(engine.camera_corners(doc.id, 0).unwrap().len(), 8);
    assert_eq!(engine.export_stem(doc.id).unwrap(), "showcase");
    assert_eq!(engine.ocr_editable_name(doc.id).unwrap(), "showcase_ocr.pdf");
    let declared = engine.pdfa_declared(doc.id).unwrap();
    assert!(!declared.shown.is_empty());
    assert!(engine.pdfa_verify(doc.id, 2).is_ok());
    assert!(engine.unlock(doc.id, "anything".into()).is_ok(), "an unrestricted document needs no unlocking");
    assert!(engine.job_status(u64::MAX).is_err());
}
