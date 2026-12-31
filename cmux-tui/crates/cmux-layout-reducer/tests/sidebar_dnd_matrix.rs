//! The sidebar's drag matrix as a test: every kind of row that can be dragged, aimed at every place
//! a row can rest or be aimed at, with the wanted result of each cell
//! (`data/sidebar_dnd_matrix.json`, 15 kinds of source by 48 places).
//!
//! A cell is run the way a drag runs: the document's rows without the dragged ones, the acceptance
//! table of the drag (`drag_begin`), the slots of those rows, the drop geometry's answer for the
//! pointer, and the move it names applied by the reducer. The cell is green when the rows rest
//! where the table says and the offered gap named that place. One place is asked with the card's
//! edges first, as the app asks it: the strip under a group's last member, where a card resting in
//! the gap is inside the group and a card past it is outside.
//!
//! The wanted results come from one model of the rules (`data/sidebar_dnd_matrix_model.py`, which
//! does not read this crate), so a cell is a second opinion on the reducer and not a copy of it.
//! When a rule changes, change the model and write the cells again.
//!
//! `data/sidebar_dnd_matrix_known_red.txt` lists the cells that are red today, one per line with
//! what is wrong. The test fails when a cell outside that list is red, so nothing turns red unseen.
//! A listed cell that is green is printed (`FIXED`) and fails only with
//! `SIDEBAR_DND_MATRIX_STRICT=1`: several fixes land on the list at once, and a fix does not have
//! to edit the list in its own commit. The list is cut down after each of them.
//!
//! `-- --nocapture` prints every cell's result.

use std::collections::{BTreeMap, BTreeSet, HashMap};

use cmux_layout_reducer::sidebar_doc::accept::{self, Acceptance};
use cmux_layout_reducer::sidebar_doc::reduce::{apply_in_place, check};
use cmux_layout_reducer::sidebar_doc::view::{LiveWorkspace, Row, ViewRequest, view};
use cmux_layout_reducer::sidebar_doc::{
    Body, Doc, Item, ItemId, Op, PINNED_IN_GROUP_KEY, PINNED_SECTION_ID, Section, Target,
    WorkspaceRef, machine_section_id, order_key, workspace_item_id,
};
use cmux_layout_reducer::{sidebar_drag_geometry as moving, sidebar_drop_geometry as kept};
use serde::Deserialize;
use serde_json::Value;

const MATRIX: &str = include_str!("data/sidebar_dnd_matrix.json");
const KNOWN_RED: &str = include_str!("data/sidebar_dnd_matrix_known_red.txt");
const RAW_KNOWN_RED: &str = include_str!("data/sidebar_dnd_matrix_raw_known_red.txt");

/// The one machine of the matrix session.
const SESSION: &str = "desk";
const ROW_HEIGHT: f64 = 20.0;
/// Rows 4 points apart, and rows that touch.
const SPACED: f64 = 24.0;
const TOUCHING: f64 = 20.0;
const WIDTH: f64 = 300.0;
/// The pointer's x: the middle of the row, where a hand holds a card.
const POINTER_X: f64 = 150.0;
const INDENT_STEP: f64 = 16.0;

#[derive(Debug, Deserialize)]
struct Matrix {
    fixtures: BTreeMap<String, Fixture>,
    cells: Vec<Cell>,
}

#[derive(Debug, Clone, Deserialize)]
struct Fixture {
    band: Vec<String>,
    list: Vec<String>,
    groups: BTreeMap<String, Group>,
}

#[derive(Debug, Clone, Deserialize)]
struct Group {
    members: Vec<String>,
    #[serde(default)]
    pinned: Vec<String>,
    #[serde(default)]
    folded: bool,
}

/// The order of every container, by the session's names.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
struct Snapshot {
    band: Vec<String>,
    list: Vec<String>,
    groups: BTreeMap<String, Vec<String>>,
    pinned_in_group: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
struct Rests {
    container: String,
    index: usize,
}

#[derive(Debug, Clone, Deserialize)]
struct Cell {
    id: String,
    fixture: String,
    drag: Vec<String>,
    row: Option<String>,
    part: String,
    code: String,
    after: Option<Snapshot>,
    rests: Option<Rests>,
}

fn matrix() -> Matrix {
    serde_json::from_str(MATRIX).expect("the matrix parses")
}

impl Fixture {
    fn is_group(&self, name: &str) -> bool {
        self.groups.contains_key(name)
    }

    fn item(&self, name: &str) -> ItemId {
        if self.is_group(name) {
            name.to_string()
        } else {
            workspace_item_id(&WorkspaceRef::new(SESSION, name))
        }
    }

    /// The container a name sits in: `band`, `list` or its group.
    fn container(&self, name: &str) -> String {
        if self.band.iter().any(|n| n == name) {
            return "band".into();
        }
        if self.list.iter().any(|n| n == name) {
            return "list".into();
        }
        self.groups
            .iter()
            .find(|(_, group)| group.members.iter().any(|n| n == name))
            .map(|(id, _)| id.clone())
            .unwrap_or_else(|| panic!("{name} is in no container"))
    }

    fn snapshot(&self) -> Snapshot {
        let mut pinned: Vec<String> =
            self.groups.values().flat_map(|group| group.pinned.clone()).collect();
        pinned.sort();
        Snapshot {
            band: self.band.clone(),
            list: self.list.iter().filter(|name| !name.starts_with('x')).cloned().collect(),
            groups: self.groups.iter().map(|(id, g)| (id.clone(), g.members.clone())).collect(),
            pinned_in_group: pinned,
        }
    }

