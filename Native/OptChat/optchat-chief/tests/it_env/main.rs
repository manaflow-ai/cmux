//! Consolidated env-mutating integration test harness for `optchat-chief`.
//!
//! Env-mutating tests acquire `env_guard::lock()` (exclusive write lock) and
//! restore any environment variables they change on drop, while non-mutating
//! sibling tests acquire `env_guard::read()` (shared read lock), allowing 14
//! suites to share one compiled binary without interfering with each other or `it`.

#[path = "../common/mod.rs"]
mod common;

#[allow(dead_code)]
#[path = "../exe/mod.rs"]
mod exe;

pub(crate) mod env_guard;

#[path = "../acpmux_ended.rs"]
mod acpmux_ended;
#[path = "../backup_gitleaks.rs"]
mod backup_gitleaks;
#[path = "../brain_daemon.rs"]
mod brain_daemon;
#[path = "../brain_gateway.rs"]
mod brain_gateway;
#[path = "../compactor_setup_acpmux.rs"]
mod compactor_setup_acpmux;
#[path = "../mcp_hub.rs"]
mod mcp_hub;
#[path = "../memory_files_cli.rs"]
mod memory_files_cli;
#[path = "../replay_live.rs"]
mod replay_live;
#[path = "../slash_skills.rs"]
mod slash_skills;
#[path = "../spawn_auto_pick.rs"]
mod spawn_auto_pick;
#[path = "../spawn_harness_route.rs"]
mod spawn_harness_route;
#[path = "../spawn_route_fixforward.rs"]
mod spawn_route_fixforward;
#[path = "../spawn_route_settings.rs"]
mod spawn_route_settings;
#[path = "../turn_hooks_skills.rs"]
mod turn_hooks_skills;
