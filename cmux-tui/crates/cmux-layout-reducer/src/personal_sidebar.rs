//! The personal sidebar's pure rules, over the home session's personal state.
//!
//! Two ops answer them over the JSON channel:
//! - `personal_mixed_order`: groups placed among the loose personal workspaces
//!   (`personal-mixed-order-v1`, cmux-tui `state/personal_order.rs`): what a
//!   group move or a new group sends so the daemon shows the group where the
//!   sidebar put it ([`group_placement`]), and where a workspace drop at a
//!   top-level slot goes ([`mixed_drop`]).
//! - `personal_group_lifecycle`: when a personal workspace group ends
//!   (cx-rcby). The home daemon keeps a group until a client deletes it, so
//!   the client that moves or closes workspaces owns the rule: an unpinned
//!   group that loses its last live member is deleted, a pinned (saved) one
//!   stays; New Group on workspaces that already are one whole group makes no
//!   second group. "Live" members are the rows the sidebar can show: a closed
//!   workspace keeps its personal row but holds no group open.
//!
//! The Mac app's `PersonalSidebar+MixedOrder.swift` and
//! `PersonalGroupLifecycle.swift` carried these rules before they moved here;
//! the tests below are their cases. Pure: the same request always answers the same.

use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

/// One node of a sidebar section as the personal order sees it: a loose
/// workspace by its personal row index (none without a row), or a group.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MixedNode {
    Workspace {
        #[serde(default)]
        row: Option<i64>,
    },
    Group {
        id: String,
    },
}

/// A personal group in the daemon's group order.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MixedGroup {
    pub id: String,
    #[serde(default)]
    pub top_index: Option<i64>,
}

/// How a group's `top_index` changes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TopChange {
    Unchanged,
    Set,
    Clear,
}

/// What to send so a group shows where the sidebar put it: its `top_index`
/// (`top` says whether it changes; `top_index` the new value when set), and an
/// insertion index for `workspace_group.move` into the group order (counted
/// with the group itself; none: no move).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GroupPlacement {
    pub top: TopChange,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub top_index: Option<i64>,
    #[serde(rename = "move", skip_serializing_if = "Option::is_none")]
    pub move_to: Option<i64>,
}

impl GroupPlacement {
    fn none() -> Self {
        GroupPlacement { top: TopChange::Unchanged, top_index: None, move_to: None }
    }

    fn top(top: Option<i64>, move_to: Option<i64>) -> Self {
        match top {
            Some(value) => GroupPlacement { top: TopChange::Set, top_index: Some(value), move_to },
            None => GroupPlacement { top: TopChange::Clear, top_index: None, move_to },
        }
    }
}

/// Where a workspace drop at a top-level slot goes in the mixed order.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MixedDrop {
    /// The personal index for the first moved workspace when the slot is
    /// right before a group; none: the slot's next loose workspace decides.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub index: Option<i64>,
    /// The groups right before the slot: each gets the first moved
    /// workspace's new index as its `top_index`, so it stays before it.
    pub regroup: Vec<String>,
}

/// Where `group` goes once the sidebar shows it between `previous` and
/// `follower` (nodes of its section, the group left out). `groups` is the
/// daemon's group order, with `group` in it; `rows` counts every personal row;
/// `home` is the home workspace's row.
///
/// Mixed order: before a loose row, the group takes that row's index (never at
/// or before `home`: home is pinned first, so the next row; a workspace without
/// a row cannot be named, so the end), and comes after the other groups at that
/// place. Before another group it takes that group's place and moves right
/// before it in group order. At the end it clears its place and follows the
/// other end groups. Without the mixed order only the group order moves: right
/// before the next group, else right after the previous one.
pub fn group_placement(
    group: &str,
    previous: Option<&MixedNode>,
    follower: Option<&MixedNode>,
    groups: &[MixedGroup],
    rows: i64,
    home: Option<i64>,
    mixed: bool,
) -> GroupPlacement {
    let Some(old) = groups.iter().position(|candidate| candidate.id == group) else {
        return GroupPlacement::none();
    };
    let old = old as i64;
    let position =
        |id: &str| groups.iter().position(|candidate| candidate.id == id).map(|i| i as i64);
    // An insertion index into `groups`, or none when it leaves the group where it is.
    let move_to = |insertion: i64| {
        let landed = if insertion > old { insertion - 1 } else { insertion };
        (landed != old).then_some(insertion)
    };
    let place = |candidate: &MixedGroup| candidate.top_index.filter(|top| *top < rows);
    if let Some(MixedNode::Group { id: next }) = follower {
        if let Some(target) = position(next) {
            if !mixed {
                return GroupPlacement { move_to: move_to(target), ..GroupPlacement::none() };
            }
            return GroupPlacement::top(place(&groups[target as usize]), move_to(target));
        }
    }
    if !mixed {
        return match previous {
            Some(MixedNode::Group { id: before }) => match position(before) {
                Some(target) => {
                    GroupPlacement { move_to: move_to(target + 1), ..GroupPlacement::none() }
                }
                None => GroupPlacement::none(),
            },
            _ => GroupPlacement::none(),
        };
    }
    let top = match follower {
        Some(MixedNode::Workspace { row: Some(row) }) => {
            Some((*row).max(home.map_or(0, |home| home + 1)))
        }
        _ => None,
    };
    // The groups at the same place show first: this one goes after them.
    let last =
        (0..groups.len() as i64).rev().find(|i| *i != old && place(&groups[*i as usize]) == top);
    let move_after = last.and_then(|last| if last > old { move_to(last + 1) } else { None });
    GroupPlacement::top(top, move_after)
}

