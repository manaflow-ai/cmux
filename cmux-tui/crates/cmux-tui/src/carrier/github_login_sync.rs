//! `cmux carrier github-login-plan`: the lifecycle of a person's own `gh`
//! login carried to their Cloud machines (cmuxterm-hq RFD "Opt in to syncing
//! your gh login to Cloud machines, with the GitHub App as the floor").
//!
//! Leo, 2026-11-29: "people need to be able to opt in to syncing up their gh
//! auth stuff from their machine. we also need to deal with the lifecycle and
//! states and edge cases there."
//!
//! The carry itself already exists (`cmux carrier secrets`, ops
//! `use-github-login` and `replace-git-host-token`). What did not exist is
//! the part that decides, for each machine, whether to carry, replace,
//! forget or leave it, and what the app shows. That decision is here, pure:
//! the app writes one JSON request on stdin, this prints one JSON plan on
//! stdout and touches nothing.
//!
//! Request:
//!
//! ```json
//! {"setting": "on" | "off" | "policy_off",
//!  "pinned_login"?: "octocat",
//!  "local": {"kind": "valid", "login": "octocat", "fingerprint": "…", "scopes"?: ["repo"]}
//!         | {"kind": "rejected", "fingerprint": "…"} | {"kind": "unreachable"}
//!         | {"kind": "signed_out"} | {"kind": "no_gh"},
//!  "accounts"?: ["octocat", "work-account"],
//!  "machines": [{"id": "vm_…", "kind": "own" | "team_shared", "awake": true,
//!                "record"?: {"login": "octocat", "fingerprint": "…", "carried_at_ms": 0},
//!                "holds"?: true,
//!                "reach"?: "works" | "rejected" | "sso" | "no_answer"}]}
//! ```
//!
//! Without `local` (what the app sends), this reads gh itself: `gh auth
//! token` (for `--user` the pinned account), then `gh api -i user` with that
//! token alone for its login, its scopes and whether GitHub accepts it, and
//! `gh auth status --json hosts` for the accounts. The token stays in this
//! process; only its fingerprint is compared.
//! `local` is what this Mac's gh says now about the account to carry (the
//! pinned one, else gh's active one); `fingerprint` is a hash of the token,
//! never the token. `record` is what the Mac last carried to that machine;
//! `holds` is whether the machine says it holds a login
//! (`cmux github login status`); `reach` is the machine's own check
//! (`cmux github login check`, cmux#68634).
//!
//! Plan: `{"ok": true, "machines": [{"id", "action", "state", "when",
//! "label", "next_step"?}]}`; `label` is the state as Settings shows it. `action` is `carry` (also a replace), `forget` or
//! `none`; `when` is `now` or `awake` (the machine sleeps: do it when it
//! wakes, never wake it for this).
//!
//! Rules, the reasons in the RFD's state table:
//! - Only a positive signal removes a login: the setting turned off, a policy,
//!   a sign-out on this Mac, GitHub rejecting the token here, a team machine.
//!   Not knowing (offline Mac, GitHub unreachable, no gh installed) keeps
//!   what is there, so a flaky network never takes a working login away.
//! - A team machine never gets a person's login, and loses one it holds.
//! - A changed token (refresh, rotation) or account replaces the old one.
//! - Without the `repo` scope nothing is carried: the App serves instead.
//!
//! Flagged off: the verb answers `{"ok": false, "error_code": "disabled"}`
//! unless `CMUX_GITHUB_LOGIN_SYNC=1`.

use std::io::Read as _;
use std::io::Write as _;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The env flag that turns the verb on.
pub(super) const FLAG: &str = "CMUX_GITHUB_LOGIN_SYNC";

/// The most stdin read: a plan for a few thousand machines.
const MAX_REQUEST_BYTES: usize = 1 << 20;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Setting {
    On,
    Off,
    PolicyOff,
}

