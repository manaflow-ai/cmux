//! `cmux carrier secrets`, op `sync-github-login`: one machine's GitHub login
//! carried, replaced, forgotten or left by the lifecycle in
//! [`super::github_login_sync`] (cmuxterm-hq RFD 0241), instead of always
//! carried (`use-github-login`).
//!
//! Leo, 2026-11-29: "people need to be able to opt in to syncing up their gh
//! auth stuff from their machine. we also need to deal with the lifecycle and
//! states and edge cases there."
//!
//! Request fields next to `api`, `credential` and `team`:
//! `{"op": "sync-github-login", "setting": "on" | "off" | "policy_off",
//!   "pinned_login"?: "octocat", "shared"?: false}`.
//!
//! Before any dial this reads this Mac's gh (the token stays in this
//! process) and what it last carried to the machine (a record under the
//! state folder: login, token fingerprint and time, never the token), and
//! decides. `none` answers at once with no dial; `carry` seals the token,
//! `forget` sends none. After the machine answers yes the record is written
//! (or removed). Every answer adds `action`, `state` and, when there is one,
//! `next_step`, which the app shows.
//!
//! `shared` is what the app knows of the machine (a team machine); absent
//! means the person's own.
//!
//! Enabled by default (RFD 0241): `{"ok": false, "error_code": "disabled"}`
//! only when `CMUX_GITHUB_LOGIN_SYNC=0` or `false`.

use std::path::{Path, PathBuf};

use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::github_login_sync::{
    Action, Local, Machine, MachineKind, Record, Request, Setting, State, Step, decide,
    is_enabled, step_line,
};

/// What the op does on the machine, ready before the dial.
pub(super) struct Prepared {
    pub step: Step,
    /// The token to seal: `Some` for `carry`, `None` for `forget`.
    pub token: Option<Zeroizing<String>>,
    /// The login the answer names.
    pub login: Option<String>,
    /// What to record once the machine has it (`carry`).
    pub carried: Option<Record>,
}

/// What this Mac's gh says now: the account, every signed-in account, and the
/// token when GitHub accepted it.
pub(super) type Observed = (Local, Option<Vec<String>>, Option<Zeroizing<String>>);

/// Whether the op is turned on here (on by default unless
/// `CMUX_GITHUB_LOGIN_SYNC=0` or `false`).
pub(super) fn enabled() -> bool {
    is_enabled()
}

