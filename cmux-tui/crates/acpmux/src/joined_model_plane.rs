//! Claude and Codex in team mode on a machine joined to the cmux hub that is not a cmux Cloud
//! image. Leo, 2026-11-21: "it's not like people buying our cloud product are gonna suddenly join
//! our tailnet. we have our own wireguard."
//!
//! A Cloud machine reaches its team's inference gateway through its own edge
//! (`codex_cloud_auth::Inputs::team_origin`). A joined machine (`acpmux machine join`) has no edge,
//! only its machine credential (`cmm_...`, `machine-credential.json`) and the hub origin it joined.
//! The hub's Worker serves the same gateway route at `<hub origin>/v1/messages`, `/v1/responses`
//! and `/v1/models` for a request carrying `x-cmux-inference-authorization: Bearer cmm_...`.
//!
//! The agent never holds the credential. Its launch gets the header with the vault placeholder
//! `cmux-secret://CMUX_MACHINE_CREDENTIAL` ([`header_value`]) and `HTTPS_PROXY` at this daemon's
//! egress proxy (`vault::egress::machine_credential_env`). The proxy fills that one name, and only
//! on a connection to the hub origin's host ([`secret`]); every other host gets the placeholder.
//!
//! Off by default. A launch opts in with `CMUX_CLAUDE_AUTH=team` / `CMUX_CODEX_AUTH=team`, or
//! `cr use`'s recorded choice `team` (`~/.config/cmux/agent-auth/<agent>`) ([`opted_in`]). Claude
//! then follows `claude_cloud_auth::team_pair`'s own rules (`joined_pair`: a pair or managed
//! credential the person set keeps own); Codex gets a provider of its own on the command line
//! ([`codex_args`]), since no cmux-generated `config.toml` is there.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use cmux_vault_egress::{HostPattern, Secret, placeholder};
use zeroize::Zeroizing;

use crate::codex_cloud_auth::Inputs;

/// The egress proxy's built-in secret: this machine's credential.
pub(crate) const CREDENTIAL_NAME: &str = "CMUX_MACHINE_CREDENTIAL";
/// The header the hub's gateway route reads the machine credential from.
pub(crate) const HEADER: &str = "x-cmux-inference-authorization";
/// Codex's provider id for the hub's gateway route.
pub(crate) const CODEX_PROVIDER: &str = "cmux_hub";

/// Whether a launch `env` reaches its model through the hub with this machine's credential: a
/// value carries [`CREDENTIAL_NAME`]'s placeholder, which only the egress proxy fills. Such an
/// agent's refused sign-in is the route's, never the person's (`turn_retry.rs`).
pub(crate) fn routes(env: &BTreeMap<String, String>) -> bool {
    let held = placeholder(CREDENTIAL_NAME);
    env.values().any(|v| v.contains(&held))
}

/// The hub this machine joined, as the model plane uses it: an `https://` origin with a DNS host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Join {
    origin: String,
}

impl Join {
    /// The join of a record's `hub_origin`; None for a malformed, non-https or IP-literal origin.
    pub(crate) fn of(hub_origin: &str) -> Option<Join> {
        let origin = crate::cli::cloud_join::hub_origin(hub_origin).ok()?;
        HostPattern::parse(origin.strip_prefix("https://")?)?;
        Some(Join { origin })
    }

    /// `https://host[:port]`, no trailing slash.
    pub(crate) fn origin(&self) -> &str {
        &self.origin
    }

    /// `host[:port]`, the egress pattern's text and the lookup's target.
    pub(crate) fn host(&self) -> &str {
        self.origin.trim_start_matches("https://")
    }
}

/// This machine's join now: a live credential (not revoked, not copied from another box, `cmm_`,
/// for this hub: `cloud_join::read_join_credential`) and an `https://` hub origin. The value is
/// read and dropped; only [`secret_for_proxy`] keeps it, for the proxy.
pub(crate) fn now() -> Option<Join> {
    state().ok().flatten()
}

