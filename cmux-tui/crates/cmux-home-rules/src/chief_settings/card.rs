//! The Chief card's and profile's decisions that were in the views (`HomeChiefSettingsView+Engine.swift`,
//! `HomeChiefSettingsView+Computer.swift`, `HomeChiefSettingsView.swift`, `HomeChiefSettingsView+Primary.swift`,
//! `HomeChiefProfileView.swift`, `HomeChiefProfileView+Computer.swift`). The views keep their AppKit
//! controls and their localized words; these say which items, which pick, which note.
//!
//! - [`harness_pick`], [`model_pick`]: the fields one engine pick writes.
//! - [`popup_items`], [`model_menu_selected`]: a picker's items and the one selected.
//! - [`computer_items`]: the Computer picker's items.
//! - [`name_commit`]: what the name field shows and whether it renames.
//! - [`primary_row`]: the Primary Chief switch.
//! - [`profile_gate`], [`gate_note`], [`profile_control`]: the profile's Computer tab.

use super::Strings;
use super::engine::{Snapshot, titles};
use super::model_menu::{Entry, release_of};
use super::names::{Pick, official_title};
use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;

/// Engine fields to write in one set: a value sets the field, null clears it (the brain's default).
pub type Fields = BTreeMap<String, Option<String>>;

// MARK: Engine picks

/// Whether a harness pick keeps the harness the turns run on: the chosen one again, or, while none is
/// chosen, the harness Default runs picked by name. Default picked while a harness is chosen counts as a
/// change, since what Default would run is not known then.
pub fn keeps_harness(value: Option<&str>, shown: Option<&Snapshot>) -> bool {
    let Some(shown) = shown else { return false };
    if shown.harness.as_deref() == value {
        return true;
    }
    if shown.harness.is_some() {
        return false;
    }
    match shown.effective.as_ref().and_then(|engine| engine.harness.as_deref()) {
        Some(runs) => value == Some(runs),
        None => false,
    }
}

/// What a harness pick does.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnessPick {
    /// The fields to write.
    pub fields: Fields,
    /// The harness to check first (one real hello turn on this Mac's acpmux); nil writes at once.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub check: Option<String>,
}

/// The write for harness `value` (nil: Default). A harness the turns already run on sets only the harness;
/// a new one starts on its own default model, effort and speed. On this Mac's brain (`local`) a new official
/// engine is checked first; another route is not on the app's acpmux, so it is not.
pub fn harness_pick(value: Option<&str>, shown: Option<&Snapshot>, local: bool) -> HarnessPick {
    let mut fields = Fields::new();
    fields.insert("harness".into(), value.map(str::to_owned));
    if keeps_harness(value, shown) {
        return HarnessPick { fields, check: None };
    }
    for key in ["model", "effort", "speed"] {
        fields.insert(key.into(), None);
    }
    let check = value
        .filter(|id| local && official_title(id, &Strings::default()).is_some())
        .map(str::to_owned);
    HarnessPick { fields, check }
}

/// The write for model `value` (nil: Default). A chosen effort the new model does not take, or Fast on a
/// model that has none, is cleared in the same write, so the next turn never starts on a level the model
/// refuses. With no engine shown yet only the model is written.
pub fn model_pick(value: Option<&str>, shown: Option<&Snapshot>, strings: &Strings) -> Fields {
    let mut fields = Fields::new();
    fields.insert("model".into(), value.map(str::to_owned));
    let Some(shown) = shown else { return fields };
    let mut next = shown.clone();
    next.model = value.map(str::to_owned);
    let after = titles(&next, &[], &[], strings);
    if let Some(effort) = next.effort.as_deref()
        && !after.efforts.iter().any(|pick| pick.value == effort)
    {
        fields.insert("effort".into(), None);
    }
    if next.speed.as_deref() == Some("fast")
        && (!after.offers_fast
            || release_of(value.unwrap_or(""), &next.models).and_then(|model| model.fast)
                == Some(false))
    {
        fields.insert("speed".into(), None);
    }
    fields
}

// MARK: Pickers

