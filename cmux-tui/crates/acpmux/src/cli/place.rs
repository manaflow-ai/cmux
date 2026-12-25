//! `acpmux host place [--build]` and `new --host auto` (`auto-build` for a
//! build): the daemon's pick from `_acpmux/place` (`server/place.rs`), and
//! why, one line per host.

use crate::client::Client;
use crate::rpc::method;
use anyhow::{Result, bail};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

/// The work `--host` names: `auto` an agent lane, `auto-build` a build; any
/// other value is a host, not a placement.
pub fn auto_work(host: Option<&str>) -> Option<&'static str> {
    host.and_then(crate::placement::Work::of_host).map(crate::placement::Work::as_str)
}

/// Where a command-line `new` with `--host` value `host` goes, on a machine the registry marks
/// interactive or not (`placement::interactive`): `Some(work)` to place it (`resolve`), `None`
/// for the host named (`Ok(None)`: this machine). With no `--host` a machine a person works at
/// places an agent lane on a fleet host, so the agents started from its command line run there
/// and not on it (Leo, 2026-10-29, after cosmic-gray beachballed under 94 sessions);
/// `--host local` keeps it here. A `--cwd` or `-w` names a folder on this machine, which a
/// fleet host refuses (`remote_guard.rs`: a peer may use only a known project or its webRoots),
/// so such a launch from the person's own terminal stays here and says how to place it
/// (`Target::HereForFolder`). From an agent (`agent`: the caller runs in an acpmux session's
/// environment, `cli_caller::in_session_env`) it is refused with the next step
/// (`Target::FolderRefused`, `FOLDER_REFUSED`): agents on a person's machine slowed it (Leo,
/// 2026-11-28: "no way you only need 1. no way this has to be serial"), and the folder is not
/// re-made on a fleet host yet. The app's
/// own chats never come through here: it creates them over its own connection (`session/new`),
/// so they stay where they were opened.
/// The host input to [`new_target`]: an explicit `--machine` (`--host`) or `--stay`
/// always wins; otherwise `defaultMachine` from `config.json` (when non-empty) applies.
pub fn effective_host<'a>(
    explicit: Option<&'a str>,
    default_machine: Option<&'a str>,
) -> Option<&'a str> {
    explicit.or_else(|| default_machine.map(str::trim).filter(|s| !s.is_empty()))
}

/// Resolve the effective host for CLI `new`/`run`/`exec`: explicit `--machine`/`--stay`
/// wins; otherwise fall back to `defaultMachine` from `config.json`.
pub fn effective_host_from_config(explicit: Option<&str>) -> Option<String> {
    if let Some(host) = explicit {
        return Some(host.to_owned());
    }
    let configured = crate::config::Config::section::<Option<String>>("defaultMachine").flatten();
    effective_host(None, configured.as_deref()).map(str::to_owned)
}

/// Whether `host` explicitly requests automatic placement (`auto`, case-insensitive).
pub fn is_auto(host: Option<&str>) -> bool {
    host.is_some_and(|h| h.eq_ignore_ascii_case("auto"))
}

/// Display suffix for `acpmux machine ls` when `name` matches `defaultMachine`.
pub fn default_peer_tag(default_machine: Option<&str>, name: &str) -> &'static str {
    if default_machine.is_some_and(|d| d.eq_ignore_ascii_case(name)) { "  [default]" } else { "" }
}

pub fn new_target(
    host: Option<&str>,
    interactive: bool,
    folder_named: bool,
    agent: bool,
) -> Target {
    match host {
        Some(h) if h.eq_ignore_ascii_case("local") => Target::Here,
        None if interactive && folder_named && agent => Target::FolderRefused,
        None if interactive && folder_named => Target::HereForFolder,
        None if interactive => Target::Place("agent"),
        None => Target::Here,
        Some(h) => match auto_work(Some(h)) {
            Some(work) => Target::Place(work),
            None => Target::Host(h.to_owned()),
        },
    }
}

