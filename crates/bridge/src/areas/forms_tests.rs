//! Forms: filling, Prepare a form, Field Properties, calculation order and the field table, through
//! the API the Swift app calls.

use super::*;
use crate::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

fn open() -> (std::sync::Arc<Engine>, u64) {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    (engine, doc.id)
}

fn field<'a>(fields: &'a [FormFieldInfo], name: &str) -> &'a FormFieldInfo {
    fields.iter().find(|f| f.name == name).unwrap_or_else(|| panic!("no field {name}"))
}

#[test]
fn the_showcase_form_is_listed_with_view_rects() {
    let (engine, id) = open();
    let fields = engine.form_fields(id).unwrap();
    assert_eq!(fields.len(), 13);
    for f in &fields {
        for w in &f.widgets {
            if let Some(v) = &w.view {
                assert!(v.width > 0.0 && v.height > 0.0, "{}: {v:?}", f.name);
                assert_eq!(w.user_rect.len(), 4);
            }
        }
    }
    let groups = engine.form_panel(id).unwrap();
    let rows: usize = groups.iter().map(|g| g.rows.len()).sum();
    assert!(rows >= 13, "panel rows: {rows}");
    assert!(groups.iter().all(|g| g.rows.iter().all(|r| r.tip.contains("field"))));
    let p = engine.form_permissions(id).unwrap();
    assert!(p.editable && p.can_fill && p.can_modify);
}

#[test]
fn text_fields_fill_undo_and_clear() {
    let (engine, id) = open();
    let fields = engine.form_fields(id).unwrap();
    let text = fields.iter().find(|f| f.kind == FormFieldType::Text && f.fillable && f.date_format.is_none()).expect("a text field").name.clone();
    let s = engine.form_set_value(id, text.clone(), FormValue::Text { text: "Hello".into() }).unwrap();
    assert!(s.dirty);
    assert_eq!(field(&engine.form_fields(id).unwrap(), &text).value, vec!["Hello".to_string()]);
    engine.undo(id).unwrap();
    assert_ne!(field(&engine.form_fields(id).unwrap(), &text).value, vec!["Hello".to_string()]);
    engine.form_set_value(id, text.clone(), FormValue::Text { text: "Again".into() }).unwrap();
    engine.form_reset(id, None).unwrap();
    assert_ne!(field(&engine.form_fields(id).unwrap(), &text).value, vec!["Again".to_string()]);
}

#[test]
fn check_boxes_toggle() {
    let (engine, id) = open();
    let fields = engine.form_fields(id).unwrap();
    let Some(check) = fields.iter().find(|f| f.kind == FormFieldType::CheckBox && f.fillable) else { return };
    let before = check.value.is_empty();
    engine.form_toggle(id, check.name.clone(), 0).unwrap();
    let after = field(&engine.form_fields(id).unwrap(), &check.name).value.is_empty();
    assert_ne!(before, after);
}

