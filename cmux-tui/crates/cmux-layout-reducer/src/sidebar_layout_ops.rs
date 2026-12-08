//! Band edits as sidebar-document ops, moved from Swift's `LayoutOpPlanner`
//! (`SidebarDocStore+LayoutOps.swift`).
//!
//! With `sidebar-doc-v1` the bands are document sections, so a band edit (`SidebarLayoutOp`: the section
//! and item actions of menus, the palette, the CLI and a section header drag) goes to the document as
//! `sidebar.apply` ops, one change. A workspace lives in one place: adding it to a section moves its
//! item there (or adopts it there), and removing it from a band unpins it. [`respond`] plans a list of
//! layout ops in order; anchors follow the earlier ops of the same list, so several adds at
//! consecutive indexes keep their order.

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, BTreeSet};

/// The workspace list of the layout: it stands for the machine sections.
pub const WORKSPACES: &str = "sec_workspaces";
/// The document's Pinned section.
pub const PINNED: &str = "sec_pinned";
/// The space an item with none stored belongs to.
pub const DEFAULT_ROOM: &str = "default";

/// What a layout item points at.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(test, derive(Default))]
pub struct Ref {
    pub kind: String,
    pub value: String,
}

impl Ref {
    /// A link, tab or app: a Pinned item of it belongs to one space.
    fn belongs_to_a_space(&self) -> bool {
        matches!(self.kind.as_str(), "url" | "tab" | "app")
    }
}

/// A layout item as the op carries it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(test, derive(Default))]
pub struct LayoutItem {
    pub id: String,
    #[serde(rename = "ref")]
    pub item_ref: Ref,
    #[serde(default = "yes")]
    pub shows_label: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub span: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// The space a Pinned link, tab or app is made in (`LayoutItem.room`), else the request's.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room: Option<String>,
}

fn yes() -> bool {
    true
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Arrangement {
    #[serde(default = "list")]
    pub layout: String,
    #[serde(default = "leading")]
    pub align: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gap: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub columns: Option<i64>,
}

fn list() -> String {
    "list".into()
}

fn leading() -> String {
    "leading".into()
}

/// A layout section as `section.add` carries it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LayoutSection {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default = "yes")]
    pub shows_title: bool,
    pub region: String,
    pub look: String,
    #[serde(default = "default_arrangement")]
    pub arrangement: Arrangement,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_rows: Option<i64>,
    pub content: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contribution: Option<String>,
    #[serde(default)]
    pub items: Vec<LayoutItem>,
}

fn default_arrangement() -> Arrangement {
    Arrangement { layout: list(), align: leading(), gap: None, columns: None }
}

impl LayoutSection {
    /// The app before `#` of an app section's contribution.
    fn owning_app(&self) -> Option<&str> {
        if self.content != "app" {
            return None;
        }
        let (app, _) = self.contribution.as_deref()?.split_once('#')?;
        (!app.is_empty()).then_some(app)
    }
}

/// A patch field: absent (`None`) keeps it, `Some(None)` (JSON null) clears it.
pub type Field<T> = Option<Option<T>>;

fn present<'de, D: Deserializer<'de>, T: Deserialize<'de>>(d: D) -> Result<Field<T>, D::Error> {
    Option::<T>::deserialize(d).map(Some)
}

/// `section.update`'s fields, as `SectionPatch` encodes them.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SectionPatch {
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub title: Field<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub look: Option<String>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub room: Field<String>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub max_rows: Field<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shows_title: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub layout: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub align: Option<String>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub gap: Field<i64>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub columns: Field<i64>,
}