/// [`now`] with its reason: `Ok(None)` when this machine never joined (no machine record),
/// `Err` with the gate's own text when it joined but the join is unusable now (a record that
/// does not read, a bad hub origin, or `read_join_credential`'s revoked, cloned, other-hub or
/// malformed answer). A launch that opted in fails with that text rather than run own mode.
pub(crate) fn state() -> Result<Option<Join>, String> {
    let record = match crate::machine_record::load() {
        Ok(Some(record)) => record,
        Ok(None) => return Ok(None),
        Err(error) => return Err(format!("the machine credential does not read: {error:#}")),
    };
    let join = Join::of(&record.hub_origin).ok_or_else(|| {
        format!(
            "the joined hub origin {:?} is not an https origin with a DNS host",
            record.hub_origin
        )
    })?;
    let credential = Zeroizing::new(
        crate::cli::cloud_join::read_join_credential(join.origin())
            .map_err(|error| format!("{error:#}"))?,
    );
    drop(credential);
    Ok(Some(join))
}

/// The launch error of a Claude launch on a joined machine with no sign-in of its own, no
/// `CMUX_CLAUDE_AUTH` pin and no recorded choice: what is missing and the one fix. The choice
/// file is what `cr use team claude` writes on a Cloud machine; a joined machine has no `cr use`.
pub(crate) fn no_sign_in() -> String {
    let file = format!("~/{}/claude", crate::codex_cloud_auth::CHOICE_DIR);
    let dir = format!("~/{}", crate::codex_cloud_auth::CHOICE_DIR);
    format!(
        "This machine is joined to your team but has no Claude sign-in of its own and no choice \
recorded. To use your team's model route, run `mkdir -p {dir} && echo team > {file}` (what `cr \
use team claude` records on a cmux Cloud machine), or sign in to Claude here."
    )
}

/// The launch error of a sandboxed remote-origin Claude launch (a peer's `acpmux new --machine`,
/// a remote device) on a joined machine with no sign-in of its own and no team choice. Its
/// sandbox reaches the hub's route through the forwarder on its API port (`joined_forward.rs`)
/// once the machine chooses team, so the fixes are that choice or a sign-in here.
pub(crate) fn remote_no_sign_in() -> String {
    let file = format!("~/{}/claude", crate::codex_cloud_auth::CHOICE_DIR);
    let dir = format!("~/{}", crate::codex_cloud_auth::CHOICE_DIR);
    format!(
        "This machine is joined to your team, but it has no Claude sign-in of its own and no \
choice recorded, so a Claude session started from another machine has nothing to sign in with \
here. To use your team's model route for it, run `mkdir -p {dir} && echo team > {file}` on this \
machine, or sign in to Claude here."
    )
}

/// The `details.cause` of a turn [`type_remote_signed_out`] typed: a client or a revive pass
/// tells it from a sign-in that lapsed, since resuming the same session never fixes it.
pub(crate) const REMOTE_NO_SIGN_IN_CAUSE: &str = "joined.remote_origin_no_sign_in";