/// What `new_target` decided.
#[derive(Debug, PartialEq, Eq)]
pub enum Target {
    /// This machine.
    Here,
    /// This machine, a person's, because the launch names a folder on it: warn and say how to
    /// place it (`FOLDER_HERE`).
    HereForFolder,
    /// Not started: an agent named a folder on this machine, a person's (`FOLDER_REFUSED`).
    FolderRefused,
    /// The peer named.
    Host(String),
    /// The placement's pick for this work (`agent`, `build`).
    Place(&'static str),
}

/// What a `Target::HereForFolder` launch prints.
pub const FOLDER_HERE: &str = "starting on this machine, which a person works at, because --cwd or \
-w names a folder here; leave them out to place it on a fleet host (`acpmux machine pick`), or \
pass --machine local to say this machine on purpose";

/// What a `Target::FolderRefused` launch fails with: the next step.
pub const FOLDER_REFUSED: &str = "not started: this machine is one a person works at, and an \
agent's --cwd or -w names a folder here, which a fleet host does not have; run `acpmux new \
--machine auto` without --cwd or -w (the fleet host picks a checkout of a known project), or \
pass --machine local if this machine is meant";

/// Whether this machine is one a person works at, by the fleet registry.
pub fn here_is_interactive() -> bool {
    crate::placement::interactive(
        crate::placement::load_registry().as_ref(),
        crate::hub::host_label(),
    )
}

/// The agent a placement is for (`resolve`): `new`'s `-m` spec and `--preset`.
#[derive(Clone, Copy, Default)]
pub struct Agent<'a> {
    pub model: Option<&'a str>,
    pub preset: Option<&'a str>,
}

impl Agent<'_> {
    /// `params` with `model` and `preset` as given, which the daemon reads the harness from
    /// (`server/place.rs` `placed_harness`).
    fn add_to(self, params: &mut Value) {
        if let Some(m) = self.model.filter(|m| !m.is_empty()) {
            params.set("model", json!(m));
        }
        if let Some(p) = self.preset.filter(|p| !p.is_empty()) {
            params.set("preset", json!(p));
        }
    }
}

/// The host `new --host auto` creates on: the one already running a session
/// of that name, else the daemon's pick. `None` is this machine. A running
/// session is used only with `--reuse`, as for `new -n`; without it this
/// says where it runs instead of making a second one elsewhere. Prints the
/// pick and why to stderr. A name running on more than one machine is not
/// guessed at: `--host` chooses. `off_interactive` (this machine is one a person works at)
/// leaves every interactive machine out of the pick. `here_if_none` (a `new` that named no
/// host): when that leaves none, the session starts here with a warning, as load and lane caps
/// only warn, unless the registry holds this machine. An explicit Auto choice also falls back
/// here so admission can wait for a provider-created machine.
/// `skip`: the machines whose remote chain refused this start already (`try_next`), which the
/// pick leaves out for the rest of it. `agent`: the `-m` spec (`HARNESS/MODEL`) and `--preset`
/// of the lane being placed, so the pick leaves out the machines whose sign-in for its harness
/// is broken (`placement::sign_in`); with neither, the daemon's default harness.
pub async fn resolve(
    client: &Client,
    work: &str,
    name: Option<&str>,
    reuse: bool,
    off_interactive: bool,
    here_if_none: bool,
    skip: &[String],
    auto_requested: bool,
    agent: Agent<'_>,
) -> Result<Option<String>> {
    if let Some(name) = name {
        let list = client.whole_list(method::MUX_SESSIONS, json!({})).await?;
        match running_on(&list, name).as_slice() {
            [] => {}
            [host] if reuse => return Ok(host.clone()),
            [host] => bail!("{}", running(name, host.as_deref())),
            many => {
                // This machine first, then the peers by name.
                let mut many = many.to_vec();
                many.sort();
                let at: Vec<String> = many.iter().map(|h| at(h.as_deref())).collect();
                bail!("session {name:?} runs on {}; pass --machine with one of them", at.join(", "))
            }
        }
    }
    let mut params = json!({"work": work});
    if off_interactive {
        params.set("offInteractive", json!(true));
    }
    if !skip.is_empty() {
        params.set("skip", json!(skip));
    }
    agent.add_to(&mut params);
    let v = client.request("_acpmux/place", params).await?;
    let (Some(pick), Some(placed)) =
        (v.get("pick").and_then(Value::as_str), crate::placement::placed(&v))
    else {
        let held = here_if_none
            .then(|| {
                let registry = crate::placement::load_registry();
                crate::placement::held(registry.as_ref(), crate::hub::host_label())
            })
            .flatten();
        return without_pick(&v, here_if_none, auto_requested, held);
    };
    eprintln!("{placed}");
    Ok((v.get("local").and_then(Value::as_bool) != Some(true)).then(|| pick.to_owned()))
}