/// What this Mac's gh says about the account to carry.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(super) enum Local {
    /// GitHub accepted the token here.
    Valid {
        login: String,
        fingerprint: String,
        /// The classic token's scopes; absent for tokens without them
        /// (fine-grained, App user tokens), which are not judged here.
        #[serde(default)]
        scopes: Option<Vec<String>>,
    },
    /// GitHub answered 401 for the token here: revoked, expired.
    Rejected { fingerprint: String },
    /// GitHub did not answer: this Mac is offline, or GitHub is down.
    Unreachable,
    /// gh is installed and signed out of github.com (or of the pinned account).
    SignedOut,
    /// No gh on this Mac.
    NoGh,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum MachineKind {
    Own,
    TeamShared,
}

/// The machine's own check of the login it holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Reach {
    Works,
    Rejected,
    Sso,
    NoAnswer,
}

/// What this Mac last carried to a machine. Never the token.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub(super) struct Record {
    pub login: String,
    pub fingerprint: String,
    #[serde(default)]
    pub carried_at_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub(super) struct Machine {
    pub id: String,
    pub kind: MachineKind,
    #[serde(default = "yes")]
    pub awake: bool,
    #[serde(default)]
    pub record: Option<Record>,
    /// Whether the machine says it holds a login (a fork or a restore can
    /// hold one this Mac never carried there).
    #[serde(default)]
    pub holds: Option<bool>,
    #[serde(default)]
    pub reach: Option<Reach>,
}