#[test]
fn fields_are_added_moved_arranged_and_deleted() {
    let (engine, id) = open();
    let before = engine.form_fields(id).unwrap().len();
    let r = engine.form_add_field(id, 0, FormViewRect { x: 40.0, y: 40.0, width: 0.0, height: 0.0 }, true, FormFieldTool::Text, None).unwrap();
    let added = r.added.expect("selects the new field");
    assert_eq!(r.summary.form_field_count as usize, before + 1);
    let f = engine.form_fields(id).unwrap();
    let v = field(&f, &added.name).widgets[0].view.unwrap();
    assert!((v.width - 144.0).abs() < 0.5 && (v.height - 22.0).abs() < 0.5, "{v:?}");
    assert!((v.x - 40.0).abs() < 0.5 && (v.y - 40.0).abs() < 0.5, "{v:?}");

    engine.form_set_widget_rect(id, added.name.clone(), 0, FormViewRect { x: 60.0, y: 70.0, width: 100.0, height: 30.0 }).unwrap();
    let v = field(&engine.form_fields(id).unwrap(), &added.name).widgets[0].view.unwrap();
    assert!((v.x - 60.0).abs() < 0.5 && (v.width - 100.0).abs() < 0.5, "{v:?}");
    engine.form_nudge(id, added.name.clone(), 0, 10.0, 0.0).unwrap();
    let v = field(&engine.form_fields(id).unwrap(), &added.name).widgets[0].view.unwrap();
    assert!((v.x - 70.0).abs() < 0.5, "{v:?}");

    let second = engine.form_add_field(id, 0, FormViewRect { x: 200.0, y: 120.0, width: 80.0, height: 20.0 }, false, FormFieldTool::Text, None).unwrap();
    let second = second.added.unwrap();
    engine.form_arrange(id, added.clone(), vec![second.clone()], FormArrange::AlignLeft).unwrap();
    let f = engine.form_fields(id).unwrap();
    let (a, b) = (field(&f, &added.name).widgets[0].view.unwrap(), field(&f, &second.name).widgets[0].view.unwrap());
    assert!((a.x - b.x).abs() < 0.5, "{a:?} {b:?}");

    let s = engine.form_delete_widgets(id, vec![added, second]).unwrap();
    assert_eq!(s.form_field_count as usize, before);
    assert_eq!(s.undo_label.as_deref(), Some("Delete 2 fields"));
}

#[test]
fn a_radio_button_joins_the_selected_group() {
    let (engine, id) = open();
    let a = engine.form_add_field(id, 0, FormViewRect { x: 300.0, y: 300.0, width: 0.0, height: 0.0 }, true, FormFieldTool::Radio, None).unwrap();
    let group = a.added.unwrap();
    let b = engine.form_add_field(id, 0, FormViewRect { x: 330.0, y: 300.0, width: 0.0, height: 0.0 }, true, FormFieldTool::Radio, Some(group.name.clone())).unwrap();
    let joined = b.added.unwrap();
    assert_eq!(joined.name, group.name);
    assert_eq!(joined.widget, 1);
    engine.form_select_radio(id, group.name.clone(), 1).unwrap();
    let f = engine.form_fields(id).unwrap();
    let g = field(&f, &group.name);
    assert_eq!(g.value.first(), g.widgets[1].on_state.as_ref());
}

#[test]
fn field_properties_write_only_what_changed() {
    let (engine, id) = open();
    let r = engine.form_add_field(id, 0, FormViewRect { x: 40.0, y: 400.0, width: 0.0, height: 0.0 }, true, FormFieldTool::Text, None).unwrap();
    let name = r.added.unwrap().name;
    let original = engine.form_field_draft(id, name.clone(), 0).unwrap();
    assert!(original.look.is_some());
    let unchanged = engine.form_apply_field_draft(id, original.clone(), original.clone()).unwrap();
    assert_ne!(unchanged.undo_label.as_deref(), Some("Change field properties"));
    let mut edited = original.clone();
    edited.name = "Renamed".into();
    edited.tooltip = "Your name".into();
    edited.required = true;
    edited.format = FormFormat::Number { decimals: 2, separator: 0, negative: 0, currency: "$".into(), prepend: true };
    engine.form_apply_field_draft(id, original, edited).unwrap();
    let f = engine.form_fields(id).unwrap();
    let renamed = field(&f, "Renamed");
    assert_eq!(renamed.tooltip.as_deref(), Some("Your name"));
    assert!(renamed.required);
    let d = engine.form_field_draft(id, "Renamed".into(), 0).unwrap();
    assert!(matches!(d.format, FormFormat::Number { decimals: 2, .. }));
    assert!(!form_format_example(d.format).is_empty());
}