    /// The same session with `count` more plain workspaces in the list, before its last workspace.
    fn with_more(&self, count: usize) -> Fixture {
        let mut more = self.clone();
        let at = more.list.iter().position(|n| n == "w4").unwrap_or(more.list.len());
        let extra: Vec<String> = (0..count).map(|n| format!("x{n:04}")).collect();
        more.list.splice(at..at, extra);
        more
    }
}

/// The session's name of an item id.
fn name_of(id: &str) -> String {
    id.strip_prefix(&format!("itm_w_{SESSION}_")).unwrap_or(id).to_string()
}

fn place(
    items: &mut Vec<Item>,
    fixture: &Fixture,
    section: &str,
    parent: Option<&str>,
    names: &[String],
) {
    for (name, key) in names.iter().zip(order_key::spread(names.len())) {
        let mut item = match fixture.groups.get(name) {
            Some(group) => Item::new(
                name,
                section,
                Body::Group {
                    name: name.clone(),
                    color: None,
                    icon: None,
                    collapsed: group.folded,
                    profile: None,
                },
            ),
            None => Item::workspace(WorkspaceRef::new(SESSION, name), section),
        };
        item.parent = parent.map(str::to_string);
        item.order = key;
        let pinned_here = parent
            .and_then(|group| fixture.groups.get(group))
            .is_some_and(|group| group.pinned.iter().any(|n| n == name));
        if pinned_here {
            item.extra.insert(PINNED_IN_GROUP_KEY.into(), Value::Bool(true));
        }
        items.push(item);
        if let Some(group) = fixture.groups.get(name) {
            place(items, fixture, section, Some(name), &group.members);
        }
    }
}

fn document(fixture: &Fixture) -> Doc {
    let mut orders = order_key::spread(2).into_iter();
    let mut pinned = Section::pinned();
    pinned.order = orders.next().unwrap_or_default();
    let mut machine = Section::machine(SESSION);
    machine.order = orders.next().unwrap_or_default();
    let mut items = Vec::new();
    place(&mut items, fixture, PINNED_SECTION_ID, None, &fixture.band);
    place(&mut items, fixture, &machine_section_id(SESSION), None, &fixture.list);
    let doc = Doc::from_parts(1, vec![pinned, machine], items);
    if let Err(refusal) = check(&doc) {
        panic!("the session does not pass the document's invariants: {refusal}");
    }
    doc
}

fn snapshot(doc: &Doc, fixture: &Fixture) -> Snapshot {
    let names = |section: &str, parent: Option<&str>| -> Vec<String> {
        doc.list(section, parent)
            .map(|item| name_of(&item.id))
            .filter(|name| !name.starts_with('x'))
            .collect()
    };
    let groups = fixture
        .groups
        .keys()
        .map(|group| {
            let section = doc.item(group).map(|item| item.section.clone()).unwrap_or_default();
            (group.clone(), names(&section, Some(group)))
        })
        .collect();
    let mut pinned: Vec<String> = doc
        .items_unordered()
        .filter(|item| item.pinned_in_group())
        .map(|item| name_of(&item.id))
        .collect();
    pinned.sort();
    Snapshot {
        band: names(PINNED_SECTION_ID, None),
        list: names(&machine_section_id(SESSION), None),
        groups,
        pinned_in_group: pinned,
    }
}

fn rows(doc: &Doc) -> Vec<Row> {
    let live = doc
        .items_unordered()
        .filter_map(|item| item.body.workspace())
        .map(|reference| LiveWorkspace {
            session_id: reference.session_id.clone(),
            workspace_id: reference.workspace_id.clone(),
            title: None,
        })
        .collect();
    view(doc, &ViewRequest { live, ..ViewRequest::default() })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    Row,
    Group,
    Section,
}

/// One place the pointer can be over, as the app builds it from a list row
/// (`SidebarDocDrag.geometry`). An open group with no member is its header alone: the list draws no
/// row under it.
#[derive(Debug, Clone)]
struct Slot {
    key: String,
    item: Option<String>,
    section: String,
    parent: Option<String>,
    kind: Kind,
    collapsed: bool,
    y: f64,
}

/// The slots of the list drawn without the dragged rows, `pitch` points from one row's top to the
/// next.
fn slots(rows: &[Row], dragged: &BTreeSet<String>, pitch: f64) -> Vec<Slot> {
    let shown: Vec<&Row> = rows
        .iter()
        .filter(|row| {
            !dragged.contains(&row.key)
                && !row.parent.as_ref().is_some_and(|parent| dragged.contains(parent))
        })
        .collect();
    shown
        .iter()
        .enumerate()
        .map(|(index, row)| {
            let kind = match row.kind.as_str() {
                "section" => Kind::Section,
                "group" => Kind::Group,
                _ => Kind::Row,
            };
            Slot {
                key: row.key.clone(),
                item: if kind == Kind::Section { None } else { row.item.clone() },
                section: row.section.clone(),
                parent: row.parent.clone(),
                kind,
                collapsed: row.collapsed,
                y: index as f64 * pitch,
            }
        })
        .collect()
}

/// The pointer's y for a cell's aim, or none when the aimed row is not drawn (it is one of the
/// dragged rows).
fn pointer_y(slots: &[Slot], fixture: &Fixture, cell: &Cell, pitch: f64) -> Option<f64> {
    let under = ROW_HEIGHT + (pitch - ROW_HEIGHT) / 2.0;
    let Some(row) = &cell.row else {
        return slots.last().map(|last| last.y + ROW_HEIGHT + 200.0);
    };
    let offset = match cell.part.as_str() {
        "upper" => 5.0,
        "lower" => 15.0,
        "top" => 2.0,
        "mid" => 10.0,
        "bottom" => 18.0,
        "under" => under,
        other => panic!("{}: no such part {other}", cell.id),
    };
    let key = fixture.item(row);
    slots.iter().find(|slot| slot.key == key).map(|slot| slot.y + offset)
}

fn table(doc: &Doc, rows: &[Row], dragged: &[ItemId]) -> BTreeMap<String, Acceptance> {
    accept::drag_begin(doc, rows, dragged)
}

/// The request the app sends the geometry it asks on every move (`sidebar_drag_geometry`, the op
/// itself), with one question.
fn moving_request(
    slots: &[Slot],
    table: &BTreeMap<String, Acceptance>,
    query: moving::Query,
) -> moving::Request {
    moving::Request {
        slots: slots
            .iter()
            .map(|slot| moving::Slot {
                key: slot.key.clone(),
                item: slot.item.clone(),
                section: slot.section.clone(),
                parent: slot.parent.clone(),
                frame: moving::Rect { x: 0.0, y: slot.y, width: WIDTH, height: ROW_HEIGHT },
                kind: match slot.kind {
                    Kind::Row => moving::SlotKind::Row,
                    Kind::Group => moving::SlotKind::Group,
                    Kind::Section => moving::SlotKind::Section,
                },
                collapsed: slot.collapsed,
            })
            .collect(),
        acceptance: table
            .iter()
            .map(|(key, got)| {
                let entry = moving::Acceptance {
                    before: got.before,
                    into: got.into,
                    after: got.after,
                    refusal: got.refusal.clone(),
                };
                (key.clone(), entry)
            })
            .collect(),
        outline: Some(moving::Outline {
            indent: moving::Indent {
                step: INDENT_STEP,
                minimum_label_width: 150.0,
                max_visual_levels: 6,
                indents_top_level: false,
            },
            leading: 0.0,
            width: WIDTH,
        }),
        home: None,
        queries: vec![query],
    }
}

/// What that geometry answers for the pointer at `y`.
fn moving_target(
    slots: &[Slot],
    table: &BTreeMap<String, Acceptance>,
    y: f64,
) -> (Option<Target>, Option<String>) {
    let request = moving_request(slots, table, moving::Query::Hit { x: POINTER_X, y });
    match moving::respond(&request).answers.into_iter().next() {
        Some(moving::Answer::Hit { hit: Some(hit), .. }) => {
            let hit = *hit;
            let target = hit.target.map(|t| Target {
                section: t.section,
                parent: t.parent,
                before: t.before,
                after: t.after,
                index: t.index,
            });
            (target, hit.refusal)
        }
        _ => (None, None),
    }
}

/// The y that geometry hit-tests a resting card at (`edge_y`).
fn moving_edge_y(
    slots: &[Slot],
    table: &BTreeMap<String, Acceptance>,
    card: &Resting,
) -> Option<f64> {
    let query = moving::Query::EdgeY {
        top: card.top,
        bottom: card.bottom,
        x: POINTER_X,
        moving_up: false,
        gap_y: Some(card.gap_y),
        gap_height: card.gap_height,
        current: Some(moving::Target {
            section: card.section.clone(),
            parent: card.parent.clone(),
            before: None,
            after: card.after.clone(),
            index: None,
        }),
        reversing: false,
    };
    match moving::respond(&moving_request(slots, table, query)).answers.into_iter().next() {
        Some(moving::Answer::EdgeY { edge_y }) => edge_y,
        _ => None,
    }
}

/// The geometry kept for the whole drag (`sidebar_drop_geometry`).
fn kept_geometry(slots: &[Slot], table: &BTreeMap<String, Acceptance>) -> kept::Geometry {
    let kept_slots = slots
        .iter()
        .map(|slot| kept::Slot {
            key: slot.key.clone(),
            item: slot.item.clone(),
            section: slot.section.clone(),
            parent: slot.parent.clone(),
            frame: kept::Frame::new(0.0, slot.y, WIDTH, ROW_HEIGHT),
            kind: match slot.kind {
                Kind::Row => kept::Kind::Row,
                Kind::Group => kept::Kind::Group,
                Kind::Section => kept::Kind::Section,
            },
            collapsed: slot.collapsed,
        })
        .collect();
    let acceptance: HashMap<String, kept::Acceptance> = table
        .iter()
        .map(|(key, got)| {
            let entry = kept::Acceptance {
                before: got.before,
                into: got.into,
                after: got.after,
                refusal: got.refusal.clone(),
            };
            (key.clone(), entry)
        })
        .collect();
    let outline =
        kept::Outline { indent: kept::Indent::new(INDENT_STEP), leading: 0.0, width: WIDTH };
    kept::Geometry::new(kept_slots, acceptance).with_outline(Some(outline))
}

/// What that geometry answers for the pointer at `y`.
fn kept_target(slots: &[Slot], table: &BTreeMap<String, Acceptance>, y: f64) -> Option<Target> {
    kept_geometry(slots, table).hit(POINTER_X, y).and_then(|hit| hit.target).map(|t| Target {
        section: t.section,
        parent: t.parent,
        before: t.before,
        after: t.after,
        index: t.index.map(i64::from),
    })
}

/// The y that geometry hit-tests a resting card at (`edge_y`).
fn kept_edge_y(
    slots: &[Slot],
    table: &BTreeMap<String, Acceptance>,
    card: &Resting,
) -> Option<f64> {
    kept_geometry(slots, table).edge_y(&kept::Edge {
        top: card.top,
        bottom: card.bottom,
        x: POINTER_X,
        moving_up: false,
        gap_y: Some(card.gap_y),
        gap_height: card.gap_height,
        current: Some(kept::Target {
            section: card.section.clone(),
            parent: card.parent.clone(),
            before: None,
            after: card.after.clone(),
            index: None,
        }),
        reversing: false,
    })
}

/// A card resting in the gap it opened under a group's last member: the drop it shows is "after
/// that member, in the group".
struct Resting {
    top: f64,
    bottom: f64,
    gap_y: f64,
    gap_height: f64,
    section: String,
    parent: Option<String>,
    after: Option<String>,
}

/// The resting card of a cell aimed at the strip under a group's last member, when the table says
/// the dragged rows rest last in that group. That strip is two places by where the card is
/// (inside the group while the card rests in the gap, outside once it has passed it), so the app
/// never asks it with the pointer alone: it asks with the card's edges first. The card is one row
/// tall and sits in the gap right under the member. A drag the group's end does not take opens no
/// gap there to rest in, and is asked with the pointer like every other cell.
fn resting(slots: &[Slot], fixture: &Fixture, cell: &Cell, pitch: f64) -> Option<Resting> {
    if cell.part != "under" || cell.code != "ok" {
        return None;
    }
    let key = fixture.item(cell.row.as_ref()?);
    let slot = slots.iter().find(|slot| slot.key == key)?;
    let group = slot.parent.as_deref().filter(|_| slot.kind == Kind::Row)?;
    if cell.rests.as_ref().is_none_or(|rests| rests.container != group) {
        return None;
    }
    let top = slot.y + pitch;
    Some(Resting {
        top,
        bottom: top + ROW_HEIGHT,
        gap_y: top,
        gap_height: pitch,
        section: slot.section.clone(),
        parent: slot.parent.clone(),
        after: slot.item.clone(),
    })
}

/// The dragged items in the order the list draws them.
fn dragged_items(fixture: &Fixture, rows: &[Row], cell: &Cell) -> Vec<ItemId> {
    let mut items: Vec<ItemId> = cell.drag.iter().map(|name| fixture.item(name)).collect();
    items.sort_by_key(|id| rows.iter().position(|row| row.key == *id).unwrap_or(usize::MAX));
    items
}

/// The document after `dragged` is dropped at `target` (none: no drop).
fn dropped(fixture: &Fixture, dragged: &[ItemId], target: Option<&Target>) -> Result<Doc, String> {
    let mut doc = document(fixture);
    let Some(target) = target else { return Ok(doc) };
    let mut minted = 0;
    let mut mint = || {
        minted += 1;
        format!("itm_minted_{minted}")
    };
    let op = Op::Move { items: dragged.to_vec(), to: target.clone() };
    apply_in_place(&mut doc, &[op], &mut mint)
        .map_err(|refusal| format!("the reducer refuses the drop the gap offered ({refusal})"))?;
    check(&doc).map_err(|refusal| format!("the drop breaks the document ({refusal})"))?;
    Ok(doc)
}

/// Whether an item is pinned: at the band's top level, or pinned inside its group.
fn is_pinned(item: &Item) -> bool {
    (item.section == PINNED_SECTION_ID && item.parent.is_none()) || item.pinned_in_group()
}

/// Whether each dragged row kept its pin: a drag never pins or unpins.
fn pins_kept(fixture: &Fixture, cell: &Cell, doc: &Doc) -> Result<(), String> {
    for name in &cell.drag {
        let was = fixture.container(name);
        let was_pinned = was == "band"
            || fixture.groups.get(&was).is_some_and(|group| group.pinned.iter().any(|n| n == name));
        let Some(item) = doc.item(&fixture.item(name)) else {
            return Err(format!("{name} is gone"));
        };
        if was_pinned && !is_pinned(item) {
            return Err(format!("{name} was pinned and the drag unpinned it"));
        }
        if !was_pinned && is_pinned(item) {
            return Err(format!("{name} was not pinned and the drag pinned it"));
        }
    }
    Ok(())
}

/// Whether the place the gap named is where the rows came to rest. A target whose anchor the
/// reducer moved the row away from drew its gap in the wrong place (R5: the indicator is the drop).
fn gap_is_the_drop(target: &Target, dragged: &[ItemId], doc: &Doc) -> Result<(), String> {
    let (Some(first), Some(last)) = (dragged.first(), dragged.last()) else { return Ok(()) };
    let siblings: Vec<ItemId> =
        doc.list(&target.section, target.parent.as_deref()).map(|item| item.id.clone()).collect();
    let at = |id: &ItemId| siblings.iter().position(|sibling| sibling == id);
    let (Some(first_at), Some(last_at)) = (at(first), at(last)) else {
        return Err("the gap named a container the row did not come to rest in".into());
    };
    if let Some(before) = &target.before
        && siblings.get(last_at + 1) != Some(before)
    {
        return Err(format!(
            "the gap opened before {} and the row rests at {} of {}",
            name_of(before),
            first_at + 1,
            siblings.len()
        ));
    }
    if let Some(after) = &target.after
        && (first_at == 0 || siblings.get(first_at - 1) != Some(after))
    {
        return Err(format!(
            "the gap opened after {} and the row rests at {} of {}",
            name_of(after),
            first_at + 1,
            siblings.len()
        ));
    }
    Ok(())
}

fn brief(snapshot: &Snapshot, fixture: &Fixture, cell: &Cell) -> String {
    let mut containers: BTreeSet<String> = BTreeSet::new();
    for name in &cell.drag {
        containers.insert(fixture.container(name));
        for (group, members) in &snapshot.groups {
            if members.contains(name) {
                containers.insert(group.clone());
            }
        }
        if snapshot.band.contains(name) {
            containers.insert("band".into());
        }
        if snapshot.list.contains(name) {
            containers.insert("list".into());
        }
    }
    let mut parts = Vec::new();
    for container in containers {
        let rows = match container.as_str() {
            "band" => snapshot.band.join(" "),
            "list" => snapshot.list.join(" "),
            group => snapshot.groups.get(group).map(|m| m.join(" ")).unwrap_or_default(),
        };
        parts.push(format!("{container}[{rows}]"));
    }
    let pinned: Vec<&String> =
        cell.drag.iter().filter(|name| snapshot.pinned_in_group.contains(name)).collect();
    if !pinned.is_empty() {
        parts.push(format!("pinned-in-group{pinned:?}"));
    }
    parts.join(" ")
}

/// What is wrong with a cell: a short kind (the known-red file's second column) and the detail.
type Red = (&'static str, String);

fn has_group(fixture: &Fixture, cell: &Cell) -> bool {
    cell.drag.iter().any(|name| fixture.is_group(name))
}

/// A cell whose dragged rows are workspaces: the row geometry decides, as in the app.
fn run_row_cell(fixture: &Fixture, cell: &Cell, pitch: f64) -> Result<Snapshot, Red> {
    let doc = document(fixture);
    let rows = rows(&doc);
    let dragged = dragged_items(fixture, &rows, cell);
    let own: BTreeSet<String> = dragged.iter().cloned().collect();
    let slots = slots(&rows, &own, pitch);
    let wanted = cell.after.clone().unwrap_or_else(|| fixture.snapshot());
    let Some(y) = pointer_y(&slots, fixture, cell, pitch) else {
        // Aimed at a dragged row: the card is over its own place.
        return Ok(snapshot(&doc, fixture));
    };
    let table = table(&doc, &rows, &dragged);
    let y = match resting(&slots, fixture, cell, pitch) {
        Some(card) => {
            let moved = moving_edge_y(&slots, &table, &card);
            let held = kept_edge_y(&slots, &table, &card);
            if moved != held {
                return Err((
                    "two-geometries",
                    format!(
                        "a card resting in the gap is hit-tested at {moved:?} by the geometry \
                         asked per move and at {held:?} by the one kept per drag"
                    ),
                ));
            }
            moved.unwrap_or(y)
        }
        None => y,
    };
    let (target, _) = moving_target(&slots, &table, y);
    let other = kept_target(&slots, &table, y);
    if other != target {
        return Err((
            "two-geometries",
            format!(
                "the geometry asked per move says {target:?}, the one kept per drag says {other:?}"
            ),
        ));
    }
    let after = dropped(fixture, &dragged, target.as_ref()).map_err(|why| ("refused-late", why))?;
    let got = snapshot(&after, fixture);
    let exact = !matches!(cell.code.as_str(), "n" | "x");
    // The rows are where the table wants them and only the pin differs: the place is right, the pin
    // is not.
    let placed =
        exact && got.band == wanted.band && got.list == wanted.list && got.groups == wanted.groups;
    pins_kept(fixture, cell, &after).map_err(|why| (if placed { "pin" } else { "kind" }, why))?;
    // A place that does not take the row: where the drop goes instead waits for the nearest-place
    // rule.
    if !exact {
        return Ok(got);
    }
    if got != wanted {
        return Err((
            "place",
            format!("wanted {} got {}", brief(&wanted, fixture, cell), brief(&got, fixture, cell)),
        ));
    }
    if let Some(target) = &target
        && got != fixture.snapshot()
        && cell.drag.len() == 1
    {
        gap_is_the_drop(target, &dragged, &after).map_err(|why| ("gap", why))?;
    }
    Ok(got)
}

/// The zone of the aimed row a cell's pointer is in: the row's key and before, into or after.
fn aimed_zone(fixture: &Fixture, cell: &Cell, doc: &Doc) -> Option<(String, &'static str)> {
    let row = cell.row.as_ref()?;
    let key = fixture.item(row);
    let section = doc.item(row).map(|item| item.section.clone()).unwrap_or_default();
    let open = fixture.groups.get(row).is_some_and(|group| !group.folded);
    Some(match cell.part.as_str() {
        "upper" | "top" => (key, "before"),
        "mid" => (key, "into"),
        // The lower quarter of an open header: first in the group.
        "bottom" if open => match doc.list(&section, Some(row)).next() {
            Some(first) => (first.id.clone(), "before"),
            None => (key, "into"),
        },
        _ => (key, "after"),
    })
}

fn accepts(table: &BTreeMap<String, Acceptance>, key: &str, zone: &str) -> bool {
    table.get(key).is_some_and(|got| match zone {
        "before" => got.before,
        "into" => got.into,
        _ => got.after,
    })
}

/// A cell whose dragged rows hold a group. The app moves a group by its own drag (blocks and
/// slots), which reads the same acceptance table; so the table is asked whether the wanted place is
/// offered, and the reducer whether the move leaves the wanted order.
fn run_group_cell(fixture: &Fixture, cell: &Cell) -> Result<Snapshot, Red> {
    let doc = document(fixture);
    let rows = rows(&doc);
    let dragged = dragged_items(fixture, &rows, cell);
    let table = table(&doc, &rows, &dragged);
    let wanted = cell.after.clone().unwrap_or_else(|| fixture.snapshot());
    let own: BTreeSet<&String> = cell.drag.iter().collect();
    if cell.code == "xx" {
        let taken: Vec<&String> = table
            .iter()
            .filter(|(key, got)| !dragged.contains(key) && (got.before || got.into || got.after))
            .map(|(key, _)| key)
            .collect();
        return if taken.is_empty() {
            Ok(fixture.snapshot())
        } else {
            Err(("offered", format!("pinned and unpinned rows in one drag are taken at {taken:?}")))
        };
    }
    if matches!(cell.code.as_str(), "x" | "n") {
        if let Some((key, zone)) = aimed_zone(fixture, cell, &doc)
            && !dragged.contains(&key)
            && accepts(&table, &key, zone)
        {
            return Err((
                "offered",
                format!("{zone} {} takes the drop and must not", name_of(&key)),
            ));
        }
        return Ok(fixture.snapshot());
    }
    let (Some(rests), true) = (&cell.rests, wanted != fixture.snapshot()) else {
        return Ok(fixture.snapshot());
    };
    // The wanted place among the rows that stay: the row before it and the row after it.
    let stay: Vec<String> = match rests.container.as_str() {
        "band" => fixture.band.clone(),
        "list" => fixture.list.clone(),
        other => return Err(("place", format!("a group is wanted inside {other}"))),
    }
    .into_iter()
    .filter(|name| !own.contains(name))
    .collect();
    let section = if rests.container == "band" {
        PINNED_SECTION_ID.to_string()
    } else {
        machine_section_id(SESSION)
    };
    let previous = rests.index.checked_sub(1).and_then(|at| stay.get(at));
    let next = stay.get(rests.index);
    let offered = previous.is_some_and(|name| accepts(&table, &fixture.item(name), "after"))
        || next.is_some_and(|name| accepts(&table, &fixture.item(name), "before"));
    if !offered {
        let reason = previous
            .or(next)
            .and_then(|name| table.get(&fixture.item(name)))
            .and_then(|got| got.refusal.clone())
            .unwrap_or_default();
        return Err((
            "not-offered",
            format!(
                "no gap between {} and {} ({reason})",
                previous.map_or("the top", String::as_str),
                next.map_or("the end", String::as_str)
            ),
        ));
    }
    let target = Target {
        section,
        before: next.map(|name| fixture.item(name)),
        after: if next.is_none() { previous.map(|name| fixture.item(name)) } else { None },
        ..Target::default()
    };
    let after = dropped(fixture, &dragged, Some(&target)).map_err(|why| ("refused-late", why))?;
    pins_kept(fixture, cell, &after).map_err(|why| ("kind", why))?;
    let got = snapshot(&after, fixture);
    if got != wanted {
        return Err((
            "place",
            format!("wanted {} got {}", brief(&wanted, fixture, cell), brief(&got, fixture, cell)),
        ));
    }
    Ok(got)
}

fn run(fixture: &Fixture, cell: &Cell, pitch: f64) -> Result<Snapshot, Red> {
    if has_group(fixture, cell) {
        run_group_cell(fixture, cell)
    } else {
        run_row_cell(fixture, cell, pitch)
    }
}

/// Whether a listed cell that is green fails the test (`SIDEBAR_DND_MATRIX_STRICT=1`), as it does
/// when the list is cut down.
fn strict() -> bool {
    std::env::var("SIDEBAR_DND_MATRIX_STRICT").is_ok_and(|value| value == "1")
}

/// The known-red file: `cell id`, a tab, the kind of red; `#` starts a comment.
fn known_red(text: &str) -> BTreeMap<String, String> {
    text.lines()
        .map(|line| line.split('#').next().unwrap_or_default().trim())
        .filter(|line| !line.is_empty())
        .map(|line| {
            let mut fields = line.split('\t');
            let id = fields.next().unwrap_or_default().trim().to_string();
            let kind = fields.next().unwrap_or_default().trim().to_string();
            (id, kind)
        })
        .collect()
}

#[test]
fn every_cell_of_the_drag_matrix_rests_where_the_table_says() {
    let matrix = matrix();
    assert_eq!(matrix.cells.len(), 720, "15 kinds of source by 48 places");
    let known = known_red(KNOWN_RED);
    let mut red: BTreeMap<String, Red> = BTreeMap::new();
    for cell in &matrix.cells {
        let fixture = &matrix.fixtures[&cell.fixture];
        match run(fixture, cell, SPACED) {
            Ok(_) => println!("GREEN\t{}", cell.id),
            Err((kind, detail)) => {
                println!("RED\t{}\t{kind}\t{detail}", cell.id);
                red.insert(cell.id.clone(), (kind, detail));
            }
        }
    }
    let new: Vec<String> = red
        .iter()
        .filter(|(id, _)| !known.contains_key(*id))
        .map(|(id, (kind, detail))| format!("{id}\t{kind}\t{detail}"))
        .collect();
    let fixed: Vec<&String> = known.keys().filter(|id| !red.contains_key(*id)).collect();
    for id in &fixed {
        println!("FIXED\t{id}");
    }
    println!(
        "drag matrix: {} cells, {} green, {} red ({} known, {} of them green now)",
        matrix.cells.len(),
        matrix.cells.len() - red.len(),
        red.len(),
        known.len(),
        fixed.len()
    );
    assert!(
        new.is_empty(),
        "{} cells are red and not in sidebar_dnd_matrix_known_red.txt:\n{}",
        new.len(),
        new.join("\n")
    );
    assert!(
        !strict() || fixed.is_empty(),
        "{} cells are green now: take them out of sidebar_dnd_matrix_known_red.txt:\n{fixed:?}",
        fixed.len()
    );
}

/// State S3 of the table: 1,500 more workspaces in the list change no answer.
#[test]
fn a_list_of_1500_more_workspaces_changes_no_answer() {
    let matrix = matrix();
    let mut differ = Vec::new();
    for cell in &matrix.cells {
        let fixture = &matrix.fixtures[&cell.fixture];
        if has_group(fixture, cell) || cell.fixture != "base" {
            continue;
        }
        let small = run(fixture, cell, SPACED).map_err(|(kind, _)| kind);
        let large = run(&fixture.with_more(1500), cell, SPACED).map_err(|(kind, _)| kind);
        if small != large {
            differ.push(format!("{}: {small:?} with 13 rows, {large:?} with 1,513", cell.id));
        }
    }
    assert!(
        differ.is_empty(),
        "{} cells change with the list's length:\n{}",
        differ.len(),
        differ.join("\n")
    );
}

/// Rows that touch and rows 4 points apart give the same answers: no answer hangs on the space
/// between rows. The cells aimed at the strip between two rows are left out: rows that touch have
/// no strip.
#[test]
fn rows_that_touch_change_no_answer() {
    let matrix = matrix();
    let mut differ = Vec::new();
    for cell in &matrix.cells {
        let fixture = &matrix.fixtures[&cell.fixture];
        if has_group(fixture, cell) || cell.part == "under" {
            continue;
        }
        let spaced = run(fixture, cell, SPACED).map_err(|(kind, _)| kind);
        let touching = run(fixture, cell, TOUCHING).map_err(|(kind, _)| kind);
        if spaced != touching {
            differ.push(format!("{}: {spaced:?} spaced, {touching:?} touching", cell.id));
        }
    }
    assert!(
        differ.is_empty(),
        "{} cells change when rows touch:\n{}",
        differ.len(),
        differ.join("\n")
    );
}

/// Every place a raw move can name (the CLI, MCP and socket `sidebar.move`, which stay free): each
/// item of the session moved to each index of each container.
fn raw_targets(fixture: &Fixture) -> Vec<(String, Target)> {
    let mut targets = Vec::new();
    let mut add = |container: &str, section: String, parent: Option<String>, len: usize| {
        for index in 0..=len {
            let target = Target {
                section: section.clone(),
                parent: parent.clone(),
                index: Some(index as i64),
                ..Target::default()
            };
            targets.push((container.to_string(), target));
        }
    };
    add("band", PINNED_SECTION_ID.to_string(), None, fixture.band.len());
    add("list", machine_section_id(SESSION), None, fixture.list.len());
    for (name, group) in &fixture.groups {
        let section = if fixture.band.contains(name) {
            PINNED_SECTION_ID.to_string()
        } else {
            machine_section_id(SESSION)
        };
        add(name, section, Some(name.clone()), group.members.len());
    }
    targets
}

/// What a raw move must leave true, wherever it was aimed. No other item's pin changes. The moved
/// item keeps its pin when it goes into a group: a pinned row is a pinned member there, an unpinned
/// one stays unpinned. A move to the band's or the list's top level is the document's own pin and
/// unpin (a row at the band's top level is pinned, one at the list's is not), and a group put
/// inside a group has no pin to keep; both are free. In every group the pinned members are one run
/// at the top.
fn raw_move_keeps_the_pins(
    fixture: &Fixture,
    name: &str,
    container: &str,
    target: &Target,
) -> Result<(), String> {
    let moved = fixture.item(name);
    let free = target.parent.is_none() || fixture.is_group(name);
    debug_assert_eq!(target.parent.is_none(), container == "band" || container == "list");
    let before = document(fixture);
    let mut doc = document(fixture);
    let mut minted = 0;
    let mut mint = || {
        minted += 1;
        format!("itm_minted_{minted}")
    };
    let op = Op::Move { items: vec![moved.clone()], to: target.clone() };
    if apply_in_place(&mut doc, &[op], &mut mint).is_err() {
        // A refusal changes nothing; which moves are refused is not this test's question.
        return Ok(());
    }
    check(&doc).map_err(|refusal| format!("the move breaks the document ({refusal})"))?;
    for was in before.items_unordered() {
        let Some(now) = doc.item(&was.id) else {
            return Err(format!("{} is gone", name_of(&was.id)));
        };
        if free && was.id == moved {
            continue;
        }
        if is_pinned(was) != is_pinned(now) {
            let change = if is_pinned(now) { "pinned" } else { "unpinned" };
            return Err(format!("the move {change} {}", name_of(&was.id)));
        }
    }
    for group in fixture.groups.keys() {
        let section = doc.item(group).map(|item| item.section.clone()).unwrap_or_default();
        let pins: Vec<bool> = doc.list(&section, Some(group)).map(Item::pinned_in_group).collect();
        if pins.windows(2).any(|pair| !pair[0] && pair[1]) {
            return Err(format!("{group}'s pinned members are no longer one run at its top"));
        }
    }
    Ok(())
}

/// A raw move is free to name any place. Into a group it keeps every pin, and it never splits a
/// group's pinned members. `data/sidebar_dnd_matrix_raw_known_red.txt` lists the `item>container`
/// pairs that break this today.
#[test]
fn a_raw_move_into_a_group_keeps_every_pin() {
    let matrix = matrix();
    let fixture = &matrix.fixtures["base"];
    let known = known_red(RAW_KNOWN_RED);
    let names: Vec<String> = fixture
        .band
        .iter()
        .chain(&fixture.list)
        .chain(fixture.groups.values().flat_map(|group| &group.members))
        .cloned()
        .collect();
    let mut red: BTreeMap<String, String> = BTreeMap::new();
    let mut pairs = BTreeSet::new();
    for name in &names {
        for (container, target) in raw_targets(fixture) {
            let pair = format!("{name}>{container}");
            pairs.insert(pair.clone());
            if let Err(why) = raw_move_keeps_the_pins(fixture, name, &container, &target) {
                red.entry(pair).or_insert(why);
            }
        }
    }
    for pair in &pairs {
        match red.get(pair) {
            Some(why) => println!("RAWRED\t{pair}\t{why}"),
            None => println!("RAWGREEN\t{pair}"),
        }
    }
    println!(
        "raw moves: {} item and container pairs, {} red ({} known)",
        pairs.len(),
        red.len(),
        known.len()
    );
    let new: Vec<String> = red
        .iter()
        .filter(|(pair, _)| !known.contains_key(*pair))
        .map(|(pair, why)| format!("{pair}\t{why}"))
        .collect();
    let fixed: Vec<&String> = known.keys().filter(|pair| !red.contains_key(*pair)).collect();
    for pair in &fixed {
        println!("RAWFIXED\t{pair}");
    }
    assert!(
        new.is_empty(),
        "{} raw moves break the pins and are not in sidebar_dnd_matrix_raw_known_red.txt:\n{}",
        new.len(),
        new.join("\n")
    );
    assert!(
        !strict() || fixed.is_empty(),
        "{} raw moves keep the pins now: take them out of sidebar_dnd_matrix_raw_known_red.txt:\n{fixed:?}",
        fixed.len()
    );
}

/// One card's travel, as the app runs a drag: each move asks the moving geometry for the card's edge
/// (`edge_y`, with the gap the list shows for the drop the drag holds, and the rows' own place named) and then
/// for the drop there. A drop the table refuses keeps the drop held, as the app keeps its last open gap.
struct Travel<'a> {
    slots: &'a [Slot],
    table: &'a BTreeMap<String, Acceptance>,
    home: moving::Target,
    held: Option<moving::Target>,
    changed_up: Option<bool>,
    top: f64,
}

impl Travel<'_> {
    /// Where the list opens the gap for `drop`: over the row it is before, or under the row (a group: its
    /// last drawn member) it is after. A drop into a group lights its header and opens none.
    fn gap(&self, drop: &moving::Target) -> Option<f64> {
        let of = |key: &String| self.slots.iter().find(|slot| slot.item.as_ref() == Some(key));
        if let Some(key) = &drop.before {
            return of(key).map(|slot| slot.y);
        }
        let key = drop.after.as_ref()?;
        let members = self.slots.iter().filter(|slot| slot.parent.as_ref() == Some(key));
        Some(members.map(|slot| slot.y).fold(of(key)?.y, f64::max) + SPACED)
    }