/// The personal index (counted without `moving`) that puts a workspace right
/// before a group whose `top_index` is `top`: the index of the first row at or
/// after `top` that stays, else the end.
pub fn anchor_index(top: Option<i64>, rows: &[String], moving: &BTreeSet<String>) -> i64 {
    let staying: Vec<&String> = rows.iter().filter(|row| !moving.contains(*row)).collect();
    let end = staying.len() as i64;
    let Some(top) = top.filter(|top| *top >= 0 && (*top as usize) < rows.len()) else { return end };
    let Some(anchor) = rows[top as usize..].iter().find(|row| !moving.contains(*row)) else {
        return end;
    };
    staying.iter().position(|row| *row == anchor).map_or(end, |index| index as i64)
}

/// A workspace drop at top-level `slot` of `nodes` (the section with the moved
/// workspaces left out). Right before a group the moved workspaces take the
/// group's row ([`anchor_index`]); the daemon keeps the group at its place
/// among the other rows, so it then shows after them. Right after a run of
/// groups, those groups take the moved workspace's new row afterwards, or they
/// would show after it.
pub fn mixed_drop(
    nodes: &[MixedNode],
    slot: i64,
    groups: &[MixedGroup],
    rows: &[String],
    moving: &BTreeSet<String>,
) -> MixedDrop {
    let slot = slot.clamp(0, nodes.len() as i64) as usize;
    let mut drop = MixedDrop::default();
    if let Some(MixedNode::Group { id: next }) = nodes.get(slot) {
        let top = groups.iter().find(|group| group.id == *next).and_then(|group| group.top_index);
        drop.index = Some(anchor_index(top, rows, moving));
    }
    for node in nodes[..slot].iter().rev() {
        let MixedNode::Group { id } = node else { break };
        drop.regroup.insert(0, id.clone());
    }
    drop
}

/// The `personal_mixed_order` request.
#[derive(Debug, Deserialize)]
#[serde(tag = "rule", rename_all = "camelCase")]
pub enum MixedOrderRequest {
    #[serde(rename_all = "camelCase")]
    GroupPlacement {
        group: String,
        #[serde(default)]
        previous: Option<MixedNode>,
        #[serde(default)]
        follower: Option<MixedNode>,
        groups: Vec<MixedGroup>,
        rows: i64,
        #[serde(default)]
        home: Option<i64>,
        mixed: bool,
    },
    #[serde(rename_all = "camelCase")]
    MixedDrop {
        nodes: Vec<MixedNode>,
        slot: i64,
        groups: Vec<MixedGroup>,
        rows: Vec<String>,
        moving: BTreeSet<String>,
    },
}

/// Answers a `personal_mixed_order` request as JSON.
pub fn respond_mixed_order(request: &MixedOrderRequest) -> serde_json::Value {
    match request {
        MixedOrderRequest::GroupPlacement {
            group,
            previous,
            follower,
            groups,
            rows,
            home,
            mixed,
        } => serde_json::to_value(group_placement(
            group,
            previous.as_ref(),
            follower.as_ref(),
            groups,
            *rows,
            *home,
            *mixed,
        )),
        MixedOrderRequest::MixedDrop { nodes, slot, groups, rows, moving } => {
            serde_json::to_value(mixed_drop(nodes, *slot, groups, rows, moving))
        }
    }
    .unwrap_or(serde_json::Value::Null)
}