#[test]
fn shared_properties_change_several_fields_in_one_step() {
    let (engine, id) = open();
    let a = engine.form_add_field(id, 0, FormViewRect { x: 40.0, y: 500.0, width: 0.0, height: 0.0 }, true, FormFieldTool::Text, None).unwrap().added.unwrap();
    let b = engine.form_add_field(id, 0, FormViewRect { x: 40.0, y: 540.0, width: 0.0, height: 0.0 }, true, FormFieldTool::Text, None).unwrap().added.unwrap();
    let mut draft = engine.form_bulk_draft(id, vec![a.name.clone(), b.name.clone()]).unwrap();
    assert!(draft.text_fields && draft.text_appearance);
    draft.required.apply = true;
    draft.required.value = true;
    let s = engine.form_apply_bulk_draft(id, draft).unwrap();
    assert_eq!(s.undo_label.as_deref(), Some("Change field properties"));
    let f = engine.form_fields(id).unwrap();
    assert!(field(&f, &a.name).required && field(&f, &b.name).required);
}

#[test]
fn calculation_order_and_trace() {
    let (engine, id) = open();
    let a = engine.form_add_field(id, 1, FormViewRect { x: 40.0, y: 40.0, width: 0.0, height: 0.0 }, true, FormFieldTool::Text, None).unwrap().added.unwrap();
    let total = engine.form_add_field(id, 1, FormViewRect { x: 40.0, y: 80.0, width: 0.0, height: 0.0 }, true, FormFieldTool::Text, None).unwrap().added.unwrap();
    let original = engine.form_field_draft(id, total.name.clone(), 0).unwrap();
    let mut edited = original.clone();
    edited.calculate = FormCalculate::Simple { op: FormCalcOp::Sum, fields: vec![a.name.clone()] };
    engine.form_apply_field_draft(id, original, edited).unwrap();
    let info = engine.form_calculation_order(id).unwrap();
    let row = info.rows.iter().find(|r| r.name == total.name).expect("total calculates");
    assert!(row.formula.starts_with("= sum("), "{}", row.formula);
    assert!(info.links.iter().any(|l| l.from == a.name && l.to == total.name));
    let trace = engine.form_calc_trace(id, total.name.clone(), None).unwrap();
    assert!(trace.contains(&format!("{} reads {}", total.name, a.name)), "{trace}");
    let names: Vec<String> = info.rows.iter().map(|r| r.name.clone()).collect();
    engine.form_set_calculation_order(id, names).unwrap();
}

#[test]
fn a_text_field_table_adds_its_cells() {
    let (engine, id) = open();
    let before = engine.form_fields(id).unwrap().len();
    let draft = engine.form_table_new(id, 2, FormViewRect { x: 50.0, y: 50.0, width: 0.0, height: 0.0 }, true).unwrap();
    assert_eq!(draft.rows, 4);
    let draft = form_table_set_columns(draft, 2);
    assert_eq!(draft.columns.len(), 2);
    let layout = engine.form_table_layout(id, draft.clone()).unwrap();
    assert_eq!(layout.cells.len(), 8);
    assert!(layout.edit_error.is_none(), "{:?}", layout.edit_error);
    let s = engine.form_table_add(id, draft.clone()).unwrap();
    assert_eq!(s.form_field_count as usize, before + 8);
    // The same names again are refused before anything is added.
    assert!(engine.form_table_layout(id, draft).unwrap().edit_error.is_some());
}

