//! `AgentPriorityChats` (CmuxNextAgentLanes/AgentPriorityChats.swift): the chats the Priority view
//! merges from every store and machine, a row's move, and an archived chat's folder name.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};

/// One lane offered to the merge.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    pub id: String,
    /// The caller leaves it out (no lane under that id, or an earlier store lists the chat).
    #[serde(default)]
    pub skip: bool,
    /// The acpmux peer the lane came from, and the machine name that peer is (none: the peer's own name).
    #[serde(default)]
    pub peer: Option<String>,
    #[serde(default)]
    pub peer_name: Option<String>,
}

/// A store's lanes, or a machine's.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Group {
    /// Visit the items by id (a store's lanes come from a dictionary).
    #[serde(default)]
    pub sort: bool,
    /// The tag of an item with no peer: this Mac's, or the machine's name.
    #[serde(default)]
    pub tag: Option<String>,
    pub items: Vec<Item>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MergeReq {
    pub groups: Vec<Group>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Merged {
    /// Each chat once, the first group's first.
    pub ids: Vec<String>,
    pub tags: BTreeMap<String, String>,
}

/// Every group's items in order, a repeated id kept where it first came, with each one's machine tag.
pub fn merge(req: &MergeReq) -> Merged {
    let mut seen = HashSet::new();
    let mut ids = Vec::new();
    let mut tags = BTreeMap::new();
    for group in &req.groups {
        let mut items: Vec<&Item> = group.items.iter().collect();
        if group.sort {
            items.sort_by(|a, b| a.id.cmp(&b.id));
        }
        for item in items {
            if item.skip || !seen.insert(item.id.as_str()) {
                continue;
            }
            let tag = match &item.peer {
                Some(peer) => Some(item.peer_name.clone().unwrap_or_else(|| peer.clone())),
                None => group.tag.clone(),
            };
            if let Some(tag) = tag {
                tags.insert(item.id.clone(), tag);
            }
            ids.push(item.id.clone());
        }
    }
    Merged { ids, tags }
}

#[derive(Debug, Clone, Deserialize)]
pub struct MoveReq {
    pub order: Vec<String>,
    pub id: String,
    pub step: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Moved {
    /// The view lists the chat.
    pub found: bool,
    /// The new order; none when the chat stays (first or last place).
    pub order: Option<Vec<String>>,
}

/// Moves `id` `step` places among `order`.
pub fn move_by(req: &MoveReq) -> Moved {
    let Some(from) = req.order.iter().position(|id| *id == req.id) else {
        return Moved { found: false, order: None };
    };
    let to = from as i64 + req.step;
    if to < 0 || to >= req.order.len() as i64 {
        return Moved { found: true, order: None };
    }
    let mut order = req.order.clone();
    order.swap(from, to as usize);
    Moved { found: true, order: Some(order) }
}

#[derive(Debug, Clone, Deserialize)]
pub struct ProjectReq {
    #[serde(default)]
    pub cwd: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Project {
    pub name: Option<String>,
}

/// The folder's last component (`lastPathComponent`), none for no folder or the root.
pub fn project(req: &ProjectReq) -> Project {
    let name = req.cwd.as_deref().and_then(|cwd| {
        let trimmed = cwd.trim_end_matches('/');
        let last = trimmed.rsplit('/').next().unwrap_or("");
        (!last.is_empty()).then(|| last.to_owned())
    });
    Project { name }
}
