//! Each window's own Home (`WindowHomes.swift`): which workspace a window shows as its Home, and which
//! surplus window Homes close after a membership change.

use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HomeRequest {
    pub window: String,
    /// The store's home workspace id, once the store reported it.
    #[serde(default)]
    pub store: Option<String>,
    /// The workspace ids the window lists, in order.
    #[serde(default)]
    pub members: Vec<String>,
    /// The members that exist in the store and are a window Home.
    #[serde(default)]
    pub window_homes: Vec<String>,
    /// The open window that lists the store's home.
    #[serde(default)]
    pub store_owner: Option<String>,
}

/// The window's Home: the store's home when the window holds it, else the window's own Home, else
/// the store's home when no other open window holds it; none when another open window holds it.
pub fn home(req: &HomeRequest) -> Option<String> {
    if let Some(store) = &req.store
        && req.members.contains(store)
    {
        return Some(store.clone());
    }
    let own = req.members.iter().find(|id| req.window_homes.contains(id));
    if let Some(own) = own {
        return Some(own.clone());
    }
    let store = req.store.as_ref()?;
    match &req.store_owner {
        None => Some(store.clone()),
        Some(owner) => (owner == &req.window).then(|| store.clone()),
    }
}

/// `cloud_home.window_home {window, store?, members, windowHomes, storeOwner?}` → `{home}`.
pub fn home_op(request: &Value) -> Result<Value, OpError> {
    let req: HomeRequest = ops::parse(request)?;
    Ok(serde_json::json!({ "home": home(&req) }))
}

/// A workspace the store has.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Workspace {
    /// The store's home or a window's own Home (`isAnyHome`).
    #[serde(default)]
    pub any_home: bool,
    #[serde(default)]
    pub window_home: bool,
    /// `home` for the store's home.
    #[serde(default)]
    pub kind: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SurplusRequest {
    /// Each open window's workspaces now.
    #[serde(default)]
    pub windows: BTreeMap<String, Vec<String>>,
    /// And before the change.
    #[serde(default)]
    pub previous: BTreeMap<String, Vec<String>>,
    /// The workspaces the store has now.
    #[serde(default)]
    pub workspaces: BTreeMap<String, Workspace>,
    /// The window Homes this app made.
    #[serde(default)]
    pub made: BTreeSet<String>,
    /// Made, failed, and waiting for the workspace to show up.
    #[serde(default)]
    pub pending_close: BTreeSet<String>,
    #[serde(default)]
    pub closing: BTreeSet<String>,
    /// The ids a dock run is kept for.
    #[serde(default)]
    pub docks: BTreeSet<String>,
}

#[derive(Debug, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SurplusReply {
    /// Late workspaces to close; their claims drop after.
    pub close_pending: Vec<String>,
    /// Still waiting for their workspace.
    pub pending: Vec<String>,
    /// Surplus window Homes to close.
    pub close: Vec<String>,
    pub closing: Vec<String>,
    pub docks: Vec<String>,
}

/// After a window membership change: a window Home this app made that moved from another window into
/// one with a Home already closes; a Home another client made is never closed here.
pub fn surplus(req: &SurplusRequest) -> SurplusReply {
    let exists = |id: &String| req.workspaces.contains_key(id);
    let mut reply = SurplusReply {
        close_pending: req.pending_close.iter().filter(|id| exists(id)).cloned().collect(),
        pending: req.pending_close.iter().filter(|id| !exists(id)).cloned().collect(),
        closing: req.closing.iter().filter(|id| exists(id)).cloned().collect(),
        docks: req.docks.iter().filter(|id| exists(id)).cloned().collect(),
        close: Vec::new(),
    };
    for (window, members) in &req.windows {
        if req.previous.get(window) == Some(members) {
            continue;
        }
        let homes: Vec<&String> = members
            .iter()
            .filter(|id| req.workspaces.get(*id).is_some_and(|w| w.any_home))
            .collect();
        let Some(first) = homes.first() else { continue };
        if homes.len() < 2 {
            continue;
        }
        let before = req.previous.get(window);
        let keep = homes
            .iter()
            .find(|id| req.workspaces.get(**id).is_some_and(|w| w.kind == "home"))
            .or_else(|| homes.iter().find(|id| before.is_some_and(|list| list.contains(**id))))
            .unwrap_or(first);
        for &id in &homes {
            let window_home = req.workspaces.get(id).is_some_and(|w| w.window_home);
            let moved =
                req.previous.iter().any(|(other, list)| other != window && list.contains(id));
            if id != *keep
                && window_home
                && req.made.contains(id)
                && moved
                && !reply.close.contains(id)
            {
                reply.close.push(id.clone());
            }
        }
    }
    reply
}

/// `cloud_home.window_surplus {windows, previous, workspaces, made, pendingClose, closing, docks}` →
/// `{closePending, pending, close, closing, docks}`.
pub fn surplus_op(request: &Value) -> Result<Value, OpError> {
    ops::reply(&surplus(&ops::parse(request)?))
}
