//! The `dock` area: what the Home dock holds, keeps and moves, as plans computed from state
//! (CmuxNextHomeEngine's HomeDock, HomeChiefTabKey, HomeChiefActionPlan, HomeSidebarLaunchCache,
//! HomePinMigration, HomeSidebarSource's pin rules, ChiefTeleport, HomeChiefDirectMessages and
//! CmuxNextAgentLanes' ChiefSidebar).
//! The app keeps the I/O; each op reads the state it sends.

pub mod action_plan;
mod bytes;
pub use bytes::call_bytes;
pub mod chief_move;
pub mod chief_sidebar;
pub mod chief_tab_key;
pub mod direct_messages;
pub mod home_dock;
pub mod launch_cache;
pub mod pins;
pub mod teleport_chip;
pub mod tree;

use crate::ops::Cost::{Constant, Derived};
use crate::ops::{self, OpError};
use crate::ops::{Op, op};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use tree::{Pane, Screen, Tab, Workspace};

pub const OPS: &[Op] = &[
    op("page_tab", Derived),
    op("page_is_docked", Derived),
    op("is_chief_tab", Constant),
    op("keeps_tab", Derived),
    op("is_placeholder_shell", Constant),
    op("placeholder_shell", Derived),
    op("ensure_plan", Derived),
    op("pin_plan", Derived),
    op("allow_tabs_plan", Derived),
    op("ids_ready", Derived),
    op("placeholder_plan", Derived),
    op("reveal_when_docked", Derived),
    op("opens_link", Constant),
    // ChiefSidebar.swift
    op("chief_sidebar_menu_removals", Constant),
    op("chief_sidebar_is_unread", Derived),
    op("chief_sidebar_home_dot", Constant),
    op("chief_sidebar_link_plan", Derived),
    op("chief_tab_open", Derived),
    op("chief_tab_key_step", Constant),
    op("chief_action_plan", Derived),
    op("launch_cache_fingerprint", Constant),
    op("launch_cache_path", Constant),
    op("launch_cache_inbox_key", Derived),
    op("launch_cache_load_accepts", Constant),
    op("launch_cache_step", Derived),
    op("pin_migration_run", Derived),
    op("pin_migration_adopted", Derived),
    op("pin_drop", Derived),
    op("sidebar_shows", Derived),
    op("sidebar_hide", Derived),
    op("sidebar_owner_of", Derived),
    op("sidebar_place", Derived),
    op("sidebar_mark_unread", Derived),
    op("move_targets", Derived),
    op("move_plan", Constant),
    op("move_rollback", Constant),
    op("move_target_home", Constant),
    op("teleport_chip", Derived),
    op("chief_dm_key", Constant),
    op("chief_dm_request", Derived),
    op("chief_dm_records", Derived),
    op("chief_dm_missing", Derived),
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct HomeReq {
    #[serde(default)]
    pub(super) workspace: Option<Workspace>,
    #[serde(default)]
    pub(super) capabilities: home_dock::Capabilities,
    #[serde(default)]
    pub(super) fresh: bool,
    #[serde(default)]
    pub(super) dock_takes_tabs: bool,
    #[serde(default)]
    pub(super) checked: bool,
    #[serde(default)]
    pub(super) checked_ever: bool,
    #[serde(default)]
    pub(super) home: String,
    #[serde(default)]
    pub(super) classic: bool,
    #[serde(default)]
    pub(super) ready: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct TabReq {
    pub(super) tab: Tab,
    #[serde(default)]
    pub(super) home: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ScreenReq {
    pub(super) screen: Screen,
    #[serde(default)]
    pub(super) home: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct KeepsReq {
    pub(super) id: String,
    pub(super) workspace: Workspace,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct LinkReq {
    #[serde(default)]
    pub(super) scheme: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PageTabReply<'a> {
    pub(super) tab: &'a Tab,
    pub(super) pane: &'a Pane,
    #[serde(rename = "screenResourceID")]
    pub(super) screen_resource_id: Option<&'a String>,
    pub(super) docked: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ActionPlanReq {
    pub(super) front: action_plan::Front,
    #[serde(default)]
    pub(super) chiefs: Vec<action_plan::Chief>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ShapeReq {
    pub(super) shape: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct OwnerReq {
    pub(super) owner: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct OwnersReq {
    pub(super) owners: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct LoadReq {
    pub(super) schema: String,
    pub(super) file_schema: String,
    pub(super) account: String,
    pub(super) file_account: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SaveStepReq {
    #[serde(default)]
    pub(super) state: launch_cache::SaveState,
    pub(super) event: launch_cache::SaveEvent,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct MigrationRunReq {
    #[serde(default)]
    pub(super) cloud: Option<String>,
    #[serde(default)]
    pub(super) rows: Vec<pins::PinRow>,
    #[serde(default)]
    pub(super) kept: Vec<String>,
    #[serde(default)]
    pub(super) sending: BTreeSet<String>,
    #[serde(default)]
    pub(super) refused: BTreeSet<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct MigrationAdoptedReq {
    pub(super) ids: Vec<String>,
    #[serde(default)]
    pub(super) accepted: Vec<String>,
    #[serde(default)]
    pub(super) sending: BTreeSet<String>,
    #[serde(default)]
    pub(super) refused: BTreeSet<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PinDropReq {
    #[serde(default)]
    pub(super) pins: pins::Pins,
    pub(super) gone: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ShowsReq {
    pub(super) rows: Vec<pins::SeqRow>,
    #[serde(default)]
    pub(super) hidden: BTreeMap<String, u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct HideReq {
    pub(super) id: String,
    #[serde(default)]
    pub(super) rows: Vec<pins::SeqRow>,
    #[serde(default)]
    pub(super) hidden: BTreeMap<String, u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct OwnerOfReq {
    pub(super) id: String,
    #[serde(default)]
    pub(super) inboxes: Vec<Option<Vec<String>>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PlaceReq {
    #[serde(default)]
    pub(super) pinned: Vec<String>,
    pub(super) id: String,
    pub(super) index: i64,
    pub(super) base: u64,
    #[serde(default)]
    pub(super) inboxes: Vec<Option<Vec<String>>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct MarkReq {
    pub(super) on: bool,
    pub(super) id: String,
    #[serde(default)]
    pub(super) marks: BTreeSet<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct TargetsReq {
    pub(super) local_home: String,
    #[serde(default)]
    pub(super) hosts: Vec<chief_move::Host>,
    pub(super) cloud: chief_move::Cloud,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct MovePlanReq {
    pub(super) to: String,
    pub(super) kind: chief_move::Kind,
    pub(super) source_home: String,
    #[serde(default)]
    pub(super) target_home: String,
    #[serde(default)]
    pub(super) token_file: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RollbackReq {
    pub(super) source_home: String,
    #[serde(default)]
    pub(super) token_file: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct TargetHomeReq {
    pub(super) home: String,
    pub(super) user_home: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DmKeyReq {
    pub(super) chief: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DmRequestReq {
    pub(super) me: Value,
    pub(super) chief: String,
    pub(super) name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DmRecordsReq {
    pub(super) listed: Value,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DmMissingReq {
    pub(super) all: Value,
    #[serde(default)]
    pub(super) listed: Vec<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct MenuRemovalsReq {
    pub(super) is_app: bool,
    pub(super) is_chief: bool,
    pub(super) is_tile: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct ChiefUnreadReq {
    pub(super) chief: Option<String>,
    pub(super) unread: Vec<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct HomeDotReq {
    pub(super) home_unread: i64,
}

/// Runs the dock op `name` on `request`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "chief_sidebar_menu_removals" => {
            let req: MenuRemovalsReq = ops::parse(request)?;
            ops::reply(&chief_sidebar::menu_removals(req.is_app, req.is_chief, req.is_tile))
        }
        "chief_sidebar_is_unread" => {
            let req: ChiefUnreadReq = ops::parse(request)?;
            ops::reply(&chief_sidebar::is_unread(req.chief.as_deref(), &req.unread))
        }
        "chief_sidebar_home_dot" => {
            let req: HomeDotReq = ops::parse(request)?;
            ops::reply(&chief_sidebar::home_unread_dot(req.home_unread))
        }
        "chief_sidebar_link_plan" => {
            let req: chief_sidebar::LinkRequest = ops::parse(request)?;
            ops::reply(&chief_sidebar::subagent_link_plan(&req))
        }
        "page_tab" => {
            let req: HomeReq = ops::parse(request)?;
            let placed = req.workspace.as_ref().and_then(home_dock::page_tab);
            ops::reply(&placed.map(|placed| PageTabReply {
                tab: placed.tab,
                pane: placed.pane,
                screen_resource_id: placed.screen.resource_id.as_ref(),
                docked: home_dock::is_docked(placed.pane, placed.screen),
            }))
        }
        "page_is_docked" => {
            let req: HomeReq = ops::parse(request)?;
            ops::reply(&req.workspace.as_ref().is_some_and(home_dock::page_is_docked))
        }
        "is_chief_tab" => {
            let req: TabReq = ops::parse(request)?;
            ops::reply(&home_dock::is_chief_tab(&req.tab))
        }
        "keeps_tab" => {
            let req: KeepsReq = ops::parse(request)?;
            ops::reply(&home_dock::keeps_tab(&req.id, &req.workspace))
        }
        "is_placeholder_shell" => {
            let req: TabReq = ops::parse(request)?;
            ops::reply(&home_dock::is_placeholder_shell(&req.tab, &req.home))
        }
        "placeholder_shell" => {
            let req: ScreenReq = ops::parse(request)?;
            ops::reply(&home_dock::placeholder_shell(&req.screen, &req.home).map(|tab| tab.surface))
        }
        "ensure_plan" => {
            let req: HomeReq = ops::parse(request)?;
            ops::reply(&home_dock::ensure_plan(req.workspace.as_ref(), req.capabilities))
        }
        "pin_plan" => {
            let req: HomeReq = ops::parse(request)?;
            ops::reply(&home_dock::pin_plan(req.workspace.as_ref(), req.capabilities))
        }
        "allow_tabs_plan" => {
            let req: HomeReq = ops::parse(request)?;
            ops::reply(&home_dock::allow_tabs_plan(
                req.workspace.as_ref(),
                req.capabilities,
                req.fresh,
                req.dock_takes_tabs,
            ))
        }
        "ids_ready" => {
            let req: HomeReq = ops::parse(request)?;
            ops::reply(&home_dock::ids_ready(req.workspace.as_ref()))
        }
        "placeholder_plan" => {
            let req: HomeReq = ops::parse(request)?;
            ops::reply(&home_dock::placeholder_plan(
                req.workspace.as_ref(),
                req.checked,
                req.checked_ever,
                &req.home,
            ))
        }
        "reveal_when_docked" => {
            let req: HomeReq = ops::parse(request)?;
            ops::reply(
                &req.workspace.as_ref().is_some_and(|home| {
                    home_dock::reveal_when_docked(home, req.classic, req.ready)
                }),
            )
        }
        "opens_link" => {
            let req: LinkReq = ops::parse(request)?;
            ops::reply(&home_dock::opens_link(req.scheme.as_deref()))
        }
        "chief_tab_open" => {
            let req: chief_tab_key::OpenRequest = ops::parse(request)?;
            ops::reply(&chief_tab_key::is_open(&req.chief, &req.workspaces))
        }
        "chief_tab_key_step" => {
            let req: chief_tab_key::StepRequest = ops::parse(request)?;
            ops::reply(&chief_tab_key::step(req.state, req.event))
        }
        "chief_action_plan" => {
            let req: ActionPlanReq = ops::parse(request)?;
            Ok(json!({
                "stop": ops::reply(&action_plan::stop(&req.front, &req.chiefs))?,
                "settings": ops::reply(&action_plan::settings(&req.front, &req.chiefs))?,
            }))
        }
        "launch_cache_fingerprint" => {
            let req: ShapeReq = ops::parse(request)?;
            ops::reply(&launch_cache::fingerprint(&req.shape))
        }
        "launch_cache_path" => {
            let req: OwnerReq = ops::parse(request)?;
            ops::reply(&launch_cache::relative_path(&req.owner))
        }
        "launch_cache_inbox_key" => {
            let req: OwnersReq = ops::parse(request)?;
            ops::reply(&launch_cache::inbox_key(&req.owners))
        }
        "launch_cache_load_accepts" => {
            let req: LoadReq = ops::parse(request)?;
            ops::reply(&launch_cache::load_accepts(
                &req.schema,
                &req.file_schema,
                &req.account,
                &req.file_account,
            ))
        }
        "launch_cache_step" => {
            let req: SaveStepReq = ops::parse(request)?;
            ops::reply(&launch_cache::step(req.state, req.event))
        }
        "pin_migration_run" => {
            let req: MigrationRunReq = ops::parse(request)?;
            ops::reply(&pins::migration_run(
                req.cloud.as_deref(),
                &req.rows,
                &req.kept,
                &req.sending,
                &req.refused,
            ))
        }
        "pin_migration_adopted" => {
            let req: MigrationAdoptedReq = ops::parse(request)?;
            ops::reply(&pins::migration_adopted(
                &req.ids,
                &req.accepted,
                &req.sending,
                &req.refused,
            ))
        }
        "pin_drop" => {
            let req: PinDropReq = ops::parse(request)?;
            ops::reply(&pins::drop_pins(req.pins, &req.gone))
        }
        "sidebar_shows" => {
            let req: ShowsReq = ops::parse(request)?;
            let shown: Vec<&str> = req
                .rows
                .iter()
                .filter(|row| pins::shows(row, &req.hidden))
                .map(|row| row.id.as_str())
                .collect();
            ops::reply(&shown)
        }
        "sidebar_hide" => {
            let req: HideReq = ops::parse(request)?;
            ops::reply(&pins::hide(&req.id, &req.rows, req.hidden))
        }
        "sidebar_owner_of" => {
            let req: OwnerOfReq = ops::parse(request)?;
            ops::reply(&pins::owner_of(&req.id, &req.inboxes))
        }
        "sidebar_place" => {
            let req: PlaceReq = ops::parse(request)?;
            ops::reply(&pins::place(&req.pinned, &req.id, req.index, req.base, &req.inboxes))
        }
        "sidebar_mark_unread" => {
            let req: MarkReq = ops::parse(request)?;
            ops::reply(&pins::mark_unread(req.on, &req.id, &req.marks))
        }
        "move_targets" => {
            let req: TargetsReq = ops::parse(request)?;
            ops::reply(&chief_move::targets(&req.local_home, &req.hosts, &req.cloud))
        }
        "move_plan" => {
            let req: MovePlanReq = ops::parse(request)?;
            ops::reply(&chief_move::plan(
                &req.to,
                &req.kind,
                &req.source_home,
                &req.target_home,
                req.token_file.as_deref(),
            ))
        }
        "move_rollback" => {
            let req: RollbackReq = ops::parse(request)?;
            ops::reply(&chief_move::rollback(&req.source_home, req.token_file.as_deref()))
        }
        "move_target_home" => {
            let req: TargetHomeReq = ops::parse(request)?;
            ops::reply(&chief_move::target_home(&req.home, &req.user_home))
        }
        "teleport_chip" => {
            let req: teleport_chip::ChipInputs = ops::parse(request)?;
            ops::reply(&teleport_chip::chip(&req))
        }
        "chief_dm_key" => {
            let req: DmKeyReq = ops::parse(request)?;
            ops::reply(&direct_messages::key(&req.chief))
        }
        "chief_dm_request" => {
            let req: DmRequestReq = ops::parse(request)?;
            Ok(direct_messages::request(&req.me, &req.chief, &req.name))
        }
        "chief_dm_records" => {
            let req: DmRecordsReq = ops::parse(request)?;
            ops::reply(&direct_messages::records(&req.listed))
        }
        "chief_dm_missing" => {
            let req: DmMissingReq = ops::parse(request)?;
            ops::reply(&direct_messages::missing(&req.all, &req.listed))
        }
        _ => Err(OpError::Unknown),
    }
}