/// A command-line `new --machine HOST` (`Target::Host`) on a machine reserved for someone
/// (`placement::reserved`: acpmux's reservations file, `placement/reservation_ledger.rs`)
/// stops before anything starts there, naming the holder and the host the pick would use
/// instead (`reserved_refusal`). `reserved_ok` (`--reserved-ok`): the holder said yes, so it
/// starts. Before, a named host skipped every reservation (2026-12-13).
pub async fn refuse_reserved(client: &Client, host: &str, reserved_ok: bool) -> Result<()> {
    if reserved_ok || host.eq_ignore_ascii_case("local") {
        return Ok(());
    }
    let registry = crate::placement::load_registry();
    let Some(why) = crate::placement::reserved(registry.as_ref(), host) else {
        return Ok(());
    };
    let next = client
        .request("_acpmux/place", json!({"work": "agent", "skip": [host]}))
        .await
        .ok()
        .and_then(|v| v.get("pick").and_then(Value::as_str).map(str::to_owned));
    bail!("{}", reserved_refusal(host, &why, next.as_deref()))
}

pub use crate::placement::reservation_ledger::reserved_refusal;

/// The most machines one automatic `new` starts on before it gives up: the pick, then the next
/// candidates after a refusal by the pick's own remote chain (`try_next`).
pub const PLACE_TRIES: usize = 3;

/// Whether an automatic start (`placed`: the host came from the pick, not `--machine HOST`) that
/// failed with `error` on `host` goes on to the next candidate: the host's own remote chain refused
/// it (`start_refusals.rs`, `remote.sandbox_refused`: its sandbox, keeper or platform), so nothing
/// started and the same start there is refused again. The next `_acpmux/place` leaves it out of
/// this start (`skip`), and the daemon's record puts it last for later ones. A refusal of the
/// start's own inputs (`remote.start_refused`: its folder, session id, a profile argument or env
/// value) would be refused on every machine, so it ends the start at once with its reason.
/// `tried`: the hosts started on so far, this one included; at `PLACE_TRIES` it stops. A named
/// machine is always tried, never moved off: that is how its record clears once it is fixed.
/// So does a start the mesh hub answered [`HUB_UNLISTED`] for: the pick chose a machine the census
/// listed but the hub's address book did not (paused, restarting or between heartbeats), so the
/// hub never asked it and another candidate can take the start. Before, that ended an automatic
/// `new` with `retryable: false` while three listed machines sat idle and naming one worked
/// (2026-11-29 10:14Z, fs-agent-lane-59).
pub fn try_next(placed: bool, host: Option<&str>, tried: usize, error: &anyhow::Error) -> bool {
    placed && host.is_some() && tried < PLACE_TRIES && moved_on_for(error).is_some()
}

/// The reason a start through the hub carries when the hub lists no machine by the picked name
/// (`server/mesh_control_send.rs` `start_error`).
pub const HUB_UNLISTED: &str = "mesh.unknown_recipient";

/// The refusal reason an automatic start moves on for ([`try_next`]), if `error` carries one.
fn moved_on_for(error: &anyhow::Error) -> Option<&'static str> {
    let d = error.downcast_ref::<crate::client::DaemonError>()?;
    match crate::start_refusals::reason(d.0.data.as_ref())? {
        crate::start_refusals::REASON => Some(crate::start_refusals::REASON),
        HUB_UNLISTED => Some(HUB_UNLISTED),
        _ => None,
    }
}

