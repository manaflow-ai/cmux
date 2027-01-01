//! A row dragged in the phone's Workspaces list and dropped in a gap: the gap as the Mac's
//! sidebar document places it, the ops the Mac's own drag sends for it, and the document as it
//! will be once the Mac applies them (cmux-next-ios/docs/workspace-drag-reorder.md).
//!
//! The phone names a gap by what it shows around it: the row above, the row below, and whether
//! the finger is in the upper half of a gap that closes a group (`inner`), or on a group header's
//! middle (`into`). This module turns that into the document's [`Target`], with the rules the
//! Mac's sidebar drag has (`sidebar_drag_geometry::target`):
//!
//! - under an open group's header: first in the group (the reducer keeps pinned members first);
//! - on a header's middle: into the group, at its end;
//! - under a collapsed group's header: after the group, at its level;
//! - between a group's last member and a row outside it: in the group (`inner`), else before the
//!   row outside; with nothing below, after the group;
//! - otherwise after the row above, or before the row below when nothing is above.
//!
//! A drag never pins or unpins and never crosses Macs (the Mac's `pinned` and `cross_machine`
//! rules): a top-level Pinned row lands only at the Pinned band's top level, any other row never
//! there, and a row of one machine never next to another's.
//!
//! The plan is the Mac's (`sidebar_doc::plan` `Drop`), on the document with the phone's drops
//! still in flight replayed (`Mirror`), so two drops made before the Mac answers each land where
//! they were dropped. [`overlay`] draws any document the Mac sends meanwhile with those drops on
//! top.

use cmux_layout_reducer::sidebar_doc::mirror::Mirror;
use cmux_layout_reducer::sidebar_doc::plan::PlanRequest;
use cmux_layout_reducer::sidebar_doc::{Doc, Item, Op, PINNED_SECTION_ID, Target, group_item_id};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// A row the phone shows next to the gap.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Neighbor {
    /// A workspace's document item id, or a group's id (the item id, or the id the phone keeps
    /// with `itm_g_` dropped).
    pub id: String,
    /// The row is a group's header.
    #[serde(default)]
    pub header: bool,
    /// A header whose members the phone shows under it (an open group).
    #[serde(default)]
    pub open: bool,
}

/// One drop, as the phone saw it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DropRequest {
    /// The dragged workspace's document item id.
    pub item: String,
    #[serde(default)]
    pub above: Option<Neighbor>,
    #[serde(default)]
    pub below: Option<Neighbor>,
    /// The finger is in the upper half of a gap that closes a group: the row joins that group.
    #[serde(default)]
    pub inner: bool,
    /// The finger is on the middle of this group's header: into it, at its end.
    #[serde(default)]
    pub into: Option<String>,
}

/// A drop of the phone's still waiting for the Mac's answer.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Pending {
    pub key: String,
    pub ops: Vec<Op>,
}

/// What a drop does.
#[derive(Debug, Clone, PartialEq)]
pub enum Outcome {
    /// Send `ops` with `sidebar.apply`; `document` is the `sidebar.get` reply as it will be
    /// (pending drops and this one applied).
    Move { ops: Vec<Op>, target: Target, document: Vec<u8> },
    /// The row is where it was dropped already: nothing to send.
    Unchanged,
    /// The Mac would refuse it (its refusal code), or the gap names nothing of the document.
    Refused(String),
}

/// A `sidebar.get` reply's document: `{"result": doc}` or the bare document.
fn document_of(reply: &Value) -> &Value {
    match reply.get("result") {
        Some(result) if result.get("revision").is_some() => result,
        _ => reply,
    }
}

