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
mod tests {
    use super::*;
    use serde_json::json;

    fn start(list: &[&str]) -> Start {
        let words: Vec<String> = list.iter().map(|w| (*w).to_owned()).collect();
        match super::super::parse(&words, None).unwrap() {
            super::super::Parsed::Run(start) => start,
            super::super::Parsed::Help => panic!("help"),
        }
    }

    fn verdict(busy: bool) -> Value {
        json!({"hosts": [{"name": "mac", "local": true, "room": if busy { 0.0 } else { 3.0 },
            "load": busy, "refused": busy.then_some("no room: RAM is the limit")}]})
    }

    fn signed_in() -> Account {
        Account { signed_in: true, flag: Some(true), ..Account::default() }
    }

    /// A chat nobody placed: here with room (the account is never read), a new Cloud VM when
    /// this Mac is busy and Cloud takes it, here when it cannot or acpmux gave no verdict.
    #[test]
    fn auto_starts_here_with_room_else_on_a_new_cloud_vm() {
        let (route, why) = pick(Ok(verdict(false)), || panic!("read the account with room"), false);
        assert_eq!(route, None);
        assert_eq!(why, "this Mac has room (for 3 more)");
        let (route, why) = pick(Ok(verdict(true)), signed_in, false);
        assert_eq!(route, Some(Route::Cloud(Machine::New)));
        assert!(why.starts_with("this Mac is busy (no room: RAM is the limit)"), "{why}");
        assert_eq!(pick(Ok(verdict(true)), Account::default, false).0, None);
        let disabled = || Account { cloud_disabled: true, ..signed_in() };
        assert_eq!(pick(Ok(verdict(true)), disabled, false).0, None);
        // No daemon: Cloud when signed in, else here with both fixes named.
        let (route, why) = pick(Err("no acpmux daemon".into()), signed_in, false);
        assert_eq!(route, Some(Route::Cloud(Machine::New)));
        assert_eq!(why, "no acpmux daemon here, so it starts in Cloud");
        let (route, why) = pick(Err("no acpmux daemon".into()), Account::default, false);
        assert_eq!(route, None);
        assert!(why.contains("acpmux daemon") && why.contains("sign in"), "{why}");
        let off = || Account { cloud_disabled: true, ..signed_in() };
        assert_eq!(pick(Err("no acpmux daemon".into()), off, false).0, None);
        let no_hybrid = || Account { flag: Some(false), ..signed_in() };
        let (route, why) = pick(Ok(verdict(true)), no_hybrid, false);
        assert_eq!(route, None);
        assert!(why.contains("hybrid chats are not on"), "{why}");
    }

    fn verdict_enrolled() -> Value {
        json!({"hosts": [
            {"name": "mac", "local": true, "room": 0.0, "load": true,
             "refused": "no room: RAM is the limit"},
            {"name": "studio", "local": false, "room": 6.0, "load": false,
             "autoCloud": {"v": 1, "enrolled": true, "accepting": true, "caps": ["macos"]}},
            {"name": "desk", "local": false, "room": 9.0, "load": false,
             "autoCloud": {"v": 1, "enrolled": true, "accepting": false,
                "why": "owner active (away 4s of 600s)", "caps": ["macos"]}}]})
    }

    /// AutoCloud on: a busy Mac's chat goes to the enrolled, idle peer (never the one whose
    /// owner is at it) before Cloud, with no account read needed for it. Off: as before.
    #[test]
    fn auto_with_autocloud_on_places_on_an_enrolled_idle_peer() {
        let (route, why) = pick(Ok(verdict_enrolled()), signed_in, true);
        assert_eq!(route, Some(Route::Peer("studio".into())), "{why}");
        assert!(why.contains("enrolled in AutoCloud and idle"), "{why}");
        let (route, _) = pick(Ok(verdict_enrolled()), signed_in, false);
        assert_eq!(route, Some(Route::Cloud(Machine::New)));
        // An older acpmux's verdict (no autoCloud on any row): as before.
        let (route, _) = pick(Ok(verdict(true)), signed_in, true);
        assert_eq!(route, Some(Route::Cloud(Machine::New)));
    }

    fn machines() -> Result<Value, Value> {
        Ok(json!({"loaded": true, "account": {"signed_in": true, "user": "user_me"},
            "machines": [{"machine_id": "m_agent", "title": "cloud-chats", "status": "running",
                "created_by": "user_me", "last_active_at": "2026-11-29T09:00:00Z"}]}))
    }

