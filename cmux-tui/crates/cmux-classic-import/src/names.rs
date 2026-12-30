//! Each classic workspace's name and key.

use std::collections::{HashMap, HashSet};

use serde_json::{Map, Value};

use crate::limits::objects;
use crate::model::MAX_KEY_BYTES;

/// The longest workspace name the daemon takes, in UTF-8 bytes.
pub const MAX_NAME_BYTES: usize = 1024;
/// The folder name used when a workspace's folder has none.
const UNNAMED: &str = "Imported workspace";

/// The first of `names` that holds a string.
pub fn text<'a>(value: &'a Map<String, Value>, names: &[&str]) -> Option<&'a str> {
    names.iter().find_map(|name| value.get(*name).and_then(Value::as_str))
}

/// The first of `names` that holds a non-empty string.
pub fn non_empty<'a>(value: &'a Map<String, Value>, names: &[&str]) -> Option<&'a str> {
    text(value, names).filter(|text| !text.is_empty())
}

/// Space and tab trimmed, as classic's reader trims (newlines kept).
pub fn trim_spaces(text: &str) -> &str {
    let space = |c: char| {
        c.is_whitespace()
            && !matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
    };
    text.trim_matches(space)
}

/// A workspace's folder (`currentDirectory`), `home` when it names none.
pub fn directory(value: &Map<String, Value>, home: &str) -> String {
    text(value, &["currentDirectory", "current_directory"]).unwrap_or(home).to_string()
}

/// What can tell a classic workspace apart, most telling first.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Clues {
    pub custom: Option<String>,
    /// Process and tab titles that are more than a path: a running command
    /// or a tab's title.
    pub titles: Vec<String>,
    pub agent: Option<String>,
    pub branch: Option<String>,
    pub folder: String,
}

pub fn clues(value: &Map<String, Value>, home: &str) -> Clues {
    let panels = objects(value.get("panels")).unwrap_or_default();
    let mut titles = Vec::new();
    let mut push_title = |raw: Option<&Value>| {
        if let Some(title) = raw.and_then(Value::as_str).map(trim_spaces)
            && !title.is_empty()
            && title != "~"
            && !title.starts_with("~/")
            && !title.starts_with('/')
        {
            titles.push(title.to_string());
        }
    };
    push_title(value.get("processTitle"));
    for panel in &panels {
        push_title(panel.get("customTitle"));
        push_title(panel.get("title"));
    }
    let agent = panels
        .iter()
        .filter_map(|panel| panel.get("terminal")?.get("agent")?.get("kind")?.as_str())
        .find(|kind| !kind.is_empty())
        .map(str::to_string);
    let branch = std::iter::once(value)
        .chain(panels.iter().copied())
        .filter_map(|item| item.get("gitBranch")?.get("branch")?.as_str())
        .find(|branch| !branch.is_empty())
        .map(str::to_string);
    let folder = directory(value, home);
    let folder = folder.trim_end_matches('/');
    let folder = match folder.rsplit('/').next() {
        Some(last) if !folder.is_empty() && !last.is_empty() => last.to_string(),
        _ => UNNAMED.to_string(),
    };
    Clues {
        custom: non_empty(value, &["customTitle"]).map(str::to_string),
        titles,
        agent,
        branch,
        folder,
    }
}

/// Whether the person gave `value` its title. Classic marks a title it chose
/// itself `auto`; a save from before that mark holds only typed ones.
pub fn named_by_person(value: &Map<String, Value>) -> bool {
    non_empty(value, &["customTitle"]).is_some()
        && value.get("customTitleSource").and_then(Value::as_str) != Some("auto")
}

/// The person's own title; else a running command or tab title, the agent
/// it ran, or the folder's name. Names several workspaces share take each
/// one's branch, and a number only as the last resort.
pub fn names(clues: &[Clues]) -> Vec<String> {
    // Room left for a branch or a number, so the final name fits the daemon's limit.
    let mut names: Vec<String> = clues
        .iter()
        .map(|clue| {
            let name = clue
                .custom
                .as_ref()
                .or(clue.titles.first())
                .or(clue.agent.as_ref())
                .unwrap_or(&clue.folder);
            fitting(name, MAX_NAME_BYTES - 128)
        })
        .collect();
    let mut counts: HashMap<&str, usize> = HashMap::with_capacity(names.len());
    for name in &names {
        let entry = counts.entry(name.as_str()).or_default();
        *entry = entry.saturating_add(1);
    }
    let duplicated: Vec<bool> = names
        .iter()
        .map(|name| counts.get(name.as_str()).is_some_and(|&count| count > 1))
        .collect();
    for ((name, clue), is_dup) in names.iter_mut().zip(clues).zip(duplicated) {
        if is_dup
            && clue.custom.is_none()
            && let Some(branch) = clue.branch.as_ref().filter(|branch| *branch != name)
        {
            name.push_str(" · ");
            name.push_str(branch);
        }
        // Cut before numbering, with room for ` <n>`, so a number always tells two apart.
        if name.len() > MAX_NAME_BYTES - NUMBER_ROOM {
            *name = fitting(name, MAX_NAME_BYTES - NUMBER_ROOM);
        }
    }
    let mut used: HashSet<String> = HashSet::new();
    let mut next: HashMap<String, usize> = HashMap::new();
    names
        .into_iter()
        .map(|name| {
            let count = next.entry(name.clone()).or_insert(1);
            let mut numbered = if *count == 1 { name.clone() } else { format!("{name} {count}") };
            // A number another workspace already has as its own name is skipped.
            while !used.insert(numbered.clone()) {
                *count = count.saturating_add(1);
                numbered = format!("{name} {count}");
            }
            *count = count.saturating_add(1);
            numbered
        })
        .collect()
}