/// A mirror of `reply` with `pending` applied on top, in order; the keys of those that no longer
/// apply are dropped.
fn mirror(reply: &[u8], pending: &[Pending]) -> Result<(Mirror, Vec<String>), String> {
    let reply: Value = serde_json::from_slice(reply).map_err(|e| e.to_string())?;
    let mut mirror = Mirror::new();
    let loaded = mirror.load(&serde_json::to_vec(document_of(&reply)).map_err(|e| e.to_string())?);
    if loaded.get("ok") != Some(&Value::Bool(true)) {
        return Err("unreadable".into());
    }
    let mut dropped = Vec::new();
    for intent in pending {
        // A drop whose rows are all gone from the Mac's document (closed meanwhile) no longer
        // applies: the reducer takes a move of nothing as a move.
        let moves_nothing = intent.ops.iter().all(|op| match op {
            Op::Move { items, .. } => items.iter().all(|id| mirror.shown().item(id).is_none()),
            _ => false,
        });
        if moves_nothing {
            dropped.push(intent.key.clone());
            continue;
        }
        let input = json!({"idempotency_key": intent.key, "ops": intent.ops});
        let answer = mirror.apply_intent(&serde_json::to_vec(&input).unwrap_or_default());
        if answer.get("ok") != Some(&Value::Bool(true)) {
            dropped.push(intent.key.clone());
        }
    }
    Ok((mirror, dropped))
}

fn shown_reply(mirror: &Mirror) -> Vec<u8> {
    serde_json::to_vec(&json!({"ok": true, "result": mirror.shown()})).unwrap_or_default()
}

/// The document of `reply` with `pending` replayed on top, as a `sidebar.get` reply, and the keys
/// of the pending drops that no longer apply (their rows are gone, or the Mac's document refuses
/// them now). `None` when the reply is not a document this build reads.
pub fn overlay(reply: &[u8], pending: &[Pending]) -> Option<(Vec<u8>, Vec<String>)> {
    let (mirror, dropped) = mirror(reply, pending).ok()?;
    Some((shown_reply(&mirror), dropped))
}

/// The document item of a neighbour: a workspace's id as it is, a group's id or `itm_g_` + id.
fn resolve<'a>(doc: &'a Doc, id: &str) -> Option<&'a Item> {
    doc.item(id).or_else(|| doc.item(&group_item_id(id)))
}

/// Where the row goes, or why nowhere.
pub fn target(doc: &Doc, request: &DropRequest) -> Result<Target, String> {
    let dragged = doc.item(&request.item).ok_or("unknown_item")?;
    let at = |item: &Item| Target {
        section: item.section.clone(),
        parent: item.parent.clone(),
        before: None,
        after: None,
        index: None,
    };
    let into_end = |group: &Item| Target { parent: Some(group.id.clone()), ..at(group) };
    if let Some(group) = &request.into {
        let group = resolve(doc, group).filter(|g| g.body.is_group()).ok_or("unknown_group")?;
        return Ok(into_end(group));
    }
    let above = request.above.as_ref().and_then(|n| resolve(doc, &n.id).map(|item| (n, item)));
    let below = request.below.as_ref().and_then(|n| resolve(doc, &n.id).map(|item| (n, item)));
    let before = |item: &Item| Target { before: Some(item.id.clone()), ..at(item) };
    let after = |item: &Item| Target { after: Some(item.id.clone()), ..at(item) };
    match (above, below) {
        (Some((shown, group)), _) if shown.header && shown.open && group.body.is_group() => {
            // Under an open header: first in the group.
            let first = doc
                .children(&group.section, Some(group.id.as_str()))
                .into_iter()
                .find(|child| child.id != dragged.id);
            Ok(match first {
                Some(first) => before(first),
                None => into_end(group),
            })
        }
        (Some((_, row)), Some((_, next))) => {
            if row.parent == next.parent || request.inner {
                return Ok(after(row));
            }
            // The gap closes the row's group: the row below's place, outside it. A row below
            // that sits deeper than the row above (a header the phone did not mark open)
            // is still placed before.
            Ok(before(next))
        }
        (Some((_, row)), None) => {
            if request.inner || row.parent.is_none() {
                return Ok(after(row));
            }
            // The end of the list under a group's last member: after the group.
            let group = row.parent.as_deref().and_then(|id| doc.item(id)).ok_or("unknown_group")?;
            Ok(after(group))
        }
        (None, Some((_, next))) => Ok(before(next)),
        (None, None) => Err("no_neighbor".into()),
    }
}

