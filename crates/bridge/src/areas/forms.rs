//! Form filling and Prepare a form (upstream `tools/forms_ui.rs`, `tools/prepare*`,
//! `tools/bulk_fields.rs`, `tools/calc_order_ui.rs`, `tools/field_table_ui.rs`, the Fields panel and
//! the `form.*` commands).
//!
//! Field rectangles cross the boundary twice: in PDF user space (Field Properties ▸ Position) and
//! in *view space*, the page as displayed after `/Rotate` and the crop box, in points from its
//! top-left corner, which is what the canvas draws in. Every edit returns a fresh
//! [`DocumentSummary`].

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use pdfcraft_engine::form_scripts::{ButtonAction, CalcOp, Calculate, DATE_PRESETS, DateTime, Format, TIME_PRESETS, Validate};
use pdfcraft_engine::{
    BorderStyle, CalculatedField, CalculationIssue, CheckStyle, Edit, FieldAction, FieldChange, FieldFont, FieldLook, FieldLookPatch, FieldProps,
    FieldTrigger, FieldValue, FormField, FormFieldKind, NewField, TabOrder, field_flags as ff, field_table, form_scripts,
};
use pdfcraft_render::PageInfo;

use crate::{BridgeError, DocumentSummary, Engine, doc};

// ───────────────────────────────────────────────────────────────────────────── records

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormFieldType {
    Text,
    CheckBox,
    Radio,
    PushButton,
    Combo,
    List,
    Signature,
}

impl From<FormFieldKind> for FormFieldType {
    fn from(k: FormFieldKind) -> Self {
        match k {
            FormFieldKind::Text => Self::Text,
            FormFieldKind::CheckBox => Self::CheckBox,
            FormFieldKind::Radio => Self::Radio,
            FormFieldKind::PushButton => Self::PushButton,
            FormFieldKind::Combo => Self::Combo,
            FormFieldKind::List => Self::List,
            FormFieldKind::Signature => Self::Signature,
        }
    }
}