/// Type a Claude turn that failed on its sign-in ("Not logged in · Please run /login") in a
/// remote-origin session on a joined machine (`joined`: [`now`] has a join, off macOS): its
/// message becomes [`remote_no_sign_in`], typed `auth.signed_out` with
/// [`REMOTE_NO_SIGN_IN_CAUSE`]. The spawn check (`hub/spawn.rs` `claude_remote_joined`) stops a
/// new one; this covers a harness that was already running, including one that outlived a
/// daemon restart, whose spawn env this daemon never saw (`claude_auth::explain` needs it), so
/// the turn said only Claude's own words and every resume failed the same way (lane hosts,
/// 2026-11-29). Returns whether it typed `e`.
pub(crate) fn type_remote_signed_out(
    e: &mut crate::rpc::RpcError,
    harness: &str,
    remote_origin: bool,
    joined: bool,
) -> bool {
    if !(remote_origin && joined && harness.to_ascii_lowercase().contains("claude"))
        || crate::recovery::auth_kind(&e.message) != Some(crate::recovery::kind::AUTH_SIGNED_OUT)
        || crate::recovery::says_api_key(&e.message)
    {
        return false;
    }
    e.message = remote_no_sign_in();
    crate::recovery::object_data(e);
    let Some(serde_json::Value::Object(data)) = &mut e.data else { return false };
    data.insert("reason".into(), serde_json::json!(crate::recovery::SIGN_IN_REQUIRED));
    data.insert("errorKind".into(), serde_json::json!(crate::recovery::kind::AUTH_SIGNED_OUT));
    data.insert(
        "recovery".into(),
        serde_json::json!(
            "Choose the team's route on this machine (`echo team > ~/.config/cmux/agent-auth/claude`, as the \
             message says) or sign in to Claude here; the session's agent then restarts on it."
        ),
    );
    data.insert(
        "details".into(),
        serde_json::json!({"harness": harness, "cause": REMOTE_NO_SIGN_IN_CAUSE}),
    );
    true
}

/// The turn error of a remote-origin Claude that was not signed in, when this machine has chosen
/// the team's route since its agent started: the agent restarts and its next spawn takes the
/// route through the forwarder (`joined_forward.rs`), so the next send goes there.
pub(crate) fn remote_route_chosen_text() -> String {
    "Claude started here before this machine chose your team's model route, so it had no sign-in. \
Its agent restarts on the team's route now; send the message again."
        .to_owned()
}

/// The launch error of a launch that chose the team's route (`CMUX_<AGENT>_AUTH=team` or the
/// recorded choice `team`) on a joined machine whose route declined it, with `why`, the gate's
/// own text.
pub(crate) fn declined_text(agent: &str, why: &str) -> String {
    let upper = agent.to_ascii_uppercase();
    let file = format!("~/{}/{agent}", crate::codex_cloud_auth::CHOICE_DIR);
    format!(
        "This launch chose your team's model route (`team` in CMUX_{upper}_AUTH or {file}), but \
this joined machine cannot use it: {why}."
    )
}

/// The proxy's entry for `join`: `value` allowed only toward the hub origin's host.
pub(crate) fn secret(join: &Join, value: Zeroizing<String>) -> Option<Secret> {
    let host = HostPattern::parse(join.host())?;
    Some(Secret::new(CREDENTIAL_NAME, value, vec![host]))
}

/// One read of this machine's join for the proxy.
pub(crate) enum Read {
    Joined(Join, Zeroizing<String>),
    /// No record, a revoked or cloned one, or an unusable origin: the join is gone.
    NotJoined,
    /// The record or credential could not be read this time (an I/O or parse error, a store
    /// mid-replace): says nothing about the join.
    Unread,
}

fn read_now() -> Read {
    let record = match crate::machine_record::load() {
        Ok(Some(record)) => record,
        Ok(None) => return Read::NotJoined,
        Err(_) => return Read::Unread,
    };
    if record.revoked || record.cloned {
        return Read::NotJoined;
    }
    let Some(join) = Join::of(&record.hub_origin) else { return Read::NotJoined };
    match crate::cli::cloud_join::read_join_credential(join.origin()) {
        Ok(value) => Read::Joined(join, Zeroizing::new(value)),
        Err(_) => Read::Unread,
    }
}

/// How long a failed read keeps serving the last credential read well. At 02:08:47Z on
/// 2026-11-29 one failed read left the proxy with no machine secret for its 2 s policy window,
/// so lanes' model calls reached the hub with the `cmux-secret://` placeholder unfilled and were
/// refused 401: lanes ended "stranded: auth" on a valid credential. A revoke or leave reads as
/// [`Read::NotJoined`] and drops it at once; this bound only covers reads that keep failing.
pub(crate) const KEEP_LAST_FOR: std::time::Duration = std::time::Duration::from_secs(120);