/// Whether `to` keeps the dragged row in its tier and on its machine.
fn allowed(doc: &Doc, dragged: &Item, to: &Target) -> Result<(), String> {
    let band = dragged.section == PINNED_SECTION_ID && dragged.parent.is_none();
    let to_band = to.section == PINNED_SECTION_ID && to.parent.is_none();
    if band != to_band {
        return Err("pinned".into());
    }
    let machine = doc.item_machine(dragged);
    let anchor = to.before.as_deref().or(to.after.as_deref()).or(to.parent.as_deref());
    if let (Some(machine), Some(anchor)) = (machine, anchor.and_then(|id| doc.item(id)))
        && let Some(other) = doc.item_machine(anchor)
        && other != machine
    {
        return Err("cross_machine".into());
    }
    Ok(())
}

/// A row's section, parent and the siblings before and after it.
type Place = (String, Option<String>, Option<String>, Option<String>);

/// The place of `id`.
fn place(doc: &Doc, id: &str) -> Option<Place> {
    let item = doc.item(id)?;
    let siblings = doc.children(&item.section, item.parent.as_deref());
    let at = siblings.iter().position(|sibling| sibling.id == id)?;
    let before = at.checked_sub(1).and_then(|i| siblings.get(i)).map(|item| item.id.clone());
    let after = siblings.get(at + 1).map(|item| item.id.clone());
    Some((item.section.clone(), item.parent.clone(), before, after))
}

/// Plans one drop on `reply` (a `sidebar.get` reply) with `pending` replayed first.
pub fn plan(reply: &[u8], pending: &[Pending], request: &DropRequest, key: &str) -> Outcome {
    let (mut mirror, _) = match mirror(reply, pending) {
        Ok(mirror) => mirror,
        Err(e) => return Outcome::Refused(e),
    };
    let shown = mirror.shown().clone();
    let Some(dragged) = shown.item(&request.item) else {
        return Outcome::Refused("unknown_item".into());
    };
    let to = match target(&shown, request) {
        Ok(to) => to,
        Err(code) => return Outcome::Refused(code),
    };
    // Next to itself is where it is.
    if to.before.as_deref() == Some(dragged.id.as_str())
        || to.after.as_deref() == Some(dragged.id.as_str())
    {
        return Outcome::Unchanged;
    }
    if let Err(code) = allowed(&shown, dragged, &to) {
        return Outcome::Refused(code);
    }
    let before = place(&shown, &dragged.id);
    let request = PlanRequest::Drop { items: vec![dragged.id.clone()], to: to.clone() };
    let planned = mirror.plan(&serde_json::to_vec(&request).unwrap_or_default());
    let Some(ops) = planned.get("ops").cloned() else {
        return Outcome::Refused(
            planned.get("refusal").and_then(Value::as_str).unwrap_or("refused").to_string(),
        );
    };
    let input = json!({"idempotency_key": key, "ops": ops});
    let applied = mirror.apply_intent(&serde_json::to_vec(&input).unwrap_or_default());
    if applied.get("ok") != Some(&Value::Bool(true)) {
        return Outcome::Refused(
            applied.get("refusal").and_then(Value::as_str).unwrap_or("refused").to_string(),
        );
    }
    let item = request_item(&request);
    if place(mirror.shown(), &item) == before && same_archive(&shown, mirror.shown()) {
        return Outcome::Unchanged;
    }
    // Ops this build cannot read would send nothing while the phone shows the move.
    let Some(ops) =
        applied.get("ops").cloned().and_then(|ops| serde_json::from_value::<Vec<Op>>(ops).ok())
    else {
        return Outcome::Refused("unreadable".to_string());
    };
    if ops.is_empty() {
        return Outcome::Unchanged;
    }
    Outcome::Move { ops, target: to, document: shown_reply(&mirror) }
}

fn request_item(request: &PlanRequest) -> String {
    match request {
        PlanRequest::Drop { items, .. } => items.first().cloned().unwrap_or_default(),
        _ => String::new(),
    }
}

/// Whether no item's archived mark changed between two documents (an archived group's drop
/// plan may change marks without moving the row).
fn same_archive(a: &Doc, b: &Doc) -> bool {
    a.items_unordered()
        .all(|item| b.item(&item.id).is_none_or(|other| other.archived() == item.archived()))
}

#[cfg(test)]
#[path = "row_drop_tests.rs"]
mod tests;