/// The line an automatic `new` prints when it moves on from `host` after `error` (`try_next`).
pub fn next_line(host: &str, error: &anyhow::Error) -> String {
    if moved_on_for(error) == Some(HUB_UNLISTED) {
        return format!(
            "the mesh hub lists no machine {host} right now (paused, restarting or between \
             heartbeats), so it never got the start: trying the next machine"
        );
    }
    format!("{host} refused the start (its remote chain): trying the next machine")
}

/// What an automatic `new --worktree` prints when it moves on from `host`: a worktree that
/// machine made for this start before its chain refused stays there, unused, until its own
/// worktree cleanup (`acpmux worktree clean`, which archives work that lives only there).
pub fn worktree_left_line(host: &str) -> String {
    format!(
        "{host} may keep a worktree it made for this start before refusing it; no session uses \
         it, and `acpmux worktree clean` on {host} archives and removes it"
    )
}

/// A verdict with no pick: Auto and a `new` that named no host start here with a warning,
/// unless the registry holds this machine (`held`). Other explicit hosts stop with why.
fn without_pick(
    v: &Value,
    here_if_none: bool,
    auto_requested: bool,
    held: Option<String>,
) -> Result<Option<String>> {
    let why = v.get("why").and_then(Value::as_str).unwrap_or_default();
    match (here_if_none || auto_requested, held) {
        (false, _) => bail!("{why}"),
        (true, Some(held)) => bail!("{why}; this machine is {held}"),
        (true, None) => {
            eprintln!("{}", no_fleet_host(v));
            Ok(None)
        }
    }
}

/// The warning when a machine a person works at finds no fleet host to place on.
fn no_fleet_host(v: &Value) -> String {
    let why = v.get("why").and_then(Value::as_str).unwrap_or("no connected fleet host");
    format!(
        "starting on this machine: no fleet host took it ({why}); `acpmux machine add` connects one"
    )
}

/// Why `new --host auto -n NAME` without `--reuse` stops: NAME already runs.
fn running(name: &str, host: Option<&str>) -> String {
    let at = at(host);
    format!("session {name:?} already runs on {at}; add --reuse to use it, or pick another -n")
}

fn at(host: Option<&str>) -> String {
    host.map_or_else(|| "this machine".to_owned(), str::to_owned)
}

/// Every machine in `_acpmux/sessions`' `list` running a session named
/// `name`, once each: `None` for this machine, else the peer (its rows read
/// `peer/name`).
fn running_on(list: &Value, name: &str) -> Vec<Option<String>> {
    let mut hosts: Vec<Option<String>> = Vec::new();
    for s in list.get("sessions").and_then(Value::as_array).into_iter().flatten() {
        let Some(listed) = s.get("name").and_then(Value::as_str) else { continue };
        let peer = s.get("peer").and_then(Value::as_str);
        let bare = peer.and_then(|p| listed.strip_prefix(p)?.strip_prefix('/')).unwrap_or(listed);
        let host = peer.map(str::to_owned);
        if bare == name && !hosts.contains(&host) {
            hosts.push(host);
        }
    }
    hosts
}

/// `host place`'s lines: the pick, then each host with its room or refusal.
pub fn lines(v: &Value) -> Vec<String> {
    let mut out = vec![match v.get("pick").and_then(Value::as_str) {
        Some(_) => format!("pick {}", v.get("why").and_then(Value::as_str).unwrap_or_default()),
        None => v.get("why").and_then(Value::as_str).unwrap_or("no pick").to_owned(),
    }];
    for h in v.get("hosts").and_then(Value::as_array).into_iter().flatten() {
        let name = h.get("name").and_then(Value::as_str).unwrap_or("?");
        let label = if h.get("local").and_then(Value::as_bool) == Some(true) {
            format!("{name} (this)")
        } else {
            name.to_owned()
        };
        let why = h.get("why").and_then(Value::as_str).unwrap_or_default();
        let line = match h.get("refused").and_then(Value::as_str) {
            Some(r) if why.is_empty() => format!("  {label:<20} refused  {r}"),
            Some(r) => format!("  {label:<20} refused  {r} ({why})"),
            None => format!("  {label:<20} ok       {why}"),
        };
        out.push(line);
    }
    out
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "place_tests.rs"]
mod tests;
