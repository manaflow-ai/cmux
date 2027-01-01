//! Rust-owned planning for the configurable sidebar projection.
//!
//! The document reducer remains the source of placement truth. This module
//! only interprets the bounded settings overlay and returns deterministic
//! projection mutations for the native view to apply mechanically.

use crate::sidebar_row_layout::quote;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};

/// The most entries a settings list (`sidebar.sections.hidden`, `.order`)
/// holds. The sidebar document the planner reads has no count limit, and
/// neither do its sections, nodes or the workspace rules: the planner costs
/// about its input, and every sidebar keeps its settings (issue 74711; at
/// 256 every setting was dropped once one section held 257 workspaces, and
/// past the document's old 64 sections or 20,000 items all of them were).
const MAX_ENTRIES: usize = 256;
const MAX_ID: usize = 128;
const MAX_ORDER: i64 = 1_000_000;

#[derive(Debug, Deserialize)]
pub struct Request {
    #[serde(default)]
    pub sections: Value,
    #[serde(default)]
    pub workspaces: Value,
    #[serde(default)]
    pub input: Vec<SectionInput>,
    #[serde(default)]
    pub selected: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct SectionInput {
    pub id: String,
    #[serde(default)]
    pub keys: Vec<String>,
    #[serde(default)]
    pub region: String,
    #[serde(default)]
    pub nodes: Vec<NodeInput>,
}

#[derive(Debug, Deserialize)]
pub struct NodeInput {
    pub id: String,
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub workspace_ids: Vec<String>,
    #[serde(default)]
    pub name: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct Reply {
    pub hidden: Vec<String>,
    pub order: Vec<String>,
    pub workspaces: BTreeMap<String, Workspace>,
    pub problems: Vec<Problem>,
    /// Section ids in the Rust-selected order. Unknown sections are retained.
    pub section_order: Vec<String>,
    /// Sections and workspaces to omit from the rendered projection.
    pub hidden_sections: Vec<String>,
    pub hidden_workspaces: Vec<String>,
    /// Valid per-workspace target group ids and explicit order keys.
    pub workspace_groups: BTreeMap<String, String>,
    pub workspace_orders: BTreeMap<String, i64>,
    /// The settings hide the selected workspace or its section, and only the selection keeps it
    /// shown: the next selection change must plan again. Any other selection change needs no plan.
    pub selection_spared: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct Workspace {
    pub hidden: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub order: Option<i64>,
}

#[derive(Debug)]
struct Plan {
    section_order: Vec<String>,
    hidden_sections: Vec<String>,
    hidden_workspaces: Vec<String>,
    workspace_groups: BTreeMap<String, String>,
    workspace_orders: BTreeMap<String, i64>,
    selection_spared: bool,
}

#[derive(Debug, Serialize)]
pub struct Problem {
    pub path: String,
    pub why: String,
}

fn valid_id(value: &str) -> bool {
    !value.is_empty() && value.chars().count() <= MAX_ID
}

fn list(value: &Value, path: &str, problems: &mut Vec<Problem>) -> Vec<String> {
    let Some(items) = value.as_array() else {
        if !value.is_null() {
            problems.push(Problem { path: path.into(), why: "expected a list of ids".into() });
        }
        return Vec::new();
    };
    if items.len() > MAX_ENTRIES {
        problems.push(Problem {
            path: path.into(),
            why: format!("ignored list with more than {MAX_ENTRIES} entries"),
        });
        return Vec::new();
    }
    let mut out = Vec::with_capacity(items.len());
    let mut seen: HashSet<&str> = HashSet::with_capacity(items.len());
    for (index, item) in items.iter().take(MAX_ENTRIES).enumerate() {
        let Some(id) = item.as_str() else {
            problems.push(Problem {
                path: format!("{path}[{index}]"),
                why: "expected a string id".into(),
            });
            continue;
        };
        if !valid_id(id) {
            problems.push(Problem {
                path: format!("{path}[{index}]"),
                why: "expected a non-empty id of at most 128 characters".into(),
            });
            continue;
        }
        if !seen.insert(id) {
            problems.push(Problem {
                path: format!("{path}[{index}]"),
                why: "duplicate id; keeping the first occurrence".into(),
            });
            continue;
        }
        out.push(id.to_owned());
    }
    out
}

fn config(
    request: &Request,
    problems: &mut Vec<Problem>,
) -> (Vec<String>, Vec<String>, BTreeMap<String, Workspace>) {
    let object = request.sections.as_object();
    let hidden = object.map_or_else(Vec::new, |value| {
        list(value.get("hidden").unwrap_or(&Value::Null), "sidebar.sections.hidden", problems)
    });
    let order = object.map_or_else(Vec::new, |value| {
        list(value.get("order").unwrap_or(&Value::Null), "sidebar.sections.order", problems)
    });
    if object.is_none() && !request.sections.is_null() {
        problems
            .push(Problem { path: "sidebar.sections".into(), why: "expected an object".into() });
    }

    let mut workspaces = BTreeMap::new();
    if let Some(entries) = request.workspaces.as_object() {
        for (id, value) in entries {
            if !valid_id(id) {
                // An id past MAX_ID can be a pasted blob: say where, quoting it short.
                let path = format!("sidebar.workspaces.{}", quote(id));
                problems.push(Problem {
                    path,
                    why: "expected a non-empty workspace id of at most 128 characters".into(),
                });
                continue;
            }
            let Some(fields) = value.as_object() else {
                problems.push(Problem {
                    path: format!("sidebar.workspaces.{id}"),
                    why: "expected an object".into(),
                });
                continue;
            };
            let hidden = match fields.get("hidden") {
                None => false,
                Some(value) => match value.as_bool() {
                    Some(flag) => flag,
                    None => {
                        problems.push(Problem {
                            path: format!("sidebar.workspaces.{id}.hidden"),
                            why: "expected true or false".into(),
                        });
                        false
                    }
                },
            };
            let group = match fields.get("group") {
                None | Some(Value::Null) => None,
                Some(value) => match value.as_str() {
                    Some(group) if valid_id(group) => Some(group.to_owned()),
                    _ => {
                        problems.push(Problem {
                            path: format!("sidebar.workspaces.{id}.group"),
                            why: "expected a non-empty group id of at most 128 characters".into(),
                        });
                        None
                    }
                },
            };
            let order = match fields.get("order") {
                None | Some(Value::Null) => None,
                Some(value) => match value.as_i64().filter(|value| (0..=MAX_ORDER).contains(value))
                {
                    Some(value) => Some(value),
                    None => {
                        problems.push(Problem {
                            path: format!("sidebar.workspaces.{id}.order"),
                            why: format!("expected an integer from 0 to {MAX_ORDER}"),
                        });
                        None
                    }
                },
            };
            workspaces.insert(id.clone(), Workspace { hidden, group, order });
        }
    } else if !request.workspaces.is_null() {
        problems.push(Problem {
            path: "sidebar.workspaces".into(),
            why: "expected an object keyed by workspace id".into(),
        });
    }
    (hidden, order, workspaces)
}

fn plan(
    input: &[SectionInput],
    selected: Option<&str>,
    hidden: &[String],
    order: &[String],
    workspaces: &BTreeMap<String, Workspace>,
    problems: &mut Vec<Problem>,
) -> Plan {
    let input_len = input.len();
    let mut section_for_workspace: HashMap<&str, &str> = HashMap::new();
    let mut section_ids: HashSet<&str> = HashSet::with_capacity(input_len);
    let mut section_keys: HashSet<&str> = HashSet::with_capacity(input_len.saturating_mul(2));
    // `None` marks an ambiguous display name. Exact group ids are kept in a
    // separate set, so an id still wins when it happens to equal another
    // group's display name.
    let mut valid_groups: HashMap<&str, HashMap<&str, Option<&str>>> = HashMap::new();
    let mut group_ids: HashMap<&str, HashSet<&str>> = HashMap::new();
    let mut workspace_group_for: HashMap<&str, (&str, &str)> = HashMap::new();
    for (section_index, section) in input.iter().enumerate() {
        let sec_id = section.id.as_str();
        if !section_ids.insert(sec_id) {
            problems.push(Problem {
                path: format!("sidebar.input[{section_index}].id"),
                why: "duplicate section id; keeping the first section".into(),
            });
        }
        section_keys.insert(sec_id);
        section_keys.extend(section.keys.iter().map(String::as_str));
        for (node_index, node) in section.nodes.iter().enumerate() {
            let is_group = node.kind == "group";
            if is_group {
                group_ids.entry(sec_id).or_default().insert(node.id.as_str());
                if let Some(name) = &node.name {
                    let aliases = valid_groups.entry(sec_id).or_default();
                    match aliases.get(name.as_str()) {
                        None => {
                            aliases.insert(name.as_str(), Some(node.id.as_str()));
                        }
                        Some(Some(existing)) if *existing == node.id.as_str() => {}
                        Some(_) => {
                            aliases.insert(name.as_str(), None);
                        }
                    }
                }
            }
            for (workspace_index, workspace) in node.workspace_ids.iter().enumerate() {
                let ws_id = workspace.as_str();
                if is_group {
                    workspace_group_for.insert(ws_id, (sec_id, node.id.as_str()));
                }
                if section_for_workspace.contains_key(ws_id) {
                    problems.push(Problem {
                        path: format!("sidebar.input[{section_index}].nodes[{node_index}].workspace_ids[{workspace_index}]"),
                        why: "duplicate workspace id; keeping the first listing".into(),
                    });
                } else {
                    section_for_workspace.insert(ws_id, sec_id);
                }
            }
        }
    }
    for (index, key) in hidden.iter().enumerate() {
        if !section_keys.contains(key.as_str()) {
            problems.push(Problem {
                path: format!("sidebar.sections.hidden[{index}]"),
                why: "unknown section id; ignoring it".into(),
            });
        }
    }
    for (index, key) in order.iter().enumerate() {
        if !section_keys.contains(key.as_str()) {
            problems.push(Problem {
                path: format!("sidebar.sections.order[{index}]"),
                why: "unknown section id; ignoring it".into(),
            });
        }
    }
    let selected_section: Option<&str> =
        selected.and_then(|id| section_for_workspace.get(id).copied());
    let mut selection_spared = selected.is_some_and(|id| {
        section_for_workspace.contains_key(id) && workspaces.get(id).is_some_and(|w| w.hidden)
    });
    let hidden_set: HashSet<&str> = hidden.iter().map(String::as_str).collect();
    let mut hidden_sections = Vec::new();
    let mut hidden_section_set: HashSet<&str> = HashSet::new();
    if !hidden_set.is_empty() {
        for section in input {
            let matches_hidden = hidden_set.contains(section.id.as_str())
                || section.keys.iter().any(|candidate| hidden_set.contains(candidate.as_str()));
            if !matches_hidden {
                continue;
            }
            let selected_here = selected_section == Some(section.id.as_str());
            selection_spared |= selected_here;
            if !selected_here {
                hidden_section_set.insert(section.id.as_str());
                hidden_sections.push(section.id.clone());
            }
        }
    }

    let mut hidden_workspaces = Vec::new();
    let mut workspace_groups = BTreeMap::new();
    let mut workspace_orders = BTreeMap::new();
    for (workspace, setting) in workspaces {
        let Some(&section) = section_for_workspace.get(workspace.as_str()) else {
            problems.push(Problem {
                path: format!("sidebar.workspaces.{workspace}"),
                why: "unknown workspace id; ignoring it".into(),
            });
            continue;
        };
        if setting.hidden
            && selected != Some(workspace.as_str())
            && !hidden_section_set.contains(section)
        {
            hidden_workspaces.push(workspace.clone());
        }
        if let Some(target) = &setting.group {
            let group_id: Option<&str> =
                if group_ids.get(section).is_some_and(|ids| ids.contains(target.as_str())) {
                    Some(target.as_str())
                } else {
                    valid_groups
                        .get(section)
                        .and_then(|groups| groups.get(target.as_str()))
                        .and_then(|opt| *opt)
                };
            if let Some(group_id) = group_id {
                if workspace_group_for.get(workspace.as_str()) != Some(&(section, group_id)) {
                    workspace_groups.insert(workspace.clone(), group_id.to_owned());
                }
            } else {
                problems.push(Problem {
                    path: format!("sidebar.workspaces.{workspace}.group"),
                    why: "group was not found in the workspace's section; keeping its document placement".into(),
                });
            }
        }
        if let Some(value) = setting.order {
            workspace_orders.insert(workspace.clone(), value);
        }
    }

    // Reorder only within each existing region. This keeps app and fixed-band
    // boundaries intact while allowing a user order to rank known sections.
    let mut order_rank: HashMap<&str, usize> = HashMap::with_capacity(order.len());
    for (idx, key) in order.iter().enumerate() {
        order_rank.entry(key.as_str()).or_insert(idx);
    }
    let mut section_order = Vec::with_capacity(input_len);
    let mut start = 0;
    while start < input_len {
        let Some(first) = input.get(start) else { break };
        let region = first.region.as_str();
        let mut end = start.saturating_add(1);
        while end < input_len && input.get(end).is_some_and(|section| section.region == region) {
            end = end.saturating_add(1);
        }
        let slice = input.get(start..end).unwrap_or_default();
        if order_rank.is_empty() {
            section_order.extend(slice.iter().map(|section| section.id.clone()));
        } else {
            let mut chunk: Vec<(usize, &SectionInput)> = slice
                .iter()
                .map(|section| {
                    let mut rank =
                        order_rank.get(section.id.as_str()).copied().unwrap_or(usize::MAX);
                    for candidate in &section.keys {
                        if let Some(&pos) = order_rank.get(candidate.as_str()) {
                            rank = rank.min(pos);
                        }
                    }
                    (rank, section)
                })
                .collect();
            chunk.sort_by_key(|&(rank, _)| rank);
            section_order.extend(chunk.into_iter().map(|(_, section)| section.id.clone()));
        }
        start = end;
    }
    Plan {
        section_order,
        hidden_sections,
        hidden_workspaces,
        workspace_groups,
        workspace_orders,
        selection_spared,
    }
}

pub fn respond(request: &Request) -> Reply {
    let mut problems = Vec::new();
    let (hidden, order, workspaces) = config(request, &mut problems);
    let plan = plan(
        &request.input,
        request.selected.as_deref(),
        &hidden,
        &order,
        &workspaces,
        &mut problems,
    );
    Reply {
        hidden,
        order,
        workspaces,
        problems,
        section_order: plan.section_order,
        hidden_sections: plan.hidden_sections,
        hidden_workspaces: plan.hidden_workspaces,
        workspace_groups: plan.workspace_groups,
        workspace_orders: plan.workspace_orders,
        selection_spared: plan.selection_spared,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn plans_visibility_order_and_valid_group_moves() {
        let request: Request = serde_json::from_value(json!({
            "sections": {"hidden": ["recents"], "order": ["projects", "pinned"]},
            "workspaces": {"ws_1": {"hidden": true}, "ws_2": {"group": "g", "order": 4}},
            "selected": "ws_1",
            "input": [
                {"id": "sec_pinned", "keys": ["pinned"], "region": "top", "nodes": []},
                {"id": "projects", "keys": ["projects"], "region": "middle", "nodes": [{"id": "ws_1", "kind": "workspace", "workspace_ids": ["ws_1"]}, {"id": "g", "kind": "group", "workspace_ids": []}, {"id": "ws_2", "kind": "workspace", "workspace_ids": ["ws_2"]}]},
                {"id": "recents", "keys": ["recents"], "region": "bottom", "nodes": []}
            ]
        })).unwrap();
        let reply = respond(&request);
        assert_eq!(reply.hidden_sections, ["recents"]);
        assert!(reply.hidden_workspaces.is_empty());
        assert_eq!(reply.workspace_groups["ws_2"], "g");
        assert_eq!(reply.section_order, ["sec_pinned", "projects", "recents"]);
    }

    #[test]
    fn unknown_group_preserves_document_placement_and_invalid_values_are_diagnosed() {
        let request: Request = serde_json::from_value(json!({
            "sections": {"hidden": [5], "order": "bad"},
            "workspaces": {"ws": {"group": "missing", "order": -1}},
            "input": [{"id": "projects", "keys": ["projects"], "region": "middle", "nodes": [{"id": "ws", "kind": "workspace", "workspace_ids": ["ws"]}]}]
        })).unwrap();
        let reply = respond(&request);
        assert!(reply.workspace_groups.is_empty());
        assert!(reply.problems.len() >= 4);
    }

    #[test]
    fn exact_group_id_wins_and_an_existing_membership_is_a_noop() {
        let request: Request = serde_json::from_value(json!({
            "workspaces": {"ws": {"group": "same"}},
            "input": [{"id": "projects", "region": "middle", "nodes": [
                {"id": "same", "kind": "group", "name": "Other", "workspace_ids": ["ws"]},
                {"id": "other", "kind": "group", "name": "same", "workspace_ids": []}
            ]}]
        }))
        .unwrap();
        let reply = respond(&request);
        assert!(reply.problems.is_empty());
        assert!(reply.workspace_groups.is_empty());

        let display_name_request: Request = serde_json::from_value(json!({
            "workspaces": {"ws": {"group": "same"}},
            "input": [{"id": "projects", "region": "middle", "nodes": [
                {"id": "first", "kind": "group", "name": "same", "workspace_ids": []},
                {"id": "second", "kind": "group", "name": "same", "workspace_ids": []},
                {"id": "ws", "kind": "workspace", "workspace_ids": ["ws"]}
            ]}]
        }))
        .unwrap();
        let reply = respond(&display_name_request);
        assert!(reply.workspace_groups.is_empty());
        assert_eq!(reply.problems.len(), 1);
    }

    #[test]
    fn a_document_of_any_size_keeps_its_settings() {
        // 257 sections: past the planner's old 256, which dropped every setting (issue 74711).
        let sections = (0..257)
            .map(|index| json!({"id": format!("sec-{index}"), "keys": ["projects"], "region": "middle", "nodes": []}))
            .collect::<Vec<_>>();
        let request: Request = serde_json::from_value(json!({
            "sections": {"hidden": ["projects"]},
            "input": sections
        }))
        .unwrap();
        let reply = respond(&request);
        assert_eq!(reply.hidden_sections.len(), 257);
        assert_eq!(reply.section_order.len(), 257);
        assert!(reply.problems.is_empty(), "{:?}", reply.problems);
    }

    #[test]
    fn duplicate_and_unknown_ids_are_diagnosed_without_changing_safe_fallbacks() {
        let request: Request = serde_json::from_value(json!({
            "sections": {"hidden": ["projects", "projects", "missing"], "order": ["missing"]},
            "workspaces": {"unknown": {"hidden": true}},
            "input": [{"id": "projects", "keys": ["projects"], "region": "middle", "nodes": [
                {"id": "ws", "kind": "workspace", "workspace_ids": ["ws", "ws"]}
            ]}]
        }))
        .unwrap();
        let reply = respond(&request);
        assert_eq!(reply.hidden_sections, ["projects"]);
        assert!(reply.hidden_workspaces.is_empty());
        assert!(reply.problems.iter().any(|problem| problem.path == "sidebar.sections.hidden[1]"));
        assert!(reply.problems.iter().any(|problem| problem.path == "sidebar.sections.hidden[1]"));
        assert!(reply.problems.iter().any(|problem| problem.path == "sidebar.sections.order[0]"));
        assert!(reply.problems.iter().any(|problem| problem.path == "sidebar.workspaces.unknown"));
        assert!(reply.problems.iter().any(|problem| problem.path.ends_with("workspace_ids[1]")));
    }
}

#[cfg(test)]
#[path = "sidebar_section_customization_stress_tests.rs"]
mod stress_tests;