/// A machine id usable as a file name: 1 to 128 letters, digits, `_`, `-`.
fn valid_machine(id: &str) -> bool {
    (1..=128).contains(&id.len())
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// The folder of records, one file per machine.
pub(super) fn records_dir() -> Option<PathBuf> {
    cmux_tui_core::platform::workspace_state_dir().map(|dir| dir.join("github-login-sync"))
}

fn record_path(dir: &Path, machine: &str) -> PathBuf {
    dir.join(format!("{machine}.json"))
}

/// What this Mac last carried to `machine`; none when unread.
pub(super) fn load_record(dir: Option<&Path>, machine: &str) -> Option<Record> {
    let bytes = std::fs::read(record_path(dir?, machine)).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// Write (or with `None`, remove) `machine`'s record, atomically, 0600.
pub(super) fn store_record(
    dir: &Path,
    machine: &str,
    record: Option<&Record>,
) -> std::io::Result<()> {
    let path = record_path(dir, machine);
    let Some(record) = record else {
        return match std::fs::remove_file(&path) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        };
    };
    std::fs::create_dir_all(dir)?;
    let bytes = serde_json::to_vec(record).map_err(std::io::Error::other)?;
    let temp = dir.join(format!(".{machine}.json.tmp"));
    {
        use std::io::Write as _;
        let mut options = std::fs::OpenOptions::new();
        options.create(true).write(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt as _;
            options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        let mut file = options.open(&temp)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
    }
    std::fs::rename(&temp, &path)
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// The answer line with the step added.
///
/// The line keeps the shape the app already reads for `use-github-login`:
/// `ok` with `login` is a login on the machine, `error_code` (`no_gh_login`,
/// else the state) is none there. `carry` adds the two answers that shape
/// lacks: `forgotten` (removed) and `off` (nothing to do, nothing sent).
pub(super) fn with_step(mut line: Value, step: &Step) -> Value {
    let Value::Object(map) = &mut line else { return line };
    if let Value::Object(step) = step_line(step) {
        for key in ["action", "state", "next_step"] {
            if let Some(value) = step.get(key) {
                map.insert(key.into(), value.clone());
            }
        }
    }
    if map.get("ok") != Some(&json!(true)) {
        return line;
    }
    let held = map.get("login").is_some_and(Value::is_string);
    match (step.action, step.state) {
        (Action::Forget, _) => {
            map.insert("carry".into(), json!("forgotten"));
        }
        (Action::None, State::Off | State::PolicyOff) => {
            map.insert("carry".into(), json!("off"));
        }
        (Action::Carry, _) | (Action::None, State::Synced) => {}
        (Action::None, State::Unverified) if held => {}
        (Action::None, state) => {
            let code = match state {
                State::NoGhLogin => json!("no_gh_login"),
                state => json!(state),
            };
            map.insert("ok".into(), json!(false));
            map.insert("error_code".into(), code);
        }
    }
    line
}

/// The op for `machine`, or the line to print with no dial (refused, or
/// nothing to do).
#[allow(clippy::too_many_arguments, reason = "each input is one fact the decision reads")]
pub(super) fn prepare(
    enabled: bool,
    machine: &str,
    setting: Setting,
    pinned_login: Option<String>,
    shared: bool,
    record: Option<Record>,
    observe: impl FnOnce(Option<&str>) -> Observed,
    now_ms: u64,
) -> Result<Prepared, Value> {
    if !enabled {
        return Err(json!({"ok": false, "error_code": "disabled", "retryable": false}));
    }
    let pinned_ok = pinned_login.as_deref().is_none_or(super::secrets::is_github_login);
    if !valid_machine(machine) || !pinned_ok {
        return Err(json!({"ok": false, "error_code": "bad_request", "retryable": false}));
    }
    // With the setting off nothing reads gh: the machine's record alone says
    // whether there is a login to remove.
    let (local, accounts, token) = match setting {
        Setting::On => observe(pinned_login.as_deref()),
        Setting::Off | Setting::PolicyOff => (Local::Unreachable, None, None),
    };
    let request = Request {
        setting,
        pinned_login,
        local: Some(local.clone()),
        accounts,
        machines: vec![Machine {
            id: machine.to_owned(),
            kind: if shared { MachineKind::TeamShared } else { MachineKind::Own },
            // Dialed now: a sleeping machine wakes for the dial.
            awake: true,
            record: record.clone(),
            holds: None,
            reach: None,
        }],
    };
    let Some(target) = request.machines.first() else {
        return Err(json!({"ok": false, "error_code": "bad_request", "retryable": false}));
    };
    let step = decide(&request, target);
    match (step.action, local, token) {
        (Action::Carry, Local::Valid { login, fingerprint, .. }, Some(token)) => Ok(Prepared {
            step,
            token: Some(token),
            login: Some(login.clone()),
            carried: Some(Record { login, fingerprint, carried_at_ms: now_ms }),
        }),
        (Action::Forget, ..) => Ok(Prepared { step, token: None, login: None, carried: None }),
        // `none`, or a carry with no token in hand (it cannot happen: a
        // valid local is read with its token): answer now.
        (Action::Carry, ..) | (Action::None, ..) => {
            let mut line = json!({"ok": true});
            if let (Some(record), Some(map)) = (record, line.as_object_mut()) {
                map.insert("login".into(), json!(record.login));
            }
            Err(with_step(line, &step))
        }
    }
}

/// `prepare` with this Mac's gh, the clock and the record on disk.
pub(super) fn prepare_here(
    machine: &str,
    setting: Setting,
    pinned_login: Option<String>,
    shared: bool,
) -> Result<Prepared, Value> {
    let dir = records_dir();
    let record = valid_machine(machine).then(|| load_record(dir.as_deref(), machine)).flatten();
    prepare(
        enabled(),
        machine,
        setting,
        pinned_login,
        shared,
        record,
        super::github_login_sync::observe_with_token,
        now_ms(),
    )
}

/// The step once the dial has named this person's role on the machine.
///
/// The carrier grant's `vmk` is the platform's word, not the app's guess: `team`
/// means a teammate's machine, so it is team-shared whatever `shared` said
/// (RFD 0241: "a team machine never gets a person's login, and loses one it
/// holds"). A planned carry becomes a forget, so the token is never sealed
/// there, and the machine drops any login it holds (a fork, or one carried
/// before it was shared). A forget stays a forget. `owner`, or no claim (an
/// older platform), keeps the step.
pub(super) fn for_role(prepared: Prepared, vmk: Option<super::contract::Vmk>) -> Prepared {
    if vmk != Some(super::contract::Vmk::Team) || prepared.step.state == State::SharedMachine {
        return prepared;
    }
    let mut step = prepared.step;
    step.action = Action::Forget;
    step.state = State::SharedMachine;
    // `prepared.token` drops here: zeroized, never sealed.
    Prepared { step, token: None, login: None, carried: None }
}

/// After the machine answered: record what it now holds, and add the step.
pub(super) fn finish(
    dir: Option<&Path>,
    machine: &str,
    step: &Step,
    carried: Option<Record>,
    line: Value,
) -> Value {
    if line.get("ok") == Some(&json!(true))
        && let Some(dir) = dir
    {
        // A record that cannot be written only costs a carry next time.
        let _ = match step.action {
            Action::Carry => store_record(dir, machine, carried.as_ref()),
            Action::Forget => store_record(dir, machine, None),
            Action::None => Ok(()),
        };
    }
    with_step(line, step)
}

#[cfg(test)]
#[path = "github_login_carry_tests.rs"]
mod tests;