/// One picker item after the "Default" item.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PopupItem {
    pub value: String,
    pub title: String,
    /// The id, for a value shown by a name, so a person can still find it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_tip: Option<String>,
}

/// A picker's items and the selected index (0: "Default").
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Popup {
    pub items: Vec<PopupItem>,
    pub selected: usize,
    /// For a picker with no "Default" item: the index in `items` of the current value, else of the
    /// value that stands for what runs while none is chosen (`Titles::standing_model`), else 0.
    pub selected_item: usize,
}

/// `values` after the "Default" item, with the current value kept even when it is not one of them (titled
/// `current_title`, else by its id).
pub fn popup_items(values: &[Pick], current: Option<&str>, current_title: Option<&str>) -> Popup {
    popup_standing(values, current, current_title, None)
}

/// `popup_items`, with `standing` the value a picker with no "Default" item selects while none is
/// chosen (`selected_item`).
pub fn popup_standing(
    values: &[Pick],
    current: Option<&str>,
    current_title: Option<&str>,
    standing: Option<&str>,
) -> Popup {
    let mut all: Vec<Pick> = values.to_vec();
    if let Some(current) = current
        && !all.iter().any(|pick| pick.value == current)
    {
        all.push(Pick { value: current.into(), title: current_title.unwrap_or(current).into() });
    }
    let at = |value: &str| all.iter().position(|pick| pick.value == value);
    let selected = current.and_then(at).map_or(0, |index| index.saturating_add(1));
    let selected_item = current.or(standing).and_then(at).unwrap_or(0);
    let items = all
        .into_iter()
        .map(|pick| {
            let tool_tip = (pick.title != pick.value).then(|| pick.value.clone());
            PopupItem { value: pick.value, title: pick.title, tool_tip }
        })
        .collect();
    Popup { items, selected, selected_item }
}

/// The Model popup's selected index: "Default" (0), headers included, and the chosen model in its own
/// section, not in Recent.
pub fn model_menu_selected(entries: &[Entry], current: Option<&str>, strings: &Strings) -> usize {
    let mut recent = false;
    for (index, entry) in entries.iter().enumerate() {
        match entry {
            Entry::Header { title } => recent = *title == strings.recent_section,
            Entry::Model(item) => {
                if !recent && Some(item.value.as_str()) == current {
                    return index.saturating_add(1);
                }
            }
        }
    }
    0
}

// MARK: Computer picker

/// One Cloud machine the Computer picker offers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Machine {
    pub id: String,
    pub title: String,
}

/// The Computer picker's words.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ComputerWords {
    pub this_mac: String,
    pub own: String,
    pub new: String,
}

impl Default for ComputerWords {
    fn default() -> Self {
        Self {
            this_mac: "This Mac".into(),
            own: "Its Own Computer".into(),
            new: "New Cloud Computer…".into(),
        }
    }
}

/// One Computer picker row.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ComputerItem {
    /// A pick: `target` is engine.json's `computer` (nil: this Mac); `new` makes a Cloud machine.
    #[serde(rename_all = "camelCase")]
    Item {
        title: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        target: Option<String>,
        new: bool,
    },
    Separator,
}

/// The Computer picker for `computer`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ComputerPicker {
    pub items: Vec<ComputerItem>,
    pub selected: usize,
    /// The note says the Chief works on a Cloud computer (else on this Mac).
    pub cloud: bool,
    /// The Cloud machine id the Chief uses (`machine:<id>`); nil: this Mac or its own computer.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attached_machine: Option<String>,
}