fn yes() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub(super) struct Request {
    pub setting: Setting,
    #[serde(default)]
    pub pinned_login: Option<String>,
    /// Absent: read here from this Mac's gh ([`observe`]).
    #[serde(default)]
    pub local: Option<Local>,
    /// Every github.com account gh is signed in to here (read here with
    /// `local` when that is absent).
    #[serde(default)]
    pub accounts: Option<Vec<String>>,
    pub machines: Vec<Machine>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Action {
    Carry,
    Forget,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum When {
    Now,
    Awake,
}

/// What the app shows for one machine.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum State {
    /// The setting is off; the machine uses the GitHub App.
    Off,
    /// A policy turned it off.
    PolicyOff,
    /// The setting is off and the machine still holds a login: removing it.
    Forgetting,
    /// On, and this Mac has no gh login to carry.
    NoGhLogin,
    /// On, being carried (or replaced).
    Syncing,
    /// Carried and the machine's check passes, or has not run yet.
    Synced,
    /// Carried, and the machine sleeps; it goes when the machine wakes.
    WaitingForMachine,
    /// The token changed here (refresh, rotation): replacing it.
    TokenChanged,
    /// Another account is now the one to carry: replacing it.
    AccountSwitched,
    /// The pinned account is no longer signed in here: removed.
    PinnedAccountGone,
    /// Signed out of gh on this Mac: removed from the machine.
    SignedOutOnMac,
    /// GitHub rejects the token here (revoked, expired): removed.
    RejectedOnMac,
    /// GitHub rejects the token on the machine and this Mac could not check.
    RejectedOnMachine,
    /// An org needs SSO authorization of the token.
    SsoRequired,
    /// The token lacks the `repo` scope; the App serves.
    MissingScopes,
    /// This Mac or GitHub is unreachable: nothing changes until it answers.
    Unverified,
    /// A team machine: a person's login is never carried there.
    SharedMachine,
}

impl State {
    /// The state as Settings shows it on a machine's line (Settings > Cloud >
    /// Use my GitHub login), one short phrase for every state.
    pub(super) fn label(self) -> &'static str {
        match self {
            Self::Off => "Off",
            Self::PolicyOff => "Off by policy",
            Self::Forgetting => "Removing",
            Self::NoGhLogin => "No gh login on this Mac",
            Self::Syncing => "Syncing",
            Self::Synced => "Synced",
            Self::WaitingForMachine => "Waiting for the machine to wake",
            Self::TokenChanged => "Updating the token",
            Self::AccountSwitched => "Switching accounts",
            Self::PinnedAccountGone => "Account signed out on this Mac",
            Self::SignedOutOnMac => "Signed out on this Mac",
            Self::RejectedOnMac => "Rejected by GitHub",
            Self::RejectedOnMachine => "Rejected on the machine",
            Self::SsoRequired => "Needs SSO authorization",
            Self::MissingScopes => "Missing the repo scope",
            Self::Unverified => "Not checked: no answer",
            Self::SharedMachine => "Team machine",
        }
    }

    /// The one next step the app shows, when there is one.
    pub(super) fn next_step(self) -> Option<&'static str> {
        Some(match self {
            Self::Off => "Turn on Use my GitHub login to act as you on this machine",
            Self::NoGhLogin => "Run gh auth login on this Mac",
            Self::SignedOutOnMac | Self::PinnedAccountGone => {
                "Run gh auth login on this Mac to sync it again"
            }
            Self::RejectedOnMac | Self::RejectedOnMachine => {
                "Run gh auth refresh on this Mac; the GitHub App serves until then"
            }
            Self::SsoRequired => "Authorize your token for the org's SSO on github.com",
            Self::MissingScopes => "Run gh auth refresh -s repo on this Mac",
            Self::SharedMachine => "Team machines use the GitHub App",
            Self::PolicyOff
            | Self::Forgetting
            | Self::Syncing
            | Self::Synced
            | Self::WaitingForMachine
            | Self::TokenChanged
            | Self::AccountSwitched
            | Self::Unverified => return None,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(super) struct Step {
    pub id: String,
    pub action: Action,
    pub state: State,
    pub when: When,
}

/// Whether the machine holds a login, by what it says or by what was carried.
fn holds(machine: &Machine) -> bool {
    machine.holds.unwrap_or(machine.record.is_some())
}

fn has_repo_scope(scopes: &[String]) -> bool {
    scopes.iter().any(|s| s == "repo")
}

/// Remove what the machine holds, else leave it.
fn forget_or(machine: &Machine, held: State, empty: State) -> (Action, State) {
    if holds(machine) { (Action::Forget, held) } else { (Action::None, empty) }
}

/// One machine's action and state.
pub(super) fn decide(request: &Request, machine: &Machine) -> Step {
    let (action, state) = decide_inner(request, machine);
    let when = if action != Action::None && !machine.awake { When::Awake } else { When::Now };
    let state = match (action, when) {
        (Action::Carry, When::Awake) => State::WaitingForMachine,
        _ => state,
    };
    Step { id: machine.id.clone(), action, state, when }
}

fn decide_inner(request: &Request, machine: &Machine) -> (Action, State) {
    if machine.kind == MachineKind::TeamShared {
        return forget_or(machine, State::SharedMachine, State::SharedMachine);
    }
    match request.setting {
        Setting::Off => return forget_or(machine, State::Forgetting, State::Off),
        Setting::PolicyOff => return forget_or(machine, State::PolicyOff, State::PolicyOff),
        Setting::On => {}
    }
    if let Some(pinned) = &request.pinned_login {
        let signed_in = request.accounts.as_ref().map(|all| all.iter().any(|a| a == pinned));
        if signed_in == Some(false) {
            return forget_or(machine, State::PinnedAccountGone, State::PinnedAccountGone);
        }
    }
    match request.local.as_ref().unwrap_or(&Local::Unreachable) {
        Local::NoGh => {
            (Action::None, if holds(machine) { State::Unverified } else { State::NoGhLogin })
        }
        // GitHub rejects the machine's copy and this Mac cannot check: the
        // machine already falls back to the App; nothing is removed.
        Local::Unreachable if machine.reach == Some(Reach::Rejected) => {
            (Action::None, State::RejectedOnMachine)
        }
        Local::Unreachable => (Action::None, State::Unverified),
        Local::SignedOut => forget_or(machine, State::SignedOutOnMac, State::NoGhLogin),
        Local::Rejected { .. } => forget_or(machine, State::RejectedOnMac, State::RejectedOnMac),
        Local::Valid { scopes: Some(scopes), .. } if !has_repo_scope(scopes) => {
            (Action::None, State::MissingScopes)
        }
        Local::Valid { login, fingerprint, .. } => valid(request, machine, login, fingerprint),
    }
}

fn valid(request: &Request, machine: &Machine, login: &str, fingerprint: &str) -> (Action, State) {
    if request.pinned_login.as_deref().is_some_and(|pinned| pinned != login) {
        // gh answered for another account than the pinned one: carry
        // nothing, remove nothing.
        return (Action::None, State::Unverified);
    }
    let Some(record) = machine.record.as_ref() else {
        // Nothing carried from here (new machine, a fork, a restore): carry,
        // which also replaces whatever it holds.
        return (Action::Carry, State::Syncing);
    };
    if machine.holds == Some(false) {
        // Carried once, gone now (wiped, rebuilt): carry again.
        return (Action::Carry, State::Syncing);
    }
    if record.login != login {
        return (Action::Carry, State::AccountSwitched);
    }
    if record.fingerprint != fingerprint {
        return (Action::Carry, State::TokenChanged);
    }
    match machine.reach {
        Some(Reach::Sso) => (Action::None, State::SsoRequired),
        // GitHub accepts this token here and rejects the machine's copy of
        // it: carry it again once.
        Some(Reach::Rejected) => (Action::Carry, State::Syncing),
        Some(Reach::Works | Reach::NoAnswer) | None => (Action::None, State::Synced),
    }
}

/// Every machine's step.
pub(super) fn plan(request: &Request) -> Vec<Step> {
    request.machines.iter().map(|machine| decide(request, machine)).collect()
}

/// A token's fingerprint: 16 hex digits of its SHA-256. Enough to see that it
/// changed; never enough to use it.
pub(super) fn fingerprint(token: &str) -> String {
    use sha2::Digest as _;
    let digest = sha2::Sha256::digest(token.as_bytes());
    digest.iter().take(8).map(|b| format!("{b:02x}")).collect()
}

/// What `gh api -i user` printed (status line, headers, a blank line, the
/// body), as a [`Local`] for the token with `fingerprint`.
pub(super) fn local_from_api(fingerprint: String, out: &str) -> Local {
    let mut lines = out.lines();
    let status = lines
        .next()
        .and_then(|line| line.strip_prefix("HTTP/"))
        .and_then(|rest| rest.split_whitespace().nth(1))
        .and_then(|code| code.parse::<u16>().ok());
    let mut scopes = None;
    for line in lines.by_ref() {
        let line = line.trim_end_matches('\r');
        if line.is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':')
            && name.trim().eq_ignore_ascii_case("x-oauth-scopes")
        {
            let list: Vec<String> = value
                .split(',')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .collect();
            // Fine-grained and App user tokens send the header empty.
            scopes = (!list.is_empty()).then_some(list);
        }
    }
    let body: String = lines.collect::<Vec<_>>().join("\n");
    let login = serde_json::from_str::<Value>(&body)
        .ok()
        .and_then(|v| v.get("login").and_then(Value::as_str).map(str::to_owned))
        .filter(|login| super::secrets::is_github_login(login));
    match (status, login) {
        (Some(200), Some(login)) => Local::Valid { login, fingerprint, scopes },
        (Some(401), _) => Local::Rejected { fingerprint },
        _ => Local::Unreachable,
    }
}

/// The logins in `gh auth status --json hosts` for github.com.
pub(super) fn accounts_from_status(out: &str) -> Option<Vec<String>> {
    let value: Value = serde_json::from_str(out).ok()?;
    let entries = value.get("hosts")?.get("github.com")?.as_array()?;
    Some(entries.iter().filter_map(|e| e.get("login")?.as_str().map(str::to_owned)).collect())
}

/// This Mac's gh, read now: the account to carry (`pinned`, else gh's active
/// one) and every signed-in account. The token never leaves this function.
fn observe(pinned: Option<&str>) -> (Local, Option<Vec<String>>) {
    let (local, accounts, _token) = observe_with_token(pinned);
    (local, accounts)
}

/// [`observe`], with the token kept when GitHub accepted it (`Local::Valid`),
/// for the one caller that carries it (`cmux carrier secrets`,
/// `sync-github-login`).
pub(super) fn observe_with_token(
    pinned: Option<&str>,
) -> (Local, Option<Vec<String>>, Option<zeroize::Zeroizing<String>>) {
    use super::secrets::{GhFailed, gh_output, gh_output_as};
    let accounts =
        match gh_output(&["auth", "status", "--hostname", "github.com", "--json", "hosts"]) {
            Ok((_, out)) => accounts_from_status(&out),
            Err(_) => None,
        };
    let mut args = vec!["auth", "token", "--hostname", "github.com"];
    if let Some(pinned) = pinned {
        args.extend(["--user", pinned]);
    }
    let token = match gh_output(&args) {
        Err(GhFailed::Missing) => return (Local::NoGh, accounts, None),
        Err(GhFailed::NoAnswer) => return (Local::Unreachable, accounts, None),
        Ok((false, _)) => return (Local::SignedOut, accounts, None),
        Ok((true, out)) => zeroize::Zeroizing::new(out.trim().to_owned()),
    };
    if !cmux_remote::secrets::files::is_git_host_token(&token) {
        return (Local::SignedOut, accounts, None);
    }
    let fingerprint = fingerprint(&token);
    let local = match gh_output_as(&["api", "-i", "user", "--hostname", "github.com"], Some(&token))
    {
        Ok((_, out)) => local_from_api(fingerprint, &out),
        Err(_) => Local::Unreachable,
    };
    let token = matches!(local, Local::Valid { .. }).then_some(token);
    (local, accounts, token)
}

/// One step as the app reads it.
pub(super) fn step_line(step: &Step) -> Value {
    let mut line = json!({
        "id": step.id, "action": step.action, "state": step.state, "when": step.when,
        "label": step.state.label(),
    });
    if let (Some(next), Some(map)) = (step.state.next_step(), line.as_object_mut()) {
        map.insert("next_step".into(), json!(next));
    }
    line
}

fn answer(request: &Request) -> Value {
    let machines: Vec<Value> = plan(request).iter().map(step_line).collect();
    json!({"ok": true, "machines": machines})
}

/// The plan for a request's text, or the failure line.
pub(super) fn answer_text(enabled: bool, text: &str) -> Value {
    if !enabled {
        return json!({"ok": false, "error_code": "disabled"});
    }
    match serde_json::from_str::<Request>(text) {
        Ok(mut request) => {
            if request.local.is_none() {
                let (local, accounts) = observe(request.pinned_login.as_deref());
                request.local = Some(local);
                request.accounts = request.accounts.or(accounts);
            }
            answer(&request)
        }
        Err(_) => json!({"ok": false, "error_code": "bad_request"}),
    }
}

/// `cmux carrier github-login-plan` from `carrier::run`: the exit code.
pub(super) fn run(args: &[String]) -> i32 {
    let enabled = std::env::var(FLAG).is_ok_and(|v| v == "1");
    let line = if args.len() != 1 {
        json!({"ok": false, "error_code": "bad_request"})
    } else {
        let mut text = String::new();
        match std::io::stdin().take(MAX_REQUEST_BYTES as u64 + 1).read_to_string(&mut text) {
            Ok(n) if n <= MAX_REQUEST_BYTES => answer_text(enabled, &text),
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
#[path = "github_login_sync_tests.rs"]
mod tests;