    fn ask(&self, query: moving::Query) -> Option<moving::Answer> {
        let mut request = moving_request(self.slots, self.table, query);
        request.home = Some(self.home.clone());
        moving::respond(&request).answers.into_iter().next()
    }

    /// Carries the card's top to `top` a point at a time.
    fn to(&mut self, top: f64) {
        while self.top != top {
            let up = top < self.top;
            self.top += if up { -1.0 } else { 1.0 };
            let edge = self.ask(moving::Query::EdgeY {
                top: self.top,
                bottom: self.top + ROW_HEIGHT,
                x: POINTER_X,
                moving_up: up,
                gap_y: self.held.as_ref().and_then(|drop| self.gap(drop)),
                gap_height: SPACED,
                current: self.held.clone(),
                reversing: self.changed_up.is_some_and(|was| was != up),
            });
            let Some(moving::Answer::EdgeY { edge_y: Some(y) }) = edge else { continue };
            let hit = self.ask(moving::Query::Hit { x: POINTER_X, y });
            let Some(moving::Answer::Hit { hit: Some(hit), .. }) = hit else { continue };
            let moving::Hit { target: drop, .. } = *hit;
            if drop.is_some() && drop != self.held {
                (self.held, self.changed_up) = (drop, Some(up));
            }
        }
    }
}