/// A rectangle in view space: points from the displayed page's top-left corner, y down.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct FormViewRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormListRows {
    pub top: u32,
    pub inset: f64,
    pub row: f64,
    pub size: f64,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormWidgetInfo {
    pub index: u32,
    pub page: Option<u32>,
    /// `[x0, y0, x1, y1]` in user space.
    pub user_rect: Vec<f64>,
    /// Where the widget is on its page, in view space (`None` when it is on no page).
    pub view: Option<FormViewRect>,
    pub on_state: Option<String>,
    pub state: Option<String>,
    /// Position in the document's tab order (`u64::MAX` when on no page).
    pub tab: u64,
    pub locked: bool,
    pub hidden: bool,
    pub read_only: bool,
    pub rotation: i64,
    pub caption: Option<String>,
    pub round: bool,
    pub list: Option<FormListRows>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormOption {
    pub export: String,
    pub display: String,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormFieldInfo {
    pub name: String,
    /// The field object (number << 16 | generation): two fields can share a name.
    pub object: u64,
    pub kind: FormFieldType,
    pub value: Vec<String>,
    pub default_value: Vec<String>,
    pub display_value: String,
    /// What a text field's editor starts with (a combo box shows its option's text).
    pub draft_text: String,
    pub flags: u32,
    pub max_len: Option<u32>,
    pub options: Vec<FormOption>,
    pub quadding: i64,
    pub tooltip: Option<String>,
    /// `/DA` font size; 0 is auto.
    pub font_size: f64,
    pub widgets: Vec<FormWidgetInfo>,
    /// A date field's format (`AFDate_FormatEx`), for the calendar.
    pub date_format: Option<String>,
    pub read_only: bool,
    pub required: bool,
    pub locked: bool,
    /// Can be typed in or picked (not read-only, not a button or signature).
    pub fillable: bool,
    pub multiline: bool,
    pub password: bool,
    pub comb: bool,
    pub editable_combo: bool,
    pub multi_select: bool,
    pub has_button_action: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FormPermissions {
    /// The document can be changed at all (it isn't read-only).
    pub editable: bool,
    pub can_fill: bool,
    pub can_modify: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum FormValue {
    Text { text: String },
    Check { checked: bool },
    Radio { state: Option<String> },
    Choice { values: Vec<String> },
}

/// One field's new value, for [`Engine::form_set_values`].
#[derive(Clone, Debug, uniffi::Record)]
pub struct FormFill {
    pub name: String,
    pub value: FormValue,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormTabOrder {
    Row,
    Column,
    Structure,
}

/// A Fields panel row: one field on one page.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormPanelRow {
    pub name: String,
    /// The render inspector's kind name ("Text", "CheckBox", "PushButton", "Unknown", …).
    pub kind_name: String,
    pub kind: Option<FormFieldType>,
    pub value: Option<String>,
    /// "{kind} field — tooltip", plus a line when it has scripts.
    pub tip: String,
    pub page: Option<u32>,
    /// The widget on this page, to select it while preparing.
    pub widget: Option<u32>,
    /// Where to flash it (view space of `page`).
    pub flash: Option<FormViewRect>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormPanelGroup {
    pub page: Option<u32>,
    /// The page label, or `None` for "Unplaced".
    pub page_label: Option<String>,
    pub rows: Vec<FormPanelRow>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FormDetectResult {
    pub summary: DocumentSummary,
    pub count: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormFieldTool {
    Text,
    TextTable,
    CheckBox,
    Radio,
    Combo,
    List,
    Button,
    Image,
    Date,
    Signature,
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct FormSize {
    pub width: f64,
    pub height: f64,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormWidgetKey {
    pub name: String,
    pub widget: u32,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FormAddResult {
    pub summary: DocumentSummary,
    /// The new field (or widget, for a radio button joining a group), to select.
    pub added: Option<FormWidgetKey>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormArrange {
    AlignLeft,
    AlignRight,
    AlignTop,
    AlignBottom,
    AlignCenterH,
    AlignCenterV,
    DistributeH,
    DistributeV,
    SameWidth,
    SameHeight,
    SameSize,
}

/// What clicking a push button asks the app to do (after any document change, which is made).
#[derive(Clone, Debug, uniffi::Enum)]
pub enum FormButtonOutcome {
    /// Nothing to do (no action).
    NoAction,
    /// The document changed (reset, show/hide); `pixels`: layers changed what the page shows.
    Changed { summary: DocumentSummary },
    LayersChanged,
    Named { name: String },
    Uri { url: String },
    GoTo { page: u32 },
    Alert { message: String },
    Submit { url: String },
    ImportIcon,
    Script { script: String },
}

// Field Properties

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct FormColor {
    pub red: f64,
    pub green: f64,
    pub blue: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormBorderStyle {
    Solid,
    Dashed,
    Beveled,
    Inset,
    Underline,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormFont {
    Helvetica,
    Times,
    Courier,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormCheckStyle {
    Check,
    Circle,
    Cross,
    Diamond,
    Square,
    Star,
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct FormLook {
    pub border: Option<FormColor>,
    pub fill: Option<FormColor>,
    pub width: f64,
    pub style: FormBorderStyle,
    pub text: FormColor,
    pub font: FormFont,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum FormFormat {
    None,
    Number { decimals: u8, separator: u8, negative: u8, currency: String, prepend: bool },
    Percent { decimals: u8, separator: u8 },
    Date { format: String },
    Time { format: String },
    /// 0 zip, 1 zip+4, 2 phone, 3 SSN.
    Special { kind: u8 },
    Mask { mask: String },
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum FormValidate {
    None,
    Range { min: Option<f64>, max: Option<f64> },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormCalcOp {
    Sum,
    Product,
    Average,
    Minimum,
    Maximum,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum FormCalculate {
    None,
    Simple { op: FormCalcOp, fields: Vec<String> },
    Notation { expression: String },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormTrigger {
    MouseUp,
    MouseDown,
    MouseEnter,
    MouseExit,
    OnFocus,
    OnBlur,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum FormAction {
    JavaScript { script: String },
    Uri { url: String },
    Reset { fields: Vec<String> },
    Named { name: String },
    GoTo { page: u32 },
    ShowHide { fields: Vec<String>, hide: bool },
    Submit { url: String },
    Other { description: String },
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormActionEntry {
    pub trigger: FormTrigger,
    pub action: FormAction,
    /// How the Actions tab lists it.
    pub description: String,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormActionChain {
    pub trigger: FormTrigger,
    pub more: u32,
}

/// Field Properties' working copy (upstream `FieldDraft`). The app edits it and hands the original
/// and the edited copy back; only what changed is written.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormFieldDraft {
    pub field: String,
    pub kind: FormFieldType,
    pub widget: u32,
    pub name: String,
    pub tooltip: String,
    pub caption: String,
    pub read_only: bool,
    pub required: bool,
    pub multiline: bool,
    pub limit: bool,
    pub max_len: u32,
    pub options: Vec<String>,
    pub flags: u32,
    pub locked: bool,
    pub quadding: i64,
    pub default_value: String,
    pub on_state: String,
    pub export_value: String,
    pub font_size: f64,
    /// Left, bottom, width, height in points.
    pub position: Vec<f64>,
    pub rotation: i64,
    pub look: Option<FormLook>,
    pub check_style: Option<FormCheckStyle>,
    pub format: FormFormat,
    pub validate: FormValidate,
    pub calculate: FormCalculate,
    /// Every other field's name (the Calculate tab picks from them).
    pub others: Vec<String>,
    pub actions: Vec<FormActionEntry>,
    pub chained: Vec<FormActionChain>,
}

// Shared Field Properties

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormChangeText {
    pub value: String,
    pub mixed: bool,
    pub apply: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormChangeBool {
    pub value: bool,
    pub mixed: bool,
    pub apply: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormChangeNumber {
    pub value: f64,
    pub mixed: bool,
    pub apply: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormChangeColor {
    pub value: FormColor,
    pub mixed: bool,
    pub apply: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormChangeOptionalColor {
    pub value: Option<FormColor>,
    pub mixed: bool,
    pub apply: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormChangeFont {
    pub value: FormFont,
    pub mixed: bool,
    pub apply: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormChangeBorderStyle {
    pub value: FormBorderStyle,
    pub mixed: bool,
    pub apply: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormChangeCheckStyle {
    pub value: FormCheckStyle,
    pub mixed: bool,
    pub apply: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormBulkFlag {
    pub bit: u32,
    pub label: String,
    pub inverted: bool,
    pub change: FormChangeBool,
}

/// Shared Field Properties' working copy (upstream `bulk_fields::Draft`).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormBulkDraft {
    pub names: Vec<String>,
    pub tooltip: FormChangeText,
    pub read_only: FormChangeBool,
    pub required: FormChangeBool,
    pub locked: FormChangeBool,
    pub font_size: FormChangeNumber,
    pub font: FormChangeFont,
    /// What the Font row shows: the font, "Mixed" or "Custom font".
    pub font_label: String,
    pub text: FormChangeColor,
    pub border: FormChangeOptionalColor,
    pub fill: FormChangeOptionalColor,
    pub width: FormChangeNumber,
    pub style: FormChangeBorderStyle,
    pub align: FormChangeNumber,
    pub multiline: FormChangeBool,
    pub max_length: FormChangeNumber,
    pub check_style: FormChangeCheckStyle,
    pub flags: Vec<FormBulkFlag>,
    pub text_fields: bool,
    pub choice_fields: bool,
    pub check_fields: bool,
    pub text_appearance: bool,
}

// Calculation order

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormCalcTone {
    Ok,
    Missing,
    Late,
    Loop,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormCalcRow {
    pub name: String,
    pub object: u64,
    pub listed: bool,
    /// The value as the field shows it, on one line.
    pub value: String,
    /// The formula on one line: "= sum(a, b)", "= a * b", or a script's first line.
    pub formula: String,
    pub script: bool,
    pub tone: FormCalcTone,
    pub built_names: bool,
    /// Why the row is marked (one line per issue), for its tooltip.
    pub explained: String,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormCalcLink {
    pub from: String,
    pub to: String,
    /// The reading field's object.
    pub reader: u64,
    pub tone: FormCalcTone,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormCalcNamed {
    pub field: String,
    pub names: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormCalcInfo {
    pub rows: Vec<FormCalcRow>,
    pub links: Vec<FormCalcLink>,
    /// Formulas reading fields the form doesn't have, with those fields.
    pub missing: Vec<FormCalcNamed>,
    /// Fields that calculate too early, with the later fields they read.
    pub late: Vec<FormCalcNamed>,
    pub unlisted: Vec<String>,
    pub extra: u32,
    pub loops: Vec<Vec<String>>,
    pub built: Vec<String>,
    pub fixable: bool,
    pub fixed: Vec<String>,
    /// Undo would undo a "Set calculation order".
    pub undo_is_order: bool,
    pub editable: bool,
}

// Text Field Table

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormTableColumn {
    pub pattern: String,
    pub width: f64,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormTableDraft {
    pub page: u32,
    /// The area in view space, `[x0, y0, x1, y1]`.
    pub rect: Vec<f64>,
    pub rows: u32,
    pub columns: Vec<FormTableColumn>,
    pub row_gap: f64,
    pub column_gap: f64,
    pub first_row: u32,
    /// The base new columns are named after.
    pub base: String,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormTableCell {
    pub name: String,
    pub rect: FormViewRect,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FormTableLayout {
    pub cells: Vec<FormTableCell>,
    /// Why the table can't be laid out (no cells then).
    pub cells_error: Option<String>,
    /// Why Add fields would be refused.
    pub edit_error: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FormDate {
    pub year: i32,
    pub month: u32,
    pub day: u32,
}

// ───────────────────────────────────────────────────────────────────────────── helpers

fn object_id(num: u32, generation: u16) -> u64 {
    (u64::from(num) << 16) | u64::from(generation)
}

fn to_u32(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

fn invalid(message: impl Into<String>) -> BridgeError {
    BridgeError::Edit { message: message.into() }
}

fn view_rect(info: &PageInfo, r: [f64; 4]) -> FormViewRect {
    let a = info.user_to_view(r[0] as f32, r[1] as f32);
    let b = info.user_to_view(r[2] as f32, r[3] as f32);
    let (x0, x1) = (f64::from(a[0].min(b[0])), f64::from(a[0].max(b[0])));
    let (y0, y1) = (f64::from(a[1].min(b[1])), f64::from(a[1].max(b[1])));
    FormViewRect { x: x0, y: y0, width: x1 - x0, height: y1 - y0 }
}

fn user_rect(info: &PageInfo, v: &FormViewRect) -> Result<[f64; 4], BridgeError> {
    let r = info.view_rect_to_user([v.x as f32, v.y as f32, (v.x + v.width) as f32, (v.y + v.height) as f32]).map(f64::from);
    if r.iter().all(|c| c.is_finite()) { Ok(r) } else { Err(invalid("The rectangle must be finite")) }
}

fn page_info(d: &pdfcraft_engine::Document, page: u32) -> Result<&PageInfo, BridgeError> {
    d.info.pages.get(page as usize).ok_or_else(|| invalid("That page no longer exists"))
}

fn find<'a>(d: &'a pdfcraft_engine::Document, name: &str) -> Result<&'a FormField, BridgeError> {
    d.form.iter().find(|f| f.name == name).ok_or_else(|| invalid(format!("There is no field named {name:?}")))
}

/// The `/DA` font size (`… 12 Tf`), 0 for auto.
fn da_size(da: &str) -> f64 {
    let mut previous = "";
    let mut size = 0.0;
    for token in da.split_whitespace() {
        if token == "Tf" {
            size = previous.parse::<f64>().ok().filter(|v| v.is_finite() && *v >= 0.0).unwrap_or(0.0);
        }
        previous = token;
    }
    size
}

/// The `/DA` font resource name (`/Helv 12 Tf` → "Helv").
fn da_font(da: &str) -> &str {
    let (mut two_back, mut previous, mut font) = ("", "", "Helv");
    for token in da.split_whitespace() {
        if token == "Tf" {
            font = two_back.trim_start_matches('/');
        }
        two_back = previous;
        previous = token;
    }
    font
}

fn fillable(f: &FormField) -> bool {
    !f.read_only() && !matches!(f.kind, FormFieldKind::PushButton | FormFieldKind::Signature)
}

fn draft_text(f: &FormField) -> String {
    let value = f.value.first().cloned().unwrap_or_default();
    if f.kind == FormFieldKind::Combo
        && let Some((_, shown)) = f.options.iter().find(|(export, _)| *export == value)
    {
        return shown.clone();
    }
    value
}

fn field_info(d: &pdfcraft_engine::Document, f: &FormField) -> FormFieldInfo {
    let widgets = f
        .widgets
        .iter()
        .enumerate()
        .map(|(i, w)| {
            let view = w.page.and_then(|p| d.info.pages.get(p)).map(|info| view_rect(info, w.rect));
            FormWidgetInfo {
                index: to_u32(i),
                page: w.page.map(to_u32),
                user_rect: w.rect.to_vec(),
                view,
                on_state: w.on_state.clone(),
                state: w.state.clone(),
                tab: u64::try_from(w.tab).unwrap_or(u64::MAX),
                locked: w.locked,
                hidden: w.hidden,
                read_only: w.read_only,
                rotation: w.rotation,
                caption: w.caption.clone(),
                round: w.round,
                list: w.list.map(|l| FormListRows { top: to_u32(l.top), inset: l.inset, row: l.row, size: l.size }),
            }
        })
        .collect();
    FormFieldInfo {
        name: f.name.clone(),
        object: object_id(f.obj.num, f.obj.generation),
        kind: f.kind.into(),
        value: f.value.clone(),
        default_value: f.default.clone(),
        display_value: f.display_value(),
        draft_text: draft_text(f),
        flags: f.flags,
        max_len: f.max_len.map(to_u32),
        options: f.options.iter().map(|(e, s)| FormOption { export: e.clone(), display: s.clone() }).collect(),
        quadding: f.quadding,
        tooltip: f.tooltip.clone(),
        font_size: da_size(&f.da),
        widgets,
        date_format: match &f.actions.format {
            Format::Date(fmt) => Some(fmt.clone()),
            _ => None,
        },
        read_only: f.read_only(),
        required: f.has(ff::REQUIRED),
        locked: f.locked(),
        fillable: fillable(f),
        multiline: f.has(ff::MULTILINE),
        password: f.has(ff::PASSWORD),
        comb: f.is_comb(),
        editable_combo: f.kind == FormFieldKind::Combo && f.has(ff::EDIT),
        multi_select: f.has(ff::MULTI_SELECT),
        has_button_action: f.button.is_some(),
    }
}

impl FormFieldTool {
    fn default_size(self) -> (f64, f64) {
        match self {
            FormFieldTool::TextTable => (180.0, 110.0),
            FormFieldTool::CheckBox | FormFieldTool::Radio => (14.0, 14.0),
            FormFieldTool::List => (144.0, 54.0),
            FormFieldTool::Button => (72.0, 22.0),
            FormFieldTool::Image => (144.0, 108.0),
            FormFieldTool::Signature => (180.0, 36.0),
            FormFieldTool::Date => (108.0, 22.0),
            FormFieldTool::Text | FormFieldTool::Combo => (144.0, 22.0),
        }
    }

    /// The field a click or drag creates. A radio button joins the selected radio group with the
    /// next free choice.
    fn new_field(self, join: Option<&FormField>) -> NewField {
        match self {
            FormFieldTool::Text | FormFieldTool::TextTable => NewField::Text { multiline: false },
            FormFieldTool::CheckBox => NewField::CheckBox,
            FormFieldTool::Radio => match join.filter(|f| f.kind == FormFieldKind::Radio) {
                Some(g) => {
                    let taken: Vec<&str> = g.widgets.iter().filter_map(|w| w.on_state.as_deref()).collect();
                    let export =
                        (1..=u64::MAX).map(|i| format!("Choice{i}")).find(|c| !taken.contains(&c.as_str())).unwrap_or_else(|| "Choice".into());
                    NewField::Radio { group: Some(g.name.clone()), export }
                }
                None => NewField::Radio { group: None, export: "Choice1".into() },
            },
            FormFieldTool::Combo => NewField::Combo { options: Vec::new(), editable: false },
            FormFieldTool::List => NewField::List { options: Vec::new(), multi: false },
            FormFieldTool::Button => NewField::Button { caption: String::new() },
            FormFieldTool::Image => NewField::Image,
            FormFieldTool::Date => NewField::Date,
            FormFieldTool::Signature => NewField::Signature,
        }
    }
}

fn rect_props(widget: usize, rect: [f64; 4]) -> Box<FieldProps> {
    Box::new(FieldProps { rect: Some((widget, rect)), ..Default::default() })
}

/// The edits that arrange the selected widgets (user space; the anchor stays put).
fn arrange(form: &[FormField], anchor: &(String, usize), others: &[(String, usize)], op: FormArrange) -> Option<Edit> {
    use FormArrange as A;
    let rect_of = |k: &(String, usize)| form.iter().find(|f| f.name == k.0).and_then(|f| f.widgets.get(k.1)).map(|w| w.rect);
    let a = rect_of(anchor)?;
    let mut items: Vec<((String, usize), [f64; 4])> = others.iter().filter_map(|k| rect_of(k).map(|r| (k.clone(), r))).collect();
    if items.is_empty() {
        return None;
    }
    let (aw, ah) = (a[2] - a[0], a[3] - a[1]);
    let mut moved: Vec<((String, usize), [f64; 4])> = Vec::new();
    match op {
        A::DistributeH | A::DistributeV => {
            items.push((anchor.clone(), a));
            if items.len() < 3 {
                return None;
            }
            let horiz = op == A::DistributeH;
            items.sort_by(|x, y| if horiz { x.1[0].total_cmp(&y.1[0]) } else { y.1[3].total_cmp(&x.1[3]) });
            let size = |r: &[f64; 4]| if horiz { r[2] - r[0] } else { r[3] - r[1] };
            let (first, last) = (items.first()?.1, items.last()?.1);
            let span = if horiz { last[2] - first[0] } else { first[3] - last[1] };
            let total: f64 = items.iter().map(|(_, r)| size(r)).sum();
            let gap = (span - total) / (items.len() - 1) as f64;
            let mut at = if horiz { first[0] } else { first[3] };
            for (k, r) in &items {
                let s = size(r);
                let nr = if horiz { [at, r[1], at + s, r[3]] } else { [r[0], at - s, r[2], at] };
                at = if horiz { at + s + gap } else { at - s - gap };
                moved.push((k.clone(), nr));
            }
        }
        _ => {
            for (k, r) in items {
                let (w, h) = (r[2] - r[0], r[3] - r[1]);
                let nr = match op {
                    A::AlignLeft => [a[0], r[1], a[0] + w, r[3]],
                    A::AlignRight => [a[2] - w, r[1], a[2], r[3]],
                    A::AlignTop => [r[0], a[3] - h, r[2], a[3]],
                    A::AlignBottom => [r[0], a[1], r[2], a[1] + h],
                    A::AlignCenterH => {
                        let cx = (a[0] + a[2]) / 2.0;
                        [cx - w / 2.0, r[1], cx + w / 2.0, r[3]]
                    }
                    A::AlignCenterV => {
                        let cy = (a[1] + a[3]) / 2.0;
                        [r[0], cy - h / 2.0, r[2], cy + h / 2.0]
                    }
                    A::SameWidth => [r[0], r[1], r[0] + aw, r[3]],
                    A::SameHeight => [r[0], r[3] - ah, r[2], r[3]],
                    _ => [r[0], r[3] - ah, r[0] + aw, r[3]],
                };
                moved.push((k, nr));
            }
        }
    }
    let label = match op {
        A::DistributeH | A::DistributeV => "Distribute fields",
        A::SameWidth | A::SameHeight | A::SameSize => "Match field sizes",
        _ => "Align fields",
    };
    let edits: Vec<Edit> = moved
        .into_iter()
        .filter(|(k, nr)| rect_of(k).is_some_and(|r| r.iter().zip(nr).any(|(x, y)| (x - y).abs() > 1e-6)))
        .map(|((name, wi), rect)| Edit::SetFieldProps { name, props: rect_props(wi, rect) })
        .collect();
    (!edits.is_empty()).then(|| Edit::Batch { label: label.into(), edits })
}

// Conversions between the engine's types and the records.

fn color(c: [f64; 3]) -> FormColor {
    FormColor { red: c[0], green: c[1], blue: c[2] }
}

fn rgb(c: FormColor) -> [f64; 3] {
    [c.red, c.green, c.blue]
}

fn border_style(s: BorderStyle) -> FormBorderStyle {
    match s {
        BorderStyle::Solid => FormBorderStyle::Solid,
        BorderStyle::Dashed => FormBorderStyle::Dashed,
        BorderStyle::Beveled => FormBorderStyle::Beveled,
        BorderStyle::Inset => FormBorderStyle::Inset,
        BorderStyle::Underline => FormBorderStyle::Underline,
    }
}

fn engine_border_style(s: FormBorderStyle) -> BorderStyle {
    match s {
        FormBorderStyle::Solid => BorderStyle::Solid,
        FormBorderStyle::Dashed => BorderStyle::Dashed,
        FormBorderStyle::Beveled => BorderStyle::Beveled,
        FormBorderStyle::Inset => BorderStyle::Inset,
        FormBorderStyle::Underline => BorderStyle::Underline,
    }
}

fn font(f: FieldFont) -> FormFont {
    match f {
        FieldFont::Helvetica => FormFont::Helvetica,
        FieldFont::Times => FormFont::Times,
        FieldFont::Courier => FormFont::Courier,
    }
}

fn engine_font(f: FormFont) -> FieldFont {
    match f {
        FormFont::Helvetica => FieldFont::Helvetica,
        FormFont::Times => FieldFont::Times,
        FormFont::Courier => FieldFont::Courier,
    }
}

fn check_style(s: CheckStyle) -> FormCheckStyle {
    match s {
        CheckStyle::Check => FormCheckStyle::Check,
        CheckStyle::Circle => FormCheckStyle::Circle,
        CheckStyle::Cross => FormCheckStyle::Cross,
        CheckStyle::Diamond => FormCheckStyle::Diamond,
        CheckStyle::Square => FormCheckStyle::Square,
        CheckStyle::Star => FormCheckStyle::Star,
    }
}

fn engine_check_style(s: FormCheckStyle) -> CheckStyle {
    match s {
        FormCheckStyle::Check => CheckStyle::Check,
        FormCheckStyle::Circle => CheckStyle::Circle,
        FormCheckStyle::Cross => CheckStyle::Cross,
        FormCheckStyle::Diamond => CheckStyle::Diamond,
        FormCheckStyle::Square => CheckStyle::Square,
        FormCheckStyle::Star => CheckStyle::Star,
    }
}

fn look(l: FieldLook) -> FormLook {
    FormLook {
        border: l.border.map(color),
        fill: l.fill.map(color),
        width: l.width,
        style: border_style(l.style),
        text: color(l.text),
        font: font(l.font),
    }
}

fn engine_look(l: FormLook) -> FieldLook {
    FieldLook {
        border: l.border.map(rgb),
        fill: l.fill.map(rgb),
        width: l.width,
        style: engine_border_style(l.style),
        text: rgb(l.text),
        font: engine_font(l.font),
    }
}

fn format(f: &Format) -> FormFormat {
    match f {
        Format::None => FormFormat::None,
        Format::Number { decimals, sep, neg, currency, prepend } => {
            FormFormat::Number { decimals: *decimals, separator: *sep, negative: *neg, currency: currency.clone(), prepend: *prepend }
        }
        Format::Percent { decimals, sep } => FormFormat::Percent { decimals: *decimals, separator: *sep },
        Format::Date(p) => FormFormat::Date { format: p.clone() },
        Format::Time(p) => FormFormat::Time { format: p.clone() },
        Format::Special(n) => FormFormat::Special { kind: *n },
        Format::Mask(m) => FormFormat::Mask { mask: m.clone() },
    }
}

fn engine_format(f: &FormFormat) -> Format {
    match f {
        FormFormat::None => Format::None,
        FormFormat::Number { decimals, separator, negative, currency, prepend } => {
            Format::Number { decimals: *decimals, sep: *separator, neg: *negative, currency: currency.clone(), prepend: *prepend }
        }
        FormFormat::Percent { decimals, separator } => Format::Percent { decimals: *decimals, sep: *separator },
        FormFormat::Date { format } => Format::Date(format.clone()),
        FormFormat::Time { format } => Format::Time(format.clone()),
        FormFormat::Special { kind } => Format::Special(*kind),
        FormFormat::Mask { mask } => Format::Mask(mask.clone()),
    }
}

fn validate(v: &Validate) -> FormValidate {
    match v {
        Validate::None => FormValidate::None,
        Validate::Range { min, max } => FormValidate::Range { min: *min, max: *max },
    }
}

fn engine_validate(v: &FormValidate) -> Validate {
    match v {
        FormValidate::None => Validate::None,
        FormValidate::Range { min, max } => Validate::Range { min: *min, max: *max },
    }
}

fn calc_op(o: CalcOp) -> FormCalcOp {
    match o {
        CalcOp::Sum => FormCalcOp::Sum,
        CalcOp::Product => FormCalcOp::Product,
        CalcOp::Average => FormCalcOp::Average,
        CalcOp::Minimum => FormCalcOp::Minimum,
        CalcOp::Maximum => FormCalcOp::Maximum,
    }
}

fn engine_calc_op(o: FormCalcOp) -> CalcOp {
    match o {
        FormCalcOp::Sum => CalcOp::Sum,
        FormCalcOp::Product => CalcOp::Product,
        FormCalcOp::Average => CalcOp::Average,
        FormCalcOp::Minimum => CalcOp::Minimum,
        FormCalcOp::Maximum => CalcOp::Maximum,
    }
}

fn calculate(c: &Calculate) -> FormCalculate {
    match c {
        Calculate::None => FormCalculate::None,
        Calculate::Simple { op, fields } => FormCalculate::Simple { op: calc_op(*op), fields: fields.clone() },
        Calculate::Notation(n) => FormCalculate::Notation { expression: n.clone() },
    }
}

fn engine_calculate(c: &FormCalculate) -> Calculate {
    match c {
        FormCalculate::None => Calculate::None,
        FormCalculate::Simple { op, fields } => Calculate::Simple { op: engine_calc_op(*op), fields: fields.clone() },
        FormCalculate::Notation { expression } => Calculate::Notation(expression.clone()),
    }
}

fn trigger(t: FieldTrigger) -> FormTrigger {
    match t {
        FieldTrigger::MouseUp => FormTrigger::MouseUp,
        FieldTrigger::MouseDown => FormTrigger::MouseDown,
        FieldTrigger::MouseEnter => FormTrigger::MouseEnter,
        FieldTrigger::MouseExit => FormTrigger::MouseExit,
        FieldTrigger::OnFocus => FormTrigger::OnFocus,
        FieldTrigger::OnBlur => FormTrigger::OnBlur,
    }
}

fn engine_trigger(t: FormTrigger) -> FieldTrigger {
    match t {
        FormTrigger::MouseUp => FieldTrigger::MouseUp,
        FormTrigger::MouseDown => FieldTrigger::MouseDown,
        FormTrigger::MouseEnter => FieldTrigger::MouseEnter,
        FormTrigger::MouseExit => FieldTrigger::MouseExit,
        FormTrigger::OnFocus => FieldTrigger::OnFocus,
        FormTrigger::OnBlur => FieldTrigger::OnBlur,
    }
}

fn action(a: &FieldAction) -> FormAction {
    match a {
        FieldAction::JavaScript(s) => FormAction::JavaScript { script: s.clone() },
        FieldAction::Uri(u) => FormAction::Uri { url: u.clone() },
        FieldAction::Reset(f) => FormAction::Reset { fields: f.clone() },
        FieldAction::Named(n) => FormAction::Named { name: n.clone() },
        FieldAction::GoTo(p) => FormAction::GoTo { page: to_u32(*p) },
        FieldAction::ShowHide { fields, hide } => FormAction::ShowHide { fields: fields.clone(), hide: *hide },
        FieldAction::Submit(u) => FormAction::Submit { url: u.clone() },
        FieldAction::Other(s) => FormAction::Other { description: s.clone() },
    }
}

fn engine_action(a: &FormAction) -> FieldAction {
    match a {
        FormAction::JavaScript { script } => FieldAction::JavaScript(script.clone()),
        FormAction::Uri { url } => FieldAction::Uri(url.clone()),
        FormAction::Reset { fields } => FieldAction::Reset(fields.clone()),
        FormAction::Named { name } => FieldAction::Named(name.clone()),
        FormAction::GoTo { page } => FieldAction::GoTo(*page as usize),
        FormAction::ShowHide { fields, hide } => FieldAction::ShowHide { fields: fields.clone(), hide: *hide },
        FormAction::Submit { url } => FieldAction::Submit(url.clone()),
        FormAction::Other { description } => FieldAction::Other(description.clone()),
    }
}

/// The Options-tab `/Ff` bits (upstream `OPTION_FLAGS`).
const OPTION_FLAGS: [u32; 10] =
    [ff::DO_NOT_SCROLL, ff::RICH_TEXT, ff::PASSWORD, ff::FILE_SELECT, ff::DO_NOT_SPELL_CHECK, ff::COMB, ff::SORT, ff::EDIT, ff::MULTI_SELECT, ff::COMMIT_ON_SEL_CHANGE];

fn draft_of(d: &pdfcraft_engine::Document, f: &FormField, widget: usize) -> FormFieldDraft {
    let r = f.widgets.get(widget).map(|w| w.rect).unwrap_or_default();
    FormFieldDraft {
        field: f.name.clone(),
        kind: f.kind.into(),
        widget: to_u32(widget),
        name: f.name.clone(),
        tooltip: f.tooltip.clone().unwrap_or_default(),
        caption: f.widgets.get(widget).and_then(|w| w.caption.clone()).unwrap_or_default(),
        read_only: f.read_only(),
        required: f.has(ff::REQUIRED),
        multiline: f.has(ff::MULTILINE),
        limit: f.max_len.is_some(),
        max_len: f.max_len.map_or(0, to_u32),
        options: f.options.iter().map(|(_, s)| s.clone()).collect(),
        flags: f.flags,
        locked: f.locked(),
        quadding: f.quadding,
        default_value: f.default.first().cloned().unwrap_or_default(),
        on_state: f.widgets.get(widget).and_then(|w| w.on_state.clone()).unwrap_or_default(),
        export_value: f.export_of(widget).unwrap_or_default().to_string(),
        font_size: da_size(&f.da),
        position: vec![r[0], r[1], r[2] - r[0], r[3] - r[1]],
        rotation: f.widgets.get(widget).map_or(0, |w| w.rotation),
        look: d.field_look(&f.name).map(look),
        check_style: d.field_check_style(&f.name).map(check_style),
        format: format(&f.actions.format),
        validate: validate(&f.actions.validate),
        calculate: calculate(&f.actions.calculate),
        others: d.form.iter().filter(|x| x.name != f.name).map(|x| x.name.clone()).collect(),
        actions: d
            .field_actions(&f.name)
            .into_iter()
            .map(|(t, a)| FormActionEntry { trigger: trigger(t), description: a.describe(), action: action(&a) })
            .collect(),
        chained: d.field_action_chains(&f.name).into_iter().map(|(t, n)| FormActionChain { trigger: trigger(t), more: to_u32(n) }).collect(),
    }
}

/// The properties that changed between `o` and `e` (upstream `FieldDraft::props`).
fn draft_props(o: &FormFieldDraft, e: &FormFieldDraft) -> Option<FieldProps> {
    let ch = |a: bool, b: bool| (a != b).then_some(a);
    let widget = e.widget as usize;
    let pos = |p: &[f64]| -> [f64; 4] { [p.first().copied().unwrap_or(0.0), p.get(1).copied().unwrap_or(0.0), p.get(2).copied().unwrap_or(0.0), p.get(3).copied().unwrap_or(0.0)] };
    let (op, ep) = (pos(&o.position), pos(&e.position));
    let p = FieldProps {
        name: (e.name.trim() != o.name).then(|| e.name.trim().to_string()),
        tooltip: (e.tooltip != o.tooltip).then(|| e.tooltip.clone()),
        caption: (e.caption != o.caption).then(|| (widget, e.caption.clone())),
        read_only: ch(e.read_only, o.read_only),
        required: ch(e.required, o.required),
        multiline: ch(e.multiline, o.multiline),
        max_len: ((e.limit, e.max_len) != (o.limit, o.max_len)).then_some((e.limit && e.max_len > 0).then_some(e.max_len as usize)),
        options: (e.options != o.options).then(|| e.options.clone()),
        export_value: (e.export_value != o.export_value).then(|| (widget, e.export_value.clone())),
        font_size: ((e.font_size - o.font_size).abs() > 1e-6).then_some(e.font_size),
        rect: (ep != op).then(|| {
            let [x, y, w, h] = ep;
            (widget, [x, y, x + w.max(4.0), y + h.max(4.0)])
        }),
        rotation: (e.rotation != o.rotation).then_some((widget, e.rotation)),
        look: (e.look != o.look).then_some(e.look).flatten().map(engine_look),
        appearance: None,
        check_style: (e.check_style != o.check_style).then_some(e.check_style).flatten().map(engine_check_style),
        format: (e.format != o.format).then(|| engine_format(&e.format)),
        validate: (e.validate != o.validate).then(|| engine_validate(&e.validate)),
        calculate: (e.calculate != o.calculate).then(|| engine_calculate(&e.calculate)),
        flags: OPTION_FLAGS.iter().filter(|b| (e.flags ^ o.flags) & **b != 0).map(|b| (*b, e.flags & b != 0)).collect(),
        quadding: (e.quadding != o.quadding).then_some(e.quadding),
        locked: ch(e.locked, o.locked),
        actions: (e.actions != o.actions).then(|| e.actions.iter().map(|a| (engine_trigger(a.trigger), engine_action(&a.action))).collect()),
        default_value: (e.default_value != o.default_value).then(|| (!e.default_value.is_empty()).then(|| e.default_value.clone())),
    };
    (p != FieldProps::default()).then_some(p)
}

fn change_from<T: Clone + PartialEq>(mut values: impl Iterator<Item = T>) -> Option<(T, bool)> {
    let value = values.next()?;
    let mixed = values.any(|other| other != value);
    Some((value, mixed))
}

fn bulk_draft(d: &pdfcraft_engine::Document, names: Vec<String>) -> Result<FormBulkDraft, BridgeError> {
    const MISSING: &str = "The selected fields could not be found. Select them again.";
    let fields = names.iter().map(|name| d.form.iter().find(|f| &f.name == name)).collect::<Option<Vec<_>>>().ok_or_else(|| invalid(MISSING))?;
    let looks = names
        .iter()
        .map(|name| d.field_look(name))
        .collect::<Option<Vec<_>>>()
        .ok_or_else(|| invalid("A selected field has no widget on any page, so the fields can't be edited together."))?;
    if fields.len() < 2 {
        return Err(invalid(MISSING));
    }
    let missing = || invalid(MISSING);
    let text_fields = fields.iter().all(|f| f.kind == FormFieldKind::Text);
    let choice_fields = fields.iter().all(|f| matches!(f.kind, FormFieldKind::Combo | FormFieldKind::List));
    let check_fields = fields.iter().all(|f| matches!(f.kind, FormFieldKind::CheckBox | FormFieldKind::Radio));
    let text_appearance = fields.iter().all(|f| matches!(f.kind, FormFieldKind::Text | FormFieldKind::Combo | FormFieldKind::List | FormFieldKind::PushButton));
    let mut defs: Vec<(u32, &str, bool)> = Vec::new();
    if text_fields {
        defs.extend([
            (ff::DO_NOT_SCROLL, "Scroll long text", true),
            (ff::DO_NOT_SPELL_CHECK, "Check spelling", true),
            (ff::PASSWORD, "Password", false),
            (ff::COMB, "Comb of characters", false),
            (ff::FILE_SELECT, "Field is used for file selection", false),
        ]);
    } else if choice_fields {
        defs.extend([(ff::SORT, "Sort items", false), (ff::COMMIT_ON_SEL_CHANGE, "Commit selected value immediately", false)]);
        if fields.iter().all(|f| f.kind == FormFieldKind::Combo) {
            defs.push((ff::EDIT, "Allow user to enter custom text", false));
        } else if fields.iter().all(|f| f.kind == FormFieldKind::List) {
            defs.push((ff::MULTI_SELECT, "Multiple selection", false));
        }
    }
    let mut flags = Vec::new();
    for (bit, label, inverted) in defs {
        let (value, mixed) = change_from(fields.iter().map(|f| f.has(bit) != inverted)).ok_or_else(missing)?;
        flags.push(FormBulkFlag { bit, label: label.into(), inverted, change: FormChangeBool { value, mixed, apply: false } });
    }
    let (font_value, mut font_mixed) = change_from(looks.iter().map(|l| l.font)).ok_or_else(missing)?;
    let resource = da_font(&fields.first().ok_or_else(missing)?.da).to_owned();
    font_mixed |= fields.iter().any(|f| da_font(&f.da) != resource);
    let font_label = if font_mixed {
        "Mixed".to_string()
    } else if ["Helv", "Helvetica", "TiRo", "Times-Roman", "Cour", "Courier"].contains(&resource.as_str()) {
        font_value.label().to_string()
    } else {
        "Custom font".to_string()
    };
    let text_c = |it: Vec<String>| change_from(it.into_iter()).map(|(value, mixed)| FormChangeText { value, mixed, apply: false });
    let bool_c = |it: Vec<bool>| change_from(it.into_iter()).map(|(value, mixed)| FormChangeBool { value, mixed, apply: false });
    let num_c = |it: Vec<f64>| change_from(it.into_iter()).map(|(value, mixed)| FormChangeNumber { value, mixed, apply: false });
    let opt_c = |it: Vec<Option<[f64; 3]>>| change_from(it.into_iter()).map(|(value, mixed)| FormChangeOptionalColor { value: value.map(color), mixed, apply: false });
    let (text, text_mixed) = change_from(looks.iter().map(|l| l.text)).ok_or_else(missing)?;
    let (style, style_mixed) = change_from(looks.iter().map(|l| l.style)).ok_or_else(missing)?;
    let (cs, cs_mixed) = change_from(fields.iter().map(|f| d.field_check_style(&f.name).unwrap_or(CheckStyle::Check))).ok_or_else(missing)?;
    Ok(FormBulkDraft {
        tooltip: text_c(fields.iter().map(|f| f.tooltip.clone().unwrap_or_default()).collect()).ok_or_else(missing)?,
        read_only: bool_c(fields.iter().map(|f| f.read_only()).collect()).ok_or_else(missing)?,
        required: bool_c(fields.iter().map(|f| f.has(ff::REQUIRED)).collect()).ok_or_else(missing)?,
        locked: bool_c(fields.iter().map(|f| f.locked()).collect()).ok_or_else(missing)?,
        font_size: num_c(fields.iter().map(|f| da_size(&f.da)).collect()).ok_or_else(missing)?,
        font: FormChangeFont { value: font(font_value), mixed: font_mixed, apply: false },
        font_label,
        text: FormChangeColor { value: color(text), mixed: text_mixed, apply: false },
        border: opt_c(looks.iter().map(|l| l.border).collect()).ok_or_else(missing)?,
        fill: opt_c(looks.iter().map(|l| l.fill).collect()).ok_or_else(missing)?,
        width: num_c(looks.iter().map(|l| l.width).collect()).ok_or_else(missing)?,
        style: FormChangeBorderStyle { value: border_style(style), mixed: style_mixed, apply: false },
        align: num_c(fields.iter().map(|f| f.quadding as f64).collect()).ok_or_else(missing)?,
        multiline: bool_c(fields.iter().map(|f| f.has(ff::MULTILINE)).collect()).ok_or_else(missing)?,
        max_length: num_c(fields.iter().map(|f| f.max_len.unwrap_or(0) as f64).collect()).ok_or_else(missing)?,
        check_style: FormChangeCheckStyle { value: check_style(cs), mixed: cs_mixed, apply: false },
        flags,
        names,
        text_fields,
        choice_fields,
        check_fields,
        text_appearance,
    })
}

fn bulk_edits(d: &pdfcraft_engine::Document, b: &FormBulkDraft) -> Result<Vec<Edit>, BridgeError> {
    let mut edits = Vec::new();
    for name in &b.names {
        let f = d.form.iter().find(|f| &f.name == name).ok_or_else(|| invalid(format!("The field {name} no longer exists.")))?;
        let patch = FieldLookPatch {
            border: b.border.apply.then_some(b.border.value.map(rgb)),
            fill: b.fill.apply.then_some(b.fill.value.map(rgb)),
            width: b.width.apply.then_some(b.width.value),
            style: b.style.apply.then_some(engine_border_style(b.style.value)),
            text: (b.text_appearance && b.text.apply).then_some(rgb(b.text.value)),
            font: (b.text_appearance && b.font.apply).then_some(engine_font(b.font.value)),
        };
        let changed_bool = |c: &FormChangeBool, current: bool| (c.apply && c.value != current).then_some(c.value);
        let max_len = b.max_length.value.max(0.0).round() as usize;
        let align = b.align.value.round() as i64;
        let current_style = d.field_check_style(name).unwrap_or(CheckStyle::Check);
        let new_style = engine_check_style(b.check_style.value);
        let props = FieldProps {
            tooltip: (b.tooltip.apply && b.tooltip.value != f.tooltip.clone().unwrap_or_default()).then(|| b.tooltip.value.clone()),
            read_only: changed_bool(&b.read_only, f.read_only()),
            required: changed_bool(&b.required, f.has(ff::REQUIRED)),
            locked: changed_bool(&b.locked, f.locked()),
            appearance: (patch != FieldLookPatch::default()).then_some(patch),
            font_size: (b.text_appearance && b.font_size.apply).then_some(b.font_size.value),
            multiline: if b.text_fields { changed_bool(&b.multiline, f.has(ff::MULTILINE)) } else { None },
            max_len: (b.text_fields && b.max_length.apply && max_len != f.max_len.unwrap_or(0)).then_some((max_len > 0).then_some(max_len)),
            quadding: ((b.text_fields || b.choice_fields) && b.align.apply && align != f.quadding).then_some(align),
            check_style: (b.check_fields && b.check_style.apply && new_style != current_style).then_some(new_style),
            flags: b
                .flags
                .iter()
                .filter_map(|flag| changed_bool(&flag.change, f.has(flag.bit) != flag.inverted).map(|v| (flag.bit, v != flag.inverted)))
                .collect(),
            ..Default::default()
        };
        if props != FieldProps::default() {
            edits.push(Edit::SetFieldProps { name: name.clone(), props: Box::new(props) });
        }
    }
    Ok(edits)
}

// Calculation order (upstream `calc_order_ui`: rows, links, loops, trace).

fn tone(issues: &[CalculationIssue]) -> FormCalcTone {
    if issues.iter().any(|i| matches!(i, CalculationIssue::MissingField { .. })) {
        FormCalcTone::Missing
    } else if issues.iter().any(|i| matches!(i, CalculationIssue::Cycle { .. })) {
        FormCalcTone::Loop
    } else if issues.iter().any(|i| matches!(i, CalculationIssue::RunsTooEarly { .. })) {
        FormCalcTone::Late
    } else {
        FormCalcTone::Ok
    }
}

fn one_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(200).collect()
}

fn explained(issues: &[CalculationIssue]) -> String {
    issues
        .iter()
        .map(|i| match i {
            CalculationIssue::MissingField { field } => format!("Reads {field}, which the form doesn't have, so it gets no value there."),
            CalculationIssue::RunsTooEarly { field } => format!("Reads {field}, which calculates later, so it shows an old value."),
            CalculationIssue::Cycle { fields } => {
                format!("Reads {}, which read it back. No order can fix a loop: change one of the formulas.", fields.join(", "))
            }
            CalculationIssue::NotInOrder => "Missing from the calculation order saved in the PDF: other PDF viewers may not calculate it.".to_owned(),
            CalculationIssue::BuiltNames => {
                "Its script also reads fields whose names it builds as it runs, so those reads can't be checked.".to_owned()
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn calc_rows(calculated: &[CalculatedField], form: &[FormField]) -> Vec<FormCalcRow> {
    let by_obj: HashMap<_, &FormField> = form.iter().map(|f| (f.obj, f)).collect();
    calculated
        .iter()
        .map(|c| {
            let field = by_obj.get(&c.obj);
            let value = match field {
                Some(f) if f.kind == FormFieldKind::Text => f.value.first().map(|v| form_scripts::format_value(&f.actions.format, v)).unwrap_or_default(),
                Some(f) => f.display_value(),
                None => String::new(),
            };
            let (formula, script) = match field.map(|f| (&f.actions.calculate, f.actions.scripts.calculate.as_deref())) {
                Some((Calculate::Simple { op, fields }, _)) => {
                    let op = match op {
                        CalcOp::Sum => "sum",
                        CalcOp::Product => "product",
                        CalcOp::Average => "average",
                        CalcOp::Minimum => "min",
                        CalcOp::Maximum => "max",
                    };
                    (format!("= {op}({})", fields.join(", ")), false)
                }
                Some((Calculate::Notation(n), _)) => (format!("= {}", one_line(n)), false),
                Some((Calculate::None, Some(js))) => (js.lines().map(str::trim).find(|l| !l.is_empty()).map(one_line).unwrap_or_default(), true),
                _ => (String::new(), false),
            };
            FormCalcRow {
                name: c.name.clone(),
                object: object_id(c.obj.num, c.obj.generation),
                listed: c.listed,
                value: one_line(&value),
                formula,
                script,
                tone: tone(&c.issues),
                built_names: c.issues.contains(&CalculationIssue::BuiltNames),
                explained: explained(&c.issues),
            }
        })
        .collect()
}

const MAX_LINKS: usize = 20_000;

fn calc_links(calculated: &[CalculatedField], mut names: Vec<&str>) -> Vec<FormCalcLink> {
    names.sort_unstable();
    names.dedup();
    let mut out = Vec::new();
    for c in calculated {
        let mut seen = HashSet::new();
        for read in &c.reads {
            let prefix = format!("{read}.");
            let exact = names.partition_point(|n| *n < read.as_str());
            let under = names.partition_point(|n| *n < prefix.as_str());
            let same = names.get(exact..).unwrap_or_default().iter().take_while(|n| **n == read.as_str());
            let below = names.get(under..).unwrap_or_default().iter().take_while(|n| n.starts_with(&prefix));
            for &from in same.chain(below) {
                if out.len() >= MAX_LINKS {
                    return out;
                }
                if !seen.insert(from) {
                    continue;
                }
                let tone = if c.issues.iter().any(|i| matches!(i, CalculationIssue::Cycle { fields } if fields.iter().any(|x| x == from))) {
                    FormCalcTone::Loop
                } else if c.issues.iter().any(|i| matches!(i, CalculationIssue::RunsTooEarly { field } if field == from)) {
                    FormCalcTone::Late
                } else {
                    FormCalcTone::Ok
                };
                out.push(FormCalcLink { from: from.to_owned(), to: c.name.clone(), reader: object_id(c.obj.num, c.obj.generation), tone });
            }
        }
    }
    out
}

fn calc_loops(calculated: &[CalculatedField]) -> Vec<Vec<String>> {
    let index: HashMap<&str, usize> = calculated.iter().enumerate().map(|(k, f)| (f.name.as_str(), k)).collect();
    let mut first: Vec<usize> = (0..calculated.len()).collect();
    let root = |first: &[usize], mut k: usize| {
        for _ in 0..first.len() {
            match first.get(k) {
                Some(&p) if p != k => k = p,
                _ => break,
            }
        }
        k
    };
    for (k, f) in calculated.iter().enumerate() {
        for issue in &f.issues {
            if let CalculationIssue::Cycle { fields } = issue {
                for j in fields.iter().filter_map(|x| index.get(x.as_str()).copied()) {
                    let (a, b) = (root(&first, k), root(&first, j));
                    if let Some(p) = first.get_mut(a.max(b)) {
                        *p = a.min(b);
                    }
                }
            }
        }
    }
    let mut groups: Vec<(usize, Vec<String>)> = Vec::new();
    for (k, f) in calculated.iter().enumerate().filter(|(_, f)| f.issues.iter().any(|i| matches!(i, CalculationIssue::Cycle { .. }))) {
        let r = root(&first, k);
        match groups.iter_mut().find(|(g, _)| *g == r) {
            Some((_, names)) => names.push(f.name.clone()),
            None => groups.push((r, vec![f.name.clone()])),
        }
    }
    groups.into_iter().map(|(_, names)| names).collect()
}

/// Names in a sentence: "a, b and c", cut with "…" after six.
fn sentence(list: &[&str]) -> String {
    match list {
        [] => String::new(),
        [one] => (*one).to_owned(),
        _ if list.len() > 6 => format!("{}, …", list.iter().take(6).copied().collect::<Vec<_>>().join(", ")),
        [rest @ .., last] => format!("{} and {last}", rest.join(", ")),
    }
}

fn calc_trace(links: &[FormCalcLink], name: &str, obj: Option<u64>, calculated: &[CalculatedField]) -> String {
    let is = |n: &str, o: u64| n == name && obj.is_none_or(|x| x == o);
    let mut reads: Vec<&str> = Vec::new();
    let mut read_by: Vec<&str> = Vec::new();
    for l in links {
        if is(&l.to, l.reader) && !reads.contains(&l.from.as_str()) {
            reads.push(&l.from);
        }
        if l.from == name && !read_by.contains(&l.to.as_str()) {
            read_by.push(&l.to);
        }
    }
    let (mut missing, mut said): (Vec<&str>, HashSet<&str>) = (Vec::new(), HashSet::new());
    let mut built = false;
    for issue in calculated.iter().filter(|c| is(&c.name, object_id(c.obj.num, c.obj.generation))).flat_map(|c| &c.issues) {
        match issue {
            CalculationIssue::MissingField { field } if said.insert(field) => missing.push(field),
            CalculationIssue::BuiltNames => built = true,
            _ => {}
        }
    }
    reads.extend(&missing);
    let mut parts = vec![if !reads.is_empty() {
        format!("{name} reads {}", sentence(&reads))
    } else if built {
        format!("{name} reads fields named as it runs")
    } else {
        format!("{name} reads no other field")
    }];
    if !missing.is_empty() {
        parts.push(format!("{} {} missing", sentence(&missing), if missing.len() == 1 { "is" } else { "are" }));
    }
    if built && !reads.is_empty() {
        parts.push("Some names are built as it runs".to_owned());
    }
    parts.push(if read_by.is_empty() {
        "No field reads it".to_owned()
    } else {
        format!("{} {} it", sentence(&read_by), if read_by.len() == 1 { "reads" } else { "read" })
    });
    parts.join(" · ")
}

fn table_of(d: &FormTableDraft) -> field_table::FieldTable {
    let r = |i: usize| d.rect.get(i).copied().unwrap_or(0.0);
    field_table::FieldTable {
        rect: [r(0), r(1), r(2), r(3)],
        rows: d.rows as usize,
        columns: d.columns.iter().map(|c| field_table::TableColumn { pattern: c.pattern.clone(), width: c.width }).collect(),
        row_gap: d.row_gap,
        column_gap: d.column_gap,
        first_row: d.first_row as usize,
    }
}

fn table_draft(page: u32, t: &field_table::FieldTable, base: String) -> FormTableDraft {
    FormTableDraft {
        page,
        rect: t.rect.to_vec(),
        rows: to_u32(t.rows),
        columns: t.columns.iter().map(|c| FormTableColumn { pattern: c.pattern.clone(), width: c.width }).collect(),
        row_gap: t.row_gap,
        column_gap: t.column_gap,
        first_row: to_u32(t.first_row),
        base,
    }
}

// ───────────────────────────────────────────────────────────────────────────── free functions

/// A field tool's size for a single click, in points.
#[uniffi::export]
pub fn form_tool_default_size(tool: FormFieldTool) -> FormSize {
    let (width, height) = tool.default_size();
    FormSize { width, height }
}

/// The Format tab's "Example: …" text (empty for None).
#[uniffi::export]
pub fn form_format_example(format: FormFormat) -> String {
    let f = engine_format(&format);
    let sample = match &f {
        Format::Number { .. } | Format::Percent { .. } => "-1234.5",
        Format::Date(_) => "10/1/2026",
        Format::Time(_) => "14:05",
        Format::Special(2) => "5551234567",
        Format::Special(_) => "123456789",
        _ => "",
    };
    if sample.is_empty() || f == Format::None { String::new() } else { form_scripts::format_value(&f, sample) }
}

/// The Format tab's date presets (Acrobat's, then four common ones).
#[uniffi::export]
pub fn form_date_presets() -> Vec<String> {
    DATE_PRESETS.iter().copied().chain(["m/d/yyyy", "mm/dd/yyyy", "yyyy-mm-dd", "dd/mm/yyyy"]).map(str::to_owned).collect()
}

#[uniffi::export]
pub fn form_time_presets() -> Vec<String> {
    TIME_PRESETS.iter().map(|s| (*s).to_owned()).collect()
}

/// The Actions tab's action from its "Select Action" choice (0–7) and text.
#[uniffi::export]
pub fn form_action_from_choice(kind: u32, text: String) -> Result<FormAction, BridgeError> {
    let t = text.trim();
    let names = || t.split(',').map(str::trim).filter(|s| !s.is_empty()).map(str::to_string).collect::<Vec<_>>();
    Ok(match kind {
        0 => FormAction::JavaScript { script: text.clone() },
        1 if !t.is_empty() => FormAction::Uri { url: t.to_string() },
        2 => FormAction::Reset { fields: names() },
        3 => FormAction::Named { name: if t.is_empty() { "Print".into() } else { t.to_string() } },
        4 => {
            let page = t.parse::<u32>().ok().filter(|p| *p >= 1).ok_or_else(|| invalid("Enter a page number"))?;
            FormAction::GoTo { page: page - 1 }
        }
        5 if !t.is_empty() => FormAction::ShowHide { fields: names(), hide: false },
        6 if !t.is_empty() => FormAction::ShowHide { fields: names(), hide: true },
        7 if !t.is_empty() => FormAction::Submit { url: t.to_string() },
        1 | 7 => return Err(invalid("Enter a URL")),
        _ => return Err(invalid("Enter the field names")),
    })
}

#[uniffi::export]
pub fn form_action_describe(action: FormAction) -> String {
    engine_action(&action).describe()
}

/// The text a date format makes of a date.
#[uniffi::export]
pub fn form_format_date(date: FormDate, format: String) -> String {
    form_scripts::format_date(DateTime { y: date.year, m: date.month, d: date.day, hh: 0, mm: 0, ss: 0 }, &format)
}

/// The date `text` names in `format`, when it names one.
#[uniffi::export]
pub fn form_parse_date(text: String, format: String) -> Option<FormDate> {
    form_scripts::parse_date(&text, &format).map(|d| FormDate { year: d.y, month: d.m, day: d.d })
}

/// The table made `columns` wide; new columns are named after the draft's base.
#[uniffi::export]
pub fn form_table_set_columns(draft: FormTableDraft, columns: u32) -> FormTableDraft {
    let mut t = table_of(&draft);
    t.set_columns(columns as usize, &draft.base);
    table_draft(draft.page, &t, draft.base)
}

/// Forms ▸ Merge data files into spreadsheet: the field values of each file as CSV rows, written
/// to `output`. Returns how many files were merged.
#[uniffi::export]
pub fn form_merge_data_files(paths: Vec<String>, output: String) -> Result<u32, BridgeError> {
    let mut files = Vec::with_capacity(paths.len());
    for p in &paths {
        let name = std::path::Path::new(p).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| p.clone());
        let bytes = std::fs::read(p).map_err(|e| BridgeError::Io { message: format!("Couldn't read {name}: {e}") })?;
        files.push((name, bytes));
    }
    let csv = pdfcraft_engine::merge_data_files(&files).map_err(|message| BridgeError::Edit { message })?;
    std::fs::write(&output, csv.as_bytes()).map_err(|e| BridgeError::Io { message: format!("Couldn't write {output}: {e}") })?;
    Ok(to_u32(files.len()))
}

// ───────────────────────────────────────────────────────────────────────────── engine calls

impl Engine {
    fn form_apply(&self, document: u64, edit: Edit) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.apply(doc(document), edit)?;
        self.summary_of(document)
    }
}

#[uniffi::export]
impl Engine {
    /// Every terminal field of the form, with its widgets.
    pub fn form_fields(&self, document: u64) -> Result<Vec<FormFieldInfo>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(d.form.iter().map(|f| field_info(d, f)).collect())
    }

    pub fn form_permissions(&self, document: u64) -> Result<FormPermissions, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(FormPermissions { editable: d.editable(), can_fill: d.allows_form_filling(), can_modify: d.allows_modification() })
    }

    /// The Fields panel: fields by page, in tab order.
    pub fn form_panel(&self, document: u64) -> Result<Vec<FormPanelGroup>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let mut by_name: HashMap<&str, &FormField> = HashMap::with_capacity(d.form.len());
        for f in d.form.iter() {
            by_name.entry(f.name.as_str()).or_insert(f);
        }
        let rank = |name: &str| by_name.get(name).and_then(|f| f.widgets.iter().map(|w| w.tab).min()).unwrap_or(usize::MAX);
        let mut ordered: Vec<&pdfcraft_render::Field> = d.info.fields.iter().collect();
        ordered.sort_by_cached_key(|f| (f.page, rank(&f.name)));
        let mut groups: Vec<FormPanelGroup> = Vec::new();
        for f in ordered {
            let field = by_name.get(f.name.as_str());
            let widget = field.and_then(|field| field.widgets.iter().position(|w| w.page == f.page));
            let kind_name = format!("{:?}", f.kind);
            let mut tip = format!("{kind_name} field");
            if let Some(tt) = &f.tooltip {
                tip.push_str(&format!(" — {tt}"));
            }
            if f.has_actions {
                tip.push_str("\nHas JavaScript actions (run in M6)");
            }
            let page = f.page.filter(|p| *p < d.info.pages.len());
            let flash = match (page.and_then(|p| d.info.pages.get(p)), f.rect) {
                (Some(info), Some(r)) => Some(view_rect(info, r.map(f64::from))),
                _ => None,
            };
            let row = FormPanelRow {
                name: f.name.clone(),
                kind_name,
                kind: field.map(|x| x.kind.into()),
                value: f.value.clone(),
                tip,
                page: page.map(to_u32),
                widget: widget.map(to_u32),
                flash,
            };
            let page = f.page.map(to_u32);
            match groups.last_mut() {
                Some(g) if g.page == page => g.rows.push(row),
                _ => groups.push(FormPanelGroup {
                    page,
                    page_label: f.page.and_then(|p| d.info.pages.get(p)).map(|i| i.label.clone()),
                    rows: vec![row],
                }),
            }
        }
        Ok(groups)
    }

    /// Fill in a field.
    pub fn form_set_value(&self, document: u64, name: String, value: FormValue) -> Result<DocumentSummary, BridgeError> {
        let value = match value {
            FormValue::Text { text } => FieldValue::Text(text),
            FormValue::Check { checked } => FieldValue::Check(checked),
            FormValue::Radio { state } => FieldValue::Radio(state),
            FormValue::Choice { values } => FieldValue::Choice(values),
        };
        self.form_apply(document, Edit::SetFieldValue { name, value })
    }

    /// Fill several fields as one step (Fill from My Card): one undo takes them all back.
    pub fn form_set_values(&self, document: u64, label: String, values: Vec<FormFill>) -> Result<DocumentSummary, BridgeError> {
        if values.is_empty() {
            return self.summary_of(document);
        }
        let edits = values
            .into_iter()
            .map(|f| {
                let value = match f.value {
                    FormValue::Text { text } => FieldValue::Text(text),
                    FormValue::Check { checked } => FieldValue::Check(checked),
                    FormValue::Radio { state } => FieldValue::Radio(state),
                    FormValue::Choice { values } => FieldValue::Choice(values),
                };
                Edit::SetFieldValue { name: f.name, value }
            })
            .collect();
        self.form_apply(document, Edit::Batch { label, edits })
    }

    /// Click a check box or radio button: a check box toggles; a radio button is selected, or
    /// turned off when it was selected and the group allows none. No edit when nothing changes.
    pub fn form_toggle(&self, document: u64, name: String, widget: u32) -> Result<DocumentSummary, BridgeError> {
        let edit = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let f = find(d, &name)?;
            let w = f.widgets.get(widget as usize).ok_or_else(|| invalid("That widget no longer exists"))?;
            match f.kind {
                FormFieldKind::CheckBox => Some(FieldValue::Check(f.value.is_empty())),
                FormFieldKind::Radio => {
                    let on = w.on_state.clone();
                    let value = if f.value.first() == on.as_ref() && !f.has(ff::NO_TOGGLE_TO_OFF) { None } else { on };
                    (value.as_ref() != f.value.first()).then_some(FieldValue::Radio(value))
                }
                _ => None,
            }
        };
        match edit {
            Some(value) => self.form_apply(document, Edit::SetFieldValue { name, value }),
            None => self.summary_of(document),
        }
    }

    /// Select radio button `widget` of group `name` (the arrows step through a group).
    pub fn form_select_radio(&self, document: u64, name: String, widget: u32) -> Result<DocumentSummary, BridgeError> {
        let state = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let f = find(d, &name)?;
            let w = f.widgets.get(widget as usize).ok_or_else(|| invalid("That widget no longer exists"))?;
            (w.on_state.as_ref() != f.value.first()).then(|| w.on_state.clone())
        };
        match state {
            Some(state) => self.form_apply(document, Edit::SetFieldValue { name, value: FieldValue::Radio(state) }),
            None => self.summary_of(document),
        }
    }

    /// Clear form: the named fields (every field when `None`) back to their defaults.
    pub fn form_reset(&self, document: u64, names: Option<Vec<String>>) -> Result<DocumentSummary, BridgeError> {
        self.form_apply(document, Edit::ResetForm { names })
    }

    /// Flatten form fields into the page content.
    pub fn form_flatten(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.form_apply(document, Edit::Flatten { comments: false, fields: true })
    }

    /// Tab order by rows, columns or document structure, on every page.
    pub fn form_set_tab_order(&self, document: u64, order: FormTabOrder) -> Result<DocumentSummary, BridgeError> {
        let pages = {
            let session = self.lock()?;
            session.get(doc(document)).ok_or(BridgeError::NoDocument)?.info.pages.len()
        };
        let order = match order {
            FormTabOrder::Row => TabOrder::Row,
            FormTabOrder::Column => TabOrder::Column,
            FormTabOrder::Structure => TabOrder::Structure,
        };
        self.form_apply(document, Edit::SetTabOrder { pages: (0..pages).collect(), order })
    }

    /// Fields panel arrows: move a field one place earlier or later in its page's tab order.
    pub fn form_move_in_tab_order(&self, document: u64, name: String, earlier: bool) -> Result<DocumentSummary, BridgeError> {
        self.form_apply(document, Edit::MoveInTabOrder { name, earlier })
    }

    /// Detect form fields from the pages' blanks, lines and boxes and add them, as one step.
    pub fn form_detect(&self, document: u64) -> Result<FormDetectResult, BridgeError> {
        let names = self.lock()?.auto_detect_fields(doc(document), &[])?;
        Ok(FormDetectResult { summary: self.summary_of(document)?, count: to_u32(names.len()) })
    }

    /// Import data: XFDF, FDF, XML, CSV or text.
    pub fn form_import_data(&self, document: u64, path: String) -> Result<DocumentSummary, BridgeError> {
        let bytes = std::fs::read(&path).map_err(|e| BridgeError::Io { message: format!("Couldn't read {path}: {e}") })?;
        let name = std::path::Path::new(&path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        self.form_apply(document, Edit::ImportData { name, bytes: Arc::new(bytes) })
    }

    /// Export form data; the format follows the file's extension (XFDF when unknown).
    pub fn form_export_data(&self, document: u64, path: String) -> Result<(), BridgeError> {
        let ext = std::path::Path::new(&path).extension().map(|e| e.to_string_lossy().into_owned()).unwrap_or_default();
        let format = pdfcraft_engine::DataFormat::from_extension(&ext).unwrap_or(pdfcraft_engine::DataFormat::Xfdf);
        let bytes = self.lock()?.export_data(doc(document), format, false, true)?;
        std::fs::write(&path, bytes).map_err(|e| BridgeError::Io { message: format!("Couldn't write {path}: {e}") })
    }

    /// Whether the document is an XFA form (Export data offers XML first).
    pub fn form_is_xfa(&self, document: u64) -> Result<bool, BridgeError> {
        let session = self.lock()?;
        Ok(session.get(doc(document)).ok_or(BridgeError::NoDocument)?.info.xfa.is_some())
    }

    /// Prepare a form: add a field with a field tool. `rect` is the dragged area in view space;
    /// with `click`, the tool's default size goes with its top-left corner at `rect`'s origin.
    /// `join` is the selected field (a radio button joins its group).
    pub fn form_add_field(
        &self,
        document: u64,
        page: u32,
        rect: FormViewRect,
        click: bool,
        tool: FormFieldTool,
        join: Option<String>,
    ) -> Result<FormAddResult, BridgeError> {
        let (edit, before, group) = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let info = page_info(d, page)?;
            let user = if click {
                let at = info.view_to_user(rect.x as f32, rect.y as f32).map(f64::from);
                let (w, h) = tool.default_size();
                [at[0], at[1] - h, at[0] + w, at[1]]
            } else {
                user_rect(info, &rect)?
            };
            let join = join.as_deref().and_then(|n| d.form.iter().find(|f| f.name == n));
            let kind = tool.new_field(join);
            let group = match &kind {
                NewField::Radio { group: Some(g), .. } => Some(g.clone()),
                _ => None,
            };
            (Edit::AddField { page: page as usize, rect: user, kind, name: None }, d.form.len(), group)
        };
        self.lock()?.apply(doc(document), edit)?;
        let added = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            if d.form.len() > before {
                d.form.last().map(|f| FormWidgetKey { name: f.name.clone(), widget: 0 })
            } else {
                group.and_then(|g| d.form.iter().find(|f| f.name == g)).map(|f| FormWidgetKey { name: f.name.clone(), widget: to_u32(f.widgets.len().saturating_sub(1)) })
            }
        };
        Ok(FormAddResult { summary: self.summary_of(document)?, added })
    }

    /// Move or resize widget `widget` of `name` to `rect` (view space).
    pub fn form_set_widget_rect(&self, document: u64, name: String, widget: u32, rect: FormViewRect) -> Result<DocumentSummary, BridgeError> {
        let user = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let f = find(d, &name)?;
            let page = f.widgets.get(widget as usize).and_then(|w| w.page).ok_or_else(|| invalid("The field is on no page"))?;
            user_rect(page_info(d, to_u32(page))?, &rect)?
        };
        self.form_apply(document, Edit::SetFieldProps { name, props: rect_props(widget as usize, user) })
    }

    /// The arrow keys: move a widget by (`dx`, `dy`) points of the displayed page (y down).
    pub fn form_nudge(&self, document: u64, name: String, widget: u32, dx: f64, dy: f64) -> Result<DocumentSummary, BridgeError> {
        let rect = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let w = find(d, &name)?.widgets.get(widget as usize).ok_or_else(|| invalid("That widget no longer exists"))?;
            let page = w.page.ok_or_else(|| invalid("The field is on no page"))?;
            let o = d.object_move_offset(page, [dx, dy]).map_err(invalid)?;
            let r = w.rect;
            [r[0] + o[0], r[1] + o[1], r[2] + o[0], r[3] + o[1]]
        };
        self.form_apply(document, Edit::SetFieldProps { name, props: rect_props(widget as usize, rect) })
    }

    /// Delete the selected widgets, as one step ("Delete {n} fields"). A field's last widget
    /// takes the field with it.
    pub fn form_delete_widgets(&self, document: u64, widgets: Vec<FormWidgetKey>) -> Result<DocumentSummary, BridgeError> {
        let mut picked: Vec<(String, usize)> = Vec::new();
        for k in widgets {
            let key = (k.name, k.widget as usize);
            if !picked.contains(&key) {
                picked.push(key);
            }
        }
        picked.sort_by_key(|w| std::cmp::Reverse(w.1));
        let edit = match picked.len() {
            0 => return self.summary_of(document),
            1 => {
                let Some((name, widget)) = picked.pop() else { return self.summary_of(document) };
                Edit::DeleteWidget { name, widget }
            }
            n => Edit::Batch { label: format!("Delete {n} fields"), edits: picked.into_iter().map(|(name, widget)| Edit::DeleteWidget { name, widget }).collect() },
        };
        self.form_apply(document, edit)
    }

    /// Align, Distribute and Set Fields to Same Size (the anchor stays put).
    pub fn form_arrange(&self, document: u64, anchor: FormWidgetKey, others: Vec<FormWidgetKey>, op: FormArrange) -> Result<DocumentSummary, BridgeError> {
        let edit = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let others: Vec<(String, usize)> = others.into_iter().map(|k| (k.name, k.widget as usize)).collect();
            arrange(&d.form, &(anchor.name, anchor.widget as usize), &others, op)
        };
        match edit {
            Some(edit) => self.form_apply(document, edit),
            None => self.summary_of(document),
        }
    }

    /// Duplicate a field onto pages (0-based): the same field, sharing its value.
    pub fn form_duplicate_field(&self, document: u64, name: String, pages: Vec<u32>) -> Result<DocumentSummary, BridgeError> {
        self.form_apply(document, Edit::DuplicateField { name, pages: pages.into_iter().map(|p| p as usize).collect() })
    }

    /// An image field (or any button): show this picture file.
    pub fn form_set_field_image(&self, document: u64, name: String, path: String) -> Result<DocumentSummary, BridgeError> {
        let bytes = std::fs::read(&path).map_err(|e| BridgeError::Io { message: format!("Couldn't read {path}: {e}") })?;
        self.form_apply(document, Edit::SetFieldImage { name, image: Arc::new(bytes) })
    }

    /// Click a push button: the document changes it makes are made here; the rest is the app's.
    pub fn form_press_button(&self, document: u64, name: String) -> Result<FormButtonOutcome, BridgeError> {
        let (action, all) = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let f = find(d, &name)?;
            (f.button.clone(), d.form.iter().map(|f| f.name.clone()).collect::<Vec<_>>())
        };
        let listed = |fields: &[String], n: &String| fields.iter().any(|f| n == f || n.starts_with(&format!("{f}.")));
        Ok(match action {
            None => FormButtonOutcome::NoAction,
            Some(ButtonAction::Reset { fields, exclude }) => {
                let names = match (fields.is_empty(), exclude) {
                    (true, _) => None,
                    (false, false) => Some(all.iter().filter(|n| listed(&fields, n)).cloned().collect()),
                    (false, true) => Some(all.iter().filter(|n| !listed(&fields, n)).cloned().collect()),
                };
                FormButtonOutcome::Changed { summary: self.form_apply(document, Edit::ResetForm { names })? }
            }
            Some(ButtonAction::ShowHide { fields, hide }) => {
                let changes: Vec<FieldChange> = all
                    .iter()
                    .filter(|n| listed(&fields, n))
                    .map(|name| FieldChange { name: name.clone(), value: None, read_only: None, required: None, display: Some(if hide { 1 } else { 0 }) })
                    .collect();
                if changes.is_empty() {
                    FormButtonOutcome::NoAction
                } else {
                    let label = if hide { "Hide a field" } else { "Show a field" };
                    let edit = Edit::Batch { label: label.into(), edits: vec![Edit::ApplyScriptChanges { changes }] };
                    FormButtonOutcome::Changed { summary: self.form_apply(document, edit)? }
                }
            }
            Some(ButtonAction::SetLayers { changes, preserve_rb }) => {
                use form_scripts::LayerOp as Op;
                let changes: Vec<(pdfcraft_render::LayerOp, (u32, u16))> = changes
                    .into_iter()
                    .map(|(op, ocg)| {
                        let op = match op {
                            Op::On => pdfcraft_render::LayerOp::On,
                            Op::Off => pdfcraft_render::LayerOp::Off,
                            Op::Toggle => pdfcraft_render::LayerOp::Toggle,
                        };
                        (op, ocg)
                    })
                    .collect();
                if self.lock()?.set_layer_state(doc(document), &changes, preserve_rb) { FormButtonOutcome::LayersChanged } else { FormButtonOutcome::NoAction }
            }
            Some(ButtonAction::Named(n)) => FormButtonOutcome::Named { name: n },
            Some(ButtonAction::Uri(u)) => FormButtonOutcome::Uri { url: u },
            Some(ButtonAction::GoTo(p)) => FormButtonOutcome::GoTo { page: to_u32(p) },
            Some(ButtonAction::Alert(m)) => FormButtonOutcome::Alert { message: m },
            Some(ButtonAction::Submit(u)) => FormButtonOutcome::Submit { url: u },
            Some(ButtonAction::ImportIcon) => FormButtonOutcome::ImportIcon,
            Some(ButtonAction::Script(s)) => FormButtonOutcome::Script { script: s },
        })
    }

    // Field Properties

    /// Field Properties' working copy for widget `widget` of `name`.
    pub fn form_field_draft(&self, document: u64, name: String, widget: u32) -> Result<FormFieldDraft, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(draft_of(d, find(d, &name)?, widget as usize))
    }

    /// OK in Field Properties: write what changed between `original` and `edited`.
    pub fn form_apply_field_draft(&self, document: u64, original: FormFieldDraft, edited: FormFieldDraft) -> Result<DocumentSummary, BridgeError> {
        match draft_props(&original, &edited) {
            Some(props) => self.form_apply(document, Edit::SetFieldProps { name: original.field, props: Box::new(props) }),
            None => self.summary_of(document),
        }
    }

    /// Shared Field Properties' working copy for the selected fields.
    pub fn form_bulk_draft(&self, document: u64, names: Vec<String>) -> Result<FormBulkDraft, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        bulk_draft(d, names)
    }

    /// OK in Shared Field Properties: one "Change field properties" step.
    pub fn form_apply_bulk_draft(&self, document: u64, draft: FormBulkDraft) -> Result<DocumentSummary, BridgeError> {
        let edits = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            bulk_edits(d, &draft)?
        };
        if edits.is_empty() {
            return self.summary_of(document);
        }
        self.form_apply(document, Edit::Batch { label: "Change field properties".into(), edits })
    }

    // Calculation order

    pub fn form_calculation_order(&self, document: u64) -> Result<FormCalcInfo, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let order = d.calculation_order();
        let rows = calc_rows(&order.fields, &d.form);
        let links = calc_links(&order.fields, d.form.iter().map(|f| f.name.as_str()).collect());
        let named = |pick: fn(&CalculationIssue) -> Option<&String>| -> Vec<FormCalcNamed> {
            order
                .fields
                .iter()
                .map(|f| FormCalcNamed { field: f.name.clone(), names: f.issues.iter().filter_map(pick).cloned().collect() })
                .filter(|n| !n.names.is_empty())
                .collect()
        };
        let missing = named(|i| if let CalculationIssue::MissingField { field } = i { Some(field) } else { None });
        let late = named(|i| if let CalculationIssue::RunsTooEarly { field } = i { Some(field) } else { None });
        Ok(FormCalcInfo {
            missing,
            late,
            unlisted: order.fields.iter().filter(|f| !f.listed).map(|f| f.name.clone()).collect(),
            extra: to_u32(order.extra.len()),
            loops: calc_loops(&order.fields),
            built: order.fields.iter().filter(|f| f.issues.contains(&CalculationIssue::BuiltNames)).map(|f| f.name.clone()).collect(),
            fixable: order.fixable(),
            fixed: order.fixed(),
            undo_is_order: d.can_undo() == Some("Set calculation order"),
            editable: d.allows_modification(),
            rows,
            links,
        })
    }

    /// What the field in focus reads and what reads it, for the pill over the page.
    pub fn form_calc_trace(&self, document: u64, name: String, object: Option<u64>) -> Result<String, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let order = d.calculation_order();
        let links = calc_links(&order.fields, d.form.iter().map(|f| f.name.as_str()).collect());
        Ok(calc_trace(&links, &name, object, &order.fields))
    }

    /// These calculated fields first, in this order, then the others. The form recalculates.
    pub fn form_set_calculation_order(&self, document: u64, names: Vec<String>) -> Result<DocumentSummary, BridgeError> {
        self.form_apply(document, Edit::SetCalculationOrder { names })
    }

    // Text Field Table

    /// A table for the area drawn with the table tool on `page` (view space). A click puts the
    /// default size's top-left corner at `rect`'s origin, kept on the page.
    pub fn form_table_new(&self, document: u64, page: u32, rect: FormViewRect, click: bool) -> Result<FormTableDraft, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let info = page_info(d, page)?;
        let area = if click || rect.width < 4.0 || rect.height < 4.0 {
            let (pw, ph) = (f64::from(info.width), f64::from(info.height));
            let (dw, dh) = FormFieldTool::TextTable.default_size();
            let (w, h) = (dw.min(pw), dh.min(ph));
            let (x, y) = (rect.x.min(pw - w).max(0.0), rect.y.min(ph - h).max(0.0));
            [x, y, x + w, y + h]
        } else {
            [rect.x, rect.y, rect.x + rect.width, rect.y + rect.height]
        };
        let base = field_table::free_base(d.form.iter().map(|f| f.name.as_str()));
        let table = field_table::FieldTable::new(area, &base);
        Ok(table_draft(page, &table, base))
    }

    /// The table laid out: its cells and names, or why it can't be added.
    pub fn form_table_layout(&self, document: u64, draft: FormTableDraft) -> Result<FormTableLayout, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let info = page_info(d, draft.page)?;
        let table = table_of(&draft);
        let (cells, cells_error) = match table.cells() {
            Ok(c) => (
                c.into_iter()
                    .map(|c| FormTableCell { name: c.name, rect: FormViewRect { x: c.rect[0], y: c.rect[1], width: c.rect[2] - c.rect[0], height: c.rect[3] - c.rect[1] } })
                    .collect(),
                None,
            ),
            Err(e) => (Vec::new(), Some(e.to_string())),
        };
        let edit_error = field_table::edit(&table, draft.page as usize, info, &d.form).err().map(|e| e.to_string());
        Ok(FormTableLayout { cells, cells_error, edit_error })
    }

    /// Add fields: the table's cells as text fields, one undoable step.
    pub fn form_table_add(&self, document: u64, draft: FormTableDraft) -> Result<DocumentSummary, BridgeError> {
        let edit = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let info = page_info(d, draft.page)?;
            field_table::edit(&table_of(&draft), draft.page as usize, info, &d.form).map_err(|e| invalid(e.to_string()))?
        };
        self.form_apply(document, edit)
    }
}

// ───────────────────────────────────────────────────────────────────────────── text sizing and scripts

/// Measures a field's text in the font the screen draws its editor with (upstream measures with
/// egui's painter): `line_width(size)` is the text's width on one line at `size` points,
/// `wrapped_height(size)` its height wrapped at the box's width.
#[uniffi::export(with_foreign)]
pub trait FormTextMeasurer: Send + Sync {
    fn line_width(&self, size: f64) -> f64;
    fn wrapped_height(&self, size: f64) -> f64;
}

/// The automatic (`0 Tf`) size, in points, of a text field whose box is `width` × `height` inside
/// its padding, the text measured by `measurer` (`pdfcraft_engine::field_auto_text_size_by`).
#[uniffi::export]
pub fn form_auto_text_size(width: f64, height: f64, multiline: bool, measurer: Arc<dyn FormTextMeasurer>) -> f64 {
    pdfcraft_engine::field_auto_text_size_by(width, height, multiline, |s| measurer.line_width(s), |s| measurer.wrapped_height(s))
}

/// The automatic size of a comb field's one-character cells, `height` tall inside the padding.
#[uniffi::export]
pub fn form_comb_auto_text_size(height: f64) -> f64 {
    pdfcraft_engine::field_comb_auto_text_size(height)
}

/// An edit to a field that doesn't scroll, as the field takes it.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FormFittedText {
    pub text: String,
    /// Where the caret goes, in characters.
    pub caret: u32,
}

/// What a script asked the app for (upstream `handle_js`).
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FormScriptRequest {
    Print,
    GoToPage { page: u32 },
    LaunchUrl { url: String },
    Submit { url: String },
    SaveAs,
    /// Show (or hide, when showing) a side panel: bookmarks, pages, attachments, signatures, layers.
    ShowPanel { panel: String },
}

/// A form script's message (`app.alert`).
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FormScriptMessage {
    pub text: String,
    pub title: Option<String>,
    /// `app.alert`'s icon: error, warning, question or status.
    pub icon: super::review_tools::ScriptMessageIcon,
}

/// What running a push button's script did.
#[derive(Clone, Debug, uniffi::Record)]
pub struct FormScriptRun {
    pub alerts: Vec<FormScriptMessage>,
    /// Lines for the JavaScript console, the script's error included (`Error: …`).
    pub console: Vec<String>,
    pub requests: Vec<FormScriptRequest>,
    /// The script's own error, if it failed.
    pub error: Option<String>,
    /// The form's scripts are off after one ran away (XFA).
    pub scripts_off: bool,
    pub summary: DocumentSummary,
}

#[uniffi::export]
impl Engine {
    /// A typing edit from `before` to `after` in widget `widget` of text field `name` as the field
    /// takes it: `None` unless it is a text field that doesn't scroll (`DoNotScroll`), which keeps
    /// only as much of the inserted text as fits (upstream `settle_text_editor`).
    pub fn form_fit_typing(&self, document: u64, name: String, widget: u32, before: String, after: String) -> Result<Option<FormFittedText>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let f = find(d, &name)?;
        if f.kind != FormFieldKind::Text || !f.has(ff::DO_NOT_SCROLL) {
            return Ok(None);
        }
        let Some(tb) = d.field_text_box(&name, widget as usize) else { return Ok(None) };
        let (text, caret) = tb.fitted_edit(&before, &after);
        Ok(Some(FormFittedText { text, caret: to_u32(caret) }))
    }

    /// Signature field `name` holds a signature (a click opens it in the Signatures panel rather
    /// than signing it).
    pub fn form_signature_signed(&self, document: u64, name: String) -> Result<bool, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(d.signatures.iter().any(|s| s.field == name && s.signed))
    }

    /// Run push button `name`'s script (`FormButtonOutcome::Script`), as the upstream app's
    /// `run_button_script`: the field is `event.target`, and what the script changed is in the
    /// document afterwards.
    pub fn form_run_button_script(&self, document: u64, name: String, script: String) -> Result<FormScriptRun, BridgeError> {
        use pdfcraft_engine::js::{Panel, Request};
        let (outcome, scripts_off) = {
            let mut session = self.lock()?;
            let outcome = session.run_javascript(doc(document), &script, Some(&name))?;
            (outcome, session.get(doc(document)).is_some_and(|d| d.xfa_scripts_off()))
        };
        let mut console = outcome.console.clone();
        if let Some(e) = &outcome.error {
            console.push(format!("Error: {e}"));
        }
        let requests = outcome
            .requests
            .into_iter()
            .filter_map(|r| match r {
                Request::Print => Some(FormScriptRequest::Print),
                Request::GoToPage(p) => Some(FormScriptRequest::GoToPage { page: to_u32(p) }),
                Request::LaunchUrl(url) => Some(FormScriptRequest::LaunchUrl { url }),
                Request::Submit(url) => Some(FormScriptRequest::Submit { url }),
                Request::SaveAs => Some(FormScriptRequest::SaveAs),
                Request::ShowPanel(p) => Some(FormScriptRequest::ShowPanel {
                    panel: match p {
                        Panel::Bookmarks => "bookmarks",
                        Panel::Pages => "pages",
                        Panel::Attachments => "attachments",
                        Panel::Signatures => "signatures",
                        Panel::Layers => "layers",
                    }
                    .into(),
                }),
                Request::Focus(_) | Request::Beep | Request::Reset(_) => None,
            })
            .collect();
        Ok(FormScriptRun {
            alerts: outcome
                .alerts
                .into_iter()
                .map(|m| {
                    let m = super::review_tools::script_message(m);
                    FormScriptMessage { text: m.text, title: m.title, icon: m.icon }
                })
                .collect(),
            console,
            requests,
            error: outcome.error,
            scripts_off,
            summary: self.summary_of(document)?,
        })
    }
}

#[cfg(test)]
#[path = "forms_tests.rs"]
mod tests;
