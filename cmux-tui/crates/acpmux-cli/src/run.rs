//! Dispatch of every parsed CLI command against the daemon.

use crate::command::*;
use crate::host_budget::{host_pressure_line, warn_host_pressure};
use crate::output::*;
use crate::session_folder::new_session_cwd;
use crate::{errors, orchestrate};
use acpmux::client::Client;
use acpmux::config::{Config, home};
use acpmux::daemon::connect;
use acpmux::rpc::method;
use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::future::Future;
use std::pin::Pin;

pub(super) type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + 'a>>;

#[inline(never)]
pub(super) fn box_fut<'a, F>(make: impl FnOnce() -> F) -> BoxFuture<'a, F::Output>
where
    F: Future + 'a,
{
    Box::pin(make())
}

pub use acpmux::cli::run::{
    move_auto, move_end, resolve_id, resume_held, sent_list_lines, sent_status_line, session_info,
    session_info_fields, session_move, transfer,
};

mod board;
mod permission;
pub(crate) use permission::{Answer, answer_permission, answer_question};

mod extra;
pub(crate) mod fanout;
mod history_upkeep;
mod host_drain;
pub(crate) mod launch;
pub(crate) mod ls;
pub(crate) mod ls_archived;
pub(crate) mod ls_leads;
pub(crate) mod ls_pages;
pub(crate) mod ls_tools;
pub(crate) mod machine_unreachable;
pub use ls::LsArgs;
mod parent;
mod rebalance;
mod route_death;
mod send_async;
mod standard;

pub(crate) async fn run_client(cmd: Command, json_out: bool, suppress_reads: bool) -> Result<()> {
    if let Command::DetachParent { session } = &cmd {
        crate::detach::run(session, json_out).await
    } else if standard::handles(&cmd) {
        standard::run(cmd, json_out, suppress_reads).await
    } else {
        extra::run(cmd, json_out, suppress_reads).await
    }
}

#[cfg(all(test, unix))]
mod list_callers_tests;