/// Room kept after a name for ` <n>`; a run has at most 1,000 workspaces.
const NUMBER_ROOM: usize = 16;

/// `name` cut at a character so it takes at most `bytes` UTF-8 bytes.
pub fn fitting(name: &str, bytes: usize) -> String {
    if name.len() <= bytes {
        return name.to_string();
    }
    let mut end = bytes;
    while end > 0 && !name.is_char_boundary(end) {
        end = end.saturating_sub(1);
    }
    name.get(..end).unwrap_or("").to_string()
}

/// The workspace's identity across classic saves: `stableId`, else
/// `workspaceId`, else (a very old snapshot, or ids too long for the ledger
/// step that records them) an FNV-1a digest of its folder, its name and its
/// panel ids.
pub fn key(value: &Map<String, Value>, name: &str, home: &str) -> String {
    // The first field holding a non-empty string that fits a ledger step wins.
    let id = ["stableId", "stable_id", "workspaceId", "workspace_id"].iter().find_map(|field| {
        value
            .get(*field)
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty() && id.len() <= MAX_KEY_BYTES)
    });
    if let Some(id) = id {
        return id.to_string();
    }
    let dir = text(value, &["currentDirectory", "current_directory"]).unwrap_or(home);
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    fnv_update(&mut hash, dir.as_bytes());
    fnv_update(&mut hash, &[0x1f]);
    fnv_update(&mut hash, name.as_bytes());
    if let Some(panels) = value.get("panels").and_then(Value::as_array)
        && panels.iter().all(Value::is_object)
    {
        for panel in panels.iter().filter_map(Value::as_object) {
            if let Some(pid) = panel.get("id").and_then(Value::as_str) {
                fnv_update(&mut hash, &[0x1f]);
                fnv_update(&mut hash, pid.as_bytes());
            }
        }
    }
    format!("derived:{hash:x}")
}

#[inline]
fn fnv_update(hash: &mut u64, bytes: &[u8]) {
    for &byte in bytes {
        *hash = (*hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3);
    }
}

/// Stable ledger key for a classic window's Dock (`window.dock`, cmux#74660): `dock:<windowId>`
/// when the window has an id that fits, else an FNV-1a digest of the window index and dock panel ids.
pub fn dock_key(window_id: Option<&str>, window_index: usize, dock: &Map<String, Value>) -> String {
    if let Some(id) = window_id.filter(|id| !id.is_empty()) {
        let candidate = format!("dock:{id}");
        if candidate.len() <= MAX_KEY_BYTES {
            return candidate;
        }
    }
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    fnv_update(&mut hash, b"dock-window-");
    fnv_update_usize(&mut hash, window_index);
    if let Some(panels) = dock.get("panels").and_then(Value::as_array)
        && panels.iter().all(Value::is_object)
    {
        for panel in panels.iter().filter_map(Value::as_object) {
            if let Some(pid) = panel.get("id").and_then(Value::as_str) {
                fnv_update(&mut hash, &[0x1f]);
                fnv_update(&mut hash, pid.as_bytes());
            }
        }
    }
    format!("dock:derived:{hash:x}")
}

#[inline]
fn fnv_update_usize(hash: &mut u64, mut v: usize) {
    let mut buf = [0u8; 20];
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        let digit = u8::try_from(v.checked_rem(10).unwrap_or(0)).unwrap_or(0);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.wrapping_add(digit);
        }
        v = v.checked_div(10).unwrap_or(0);
        if v == 0 {
            break;
        }
    }
    if let Some(slice) = buf.get(pos..) {
        fnv_update(hash, slice);
    }
}

#[cfg(test)]
#[path = "names_tests.rs"]
mod tests;
