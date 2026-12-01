//! `cmux carrier github-login-status`: the one line Settings > Cloud > Use My
//! GitHub Login shows under its toggle (cmux#69162 item 2, cmuxterm-hq RFD
//! 0241's state table).
//!
//! Leo, 2026-11-29: "we also need to deal with the lifecycle and states and
//! edge cases there."
//!
//! The per-machine decision is [`super::github_login_sync::decide`]; this
//! folds it over every machine this Mac carried its login to (the records
//! `sync-github-login` keeps, [`super::github_login_carry::records_dir`]) into
//! one state, the worst first, so Settings is a thin view: it reads `state`,
//! shows its sentence and `next_step`, and decides nothing.
//!
//! Request on stdin: `{"setting": "on" | "off" | "policy_off",
//! "pinned_login"?: "octocat", "reach"?: {"vm_…": "works" | "rejected" | "sso"
//! | "no_answer"}}`. `reach` is what a machine's own check said
//! (`cmux github login check`, cmux#68634), when the caller has it.
//!
//! Answer: `{"ok": true, "state": "…", "machines": N, "login"?: "octocat",
//! "next_step"?: "…"}`. `machines` is how many machines hold the login now.
//!
//! States: `off` (nothing held anywhere), `forgotten` (off, and every login
//! this Mac carried has been removed), `forgetting` (off, some machine still
//! holds one: removed when it next starts), `policy_off`, `ready` (on, nothing
//! carried yet: the next Cloud start carries it), `syncing` (a new token or
//! account is carried on the next start), `carried`, `rejected` (GitHub
//! rejects the token, here or on a machine), `sso`, `signed_out` (no gh login
//! on this Mac, or the pinned account left), `missing_scopes`, `unverified`
//! (GitHub or gh did not answer: nothing changes).
//!
//! Flagged off with the rest of RFD 0241: `{"ok": false, "error_code":
//! "disabled"}` unless `CMUX_GITHUB_LOGIN_SYNC=1`.

use std::collections::HashMap;
use std::io::Read as _;
use std::io::Write as _;
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::github_login_sync::{
    FLAG, Local, Machine, MachineKind, Reach, Record, Request, Setting, State, decide,
};

/// The most stdin read: the setting and one reach per machine.
const MAX_REQUEST_BYTES: usize = 1 << 20;

/// The most record files read: more machines than a person has.
const MAX_RECORDS: usize = 4096;

/// The suffix of the mark `sync-github-login` leaves where it removed a login.
pub(super) const FORGOTTEN_SUFFIX: &str = ".forgotten";

/// The one state Settings shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Summary {
    // Worst first: the fold keeps the smallest.
    Rejected,
    Sso,
    SignedOut,
    MissingScopes,
    Unverified,
    Syncing,
    Forgetting,
    Carried,
    Ready,
    PolicyOff,
    Forgotten,
    Off,
}