/// One layout op (`SidebarLayoutOp`'s wire).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum LayoutOp {
    #[serde(rename = "section.add")]
    SectionAdd { section: LayoutSection, index: i64 },
    #[serde(rename = "section.update")]
    SectionUpdate { id: String, patch: SectionPatch },
    #[serde(rename = "section.move")]
    SectionMove { id: String, region: String, index: i64 },
    #[serde(rename = "section.remove")]
    SectionRemove { id: String },
    #[serde(rename = "item.add")]
    ItemAdd { item: LayoutItem, section: String, index: i64 },
    #[serde(rename = "item.move")]
    ItemMove { id: String, section: String, index: i64 },
    #[serde(rename = "item.remove")]
    ItemRemove { id: String },
    #[serde(rename = "item.remove_ref")]
    ItemRemoveRef {
        #[serde(rename = "ref")]
        item_ref: Ref,
    },
    #[serde(rename = "item.update")]
    ItemUpdate { id: String, shows_label: bool },
    #[serde(rename = "layout.reset")]
    Reset,
}

/// A workspace on one machine.
#[derive(Clone, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct WorkspaceRef {
    pub session_id: String,
    pub workspace_id: String,
}

/// The fields of an item record the planner reads.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    pub id: String,
    pub section: String,
    /// Its layout ref (`SidebarDocProjection.ref`).
    #[serde(rename = "ref")]
    pub item_ref: Ref,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<WorkspaceRef>,
    /// A group body.
    #[serde(default)]
    pub group: bool,
    /// A body this client does not know.
    #[serde(default)]
    pub other: bool,
    /// A link, tab or app (`SidebarDocBody.belongsToASpace`).
    #[serde(default)]
    pub space: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room: Option<String>,
}

/// A section record: its id and whether it is a machine section.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SectionRecord {
    pub id: String,
    #[serde(default)]
    pub machine: bool,
}

/// Records by id, items in the caller's order (a lookup by ref takes the first).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Records {
    #[serde(default)]
    pub sections: Vec<SectionRecord>,
    #[serde(default)]
    pub items: Vec<Record>,
}

/// One band section as shown: its region and its top-level item ids.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(test, derive(Default))]
pub struct BandSection {
    pub id: String,
    pub region: String,
    #[serde(default)]
    pub items: Vec<String>,
}

/// A shown workspace placement.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Placement {
    #[serde(rename = "ref")]
    pub workspace: WorkspaceRef,
    pub item: String,
}

/// The projection's parts the planner reads.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Shown {
    #[serde(default)]
    pub items: Vec<Placement>,
    #[serde(default)]
    pub machine_order: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Request {
    pub ops: Vec<LayoutOp>,
    /// The bands as shown.
    pub layout: Vec<BandSection>,
    /// The records as drawn (a pending Chief too).
    pub records: Records,
    /// The confirmed records: an edit of an item's own fields waits for its echo.
    pub confirmed: Records,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shown: Option<Shown>,
    /// The space a Pinned item is made in or moved into Pinned in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room: Option<String>,
    /// The spaces of layout items the ops add, by item id (`LayoutItem.room`, kept off the layout's wire).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub item_rooms: BTreeMap<String, String>,
}

/// Why a band edit has no document op (`SidebarDocStore.LayoutOpGap`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Gap {
    Unsupported,
    WorkspaceList,
    UnknownItem,
    /// A `SidebarLayoutReject` reason.
    Rejected(String),
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Response {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ops: Option<Vec<Value>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gap: Option<Gap>,
}

pub fn respond(request: Request) -> Response {
    match plan(&request) {
        Ok(ops) => Response { ops: Some(ops), gap: None },
        Err(gap) => Response { ops: None, gap: Some(gap) },
    }
}

/// The document ops of `request.ops`, in order.
pub fn plan(request: &Request) -> Result<Vec<Value>, Gap> {
    let mut planner = Planner::new(request);
    let mut out = Vec::new();
    for op in &request.ops {
        out.extend(planner.ops(op)?);
    }
    Ok(out)
}

