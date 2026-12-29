//! Consolidated integration tests running under `daemon_env::Process::stand_in()`.
//!
//! Each suite previously linked the whole `cmux-tui` binary only to install the same
//! `Process::stand_in()` hermetic environment before `main`. Grouping them cuts 5 binaries to 1.

#![cfg(unix)]
#![allow(clippy::duplicate_mod, clippy::needless_borrow)]

#[path = "../../acpmux/tests/support/daemon_env.rs"]
mod daemon_env;

const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

#[path = "journey_support/mod.rs"]
mod journey_support;

#[path = "it_stand_in/acp_subsession_mcp.rs"]
mod acp_subsession_mcp;
#[path = "it_stand_in/acpmux_bin_cmux_layout.rs"]
mod acpmux_bin_cmux_layout;
#[path = "it_stand_in/agent_cli_job_journey.rs"]
mod agent_cli_job_journey;
#[path = "it_stand_in/chief_work_daemons.rs"]
mod chief_work_daemons;
#[cfg(target_os = "linux")]
#[path = "it_stand_in/native_workflow.rs"]
mod native_workflow;