impl Summary {
    fn of(state: State) -> Self {
        match state {
            State::RejectedOnMac | State::RejectedOnMachine => Self::Rejected,
            State::SsoRequired => Self::Sso,
            State::SignedOutOnMac | State::PinnedAccountGone | State::NoGhLogin => Self::SignedOut,
            State::MissingScopes => Self::MissingScopes,
            State::Unverified => Self::Unverified,
            State::Syncing
            | State::TokenChanged
            | State::AccountSwitched
            | State::WaitingForMachine => Self::Syncing,
            State::Forgetting => Self::Forgetting,
            State::Synced => Self::Carried,
            // A team machine never holds the person's login: nothing of theirs there.
            State::SharedMachine => Self::Ready,
            State::PolicyOff => Self::PolicyOff,
            State::Off => Self::Off,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub(super) struct StatusRequest {
    pub setting: Setting,
    #[serde(default)]
    pub pinned_login: Option<String>,
    #[serde(default)]
    pub reach: HashMap<String, Reach>,
}

/// What this Mac carried: each machine's record, and whether any login it
/// carried was later removed.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct Carried {
    pub records: Vec<(String, Record)>,
    pub forgotten: bool,
}

/// Read the records folder. Unreadable means nothing carried.
pub(super) fn read_carried(dir: Option<&Path>) -> Carried {
    let mut carried = Carried::default();
    let Some(entries) = dir.and_then(|dir| std::fs::read_dir(dir).ok()) else {
        return carried;
    };
    for entry in entries.flatten().take(MAX_RECORDS) {
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        if name.starts_with('.') {
            continue;
        }
        if name.ends_with(FORGOTTEN_SUFFIX) {
            carried.forgotten = true;
        } else if let Some(machine) = name.strip_suffix(".json")
            && let Ok(bytes) = std::fs::read(entry.path())
            && let Ok(record) = serde_json::from_slice::<Record>(&bytes)
        {
            carried.records.push((machine.to_owned(), record));
        }
    }
    carried.records.sort_by(|a, b| a.0.cmp(&b.0));
    carried
}

/// The one line for Settings, from the setting, what this Mac's gh says, and
/// what it carried.
pub(super) fn summarize(
    status: &StatusRequest,
    local: Local,
    accounts: Option<Vec<String>>,
    carried: &Carried,
) -> Value {
    let request = Request {
        setting: status.setting,
        pinned_login: status.pinned_login.clone(),
        local: Some(local),
        accounts,
        machines: Vec::new(),
    };
    let machine = |id: &str, record: Option<Record>| Machine {
        id: id.to_owned(),
        kind: MachineKind::Own,
        awake: true,
        record,
        holds: None,
        reach: status.reach.get(id).copied(),
    };
    let steps: Vec<_> = carried
        .records
        .iter()
        .map(|(id, record)| decide(&request, &machine(id, Some(record.clone()))))
        .collect();
    let worst = steps.iter().map(|s| (Summary::of(s.state), s.state)).min_by_key(|(s, _)| *s);
    let (summary, state) = match worst {
        Some(worst) => worst,
        None => {
            // Nothing carried yet: what the next Cloud start would do.
            let state = decide(&request, &machine("next", None)).state;
            let summary = match (Summary::of(state), status.setting) {
                (Summary::Syncing, _) => Summary::Ready,
                (Summary::Off, Setting::Off) if carried.forgotten => Summary::Forgotten,
                (summary, _) => summary,
            };
            (summary, state)
        }
    };
    let held = carried.records.len();
    let mut line = json!({"ok": true, "state": summary, "machines": held});
    if let Some(map) = line.as_object_mut() {
        let login = match &request.local {
            Some(Local::Valid { login, .. }) => Some(login.clone()),
            _ => carried.records.first().map(|(_, record)| record.login.clone()),
        };
        if let Some(login) = login {
            map.insert("login".into(), json!(login));
        }
        // Only a state the person fixes outside Settings has a step: the toggle beside the line is the rest's.
        let next = match summary {
            Summary::Rejected | Summary::Sso | Summary::SignedOut | Summary::MissingScopes => {
                state.next_step()
            }
            _ => None,
        };
        if let Some(next) = next {
            map.insert("next_step".into(), json!(next));
        }
    }
    line
}

/// The answer for a request's text, reading gh through `observe` only when
/// the setting is on.
pub(super) fn answer_text(
    enabled: bool,
    text: &str,
    carried: &Carried,
    observe: impl FnOnce(Option<&str>) -> (Local, Option<Vec<String>>),
) -> Value {
    if !enabled {
        return json!({"ok": false, "error_code": "disabled"});
    }
    let Ok(status) = serde_json::from_str::<StatusRequest>(text) else {
        return json!({"ok": false, "error_code": "bad_request"});
    };
    if !status.pinned_login.as_deref().is_none_or(super::secrets::is_github_login) {
        return json!({"ok": false, "error_code": "bad_request"});
    }
    let (local, accounts) = match status.setting {
        Setting::On => observe(status.pinned_login.as_deref()),
        Setting::Off | Setting::PolicyOff => (Local::Unreachable, None),
    };
    summarize(&status, local, accounts, carried)
}

/// `cmux carrier github-login-status` from `carrier::run`: the exit code.
pub(super) fn run(args: &[String]) -> i32 {
    let enabled = std::env::var(FLAG).is_ok_and(|v| v == "1");
    let line = if args.len() != 1 {
        json!({"ok": false, "error_code": "bad_request"})
    } else {
        let mut text = String::new();
        match std::io::stdin().take(MAX_REQUEST_BYTES as u64 + 1).read_to_string(&mut text) {
            Ok(n) if n <= MAX_REQUEST_BYTES => {
                let dir = super::github_login_carry::records_dir();
                let carried =
                    if enabled { read_carried(dir.as_deref()) } else { Carried::default() };
                answer_text(enabled, &text, &carried, |pinned| {
                    let (local, accounts, _token) =
                        super::github_login_sync::observe_with_token(pinned);
                    (local, accounts)
                })
            }
            _ => json!({"ok": false, "error_code": "bad_request"}),
        }
    };
    let ok = line.get("ok") == Some(&json!(true));
    let mut stdout = std::io::stdout().lock();
    let _ = writeln!(stdout, "{line}");
    let _ = stdout.flush();
    if ok { 0 } else { 64 }
}

#[cfg(test)]
#[path = "github_login_status_tests.rs"]
mod tests;