/// The last credential read well, kept for [`KEEP_LAST_FOR`] across [`Read::Unread`] reads.
#[derive(Default)]
pub(crate) struct LastGood(Option<(std::time::Instant, Join, Zeroizing<String>)>);

impl LastGood {
    /// The proxy's entry for `read` at `now`.
    pub(crate) fn serve(&mut self, read: Read, now: std::time::Instant) -> Option<Secret> {
        match read {
            Read::Joined(join, value) => {
                let entry = secret(&join, value.clone());
                self.0 = Some((now, join, value));
                entry
            }
            Read::NotJoined => {
                self.0 = None;
                None
            }
            Read::Unread => match &self.0 {
                Some((at, join, value)) if now.duration_since(*at) < KEEP_LAST_FOR => {
                    tracing::warn!(
                        target: "vault",
                        event = "vault.machine_credential_read_kept",
                        "the machine credential could not be read; serving the last one read"
                    );
                    secret(join, value.clone())
                }
                _ => None,
            },
        }
    }
}

static LAST_GOOD: std::sync::Mutex<LastGood> = std::sync::Mutex::new(LastGood(None));

/// The proxy's entry now ([`now`]'s rules, None when not joined): a failed read serves the last credential read well
/// ([`LastGood`]), so the placeholder never goes toward the hub unfilled on a passing read error.
pub(crate) fn secret_for_proxy() -> Option<Secret> {
    let read = read_now();
    LAST_GOOD.lock().unwrap_or_else(|e| e.into_inner()).serve(read, std::time::Instant::now())
}

/// This machine's join as `cmux github` asks the hub with it (`cmux_host::github_cli_joined`):
/// [`now`]'s rules, with the credential kept for that one ask. None when not joined or the join
/// is unusable (revoked, copied from another box, another hub's, malformed).
#[cfg(unix)]
pub fn github_machine() -> Option<cmux_host::github_cli_joined::JoinedMachine> {
    let record = crate::machine_record::load().ok()??;
    let join = Join::of(&record.hub_origin)?;
    let credential =
        Zeroizing::new(crate::cli::cloud_join::read_join_credential(join.origin()).ok()?);
    Some(cmux_host::github_cli_joined::JoinedMachine {
        hub_origin: join.origin().to_owned(),
        credential,
    })
}

/// Installs [`github_machine`] as this process's join reader for `cmux github` and the GitHub
/// MCP bridge: with no Cloud agent socket, a joined machine asks its hub.
#[cfg(unix)]
pub fn install_github_source() {
    cmux_host::github_cli_joined::set_joined_source(github_machine);
    // A machine added from a Mac: its agent sessions ask the Mac through this daemon.
    #[cfg(unix)]
    cmux_host::github_cli_lane::set_lane_source(crate::github_lane_mint::ask);
}

/// Whether the launch opted in: `env_name` (`CMUX_CLAUDE_AUTH`, `CMUX_CODEX_AUTH`) pins `own` or
/// `team`, else `cr use`'s recorded choice for `agent`. No choice is own.
pub(crate) fn opted_in(inputs: &Inputs<'_>, env_name: &str, agent: &str) -> bool {
    match (inputs.var)(env_name).as_deref().map(str::trim) {
        Some("team") => true,
        Some("own") => false,
        _ => inputs.choice_for(agent) == Some("team"),
    }
}

/// [`opted_in`] before the launch's profile references are resolved: its profile env, then the
/// login env and this daemon's. A cheap check, so a launch that never opted in resolves nothing
/// twice.
pub(crate) fn may_opt_in(env: &BTreeMap<String, String>, env_name: &str, agent: &str) -> bool {
    let var = |k: &str| {
        env.get(k)
            .cloned()
            .or_else(|| crate::login_env::var(k))
            .or_else(|| std::env::var(k).ok())
            .filter(|v| !v.is_empty())
    };
    let home = var("HOME").map(PathBuf::from).or_else(dirs::home_dir).unwrap_or_default();
    let inputs = Inputs { root: Path::new("/"), home: &home, var: &var, broker: false };
    opted_in(&inputs, env_name, agent)
}