/// `item.update` ops that store `room` on `items` moving into `section` (Swift `SidebarDocStore.roomOps`).
pub fn room_ops(
    items: &[String],
    section: &str,
    room: Option<&str>,
    records: &Records,
) -> Vec<Value> {
    let Some(room) = room else { return Vec::new() };
    if section != PINNED {
        return Vec::new();
    }
    items
        .iter()
        .filter(|id| {
            records
                .items
                .iter()
                .find(|r| &r.id == *id)
                .is_some_and(|r| r.space && r.room.as_deref().unwrap_or(DEFAULT_ROOM) != room)
        })
        .map(|id| json!({"op": "item.update", "id": id, "patch": {"room": room}}))
        .collect()
}

/// `<session>:<ws_…>` -> a workspace ref.
pub fn workspace_ref(value: &str) -> Option<WorkspaceRef> {
    let (session, workspace) = value.split_once(':')?;
    (!session.is_empty() && !workspace.is_empty())
        .then(|| WorkspaceRef { session_id: session.into(), workspace_id: workspace.into() })
}

/// The id a workspace adopted into the document takes (`SidebarDocStore.adoptedID`).
pub fn adopted_id(r: &WorkspaceRef) -> String {
    format!("itm_w_{}_{}", r.session_id, r.workspace_id)
}

/// The document body of a non-workspace layout item.
pub fn body(item: &LayoutItem) -> Value {
    let value = &item.item_ref.value;
    match item.item_ref.kind.as_str() {
        "built_in" => json!({"type": "builtin", "id": value}),
        "app" => json!({"type": "app", "id": value}),
        "url" => {
            let mut body = json!({"type": "url", "url": value});
            if let Some(label) = &item.label {
                put(&mut body, "title", json!(label));
            }
            body
        }
        "tab" => json!({"type": "tab", "ref": value}),
        "room" => json!({"type": "room", "id": value}),
        "saved_group" => json!({"type": "saved_group", "id": value}),
        kind => json!({"type": "ref", "kind": kind, "value": value}),
    }
}

fn update<T: Serialize>(field: &Option<T>) -> Value {
    field.as_ref().map_or(Value::Null, |v| json!(v))
}

struct Planner<'r> {
    request: &'r Request,
    records: BTreeMap<&'r str, &'r Record>,
    confirmed: BTreeSet<&'r str>,
    machine: BTreeMap<&'r str, bool>,
    /// The top-level item ids of each band section in shown order, as the planned ops leave them.
    siblings: BTreeMap<String, Vec<String>>,
}

impl<'r> Planner<'r> {
    fn new(request: &'r Request) -> Self {
        let mut siblings = BTreeMap::new();
        for section in &request.layout {
            siblings.entry(section.id.clone()).or_insert_with(|| section.items.clone());
        }
        Planner {
            request,
            records: request.records.items.iter().map(|r| (r.id.as_str(), r)).collect(),
            confirmed: request.confirmed.items.iter().map(|r| r.id.as_str()).collect(),
            machine: request.records.sections.iter().map(|s| (s.id.as_str(), s.machine)).collect(),
            siblings,
        }
    }