/// A personal group: its id and whether it is pinned (saved).
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct LifeGroup {
    pub id: String,
    #[serde(default)]
    pub pinned: bool,
}

/// One personal row: its session-qualified workspace (`member`), its group,
/// and whether it is live (its session's tree holds the workspace, or this app
/// cannot tell, so no group goes on a guess).
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct LifeRow {
    pub member: String,
    #[serde(default)]
    pub group: Option<String>,
    pub live: bool,
}

/// The unpinned groups that `leaving` leaves with no live member when they move
/// to `target` (none: loose, or a new group).
pub fn emptied(
    groups: &[LifeGroup],
    rows: &[LifeRow],
    leaving: &BTreeSet<String>,
    target: Option<&str>,
) -> Vec<String> {
    let sources: BTreeSet<&str> = rows
        .iter()
        .filter(|row| leaving.contains(&row.member))
        .filter_map(|row| row.group.as_deref())
        .collect();
    groups
        .iter()
        .filter(|group| {
            !group.pinned
                && Some(group.id.as_str()) != target
                && sources.contains(group.id.as_str())
                && !rows.iter().any(|row| {
                    row.group.as_deref() == Some(group.id.as_str())
                        && !leaving.contains(&row.member)
                        && row.live
                })
        })
        .map(|group| group.id.clone())
        .collect()
}

/// The group whose live members are exactly `members`, if any.
pub fn whole(groups: &[LifeGroup], rows: &[LifeRow], members: &BTreeSet<String>) -> Option<String> {
    if members.is_empty() {
        return None;
    }
    groups
        .iter()
        .find(|group| {
            let live: BTreeSet<String> = rows
                .iter()
                .filter(|row| row.group.as_deref() == Some(group.id.as_str()) && row.live)
                .map(|row| row.member.clone())
                .collect();
            live == *members
        })
        .map(|group| group.id.clone())
}

/// Whether `group` has no live member.
pub fn is_empty(rows: &[LifeRow], group: &str) -> bool {
    !rows.iter().any(|row| row.group.as_deref() == Some(group) && row.live)
}

/// The groups of closing workspaces that their close may delete: unpinned ones
/// only, since a pinned (saved) group stays when its last workspace closes.
pub fn prunable(groups: &[LifeGroup], closing: &BTreeSet<String>) -> Vec<String> {
    closing
        .iter()
        .filter(|id| groups.iter().any(|group| group.id == **id && !group.pinned))
        .cloned()
        .collect()
}

/// The `personal_group_lifecycle` request.
#[derive(Debug, Deserialize)]
#[serde(tag = "rule", rename_all = "camelCase")]
pub enum LifecycleRequest {
    Emptied {
        groups: Vec<LifeGroup>,
        rows: Vec<LifeRow>,
        leaving: BTreeSet<String>,
        #[serde(default)]
        target: Option<String>,
    },
    Whole {
        groups: Vec<LifeGroup>,
        rows: Vec<LifeRow>,
        members: BTreeSet<String>,
    },
    IsEmpty {
        rows: Vec<LifeRow>,
        group: String,
    },
    Prunable {
        groups: Vec<LifeGroup>,
        closing: BTreeSet<String>,
    },
}

/// Answers a `personal_group_lifecycle` request as JSON: `{groups}` for
/// emptied and prunable, `{group}` for whole, `{empty}` for isEmpty.
pub fn respond_lifecycle(request: &LifecycleRequest) -> serde_json::Value {
    use serde_json::json;
    match request {
        LifecycleRequest::Emptied { groups, rows, leaving, target } => {
            json!({ "groups": emptied(groups, rows, leaving, target.as_deref()) })
        }
        LifecycleRequest::Whole { groups, rows, members } => {
            json!({ "group": whole(groups, rows, members) })
        }
        LifecycleRequest::IsEmpty { rows, group } => json!({ "empty": is_empty(rows, group) }),
        LifecycleRequest::Prunable { groups, closing } => {
            json!({ "groups": prunable(groups, closing) })
        }
    }
}

#[cfg(test)]
mod tests;
