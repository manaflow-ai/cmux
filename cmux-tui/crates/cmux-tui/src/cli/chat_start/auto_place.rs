//! A new chat's Auto place (acpmux `place_mode`): the mode of every chat whose
//! start names no target (no `--on`, `CMUX_ON` or `chat.on`), and `--on auto`. This Mac when
//! acpmux's placement says it has room, as before; when it is busy and AutoCloud is on here
//! (`cloud.autoCloud`, default off), a machine its owner enrolled in AutoCloud that is idle
//! (`autocloud_enroll.rs`); else a new Cloud VM (the hybrid start where it is on). Never a
//! machine that is not enrolled. With AutoCloud on, the new Cloud VM is the person's agent VM,
//! the one their login is on (`agent_vm.rs`), so new chats reuse that login. With Cloud off or
//! signed out, the chat starts here as before; with no acpmux daemon here, a new Cloud VM when
//! signed in. The same `place_mode::decide` as acpmux's `_acpmux/chat_place`,
//! from the same verdict (its host rows carry `autoCloud` since chat_place v2).

use acpmux::place_mode::{self, Facts, Place, PlaceMode};
use cmux_cloud_start_core::hybrid::Account;
use serde_json::Value;

use super::super::cloud_start_chat::Machine;
use super::super::{GlobalArgs, OutputMode};
use super::{Route, Start, hybrid_start};
use agent_vm::AgentVm;

#[path = "agent_vm.rs"]
mod agent_vm;

/// The `--on` word that asks for Auto by name.
pub(super) const AUTO: &str = "auto";

/// Whether Auto weighs this start: it names no target, and nothing in it is this Mac's own (a
/// clone, a folder here, an environment, files to attach), so a Cloud VM would run it the same.
pub(super) fn applies(start: &Start) -> bool {
    start.on.is_none()
        // The signed endpoint and Cloud bridge both launch through this Mac's daemon.
        && start.inference_mode.is_none()
        && start.repo.is_none()
        && start.cwd.is_none()
        && start.from_folder.is_none()
        && start.environment.is_none()
        && !start.no_folder
        && start.attach.is_empty()
}

/// Auto's route from the placement verdict and the account (read only when this Mac is busy),
/// and why. None: here, as before.
pub(super) fn pick(
    verdict: Result<Value, String>,
    account: impl FnOnce() -> Account,
    auto_cloud: bool,
) -> (Option<Route>, String) {
    let Ok(verdict) = verdict else {
        // No answer: no daemon here (a Linux box, a CI runner), so "here" is no place a chat can
        // start. Cloud when the account has it; else say both ways out.
        let account = account();
        return if account.signed_in && !account.cloud_disabled {
            (
                Some(Route::Cloud(Machine::New)),
                "no acpmux daemon here, so it starts in Cloud".into(),
            )
        } else {
            (
                None,
                "no acpmux daemon here and not signed in to Cloud: start the daemon \
                 (`acpmux daemon`) or sign in (`cmux login`, or --cloud-token-file)"
                    .into(),
            )
        };
    };
    let local = place_mode::local_of(&verdict);
    let account = if local.busy.is_some() { account() } else { Account::default() };
    let enrolled = if auto_cloud { place_mode::enrolled_of(&verdict) } else { Vec::new() };
    let facts = Facts { local, account, enrolled, ..Facts::default() };
    let decision = place_mode::decide(&PlaceMode::Auto, &facts);
    // Auto leaves a busy Mac only where the hybrid start is on for the account (its flag or a
    // plan that grants it): nobody without it gets a Cloud VM they did not pick.
    match decision.place {
        Place::Cloud { hybrid: true } => (Some(Route::Cloud(Machine::New)), decision.why),
        // AutoCloud's enrolled tier: a peer of the app's acpmux, by name.
        Place::Machine { id } => (Some(Route::Peer(id)), decision.why),
        Place::Cloud { hybrid: false } => (
            None,
            "this Mac is busy, and hybrid chats are not on for this account, so it starts here"
                .into(),
        ),
        _ => (None, decision.why),
    }
}

/// With AutoCloud on, Auto's new Cloud VM becomes the person's agent VM, the one their login is
/// on ([`agent_vm`]): two chats in a row land on one VM, and a VM still being made keeps the
/// chat here rather than making a second. `listed` (the app's `cloud list-machines`) is read
/// only then. Off, or any other route: as `pick` gave it.
pub(super) fn on_agent_vm(
    route: Option<Route>,
    why: String,
    auto_cloud: bool,
    lane: bool,
    listed: impl FnOnce() -> Result<Value, Value>,
) -> (Option<Route>, String) {
    if !auto_cloud || route != Some(Route::Cloud(Machine::New)) {
        return (route, why);
    }
    // A lane start (`--brief`) keeps a machine of its own (RFD 0063: one VM per agent); only
    // the person's own chats share the agent VM.
    if lane {
        return (route, why);
    }
    let pick = listed().map_or(AgentVm::On(Machine::New), |listed| agent_vm::pick(&listed));
    match pick {
        AgentVm::On(Machine::Target(id)) => {
            (Some(Route::Cloud(Machine::Target(id))), format!("{why}; on your agent VM"))
        }
        AgentVm::On(machine) => (Some(Route::Cloud(machine)), why),
        AgentVm::Making => (
            None,
            "this Mac is busy, and your agent VM is still being made, so it starts here".into(),
        ),
    }
}

/// `--on cloud` with AutoCloud on: the person's agent VM ([`agent_vm`]), or a new one when they
/// have none. None: it is still being made (the caller refuses, retryable, never a second VM).
pub(super) fn agent_vm_for_cloud(listed: &Value) -> Option<Machine> {
    match agent_vm::pick(listed) {
        AgentVm::On(machine) => Some(machine),
        AgentVm::Making => None,
    }
}

/// The route Auto gives `start`, or `Route::Here`. A Cloud route says why on stderr.
pub(super) fn route(global: &GlobalArgs, start: &Start) -> Route {
    if !applies(start) {
        return Route::Here;
    }
    // Signed in and Cloud allowed, read with the start's own machine list; the plan is the
    // hybrid start's own read, so none here.
    let account = || hybrid_start::account_now(global);
    let verdict = super::super::agents::chat::chat_place_verdict(global);
    let auto_cloud = acpmux::placement::auto_cloud_on();
    let (route, why) = pick(verdict, account, auto_cloud);
    let listed = || super::super::cloud_start_chat::app_machines(global);
    let (route, why) = on_agent_vm(route, why, auto_cloud, start.brief.is_some(), listed);
    // Said for a start here too: a host signed out of Cloud, or one with room, starts here, and
    // its caller learns which (a lane host read three silent starts here as Auto never trying).
    if let Some(line) = said(global.output, &why) {
        eprintln!("{line}");
    }
    route.unwrap_or(Route::Here)
}

/// Auto's choice as the stderr line `output` shows: `Auto: WHY` for a person, a `progress`
/// object (as `--fallback`'s placement lines) for `--json`, nothing for `--quiet`.
pub(super) fn said(output: OutputMode, why: &str) -> Option<String> {
    match output {
        OutputMode::Human => Some(format!("Auto: {why}")),
        OutputMode::Quiet => None,
        _ => Some(serde_json::json!({"progress": format!("auto: {why}")}).to_string()),
    }
}

#[cfg(test)]
#[path = "auto_place_tests.rs"]
mod tests;