    fn record(&self, id: &str) -> Option<&'r Record> {
        self.records.get(id).copied()
    }

    fn has_section(&self, id: &str) -> bool {
        self.machine.contains_key(id)
    }

    fn in_machine_section(&self, record: &Record) -> bool {
        self.machine.get(record.section.as_str()).copied().unwrap_or(false)
    }

    fn ops(&mut self, op: &LayoutOp) -> Result<Vec<Value>, Gap> {
        match op {
            LayoutOp::SectionAdd { section, index } => {
                match section.content.as_str() {
                    "workspaces" => return Err(Gap::Rejected("workspaces_required".into())),
                    "app" => {
                        let contribution = match (&section.owning_app(), &section.contribution) {
                            (Some(_), Some(c)) if !c.ends_with('#') => c,
                            _ => return Err(Gap::Rejected("invalid_contribution".into())),
                        };
                        if !section.items.is_empty() {
                            return Err(Gap::Rejected("items_not_allowed".into()));
                        }
                        if self.has_section(&section.id) {
                            return Ok(Vec::new());
                        }
                        let kind = json!({"type": "app", "contribution": contribution});
                        return Ok(vec![self.section_add(section, *index, kind)]);
                    }
                    _ => {}
                }
                let mut out = Vec::new();
                if !self.has_section(&section.id) {
                    out.push(self.section_add(section, *index, json!({"type": "custom"})));
                }
                for item in &section.items {
                    out.extend(self.add(item, &section.id, i64::MAX)?);
                }
                Ok(out)
            }
            LayoutOp::SectionUpdate { id, patch } => {
                if id == WORKSPACES
                    && (patch.title.is_some()
                        || patch.room.is_some()
                        || patch.shows_title.is_some())
                {
                    return Err(Gap::WorkspaceList);
                }
                let mut wire = Map::new();
                if let Some(title) = &patch.title {
                    wire.insert("title".into(), update(title));
                }
                if let Some(shows_title) = patch.shows_title {
                    wire.insert("shows_title".into(), json!(shows_title));
                }
                if let Some(look) = &patch.look {
                    wire.insert("look".into(), json!(look));
                }
                if let Some(layout) = &patch.layout {
                    wire.insert("arrangement".into(), json!(layout));
                }
                if let Some(columns) = &patch.columns {
                    wire.insert("columns".into(), update(columns));
                }
                if let Some(align) = &patch.align {
                    wire.insert("align".into(), json!(align));
                }
                if let Some(gap) = &patch.gap {
                    wire.insert("gap".into(), update(gap));
                }
                if let Some(max_rows) = &patch.max_rows {
                    wire.insert("max_rows".into(), update(max_rows));
                }
                if let Some(room) = &patch.room {
                    wire.insert("room".into(), update(room));
                }
                if wire.is_empty() {
                    return Ok(Vec::new());
                }
                let ids: Vec<String> = if id == WORKSPACES {
                    self.request.shown.as_ref().map(|s| s.machine_order.clone()).unwrap_or_default()
                } else {
                    vec![id.clone()]
                };
                Ok(ids
                    .into_iter()
                    .map(|id| json!({"op": "section.update", "id": id, "patch": wire}))
                    .collect())
            }
            LayoutOp::SectionMove { id, region, index } => {
                if id == WORKSPACES {
                    return Err(Gap::WorkspaceList);
                }
                Ok(vec![
                    json!({"op": "section.move", "id": id, "place": self.section_place(id, region, *index)}),
                ])
            }
            LayoutOp::SectionRemove { id } => {
                if id == WORKSPACES {
                    return Err(Gap::WorkspaceList);
                }
                Ok(vec![json!({"op": "section.remove", "id": id})])
            }
            LayoutOp::ItemAdd { item, section, index } => self.add(item, section, *index),
            LayoutOp::ItemMove { id, section, index } => {
                let record = self.record(id).ok_or(Gap::UnknownItem)?;
                if section == WORKSPACES {
                    return Ok(self.back_to_machine(record));
                }
                let to = self.target(section, *index, &record.id);
                let mut out = vec![json!({"op": "move", "items": [record.id], "to": to})];
                out.extend(room_ops(
                    std::slice::from_ref(&record.id),
                    section,
                    self.request.room.as_deref(),
                    &self.request.confirmed,
                ));
                Ok(out)
            }
            LayoutOp::ItemRemove { id } => {
                let record = self.record(id).ok_or(Gap::UnknownItem)?;
                Ok(self.remove(record))
            }
            LayoutOp::ItemRemoveRef { item_ref } => {
                let request = self.request;
                let matching: Vec<&Record> =
                    request.records.items.iter().filter(|r| &r.item_ref == item_ref).collect();
                if matching.is_empty() {
                    return Ok(Vec::new());
                }
                // A workspace has one item: out of a band it goes back to its machine section at its place.
                if let Some(workspace) = matching.iter().find(|r| r.workspace.is_some()) {
                    return Ok(self.remove(workspace));
                }
                // A group or an unknown body has no document ref: remove it by id.
                if matching.iter().any(|r| r.group || r.other) {
                    let mut sorted = matching;
                    sorted.sort_by(|a, b| a.id.cmp(&b.id));
                    return Ok(sorted
                        .into_iter()
                        .flat_map(|r| {
                            self.drop_item(&r.id, json!({"op": "item.remove", "id": r.id}))
                        })
                        .collect());
                }
                // The document's own op removes every item that shows the ref; it must be the batch's last op.
                let gone: BTreeSet<&str> = matching.iter().map(|r| r.id.as_str()).collect();
                for list in self.siblings.values_mut() {
                    list.retain(|id| !gone.contains(id.as_str()));
                }
                Ok(vec![
                    json!({"op": "item.remove_ref", "ref": {"kind": item_ref.kind, "value": item_ref.value}}),
                ])
            }
            LayoutOp::ItemUpdate { id, shows_label } => {
                if !self.confirmed.contains(id.as_str()) {
                    return Err(Gap::UnknownItem);
                }
                Ok(vec![
                    json!({"op": "item.update", "id": id, "patch": {"shows_label": shows_label}}),
                ])
            }
            LayoutOp::Reset => {
                // The planner does not follow the reset: it must be the batch's last op.
                self.siblings.clear();
                Ok(vec![json!({"op": "reset"})])
            }
        }
    }

    /// `section.add` of `section` as a document section of `kind`.
    fn section_add(&mut self, section: &LayoutSection, index: i64, kind: Value) -> Value {
        let arrangement = &section.arrangement;
        let mut wire = json!({
            "id": section.id, "kind": kind, "shows_title": section.shows_title, "region": section.region,
            "look": section.look, "arrangement": arrangement.layout, "align": arrangement.align,
        });
        if let Some(gap) = arrangement.gap {
            put(&mut wire, "gap", json!(gap));
        }
        if let Some(title) = &section.title {
            put(&mut wire, "title", json!(title));
        }
        if let Some(columns) = arrangement.columns {
            put(&mut wire, "columns", json!(columns));
        }
        if let Some(max_rows) = section.max_rows {
            put(&mut wire, "max_rows", json!(max_rows));
        }
        if let Some(room) = &section.room {
            put(&mut wire, "room", json!(room));
        }
        self.siblings.insert(section.id.clone(), Vec::new());
        json!({"op": "section.add", "section": wire, "place": self.section_place(&section.id, &section.region, index)})
    }

    /// An item into a band. A workspace has one place: its item moves there (or is adopted there).
    fn add(&mut self, item: &LayoutItem, section: &str, index: i64) -> Result<Vec<Value>, Gap> {
        if item.item_ref.kind == "workspace" {
            let r = workspace_ref(&item.item_ref.value).ok_or(Gap::UnknownItem)?;
            // A pending-only placement (no confirmed record) is adopted again, so this change does not depend on it.
            let shown = self
                .request
                .shown
                .as_ref()
                .and_then(|s| s.items.iter().find(|p| p.workspace == r))
                .map(|p| p.item.as_str())
                .filter(|id| self.records.contains_key(id));
            let placed = shown.map(str::to_owned).or_else(|| {
                self.request
                    .records
                    .items
                    .iter()
                    .find(|i| i.workspace.as_ref() == Some(&r))
                    .map(|i| i.id.clone())
            });
            if let Some(placed) = placed {
                if section == WORKSPACES {
                    let Some(record) = self.record(&placed) else { return Ok(Vec::new()) };
                    return Ok(self.back_to_machine(record));
                }
                let to = self.target(section, index, &placed);
                return Ok(vec![json!({"op": "move", "items": [placed], "to": to})]);
            }
            let wire_ref = json!({"session_id": r.session_id, "workspace_id": r.workspace_id});
            if section == WORKSPACES {
                return Ok(vec![json!({"op": "adopt", "refs": [wire_ref]})]);
            }
            let to = self.target(section, index, &adopted_id(&r));
            return Ok(vec![json!({"op": "adopt", "refs": [wire_ref], "to": to})]);
        }
        if section == WORKSPACES {
            return Err(Gap::Unsupported);
        }
        let mut wire = json!({"id": item.id, "body": body(item), "shows_label": item.shows_label});
        if let Some(span) = item.span {
            put(&mut wire, "span", json!(span));
        }
        // A link, tab or app pinned in one space is that space's; other bands are not per space.
        if section == PINNED && item.item_ref.belongs_to_a_space() {
            let room =
                item.room.as_deref().or(self.request.item_rooms.get(&item.id).map(String::as_str));
            if let Some(room) = room.or(self.request.room.as_deref()) {
                put(&mut wire, "extra", json!({"room": room}));
            }
        }
        let to = self.target(section, index, &item.id);
        Ok(vec![json!({"op": "item.add", "item": wire, "to": to})])
    }

    /// A band item out of its band: a workspace or group goes back to its machine section; any other is removed.
    fn remove(&mut self, record: &Record) -> Vec<Value> {
        if self.in_machine_section(record) {
            return Vec::new();
        }
        if record.workspace.is_some() || record.group {
            self.back_to_machine(record)
        } else {
            self.drop_item(&record.id, json!({"op": "item.remove", "id": record.id}))
        }
    }

    fn back_to_machine(&mut self, record: &Record) -> Vec<Value> {
        if self.in_machine_section(record) {
            return Vec::new();
        }
        self.drop_item(&record.id, json!({"op": "unpin", "items": [record.id]}))
    }

    fn drop_item(&mut self, id: &str, op: Value) -> Vec<Value> {
        for list in self.siblings.values_mut() {
            list.retain(|x| x != id);
        }
        vec![op]
    }

    /// Where an item lands at `index` (counted without it) of a band section: before the item shown there,
    /// else the section's end. The planned order takes the item at once.
    fn target(&mut self, section: &str, index: i64, moving: &str) -> Value {
        for list in self.siblings.values_mut() {
            list.retain(|x| x != moving);
        }
        let mut list = self.siblings.get(section).cloned().unwrap_or_default();
        let mut to = json!({"section": section});
        match usize::try_from(index).ok().filter(|&i| i < list.len()) {
            Some(i) => {
                put(&mut to, "before", json!(list.get(i)));
                list.insert(i, moving.to_owned());
            }
            None => list.push(moving.to_owned()),
        }
        self.siblings.insert(section.to_owned(), list);
        to
    }

    /// Where a section lands among its region's sections (counted without it, as the bands show them). The
    /// workspace list stands for the machine sections and is the first of them.
    fn section_place(&self, id: &str, region: &str, index: i64) -> Value {
        let mut place = json!({"region": region});
        let others: Vec<&BandSection> =
            self.request.layout.iter().filter(|s| s.region == region && s.id != id).collect();
        let Some(anchor) = usize::try_from(index).ok().and_then(|i| others.get(i)) else {
            return place;
        };
        if anchor.id != WORKSPACES {
            put(&mut place, "before", json!(anchor.id));
        } else if let Some(first) =
            self.request.shown.as_ref().and_then(|s| s.machine_order.first())
        {
            put(&mut place, "before", json!(first));
        } else {
            put(&mut place, "index", json!(index));
        }
        place
    }
}

#[cfg(test)]
#[path = "sidebar_layout_ops_tests.rs"]
mod tests;

/// Sets `key` on a JSON object (a no-op on anything else; every caller passes one).
fn put(object: &mut Value, key: &str, value: Value) {
    if let Some(map) = object.as_object_mut() {
        map.insert(key.to_owned(), value);
    }
}
