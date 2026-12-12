//! The `window_tab_drop_targets_*` ops: the tab drag session's drop target rules (the app's
//! `TabDropTargets`, `BonsplitDropRules`, `TabPromotion`, `StripOrder`, and `TabDragSession`'s
//! `+Commit`, `+State`, `+Workspaces`, `+WorkspaceMerge` and `+SourceWorkspace`). `window_rules.rs`
//! declares and routes it: `window_rules_misc.rs` is at its god-file ceiling.

use cmux_window_rules::tab_drop_targets;
use serde::Deserialize;
use serde_json::{Value, json};

use super::read;
use crate::ERR_INVALID;

pub(super) fn respond(operation: &[u8], request: &[u8]) -> Result<Value, i32> {
    let answer = match operation {
        b"window_tab_drop_targets_drag_id" => {
            let payload: tab_drop_targets::Payload = read(request)?;
            json!({ "id": tab_drop_targets::drag_id(&payload) })
        }
        b"window_tab_drop_targets_own_place" => {
            #[derive(Deserialize)]
            struct Facts {
                payload: tab_drop_targets::Payload,
                #[serde(default)]
                tabs: Vec<tab_drop_targets::StripTab>,
            }
            let facts: Facts = read(request)?;
            json!({ "place": tab_drop_targets::own_place(&facts.payload, &facts.tabs) })
        }
        b"window_tab_drop_targets_sidebar_kind" => {
            #[derive(Deserialize)]
            struct Facts {
                #[serde(default)]
                hit: Option<tab_drop_targets::SidebarDrop>,
                #[serde(default)]
                refuses: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "proposal": tab_drop_targets::sidebar_kind(facts.hit.as_ref(), facts.refuses) })
        }
        b"window_tab_drop_targets_clamp_to_layout" => {
            #[derive(Deserialize)]
            struct Facts {
                point: tab_drop_targets::Point,
                bounds: tab_drop_targets::Rect,
            }
            let facts: Facts = read(request)?;
            json!({ "point": tab_drop_targets::clamp_to_layout(facts.point, facts.bounds) })
        }
        b"window_tab_drop_targets_layout_kind" => {
            #[derive(Deserialize)]
            struct Facts {
                target: tab_drop_targets::LayoutTarget,
            }
            let facts: Facts = read(request)?;
            json!({ "kind": tab_drop_targets::layout_kind(facts.target) })
        }
        b"window_tab_drop_targets_tab_stays_put" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                #[serde(default)]
                kind: Option<String>,
                #[serde(default)]
                home_keeps_tab: bool,
            }
            let facts: Facts = read(request)?;
            let stays =
                tab_drop_targets::tab_stays_put(facts.kind.as_deref(), facts.home_keeps_tab);
            json!({
                "kindStaysPut": tab_drop_targets::stays_put_kind(facts.kind.as_deref()),
                "staysPut": stays,
                "menuRemovals": tab_drop_targets::menu_removals(stays),
            })
        }
        b"window_tab_drop_targets_merge_allowed" => {
            let facts: tab_drop_targets::MergeFacts = read(request)?;
            json!({ "allowed": tab_drop_targets::merge_allowed(&facts) })
        }
        b"window_tab_drop_targets_merge_hit_keeps" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                kind: tab_drop_targets::DropKind,
                merges: bool,
                #[serde(default)]
                multi_view: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "keeps": tab_drop_targets::merge_hit_keeps(&facts.kind, facts.merges, facts.multi_view) })
        }
        b"window_tab_drop_targets_finish_closing" => {
            let facts: tab_drop_targets::ClosingFacts = read(request)?;
            json!({ "closing": tab_drop_targets::finish_closing(facts) })
        }
        b"window_tab_drop_targets_workspace_hit" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                #[serde(default)]
                ids: Vec<String>,
                #[serde(default)]
                source_members: Vec<String>,
                #[serde(default)]
                is_group: bool,
                #[serde(default)]
                other_window: bool,
            }
            let facts: Facts = read(request)?;
            json!({
                "wholeGroup": tab_drop_targets::whole_group(facts.is_group, facts.other_window),
                "dragsAllOfSource": tab_drop_targets::drags_all_of_source(&facts.ids, &facts.source_members),
            })
        }
        b"window_tab_drop_targets_workspace_highlight" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                outcome: tab_drop_targets::WorkspaceOutcome,
                #[serde(default)]
                crosses_incognito: bool,
                #[serde(default)]
                has_hit: bool,
                #[serde(default)]
                has_beside: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "highlight": tab_drop_targets::workspace_highlight(facts.outcome, facts.crosses_incognito, facts.has_hit, facts.has_beside) })
        }
        b"window_tab_drop_targets_landing_frame" => {
            #[derive(Deserialize)]
            struct Facts {
                target: tab_drop_targets::Rect,
                card: tab_drop_targets::Rect,
            }
            let facts: Facts = read(request)?;
            json!({ "frame": tab_drop_targets::landing_frame(facts.target, facts.card) })
        }
        b"window_tab_drop_targets_source_workspace_move" => {
            #[derive(Deserialize)]
            struct Facts {
                #[serde(default)]
                last: Option<tab_drop_targets::LastDropKind>,
            }
            let facts: Facts = read(request)?;
            json!({ "move": tab_drop_targets::source_workspace_move(facts.last) })
        }
        b"window_tab_drop_targets_commit_choices" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                #[serde(default)]
                empties_source_pane: bool,
                #[serde(default)]
                source_pane_id: String,
                #[serde(default)]
                splits_behind: bool,
            }
            let facts: Facts = read(request)?;
            json!({
                "emptiedPane": tab_drop_targets::emptied_pane(facts.empties_source_pane, &facts.source_pane_id),
                "groupSplit": tab_drop_targets::group_split(facts.splits_behind, facts.empties_source_pane),
            })
        }
        b"window_tab_drop_targets_reorder_continues" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                moved: usize,
                count: usize,
                has_step: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "continues": tab_drop_targets::reorder_continues(facts.moved, facts.count, facts.has_step) })
        }
        _ => return Err(ERR_INVALID),
    };
    Ok(answer)
}