/// A travel, which no cell of the matrix is: a cell asks one point, with no place named as the rows' own, and
/// no source is its group's last member. Filmed 2026-12-08: the last member of an open pinned group, pressed,
/// carried down past the group's end and brought back to the point it was pressed at, left its group at the
/// release. Under a pinned group that ends the pinned rows it became the list's first row; with another
/// pinned group right under its own it went into that group.
///
/// The card turns most of a row, a row and a quarter, and two rows under its rest. At each turn the member
/// has left its group. Back at the press point the drag holds the member's own place again, and the reducer,
/// given that drop, moves nothing.
#[test]
fn a_pinned_groups_last_member_carried_past_the_end_and_back_rests_where_it_was() {
    let ends_the_band = matrix().fixtures["ends-open"].clone();
    let mut over_a_pinned_group = ends_the_band.clone();
    over_a_pinned_group.band = ["p1", "p2", "PGE", "p3", "PGA", "PGF"].map(String::from).to_vec();
    for fixture in [&ends_the_band, &over_a_pinned_group] {
        let doc = document(fixture);
        let rows = rows(&doc);
        let dragged = vec![fixture.item("a4")];
        let table = table(&doc, &rows, &dragged);
        let slots = slots(&rows, &dragged.iter().cloned().collect(), SPACED);
        let above = fixture.item("a3");
        let above = slots.iter().find(|slot| slot.key == above).expect("a3 is drawn");
        let home = moving::Target {
            section: above.section.clone(),
            parent: above.parent.clone(),
            before: None,
            after: above.item.clone(),
            index: None,
        };
        let rest = above.y + SPACED;
        let rests = |held: &Option<moving::Target>| {
            let drop = held.clone().map(|drop| Target {
                section: drop.section,
                parent: drop.parent,
                before: drop.before,
                after: drop.after,
                index: drop.index,
            });
            dropped(fixture, &dragged, drop.as_ref()).map(|doc| snapshot(&doc, fixture))
        };
        for turn in [20.0, 30.0, 48.0] {
            let at = format!("{:?}, turn {turn} under the rest", fixture.band);
            let mut travel = Travel {
                slots: &slots,
                table: &table,
                home: home.clone(),
                held: Some(home.clone()),
                changed_up: None,
                top: rest,
            };
            travel.to(rest + turn);
            assert_ne!(travel.held, Some(home.clone()), "{at}: past the end");
            assert_ne!(rests(&travel.held), Ok(fixture.snapshot()), "{at}: past the end");
            travel.to(rest);
            assert_eq!(travel.held, Some(home.clone()), "{at}: back at the press point");
            assert_eq!(
                rests(&travel.held),
                Ok(fixture.snapshot()),
                "{at}: back at the press point"
            );
        }
    }
}