/// The Computer picker for `computer` (engine.json's `machine:<id>` or `chief:<id>`; nil: this Mac): this
/// Mac, the machines, the Chief's own computer or a machine the list no longer has (by its id), then
/// New Cloud Computer….
pub fn computer_items(
    computer: Option<&str>,
    machines: &[Machine],
    words: &ComputerWords,
) -> ComputerPicker {
    let item = |title: &str, target: Option<&str>| ComputerItem::Item {
        title: title.into(),
        target: target.map(str::to_owned),
        new: false,
    };
    let mut items = vec![item(&words.this_mac, None)];
    for machine in machines {
        items.push(item(&machine.title, Some(&format!("machine:{}", machine.id))));
    }
    if let Some(computer) = computer {
        if computer.starts_with("chief:") {
            items.push(item(&words.own, Some(computer)));
        } else if !machines.iter().any(|machine| format!("machine:{}", machine.id) == computer) {
            items.push(item(computer, Some(computer)));
        }
    }
    items.push(ComputerItem::Separator);
    items.push(ComputerItem::Item { title: words.new.clone(), target: None, new: true });
    let selected = computer
        .and_then(|computer| {
            items.iter().position(|entry| {
                matches!(entry, ComputerItem::Item { target: Some(target), .. } if target == computer)
            })
        })
        .unwrap_or(0);
    ComputerPicker {
        items,
        selected,
        cloud: computer.is_some(),
        attached_machine: computer
            .and_then(|computer| computer.strip_prefix("machine:"))
            .map(str::to_owned),
    }
}

// MARK: Name and Primary

/// What the name field shows after an edit, and the rename to send.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct NameCommit {
    pub show: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rename: Option<String>,
}

/// The field's `text` committed: a blank name, or a text the person never changed (`field_name`, what the
/// field was given), renames nothing and the field shows the kept `shown_name`; a new name shows without the
/// spaces around it and is sent.
pub fn name_commit(text: &str, field_name: &str, shown_name: &str) -> NameCommit {
    let name = text.trim();
    let untouched = name == field_name.trim();
    let show = if name.is_empty() || untouched { shown_name } else { name };
    let rename = (!name.is_empty() && !untouched && name != shown_name).then(|| name.to_owned());
    NameCommit { show: show.to_owned(), rename }
}

/// The Primary Chief switch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PrimaryRow {
    pub hidden: bool,
    pub on: bool,
    pub enabled: bool,
}

/// The switch for `primary` (nil: a Chief with no account record, the row hidden). Only a Chief that is not
/// primary can be made primary.
pub fn primary_row(primary: Option<bool>) -> PrimaryRow {
    PrimaryRow {
        hidden: primary.is_none(),
        on: primary == Some(true),
        enabled: primary == Some(false),
    }
}

// MARK: Profile Computer tab

/// Why the Computer tab has no screen (`HomeChiefProfileView.Gate`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Gate {
    Paywall,
    NeedsCloudChief,
    NotSetUp,
    Machine,
    NoComputer,
    PlanUnreadable,
}

/// The gate for a read: the plan first, since the upsell is the same wherever the Chief runs. A Chief of
/// this Mac uses the Cloud machine picked for it (`machine`), else its own computer once it has one, else
/// `sets_up` offers one. `plan_unreadable`: the plan read failed and nothing else says the plan allows it;
/// a computer on screen still shows.
pub fn profile_gate(
    paid: bool,
    cloud_chief: bool,
    has_computer: bool,
    machine: bool,
    sets_up: bool,
    plan_unreadable: bool,
) -> Option<Gate> {
    if plan_unreadable && !has_computer {
        return Some(Gate::PlanUnreadable);
    }
    if !paid {
        return Some(Gate::Paywall);
    }
    if !cloud_chief {
        return if has_computer {
            None
        } else if machine {
            Some(Gate::Machine)
        } else if sets_up {
            Some(Gate::NoComputer)
        } else {
            Some(Gate::NeedsCloudChief)
        };
    }
    if has_computer { None } else { Some(Gate::NotSetUp) }
}

/// Where the last Set Up Computer ask stands (`HomeChiefProfileView.ProvisionAsk`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ProvisionAsk {
    #[default]
    Idle,
    Asking,
    Failed,
    LocalLimit,
    Unavailable,
}

/// The note standing in for the screen: which words (the view says them with the Chief's name).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum GateLabel {
    Paywall,
    NeedsCloudChief,
    NeedsCloudOrMachine,
    Provisioning,
    NotOnServer,
    LocalLimit,
    ProvisionFailed,
    ProvisionNote,
    NotSetUp,
    OnMachine,
    PlanUnreadable,
}

/// The gate button's words.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum GateButton {
    Upgrade,
    Move,
    Provision,
}

