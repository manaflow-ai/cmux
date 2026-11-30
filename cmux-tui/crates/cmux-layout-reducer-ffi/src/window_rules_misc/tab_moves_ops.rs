//! `window_tab_moves_*`: the tab, pane and link drag move rules (`TabMoves`, `PaneSwapDrag`,
//! `LinkDragSession`, `DropReveal+Apply`, `VerticalTabDrop`, the sidebar filter).

use cmux_window_rules::tab_moves;
use serde::Deserialize;
use serde_json::{Value, json};

use super::{read, value};
use crate::ERR_INVALID;

pub(super) fn respond(operation: &[u8], request: &[u8]) -> Result<Value, i32> {
    let answer = match operation {
        // Why a tab cannot move to the target, or none when it can.
        b"window_tab_moves_refusal" => {
            json!({ "refusal": tab_moves::refusal(read(request)?) })
        }
        // Whether a tab leaves its window, and whether its emptied pane closes with it.
        b"window_tab_moves_departs" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                located: Option<String>,
                target: Option<String>,
                has_controller: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "departs": tab_moves::departs(
                facts.located.as_deref(),
                facts.target.as_deref(),
                facts.has_controller,
            ) })
        }
        b"window_tab_moves_departure_closes_pane" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                closes_pane: bool,
                pane_tab_count: usize,
                strip: Vec<tab_moves::StripTab>,
                departing: String,
            }
            let facts: Facts = read(request)?;
            json!({ "closes": tab_moves::departure_closes_pane(
                facts.closes_pane,
                facts.pane_tab_count,
                &facts.strip,
                &facts.departing,
            ) })
        }
        // What a moved tab respawns as in its new window.
        b"window_tab_moves_respawn" => {
            let facts: tab_moves::RespawnFacts = read(request)?;
            json!({ "respawn": tab_moves::respawn(&facts) })
        }
        // How a tab moves into another workspace.
        b"window_tab_moves_workspace_route" => {
            value(tab_moves::workspace_route(read(request)?))?
        }
        // Which name a workspace made from a tab takes.
        b"window_tab_moves_name_kind" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                kind: String,
                app_tab: bool,
                incognito: bool,
            }
            let facts: Facts = read(request)?;
            json!({
                "nameKind": tab_moves::name_kind(&facts.kind, facts.app_tab),
                "readsPageTitle": tab_moves::reads_page_title(&facts.kind, facts.incognito),
            })
        }
        b"window_tab_moves_own_name" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                agent_session: bool,
                app_tab: bool,
                page: bool,
                title: Option<String>,
                generic: Vec<String>,
            }
            let facts: Facts = read(request)?;
            let home = facts
                .title
                .as_deref()
                .and_then(|title| tab_moves::home_own_name(title, &facts.generic));
            json!({
                "source": tab_moves::own_name_source(facts.agent_session, facts.app_tab, facts.page),
                "home": home,
            })
        }
        // What a whole pane dropped on a target does.
        b"window_tab_moves_pane_move" => {
            #[derive(Deserialize)]
            struct Facts {
                target: tab_moves::Target,
                source: String,
            }
            let facts: Facts = read(request)?;
            value(tab_moves::pane_move(&facts.target, &facts.source))?
        }
        // Whether a press on a pane starts, and claims, a pane swap drag.
        b"window_tab_moves_pane_press" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                press: tab_moves::PanePress,
                strip_drags_panes: bool,
            }
            let facts: Facts = read(request)?;
            json!({
                "starts": tab_moves::pane_drag_starts(facts.press),
                "claims": tab_moves::pane_drag_claims(facts.press, facts.strip_drags_panes),
            })
        }
        // Whether the hovered target shows a preview, and what the release does.
        b"window_tab_moves_pane_release" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                armed: bool,
                target: Option<tab_moves::Target>,
                own: String,
            }
            let facts: Facts = read(request)?;
            json!({
                "shows": tab_moves::pane_drag_shows(facts.target.as_ref(), &facts.own),
                "release": tab_moves::pane_release(facts.armed, facts.target.as_ref(), &facts.own),
            })
        }
        // What a link drag does with an event, and whether one begins.
        b"window_tab_moves_link_event" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                event: tab_moves::LinkEvent,
            }
            value(tab_moves::link_event(read::<Facts>(request)?.event))?
        }
        b"window_tab_moves_link_begins" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                link_dragging: bool,
                tab_dragging: bool,
                link_drags: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "begins": tab_moves::link_begins(
                facts.link_dragging,
                facts.tab_dragging,
                facts.link_drags,
            ) })
        }
        b"window_tab_moves_link_hover" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                has_layout: bool,
                inside: bool,
                has_target: bool,
                has_plan: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "hover": tab_moves::link_hover(
                facts.has_layout,
                facts.inside,
                facts.has_target,
                facts.has_plan,
            ) })
        }
        // Which window selects, claims and fronts a dropped tab.
        b"window_tab_moves_reveal_plan" => {
            let facts: tab_moves::RevealFacts = read(request)?;
            value(tab_moves::reveal_plan(&facts))?
        }
        b"window_tab_moves_landing_window" => {
            let facts: tab_moves::LandingFacts = read(request)?;
            json!({ "window": tab_moves::landing_window(&facts) })
        }
        // What a drop on a slot of the vertical tab list asks for.
        b"window_tab_moves_vertical_drop" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                list: tab_moves::VerticalDrop,
                id: String,
                index: i64,
                group: Option<String>,
            }
            let facts: Facts = read(request)?;
            json!({ "intent": facts.list.intent(&facts.id, facts.index, facts.group.as_deref()) })
        }
        // Which sidebar rows a filter query keeps (none: no filter).
        b"window_tab_moves_sidebar_filter" => {
            #[derive(Deserialize, Default)]
            #[serde(rename_all = "camelCase", default)]
            struct Facts {
                query: String,
                rows: Vec<tab_moves::FilterRow>,
            }
            let facts: Facts = read(request)?;
            json!({ "ids": tab_moves::filter_matches(&facts.query, &facts.rows) })
        }
        _ => return Err(ERR_INVALID),
    };
    Ok(answer)
}