#[test]
fn tab_order_flatten_and_data_round_trip() {
    let (engine, id) = open();
    engine.form_set_tab_order(id, FormTabOrder::Row).unwrap();
    let fields = engine.form_fields(id).unwrap();
    let text = fields.iter().find(|f| f.kind == FormFieldType::Text && f.fillable && f.date_format.is_none()).unwrap().name.clone();
    engine.form_set_value(id, text.clone(), FormValue::Text { text: "Exported".into() }).unwrap();
    let dir = std::env::temp_dir().join(format!("maestro-forms-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("data.xfdf").to_string_lossy().into_owned();
    engine.form_export_data(id, path.clone()).unwrap();
    engine.form_reset(id, None).unwrap();
    engine.form_import_data(id, path).unwrap();
    assert_eq!(field(&engine.form_fields(id).unwrap(), &text).value, vec!["Exported".to_string()]);
    let s = engine.form_flatten(id).unwrap();
    assert_eq!(s.form_field_count, 0);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn actions_and_dates() {
    assert_eq!(form_action_from_choice(4, "3".into()).unwrap(), FormAction::GoTo { page: 2 });
    assert!(form_action_from_choice(4, "x".into()).is_err());
    assert!(form_action_from_choice(1, "".into()).is_err());
    assert_eq!(form_action_describe(FormAction::Uri { url: "https://a.b".into() }), "Open a web link: https://a.b");
    let d = FormDate { year: 2026, month: 10, day: 1 };
    let text = form_format_date(d, "mm/dd/yyyy".into());
    assert_eq!(text, "10/01/2026");
    assert_eq!(form_parse_date(text, "mm/dd/yyyy".into()), Some(d));
    assert!(form_date_presets().contains(&"mm/dd/yyyy".to_string()));
    assert_eq!(form_tool_default_size(FormFieldTool::Signature), FormSize { width: 180.0, height: 36.0 });
}

#[test]
fn bad_input_is_an_error_not_a_crash() {
    let (engine, id) = open();
    assert!(engine.form_set_value(id, "no such field".into(), FormValue::Text { text: "x".into() }).is_err());
    assert!(engine.form_field_draft(id, "no such field".into(), 0).is_err());
    assert!(engine.form_add_field(id, 999, FormViewRect { x: 0.0, y: 0.0, width: 1.0, height: 1.0 }, true, FormFieldTool::Text, None).is_err());
    assert!(engine.form_bulk_draft(id, vec!["x".into()]).is_err());
    assert!(engine.form_fields(9999).is_err());
}

struct FixedWidth(f64);

impl FormTextMeasurer for FixedWidth {
    /// `self.0` em wide on one line.
    fn line_width(&self, size: f64) -> f64 {
        self.0 * size
    }
    /// One line per 100 pt of width at 10 pt.
    fn wrapped_height(&self, size: f64) -> f64 {
        (self.0 * size / 100.0).ceil().max(1.0) * size * 1.15
    }
}

#[test]
fn automatic_text_sizes_follow_the_engine() {
    // One line: the box height, shrunk to the width when the text is wider.
    let short = form_auto_text_size(200.0, 23.0, false, std::sync::Arc::new(FixedWidth(2.0)));
    assert!((short - 20.0).abs() < 1e-9, "{short}");
    let long = form_auto_text_size(100.0, 23.0, false, std::sync::Arc::new(FixedWidth(20.0)));
    assert!((long - 5.0).abs() < 1e-9, "{long}");
    // Never under 4 pt.
    assert!((form_auto_text_size(10.0, 23.0, false, std::sync::Arc::new(FixedWidth(500.0))) - 4.0).abs() < 1e-9);
    // Multi-line: 12 pt, smaller until the wrapped text fits the height.
    assert!((form_auto_text_size(100.0, 500.0, true, std::sync::Arc::new(FixedWidth(2.0))) - 12.0).abs() < 1e-9);
    assert!(form_auto_text_size(100.0, 30.0, true, std::sync::Arc::new(FixedWidth(40.0))) < 12.0);
    // Comb cells: 4 to 12 pt by height.
    assert!((form_comb_auto_text_size(11.5) - 10.0).abs() < 1e-9);
    assert!((form_comb_auto_text_size(100.0) - 12.0).abs() < 1e-9);
    assert!((form_comb_auto_text_size(f64::NAN) - 4.0).abs() < 1e-9);
}

#[test]
fn a_field_that_does_not_scroll_takes_only_what_fits() {
    let (engine, id) = open();
    let added = engine.form_add_field(id, 0, FormViewRect { x: 40.0, y: 600.0, width: 60.0, height: 20.0 }, false, FormFieldTool::Text, None).unwrap().added.unwrap();
    // Scrolling fields take anything.
    assert_eq!(engine.form_fit_typing(id, added.name.clone(), 0, "".into(), "a".repeat(200)).unwrap(), None);
    let original = engine.form_field_draft(id, added.name.clone(), 0).unwrap();
    let mut edited = original.clone();
    edited.flags |= ff::DO_NOT_SCROLL;
    edited.font_size = 12.0;
    engine.form_apply_field_draft(id, original, edited).unwrap();
    let short = engine.form_fit_typing(id, added.name.clone(), 0, "".into(), "ab".into()).unwrap().unwrap();
    assert_eq!(short, FormFittedText { text: "ab".into(), caret: 2 });
    let long = engine.form_fit_typing(id, added.name.clone(), 0, "ab".into(), format!("ab{}", "W".repeat(200))).unwrap().unwrap();
    assert!(long.text.starts_with("ab") && long.text.chars().count() < 30, "{long:?}");
    assert_eq!(long.caret as usize, long.text.chars().count());
    // Other kinds don't fit text.
    let check = engine.form_add_field(id, 0, FormViewRect { x: 200.0, y: 600.0, width: 0.0, height: 0.0 }, true, FormFieldTool::CheckBox, None).unwrap().added.unwrap();
    assert_eq!(engine.form_fit_typing(id, check.name, 0, "".into(), "x".into()).unwrap(), None);
    assert!(engine.form_fit_typing(id, "no such field".into(), 0, "".into(), "x".into()).is_err());
}

#[test]
fn a_button_script_runs_with_its_messages_and_changes() {
    let (engine, id) = open();
    let target = engine.form_add_field(id, 0, FormViewRect { x: 40.0, y: 650.0, width: 120.0, height: 20.0 }, false, FormFieldTool::Text, None).unwrap().added.unwrap();
    let button = engine.form_add_field(id, 0, FormViewRect { x: 200.0, y: 650.0, width: 80.0, height: 24.0 }, false, FormFieldTool::Button, None).unwrap().added.unwrap();
    let original = engine.form_field_draft(id, button.name.clone(), 0).unwrap();
    let mut edited = original.clone();
    // Not one of the one-line scripts upstream recognises (a plain `app.alert('…')` is shown
    // without running it), so it runs as JavaScript.
    let script = format!(
        "this.getField('{}').value = 'pressed'; app.alert({{cMsg: 'Done', cTitle: 'Form'}}); console.println('ran'); this.pageNum = 1;",
        target.name
    );
    edited.actions = vec![FormActionEntry { trigger: FormTrigger::MouseUp, action: FormAction::JavaScript { script: script.clone() }, description: String::new() }];
    engine.form_apply_field_draft(id, original, edited).unwrap();
    let pressed = engine.form_press_button(id, button.name.clone()).unwrap();
    let FormButtonOutcome::Script { script: got } = pressed else { panic!("not a script button: {pressed:?}") };
    let run = engine.form_run_button_script(id, button.name.clone(), got).unwrap();
    assert_eq!(run.error, None, "{:?}", run.console);
    assert_eq!(run.alerts.first(), Some(&FormScriptMessage { text: "Done".into(), title: Some("Form".into()), icon: crate::areas::review_tools::ScriptMessageIcon::Error }));
    assert!(run.console.iter().any(|l| l.contains("ran")), "{:?}", run.console);
    assert!(run.requests.contains(&FormScriptRequest::GoToPage { page: 1 }), "{:?}", run.requests);
    assert!(!run.scripts_off);
    let fields = engine.form_fields(id).unwrap();
    assert_eq!(field(&fields, &target.name).value, vec!["pressed".to_string()]);
    // A failing script reports its error rather than failing the call.
    let bad = engine.form_run_button_script(id, button.name.clone(), "nonsense(".into()).unwrap();
    assert!(bad.error.is_some() && bad.console.iter().any(|l| l.starts_with("Error: ")));
}

#[test]
fn an_unsigned_signature_field_is_not_signed() {
    let (engine, id) = open();
    let sig = engine.form_add_field(id, 0, FormViewRect { x: 40.0, y: 700.0, width: 0.0, height: 0.0 }, true, FormFieldTool::Signature, None).unwrap().added.unwrap();
    assert!(!engine.form_signature_signed(id, sig.name).unwrap());
    assert!(!engine.form_signature_signed(id, "no such field".into()).unwrap());
}