/// What the Computer tab's note shows for a gate.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GateNote {
    /// The note's words; nil (no gate) leaves the note as it was.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<GateLabel>,
    /// The button's new words; nil keeps them.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub button: Option<GateButton>,
    /// Whether the button hides; nil keeps it as it was.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub button_hidden: Option<bool>,
    /// The move-to-the-Cloud button beside Set Up Computer hides.
    pub move_hidden: bool,
    /// Return presses the button (Upgrade, while the popover's Computer tab shows).
    pub default_button: bool,
}

/// What the note says for one gate.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct GateState {
    pub gate: Option<Gate>,
    /// The profile shows in the card's popover (it has the Computer Use picker), not as a page.
    pub popover: bool,
    /// The Computer tab is the one shown.
    pub computer_tab: bool,
    pub provision_ask: ProvisionAsk,
    /// The Cloud service says the computer is being made.
    pub provisioning: bool,
    /// The Cloud service says the last make failed.
    pub provision_failed: bool,
    /// Set Up Computer has a way to ask (a provision or a machine maker).
    pub offers_set_up: bool,
}

/// The note, button and move button for `state` (`showGate`, `showSetUp`).
pub fn gate_note(state: &GateState) -> GateNote {
    let making = state.provision_ask == ProvisionAsk::Asking || state.provisioning;
    let move_hidden = state.gate != Some(Gate::NoComputer)
        || state.provision_ask == ProvisionAsk::Unavailable
        || state.provision_ask == ProvisionAsk::Asking
        || state.provisioning;
    let default_button = state.gate == Some(Gate::Paywall) && state.popover && state.computer_tab;
    let note = |label, button, hidden| GateNote {
        label: Some(label),
        button,
        button_hidden: Some(hidden),
        move_hidden,
        default_button,
    };
    let set_up = || {
        let label = match state.provision_ask {
            _ if making => GateLabel::Provisioning,
            ProvisionAsk::Unavailable => GateLabel::NotOnServer,
            ProvisionAsk::LocalLimit => GateLabel::LocalLimit,
            ProvisionAsk::Failed => GateLabel::ProvisionFailed,
            ProvisionAsk::Idle | ProvisionAsk::Asking => {
                if state.provision_failed {
                    GateLabel::ProvisionFailed
                } else {
                    GateLabel::ProvisionNote
                }
            }
        };
        note(
            label,
            Some(GateButton::Provision),
            making || state.provision_ask == ProvisionAsk::Unavailable,
        )
    };
    match state.gate {
        Some(Gate::Paywall) => note(GateLabel::Paywall, Some(GateButton::Upgrade), false),
        Some(Gate::NeedsCloudChief) => note(
            if state.popover { GateLabel::NeedsCloudOrMachine } else { GateLabel::NeedsCloudChief },
            Some(GateButton::Move),
            false,
        ),
        // A Chief of this Mac with no computer is always offered one; a Cloud Chief's only when it can ask.
        Some(Gate::NoComputer) => set_up(),
        Some(Gate::NotSetUp) if state.offers_set_up => set_up(),
        Some(Gate::NotSetUp) => note(
            if state.provisioning { GateLabel::Provisioning } else { GateLabel::NotSetUp },
            None,
            true,
        ),
        Some(Gate::Machine) => note(GateLabel::OnMachine, None, true),
        // No button: the app reads the plan again on its own while it could not be read.
        Some(Gate::PlanUnreadable) => note(GateLabel::PlanUnreadable, None, true),
        None => {
            GateNote { label: None, button: None, button_hidden: None, move_hidden, default_button }
        }
    }
}

/// The control bar under the Computer tab and whether the screen takes the person's input.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProfileControl {
    pub bar_hidden: bool,
    pub takes_input: bool,
}

/// What the control bar's owner knows (`followControl`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ControlState {
    pub gate: Option<Gate>,
    /// A control source follows the Chief's computer.
    pub has_control: bool,
    /// The bar has a line to show.
    pub bar_line: bool,
    pub computer_tab: bool,
    pub person_drives: bool,
    pub giving_back: bool,
    /// The control source can send input.
    pub can_send: bool,
    /// The profile is open on screen.
    pub open: bool,
}

