//! Zero-DOM bytes dispatch for all `dock.*` ops.

use super::*;
use crate::ops::{self, OpError};
use serde::Serialize;

#[derive(Serialize)]
struct ActionPlanOut {
    stop: action_plan::Stop,
    settings: action_plan::Settings,
}

/// Runs `dock.NAME` directly from request JSON bytes to reply JSON bytes without `Value` trees.
pub fn call_bytes(name: &str, bytes: &[u8]) -> Option<Result<Vec<u8>, OpError>> {
    match name {
        "chief_sidebar_menu_removals" => ops::typed_bytes_ok(bytes, |req: MenuRemovalsReq| {
            chief_sidebar::menu_removals(req.is_app, req.is_chief, req.is_tile)
        }),
        "chief_sidebar_is_unread" => ops::typed_bytes_ok(bytes, |req: ChiefUnreadReq| {
            chief_sidebar::is_unread(req.chief.as_deref(), &req.unread)
        }),
        "chief_sidebar_home_dot" => ops::typed_bytes_ok(bytes, |req: HomeDotReq| {
            chief_sidebar::home_unread_dot(req.home_unread)
        }),
        "chief_sidebar_link_plan" => {
            ops::typed_bytes_ok(bytes, |req: chief_sidebar::LinkRequest| {
                chief_sidebar::subagent_link_plan(&req)
            })
        }
        "page_tab" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let req: HomeReq = serde_json::from_slice(bytes).ok()?;
            let placed = req.workspace.as_ref().and_then(home_dock::page_tab);
            let out = placed.map(|placed| PageTabReply {
                tab: placed.tab,
                pane: placed.pane,
                screen_resource_id: placed.screen.resource_id.as_ref(),
                docked: home_dock::is_docked(placed.pane, placed.screen),
            });
            Some(ops::to_json_vec_with_cap(&out, 512))
        }
        "page_is_docked" => ops::typed_bytes_ok(bytes, |req: HomeReq| {
            req.workspace.as_ref().is_some_and(home_dock::page_is_docked)
        }),
        "is_chief_tab" => {
            ops::typed_bytes_ok(bytes, |req: TabReq| home_dock::is_chief_tab(&req.tab))
        }
        "keeps_tab" => ops::typed_bytes_ok(bytes, |req: KeepsReq| {
            home_dock::keeps_tab(&req.id, &req.workspace)
        }),
        "is_placeholder_shell" => ops::typed_bytes_ok(bytes, |req: TabReq| {
            home_dock::is_placeholder_shell(&req.tab, &req.home)
        }),
        "placeholder_shell" => ops::typed_bytes_ok(bytes, |req: ScreenReq| {
            home_dock::placeholder_shell(&req.screen, &req.home).map(|tab| tab.surface)
        }),
        "ensure_plan" => ops::typed_bytes_ok(bytes, |req: HomeReq| {
            home_dock::ensure_plan(req.workspace.as_ref(), req.capabilities)
        }),
        "pin_plan" => ops::typed_bytes_ok(bytes, |req: HomeReq| {
            home_dock::pin_plan(req.workspace.as_ref(), req.capabilities)
        }),
        "allow_tabs_plan" => ops::typed_bytes_ok(bytes, |req: HomeReq| {
            home_dock::allow_tabs_plan(
                req.workspace.as_ref(),
                req.capabilities,
                req.fresh,
                req.dock_takes_tabs,
            )
        }),
        "ids_ready" => {
            ops::typed_bytes_ok(bytes, |req: HomeReq| home_dock::ids_ready(req.workspace.as_ref()))
        }
        "placeholder_plan" => ops::typed_bytes_ok(bytes, |req: HomeReq| {
            home_dock::placeholder_plan(
                req.workspace.as_ref(),
                req.checked,
                req.checked_ever,
                &req.home,
            )
        }),
        "reveal_when_docked" => ops::typed_bytes_ok(bytes, |req: HomeReq| {
            req.workspace
                .as_ref()
                .is_some_and(|home| home_dock::reveal_when_docked(home, req.classic, req.ready))
        }),
        "opens_link" => {
            ops::typed_bytes_ok(bytes, |req: LinkReq| home_dock::opens_link(req.scheme.as_deref()))
        }
        "chief_tab_open" => ops::typed_bytes_ok(bytes, |req: chief_tab_key::OpenRequest| {
            chief_tab_key::is_open(&req.chief, &req.workspaces)
        }),
        "chief_tab_key_step" => ops::typed_bytes_ok(bytes, |req: chief_tab_key::StepRequest| {
            chief_tab_key::step(req.state, req.event)
        }),
        "chief_action_plan" => ops::typed_bytes_ok(bytes, |req: ActionPlanReq| ActionPlanOut {
            stop: action_plan::stop(&req.front, &req.chiefs),
            settings: action_plan::settings(&req.front, &req.chiefs),
        }),
        "launch_cache_fingerprint" => {
            ops::typed_bytes_ok(bytes, |req: ShapeReq| launch_cache::fingerprint(&req.shape))
        }
        "launch_cache_path" => {
            ops::typed_bytes_ok(bytes, |req: OwnerReq| launch_cache::relative_path(&req.owner))
        }
        "launch_cache_inbox_key" => {
            ops::typed_bytes_ok(bytes, |req: OwnersReq| launch_cache::inbox_key(&req.owners))
        }
        "launch_cache_load_accepts" => ops::typed_bytes_ok(bytes, |req: LoadReq| {
            launch_cache::load_accepts(
                &req.schema,
                &req.file_schema,
                &req.account,
                &req.file_account,
            )
        }),
        "launch_cache_step" => {
            ops::typed_bytes_ok(bytes, |req: SaveStepReq| launch_cache::step(req.state, req.event))
        }
        "pin_migration_run" => ops::typed_bytes_ok(bytes, |req: MigrationRunReq| {
            pins::migration_run(
                req.cloud.as_deref(),
                &req.rows,
                &req.kept,
                &req.sending,
                &req.refused,
            )
        }),
        "pin_migration_adopted" => ops::typed_bytes_ok(bytes, |req: MigrationAdoptedReq| {
            pins::migration_adopted(&req.ids, &req.accepted, &req.sending, &req.refused)
        }),
        "pin_drop" => {
            ops::typed_bytes_ok(bytes, |req: PinDropReq| pins::drop_pins(req.pins, &req.gone))
        }
        "sidebar_shows" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let req: ShowsReq = serde_json::from_slice(bytes).ok()?;
            let shown: Vec<&str> = req
                .rows
                .iter()
                .filter(|row| pins::shows(row, &req.hidden))
                .map(|row| row.id.as_str())
                .collect();
            Some(ops::to_json_vec_with_cap(
                &shown,
                shown.len().saturating_mul(20).clamp(128, 1 << 20),
            ))
        }
        "sidebar_hide" => {
            ops::typed_bytes_ok(bytes, |req: HideReq| pins::hide(&req.id, &req.rows, req.hidden))
        }
        "sidebar_owner_of" => {
            ops::typed_bytes_ok(bytes, |req: OwnerOfReq| pins::owner_of(&req.id, &req.inboxes))
        }
        "sidebar_place" => ops::typed_bytes_ok(bytes, |req: PlaceReq| {
            pins::place(&req.pinned, &req.id, req.index, req.base, &req.inboxes)
        }),
        "sidebar_mark_unread" => ops::typed_bytes_ok(bytes, |req: MarkReq| {
            pins::mark_unread(req.on, &req.id, &req.marks)
        }),
        "move_targets" => ops::typed_bytes_ok(bytes, |req: TargetsReq| {
            chief_move::targets(&req.local_home, &req.hosts, &req.cloud)
        }),
        "move_plan" => ops::typed_bytes_ok(bytes, |req: MovePlanReq| {
            chief_move::plan(
                &req.to,
                &req.kind,
                &req.source_home,
                &req.target_home,
                req.token_file.as_deref(),
            )
        }),
        "move_rollback" => ops::typed_bytes_ok(bytes, |req: RollbackReq| {
            chief_move::rollback(&req.source_home, req.token_file.as_deref())
        }),
        "move_target_home" => ops::typed_bytes_ok(bytes, |req: TargetHomeReq| {
            chief_move::target_home(&req.home, &req.user_home)
        }),
        "teleport_chip" => {
            ops::typed_bytes_ok(bytes, |req: teleport_chip::ChipInputs| teleport_chip::chip(&req))
        }
        "chief_dm_key" => {
            ops::typed_bytes_ok(bytes, |req: DmKeyReq| direct_messages::key(&req.chief))
        }
        "chief_dm_request" => ops::typed_bytes_ok(bytes, |req: DmRequestReq| {
            direct_messages::request(&req.me, &req.chief, &req.name)
        }),
        "chief_dm_records" => {
            ops::typed_bytes_ok(bytes, |req: DmRecordsReq| direct_messages::records(&req.listed))
        }
        "chief_dm_missing" => ops::typed_bytes_ok(bytes, |req: DmMissingReq| {
            direct_messages::missing(&req.all, &req.listed)
        }),
        _ => None,
    }
}
