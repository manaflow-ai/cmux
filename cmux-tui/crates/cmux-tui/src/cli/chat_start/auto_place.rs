//! A new chat's Auto place (acpmux `place_mode`): the mode of every chat whose
//! start names no target (no `--on`, `CMUX_ON` or `chat.on`), and `--on auto`. This Mac when
//! acpmux's placement says it has room, as before; when it is busy and AutoCloud is on here
//! (`cloud.autoCloud`, default off), a machine its owner enrolled in AutoCloud that is idle
//! (`autocloud_enroll.rs`); else a new Cloud VM (the hybrid start where it is on). Never a
//! machine that is not enrolled. With Cloud off or signed out, the
//! chat starts here as before; with no acpmux daemon here, a new Cloud VM when signed in. The same `place_mode::decide` as acpmux's `_acpmux/chat_place`,
//! from the same verdict (its host rows carry `autoCloud` since chat_place v2).

use acpmux::place_mode::{self, Facts, Place, PlaceMode};
use cmux_cloud_start_core::hybrid::Account;
use serde_json::Value;

use super::super::cloud_start_chat::Machine;
use super::super::{GlobalArgs, OutputMode};
use super::{Route, Start, hybrid_start};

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

/// The route Auto gives `start`, or `Route::Here`. A Cloud route says why on stderr.
pub(super) fn route(global: &GlobalArgs, start: &Start) -> Route {
    if !applies(start) {
        return Route::Here;
    }
    // Signed in and Cloud allowed, read with the start's own machine list; the plan is the
    // hybrid start's own read, so none here.
    let account = || hybrid_start::account_now(global);
    let verdict = super::super::agents::chat::chat_place_verdict(global);
    let (route, why) = pick(verdict, account, acpmux::placement::auto_cloud_on());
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