/// The bar shows under a computer it can change (a Cloud Chief's on screen, or the Cloud machine a Chief of
/// this Mac uses); the screen takes input only while the person holds control of a Cloud Chief's own.
pub fn profile_control(state: &ControlState) -> ProfileControl {
    let shows = state.gate.is_none() || state.gate == Some(Gate::Machine);
    let shown = state.has_control && shows;
    ProfileControl {
        bar_hidden: !shown || !state.bar_line,
        takes_input: shown
            && state.gate.is_none()
            && state.computer_tab
            && state.person_drives
            && !state.giving_back
            && state.can_send
            && state.open,
    }
}

// MARK: Ops

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", default)]
#[derive(Default)]
struct PickRequest {
    value: Option<String>,
    shown: Option<Snapshot>,
    local: bool,
    strings: Strings,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", default)]
#[derive(Default)]
struct PopupRequest {
    values: Vec<Pick>,
    current: Option<String>,
    current_title: Option<String>,
    standing: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", default)]
#[derive(Default)]
struct MenuRequest {
    entries: Vec<Entry>,
    current: Option<String>,
    strings: Strings,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", default)]
#[derive(Default)]
struct ComputerRequest {
    computer: Option<String>,
    machines: Vec<Machine>,
    words: ComputerWords,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", default)]
#[derive(Default)]
struct NameRequest {
    text: String,
    field_name: String,
    shown_name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", default)]
#[derive(Default)]
struct PrimaryRequest {
    primary: Option<bool>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", default)]
#[derive(Default)]
struct GateRequest {
    paid: bool,
    cloud_chief: bool,
    has_computer: bool,
    machine: bool,
    sets_up: bool,
    plan_unreadable: bool,
}

fn object(request: &Value) -> Value {
    if request.is_null() { Value::Object(Map::new()) } else { request.clone() }
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    let request = &object(request);
    match name {
        "keepsHarness" => {
            let parsed: PickRequest = ops::parse(request)?;
            ops::reply(&keeps_harness(parsed.value.as_deref(), parsed.shown.as_ref()))
        }
        "harnessPick" => {
            let parsed: PickRequest = ops::parse(request)?;
            ops::reply(&harness_pick(parsed.value.as_deref(), parsed.shown.as_ref(), parsed.local))
        }
        "modelPick" => {
            let parsed: PickRequest = ops::parse(request)?;
            ops::reply(&model_pick(parsed.value.as_deref(), parsed.shown.as_ref(), &parsed.strings))
        }
        "popupItems" => {
            let parsed: PopupRequest = ops::parse(request)?;
            ops::reply(&popup_standing(
                &parsed.values,
                parsed.current.as_deref(),
                parsed.current_title.as_deref(),
                parsed.standing.as_deref(),
            ))
        }
        "modelMenuSelected" => {
            let parsed: MenuRequest = ops::parse(request)?;
            ops::reply(&model_menu_selected(
                &parsed.entries,
                parsed.current.as_deref(),
                &parsed.strings,
            ))
        }
        "computerItems" => {
            let parsed: ComputerRequest = ops::parse(request)?;
            ops::reply(&computer_items(parsed.computer.as_deref(), &parsed.machines, &parsed.words))
        }
        "nameCommit" => {
            let parsed: NameRequest = ops::parse(request)?;
            ops::reply(&name_commit(&parsed.text, &parsed.field_name, &parsed.shown_name))
        }
        "primaryRow" => ops::reply(&primary_row(ops::parse::<PrimaryRequest>(request)?.primary)),
        "profileGate" => {
            let parsed: GateRequest = ops::parse(request)?;
            ops::reply(&profile_gate(
                parsed.paid,
                parsed.cloud_chief,
                parsed.has_computer,
                parsed.machine,
                parsed.sets_up,
                parsed.plan_unreadable,
            ))
        }
        "gateNote" => ops::reply(&gate_note(&ops::parse::<GateState>(request)?)),
        "profileControl" => ops::reply(&profile_control(&ops::parse::<ControlState>(request)?)),
        _ => Err(OpError::Unknown),
    }
}
