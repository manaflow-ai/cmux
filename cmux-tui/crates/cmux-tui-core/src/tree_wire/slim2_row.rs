//! The second slim `list-workspaces` row (`list-workspaces-slim-v2`): the slim row
//! ([`super::tree_json::slim_fields`]) without each terminal's identity, and with a parked tab
//! read as the tab it becomes, so a terminal the daemon starts lazily changes no row.

use super::tree_json::{
    SLIM_PANE, SLIM_SCREEN, SLIM_TAB, SLIM_WORKSPACE, row_children, slim_fields,
};
use serde_json::Value;

/// The fields of a tab that the second slim row (`list-workspaces-slim-v2`) leaves out of
/// [`SLIM_TAB`]: the terminal's identity (`terminal_id` and `terminal_incarnation` are a new
/// process's, so they change whenever a terminal starts; `terminal_resource_id` is none until
/// it does), and two ids no phone reads (`short_id`, `content_resource_id`). A phone that reads
/// this row names a tab's terminal by the tab (`resolve-terminal {tab}`, `close-terminal {tab}`,
/// `terminal-by-tab-v1`).
const SLIM2_TAB_LEFT_OUT: &[&str] = &[
    "terminal_id",
    "terminal_incarnation",
    "terminal_resource_id",
    "short_id",
    "content_resource_id",
];

/// Whether `tab` (a whole or slim tab) is parked: a terminal tab whose shell starts on its first
/// need (`relaunch.on_show`, mux/terminal_respawn/lazy.rs). It lists as dead until then.
fn parked(tab: &serde_json::Map<String, Value>) -> bool {
    tab.get("dead") == Some(&Value::Bool(true))
        && tab.get("relaunch").and_then(|relaunch| relaunch.get("on_show"))
            == Some(&Value::Bool(true))
}

/// The folder a parked tab's shell starts in: the tab's own when it lists one, else the kept
/// one (`relaunch.cwd`), else home, as the start chooses it (mux/terminal_respawn/launch.rs).
fn parked_cwd(tab: &serde_json::Map<String, Value>) -> Value {
    let listed = |value: Option<&Value>| value.filter(|value| value.is_string()).cloned();
    listed(tab.get("cwd"))
        .or_else(|| listed(tab.get("relaunch").and_then(|relaunch| relaunch.get("cwd"))))
        .or_else(|| {
            crate::platform::home_dir()
                .map(|home| Value::String(home.to_string_lossy().into_owned()))
        })
        .unwrap_or(Value::Null)
}

/// Leaves only the second slim row's fields (`list-workspaces-slim-v2`) at each level of a
/// `list-workspaces` row: [`slim_fields`] without [`SLIM2_TAB_LEFT_OUT`], and a parked tab reads
/// as the tab it becomes on its first need: not dead, no `relaunch`, in the folder its shell
/// starts in. So a parked terminal that starts changes nothing in this row: after a daemon
/// restart a third of 1,002 workspaces started theirs while a phone read the list, and each
/// was sent again, 744 bytes a row, 249 KB (2026-12-13).
pub(crate) fn slim2_fields(workspace: &mut Value) {
    slim_fields(workspace);
    let Some(workspace) = workspace.as_object_mut() else { return };
    for screen in row_children(workspace, "screens") {
        for pane in row_children(screen, "panes") {
            for tab in row_children(pane, "tabs") {
                if parked(tab) {
                    let cwd = parked_cwd(tab);
                    tab.insert("cwd".to_string(), cwd);
                    tab.insert("dead".to_string(), Value::Bool(false));
                    tab.remove("relaunch");
                } else if tab.get("relaunch").is_some_and(Value::is_null) {
                    tab.remove("relaunch");
                }
                tab.retain(|key, _| !SLIM2_TAB_LEFT_OUT.contains(&key.as_str()));
            }
        }
    }
}

/// [`super::tree_json::slim_digest`] of the second slim row ([`slim2_fields`]), read in place.
pub(crate) fn slim2_digest(workspace: &Value) -> u64 {
    use crate::workspace_delta::{hash_json_str, hash_json_value};
    use std::collections::hash_map::DefaultHasher;
    use std::hash::{Hash as _, Hasher as _};
    let mut hasher = DefaultHasher::new();
    fn level<'a>(
        hasher: &mut DefaultHasher,
        object: &'a Value,
        fields: &[&str],
        children: &str,
    ) -> &'a [Value] {
        for field in fields.iter().filter(|field| **field != children) {
            if let Some(value) = object.get(*field) {
                field.hash(hasher);
                hash_json_value(value, hasher);
            }
        }
        let items = object.get(children).and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
        items.len().hash(hasher);
        items
    }
    for screen in level(&mut hasher, workspace, SLIM_WORKSPACE, "screens") {
        for pane in level(&mut hasher, screen, SLIM_SCREEN, "panes") {
            for tab in level(&mut hasher, pane, SLIM_PANE, "tabs") {
                let Some(tab) = tab.as_object() else { continue };
                let parked = parked(tab);
                for field in SLIM_TAB.iter().filter(|field| !SLIM2_TAB_LEFT_OUT.contains(field)) {
                    // A parked tab as its slim row says it: what it reads once started.
                    // A started tab's null `relaunch` and a missing one are the same row.
                    match (parked, *field) {
                        (true, "dead") => {
                            field.hash(&mut hasher);
                            hash_json_value(&Value::Bool(false), &mut hasher);
                        }
                        (true, "relaunch") => {}
                        (true, "cwd") => {
                            field.hash(&mut hasher);
                            if let Some(cwd) =
                                tab.get("cwd").and_then(Value::as_str).or_else(|| {
                                    tab.get("relaunch")
                                        .and_then(|relaunch| relaunch.get("cwd"))
                                        .and_then(Value::as_str)
                                })
                            {
                                hash_json_str(cwd, &mut hasher);
                            } else if let Some(home) = crate::platform::home_dir() {
                                hash_json_str(&home.to_string_lossy(), &mut hasher);
                            } else {
                                hash_json_value(&Value::Null, &mut hasher);
                            }
                        }
                        (false, "relaunch") => {
                            if let Some(value) = tab.get(*field).filter(|kept| !kept.is_null()) {
                                field.hash(&mut hasher);
                                hash_json_value(value, &mut hasher);
                            }
                        }
                        _ => {
                            if let Some(value) = tab.get(*field) {
                                field.hash(&mut hasher);
                                hash_json_value(value, &mut hasher);
                            }
                        }
                    }
                }
            }
        }
    }
    hasher.finish()
}