/// `acpmux harness route ID`'s answer: `team` when a session of `agent` (`claude`, `codex`)
/// here takes the team's model route, so it needs no sign-in of its own: the launch's choice
/// ([`may_opt_in`] with no profile env) is `team` and this machine is a cmux Cloud machine or
/// has a usable join ([`now`]). Else `own`.
pub(crate) fn route_word(agent: &str) -> &'static str {
    let var = |k: &str| {
        crate::login_env::var(k).or_else(|| std::env::var(k).ok()).filter(|v| !v.is_empty())
    };
    let home = var("HOME").map(PathBuf::from).or_else(dirs::home_dir).unwrap_or_default();
    let inputs = Inputs { root: Path::new("/"), home: &home, var: &var, broker: false };
    if takes_team_route(&inputs, agent, || now().is_some()) { "team" } else { "own" }
}

/// [`route_word`] over `inputs`: the agent's pin or recorded choice is `team` and the machine is
/// a cmux Cloud machine (under `inputs.root`) or `joined` says it has a usable join.
pub(crate) fn takes_team_route(
    inputs: &Inputs<'_>,
    agent: &str,
    joined: impl FnOnce() -> bool,
) -> bool {
    let env_name = match agent {
        "claude" => "CMUX_CLAUDE_AUTH",
        "codex" => "CMUX_CODEX_AUTH",
        _ => return false,
    };
    opted_in(inputs, env_name, agent)
        && (crate::codex_cloud_auth::owner_cloud_image_at(inputs.root) || joined())
}

/// The header's value as the agent holds it: the placeholder the proxy fills.
pub(crate) fn header_value() -> String {
    format!("Bearer {}", placeholder(CREDENTIAL_NAME))
}

/// Claude's `ANTHROPIC_CUSTOM_HEADERS` for a joined launch: `existing` without any line of
/// [`HEADER`], then that header. `claude_cloud_auth::apply_team` keeps it (an `x-cmux-` line).
pub(crate) fn claude_headers(existing: &str) -> String {
    let mut lines: Vec<&str> = existing
        .lines()
        .filter(|l| !l.trim().is_empty())
        .filter(|l| !l.trim_start().to_ascii_lowercase().starts_with(HEADER))
        .collect();
    let ours = format!("{HEADER}: {}", header_value());
    lines.push(&ours);
    lines.join("\n")
}

/// Whether a codex `argv` already picks its provider (`-c model_provider=...`): it keeps it.
pub(crate) fn names_provider(argv: &[String]) -> bool {
    argv.iter().any(|a| a.starts_with("model_provider="))
}

/// The `-c` overrides that point Codex at the hub's gateway route: a provider of its own with no
/// OpenAI sign-in and the placeholder header.
pub(crate) fn codex_args(join: &Join) -> Vec<String> {
    let p = format!("model_providers.{CODEX_PROVIDER}");
    let toml = |s: &str| serde_json::Value::String(s.to_owned()).to_string();
    let base = format!("{}/v1", join.origin());
    [
        format!("model_provider={}", toml(CODEX_PROVIDER)),
        format!("{p}.name={}", toml("cmux")),
        format!("{p}.base_url={}", toml(&base)),
        format!("{p}.wire_api={}", toml("responses")),
        format!("{p}.requires_openai_auth=false"),
        format!("{p}.http_headers={{ {} = {} }}", toml(HEADER), toml(&header_value())),
    ]
    .into_iter()
    .flat_map(|o| ["-c".to_owned(), o])
    .collect()
}

/// Put [`codex_args`] in a codex launch, after its own overrides (`codex_config_index`).
pub(crate) fn apply_codex(argv: &mut Vec<String>, join: &Join) {
    if argv.is_empty() {
        return;
    }
    let at = crate::agent_credentials::codex_config_index(argv);
    argv.splice(at..at, codex_args(join));
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "joined_model_plane_tests.rs"]
mod tests;
