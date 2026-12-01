//! The `window_workspace_blueprint_*` ops: a workspace's shape without its processes and the daemon
//! commands that build it (the app's `WorkspaceBlueprint` and `WorkspaceBlueprintBuilder`).

use serde::Deserialize;
use serde_json::{Value, json};

use super::{read, value, workspace_blueprint};
use crate::ERR_INVALID;

pub(super) fn respond(operation: &[u8], request: &[u8]) -> Result<Value, i32> {
    let answer = match operation {
        // A workspace's shape without its processes (the app's `WorkspaceBlueprint`): where a duplicate starts.
        b"window_workspace_blueprint_first_directory" => {
            #[derive(Deserialize)]
            struct Facts {
                blueprint: workspace_blueprint::Blueprint,
            }
            let facts: Facts = read(request)?;
            json!({ "directory": facts.blueprint.first_directory() })
        }
        // The same shape without browser tabs (empty panes collapse; nothing left: one terminal).
        b"window_workspace_blueprint_without_browser_tabs" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                blueprint: workspace_blueprint::Blueprint,
                fallback_directory: Option<String>,
            }
            let facts: Facts = read(request)?;
            value(facts.blueprint.without_browser_tabs(facts.fallback_directory.as_deref()))?
        }
        // One mirrored screen's blueprint screen (null: nothing on it a duplicate re-creates).
        b"window_workspace_blueprint_capture_screen" => {
            #[derive(Deserialize)]
            struct Facts {
                screen: workspace_blueprint::SourceScreen,
            }
            let facts: Facts = read(request)?;
            json!({ "screen": workspace_blueprint::capture_screen(&facts.screen) })
        }
        // The daemon commands, in order, that fill a new workspace with a blueprint (the app's
        // `WorkspaceBlueprintBuilder`); panes are slots, slot 0 the workspace's first pane.
        b"window_workspace_blueprint_plan" => {
            #[derive(Deserialize)]
            struct Facts {
                blueprint: workspace_blueprint::Blueprint,
                #[serde(flatten)]
                facts: workspace_blueprint::BuildFacts,
            }
            let facts: Facts = read(request)?;
            json!({ "steps": workspace_blueprint::plan(&facts.blueprint, &facts.facts) })
        }
        // The split ratios to set once built: `built` is each screen's column layouts.
        b"window_workspace_blueprint_ratio_updates" => {
            #[derive(Deserialize)]
            struct Facts {
                blueprint: workspace_blueprint::Blueprint,
                #[serde(default)]
                built: Vec<Vec<workspace_blueprint::Layout>>,
            }
            let facts: Facts = read(request)?;
            json!({ "updates": workspace_blueprint::ratio_updates(&facts.blueprint, &facts.built) })
        }
        _ => return Err(ERR_INVALID),
    };
    Ok(answer)
}