    /// AutoCloud on: two Auto starts from a busy Mac land on the one agent VM, never a new VM
    /// each. Off: a new VM as before, and the list is never read.
    #[test]
    fn two_auto_starts_with_autocloud_on_land_on_the_same_agent_vm() {
        let start = || {
            let (route, why) = pick(Ok(verdict(true)), signed_in, true);
            on_agent_vm(route, why, true, false, machines)
        };
        let (first, why) = start();
        assert_eq!(first, Some(Route::Cloud(Machine::Target("m_agent".into()))), "{why}");
        assert!(why.ends_with("on your agent VM"), "{why}");
        assert_eq!(start().0, first);
        let (route, why) = pick(Ok(verdict(true)), signed_in, false);
        let off =
            on_agent_vm(route, why, false, false, || panic!("read the list with AutoCloud off"));
        assert_eq!(off.0, Some(Route::Cloud(Machine::New)));
        // Room here: here, and the list is never read.
        let (route, why) = pick(Ok(verdict(false)), || panic!("account"), true);
        assert_eq!(on_agent_vm(route, why, true, false, || panic!("list")).0, None);
        // An enrolled peer stays the peer.
        let (route, why) = pick(Ok(verdict_enrolled()), signed_in, true);
        let peer = on_agent_vm(route, why, true, false, || panic!("list"));
        assert_eq!(peer.0, Some(Route::Peer("studio".into())));
    }

    /// A lane start (`--brief`) keeps a machine of its own (RFD 0063), so the list is never read.
    #[test]
    fn a_lane_start_with_autocloud_on_keeps_its_own_new_vm() {
        let (route, why) = pick(Ok(verdict(true)), signed_in, true);
        let lane = on_agent_vm(route, why, true, true, || panic!("a lane read the list"));
        assert_eq!(lane.0, Some(Route::Cloud(Machine::New)));
    }

    /// `--on cloud` with AutoCloud on: the agent VM, paused too; none while one is being made.
    #[test]
    fn on_cloud_with_autocloud_on_names_the_agent_vm_even_paused() {
        let paused = json!({"loaded": true, "account": {"signed_in": true, "user": "u"},
            "machines": [{"machine_id": "m_nap", "title": "cloud-chats", "status": "paused",
                "created_by": "u"}]});
        assert_eq!(agent_vm_for_cloud(&paused), Some(Machine::Target("m_nap".into())));
        let making = json!({"loaded": true, "machines": [], "creating": [{"status": "creating"}]});
        assert_eq!(agent_vm_for_cloud(&making), None);
        let none = json!({"loaded": true, "machines": []});
        assert_eq!(agent_vm_for_cloud(&none), Some(Machine::New));
    }

    /// AutoCloud on and the agent VM still being made: the chat starts here, not on a second VM.
    /// A list Auto cannot read: a new VM as before (the Cloud start refuses it with its reason).
    #[test]
    fn an_agent_vm_being_made_keeps_the_chat_here() {
        let making =
            || Ok(json!({"loaded": true, "machines": [], "creating": [{"status": "creating"}]}));
        let (route, why) = pick(Ok(verdict(true)), signed_in, true);
        let (route, why) = on_agent_vm(route, why, true, false, making);
        assert_eq!(route, None);
        assert!(why.contains("still being made"), "{why}");
        let (route, why) = pick(Ok(verdict(true)), signed_in, true);
        let unread =
            on_agent_vm(route, why, true, false, || Err(json!({"code": "app.unavailable"})));
        assert_eq!(unread.0, Some(Route::Cloud(Machine::New)));
    }

    /// Every Auto choice is said, a start here too, so a signed-out host's caller learns why it
    /// stayed here: a line for a person, a `progress` object for `--json`, nothing when quiet.
    #[test]
    fn auto_says_why_it_starts_here() {
        let (route, why) = pick(Ok(verdict(true)), Account::default, false);
        assert_eq!(route, None);
        let line = said(OutputMode::Human, &why).unwrap();
        assert!(line.starts_with("Auto: this Mac is busy"), "{line}");
        assert!(line.contains("cloud needs you signed in"), "{line}");
        let progress: Value = serde_json::from_str(&said(OutputMode::Json, &why).unwrap()).unwrap();
        assert!(progress["progress"].as_str().unwrap().starts_with("auto: "), "{progress}");
        assert_eq!(said(OutputMode::Quiet, &why), None);
    }

    /// Auto weighs only a start a Cloud VM runs the same: no target named, nothing of this
    /// Mac's own in it.
    #[test]
    fn auto_weighs_only_a_start_with_nothing_of_this_macs_own() {
        assert!(applies(&start(&["--prompt", "hi"])));
        assert!(applies(&start(&[])));
        assert!(!applies(&start(&["--on", "here", "--prompt", "hi"])));
        assert!(!applies(&start(&["--on", "vm:new", "--prompt", "hi"])));
        assert!(!applies(&start(&["--cwd", "/tmp", "--prompt", "hi"])));
        assert!(!applies(&start(&["--environment", "env_1", "--prompt", "hi"])));
    }
}