/// A travel onto a folded group's header from above, as a hand carries a row down onto it. Seen 2026-12-09
/// with an archived group: a row carried down in a steady drag until the pointer was on the middle of the folded
/// header, and let go there, did not join the group. The place the drag held read "top level, after the group".
///
/// The card's bottom lights the header a quarter in. The list draws no gap for a drop into a group, so the gap
/// the card had open over the header closes, and the header slides up a row from under the still card. A point
/// either way then flips nothing, and the drag holds "into the group" while the card's bottom is on the band as
/// it was drawn when the row was lifted. The reducer, given that drop, makes the row the group's member. A card
/// carried on until it rests under the header is after the group. A live folded group, and an archived one.
#[test]
fn a_row_carried_down_onto_a_folded_groups_header_joins_the_group() {
    let fixture = matrix().fixtures["ends-folded"].clone();
    for archived in [false, true] {
        let at = format!("archived {archived}");
        let mut doc = document(&fixture);
        let mut minted = 0;
        let mut mint = || {
            minted += 1;
            format!("itm_minted_{minted}")
        };
        let group = fixture.item("GF");
        if archived {
            let archive = Op::Archive { items: vec![group.clone()] };
            if let Err(refusal) = apply_in_place(&mut doc, &[archive], &mut mint) {
                panic!("{at}: the group does not archive: {refusal}");
            }
        }
        let rows = rows(&doc);
        let row = fixture.item("w3");
        let dragged = vec![row.clone()];
        let table = table(&doc, &rows, &dragged);
        let slots = slots(&rows, &dragged.iter().cloned().collect(), SPACED);
        let drawn = |name: &str| {
            let key = fixture.item(name);
            slots.iter().find(|slot| slot.key == key).unwrap_or_else(|| panic!("{name} is drawn"))
        };
        let (under, header) = (drawn("w4"), drawn("GF"));
        assert!(header.collapsed, "{at}: the group is drawn folded");
        assert_eq!(
            header.y,
            under.y + SPACED,
            "{at}: the group is the row after the lifted row's place"
        );
        // The lifted row's own place, where its gap is open from the first move: before the row under it.
        let home = moving::Target {
            section: under.section.clone(),
            parent: under.parent.clone(),
            before: under.item.clone(),
            after: None,
            index: None,
        };
        let into = moving::Target {
            section: header.section.clone(),
            parent: header.item.clone(),
            before: None,
            after: None,
            index: None,
        };
        let mut travel = Travel {
            slots: &slots,
            table: &table,
            home: home.clone(),
            held: Some(home),
            changed_up: None,
            top: under.y,
        };
        // The card's bottom a quarter into the header, which is drawn one gap under its slot.
        let lit = header.y + SPACED + ROW_HEIGHT / 4.0 - ROW_HEIGHT;
        travel.to(lit - 1.0);
        assert_ne!(travel.held, Some(into.clone()), "{at}: a point short of the header's quarter");
        for top in [lit, lit + 1.0, lit - 1.0, lit] {
            travel.to(top);
            assert_eq!(
                travel.held,
                Some(into.clone()),
                "{at}: the header lit, the card's top at {top}"
            );
        }
        // The card's bottom at the far end of the band as it was drawn at the lift.
        travel.to(header.y + SPACED + 3.0 * ROW_HEIGHT / 4.0 - ROW_HEIGHT);
        assert_eq!(
            travel.held,
            Some(into.clone()),
            "{at}: at the far end of the band as drawn at the lift"
        );
        // Carried on to rest under the header: not into the group.
        let mut on = Travel {
            slots: &slots,
            table: &table,
            home: travel.home.clone(),
            held: travel.held.clone(),
            changed_up: travel.changed_up,
            top: travel.top,
        };
        on.to(header.y + SPACED);
        assert_ne!(on.held, Some(into.clone()), "{at}: at rest under the header");
        let drop = Target {
            section: into.section,
            parent: into.parent,
            before: None,
            after: None,
            index: None,
        };
        let moved = Op::Move { items: dragged, to: drop };
        if let Err(refusal) = apply_in_place(&mut doc, &[moved], &mut mint) {
            panic!("{at}: the reducer refuses the drop the drag held: {refusal}");
        }
        if let Err(refusal) = check(&doc) {
            panic!("{at}: the drop breaks the document: {refusal}");
        }
        let parent = doc.item(&row).and_then(|item| item.parent.clone());
        assert_eq!(parent, Some(group), "{at}: the row is the group's member");
    }
}
