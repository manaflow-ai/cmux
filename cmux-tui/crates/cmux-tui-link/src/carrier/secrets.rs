//! `cmux carrier secrets --machine <vm_id> [--deadline-ms N]`: secrets
//! sealed to a Cloud machine's daemon and sent over its carrier session
//! (design/cloud-carrier.md, item 5).
//!
//! The app (CloudSealedDelivery.swift) only forwards: it reads the values
//! from the Mac's Keychain and writes one JSON request on stdin, never in
//! argv or the environment:
//!
//! ```json
//! {"api": "https://…", "credential": "…", "team"?: "team_…",
//!  "op": "replace-machine-secrets", "values": [{"name": "NAME", "value": "…"}]}
//! ```
//!
//! `team` names the machine's team, as `cmux carrier dial --team` does.
//!
//! Two more ops carry the person's own git login (`git-host-tokens-v1`;
//! Leo, 2026-11-25: "Convienient beats all. Just make good ui for it so
//! people flow."), each sealed on its own with purpose `git-host`:
//! - `{"op": "use-github-login"}`: this Mac's own `gh` login for github.com,
//!   read here from gh (`gh auth token`, with every GitHub token variable
//!   removed from its env so only gh's own keyring or hosts file answers),
//!   never passed in by the app; the answer names its `login`. With no gh
//!   login, the GitHub token git itself keeps for github.com, once GitHub
//!   accepted it (`git_login.rs`, cmux#73991).
//!   Neither here: `error_code` `no_gh_login`.
//! - `{"op": "replace-git-host-token", "host": H, "token"?: T}`: a token the
//!   app holds for host `H`; without `token`, the machine's token for `H` is
//!   removed (`forget`).
//!
//! This dials the carrier (one deadline), asks the daemon for `secrets-v1`,
//! seals each value with HPKE, with the time it was sealed, to the daemon key
//! the session's handshake was pinned to (the carrier answer's `daemon_key`)
//! for this machine id, sends the request and prints one JSON line on stdout:
//! `{"ok": true, "count": N}` |
//! `{"ok": true, "host": H, "present": B, "login"?: L}` (the git host ops below) |
//! `{"ok": false, "error_code": C, "refusal"?: R, "retryable": B}`.
//! `error_code` is a dial step (`ticket`, `relay`, `parked_timeout`,
//! `handshake`), `timeout` (the deadline passed after the dial), `bad_request`, `unsupported` (a daemon without
//! `secrets-v1`), `refused` (with `refusal`, one of the daemon's
//! `REFUSAL_CODES` such as `bad-name`, `replay`, `stale` or the retryable
//! `busy`; no `refusal` for any other message) or `transport`. No value, credential
//! or daemon text other than those codes is ever printed. Exit 0 on `ok`.

use std::io::Read as _;
use std::io::Write as _;
use std::sync::Arc;

use cmux_remote::client::WorkspaceClient;
use cmux_remote_protocol::{RemoteCapability, WorkspaceRequest, WorkspaceResponse};
use serde::Deserialize;
use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::contract::{self, DEFAULT_DEADLINE, Failure};
use super::{answer, client, noise_key};

/// The most stdin read: 256 values of at most 16 KiB, with room for JSON.
const MAX_REQUEST_BYTES: usize = 8 << 20;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct SecretsArgs {
    pub machine: String,
    pub deadline: std::time::Duration,
}

/// `secrets --machine vm_… [--deadline-ms N]`, each once, nothing else.
pub(super) fn parse(args: &[String]) -> Option<SecretsArgs> {
    let (verb, rest) = args.split_first()?;
    if verb != "secrets" {
        return None;
    }
    let (mut machine, mut deadline) = (None, None);
    let mut words = rest.iter();
    while let Some(flag) = words.next() {
        let value = words.next()?.clone();
        let slot = match flag.as_str() {
            "--machine" => &mut machine,
            "--deadline-ms" => &mut deadline,
            _ => return None,
        };
        if slot.replace(value).is_some() {
            return None;
        }
    }
    let machine = machine.filter(|m| contract::valid_machine(m))?;
    let deadline = match deadline {
        Some(text) => contract::parse_deadline(&text)?,
        None => DEFAULT_DEADLINE,
    };
    Some(SecretsArgs { machine, deadline })
}

/// A string moved, not copied, into a buffer that is wiped when dropped.
fn zeroizing<'de, D: serde::Deserializer<'de>>(input: D) -> Result<Zeroizing<String>, D::Error> {
    String::deserialize(input).map(Zeroizing::new)
}

#[derive(Deserialize)]
struct NamedValue {
    name: String,
    #[serde(deserialize_with = "zeroizing")]
    value: Zeroizing<String>,
}

fn zeroizing_opt<'de, D: serde::Deserializer<'de>>(
    input: D,
) -> Result<Option<Zeroizing<String>>, D::Error> {
    Option::<String>::deserialize(input).map(|value| value.map(Zeroizing::new))
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "kebab-case")]
enum Op {
    ReplaceMachineSecrets {
        values: Vec<NamedValue>,
    },
    ReplaceGitHostToken {
        host: String,
        #[serde(default, deserialize_with = "zeroizing_opt")]
        token: Option<Zeroizing<String>>,
    },
    UseGithubLogin {},
    /// The lifecycle's carry, forget or nothing (`github_login_carry`).
    SyncGithubLogin {
        setting: super::github_login_sync::Setting,
        #[serde(default)]
        pinned_login: Option<String>,
        #[serde(default)]
        shared: bool,
    },
}

/// The host `use-github-login` writes.
const GITHUB_HOST: &str = "github.com";
/// How long `gh` may take to answer its token or its login.
pub(super) const GH_WAIT: std::time::Duration = std::time::Duration::from_secs(15);

/// Why a gh run gave no output.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum GhFailed {
    /// gh could not be started: none on this Mac.
    Missing,
    /// gh did not exit within [`GH_WAIT`], or its output could not be read.
    NoAnswer,
}

/// One gh run for github.com with only gh's own login: every token variable
/// removed, no prompt. Whether it exited 0, and its stdout (at most 64 KiB).
pub(super) fn gh_output(args: &[&str]) -> Result<(bool, Zeroizing<String>), GhFailed> {
    gh_output_as(args, None)
}

/// Resolve the `gh` binary: `CMUX_GH` when set, else `gh` on `PATH`, else standard
/// install locations that macOS `.app` bundles launched from Finder/Dock lack on `PATH`.
pub(super) fn resolve_gh() -> std::ffi::OsString {
    resolve_gh_with(
        std::env::var_os("CMUX_GH"),
        std::env::var_os("PATH"),
        std::env::var_os("HOME"),
        is_executable_file,
    )
}

fn is_executable_file(path: &std::path::Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::metadata(path)
            .is_ok_and(|meta| meta.is_file() && (meta.permissions().mode() & 0o111 != 0))
    }
    #[cfg(not(unix))]
    {
        path.is_file()
    }
}

pub(super) fn resolve_gh_with(
    override_gh: Option<std::ffi::OsString>,
    path_env: Option<std::ffi::OsString>,
    home: Option<std::ffi::OsString>,
    exists: impl Fn(&std::path::Path) -> bool,
) -> std::ffi::OsString {
    if let Some(gh) = override_gh.filter(|v| !v.is_empty()) {
        return gh;
    }
    if let Some(path_env) = path_env {
        for dir in std::env::split_paths(&path_env) {
            if dir.as_os_str().is_empty() {
                continue;
            }
            let candidate = dir.join("gh");
            if exists(&candidate) {
                return candidate.into_os_string();
            }
        }
    }
    let mut fallbacks = vec![
        std::path::PathBuf::from("/opt/homebrew/bin/gh"),
        std::path::PathBuf::from("/usr/local/bin/gh"),
    ];
    if let Some(home) = home.filter(|h| !h.is_empty()) {
        fallbacks.push(std::path::PathBuf::from(home).join(".local/bin/gh"));
    }
    fallbacks.push(std::path::PathBuf::from("/usr/bin/gh"));
    for candidate in fallbacks {
        if exists(&candidate) {
            return candidate.into_os_string();
        }
    }
    std::ffi::OsString::from("gh")
}

/// [`gh_output`], with `token` as gh's only credential when given (so a check
/// reads the very token it was handed, not gh's active account's).
pub(super) fn gh_output_as(
    args: &[&str],
    token: Option<&str>,
) -> Result<(bool, Zeroizing<String>), GhFailed> {
    let gh = resolve_gh();
    let mut child = cmux_process::Command::new(gh)
        .args(args)
        .env_remove("GH_TOKEN")
        .env_remove("GITHUB_TOKEN")
        .env_remove("GH_ENTERPRISE_TOKEN")
        .env_remove("GITHUB_ENTERPRISE_TOKEN")
        .env_remove("GH_HOST")
        .env("GH_PROMPT_DISABLED", "1")
        .env("GH_NO_UPDATE_NOTIFIER", "1")
        .envs(token.map(|token| ("GH_TOKEN", token)))
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null())
        .spawn()
        .map_err(|_| GhFailed::Missing)?;
    // The Child is owned here: a drop past the wait ends gh with it.
    let success = match child.wait_timeout(GH_WAIT) {
        Ok(Some(status)) => status.success(),
        _ => return Err(GhFailed::NoAnswer),
    };
    let mut out = Zeroizing::new(String::new());
    let stdout = child.stdout.take().ok_or(GhFailed::NoAnswer)?;
    stdout.take(64 * 1024).read_to_string(&mut out).map_err(|_| GhFailed::NoAnswer)?;
    Ok((success, out))
}

/// [`gh_output`]'s first line, when gh exits 0 in time.
fn gh_line(args: &[&str]) -> Option<Zeroizing<String>> {
    let (success, out) = gh_output(args).ok()?;
    if !success {
        return None;
    }
    let line = out.lines().next().unwrap_or_default().trim();
    (!line.is_empty()).then(|| Zeroizing::new(line.to_owned()))
}

/// This Mac's own GitHub login for github.com: its token and its login name.
/// gh's login first; with none, the token git itself keeps for github.com,
/// once GitHub accepted it (`git_login`, cmux#73991).
fn own_github_login() -> Option<(Zeroizing<String>, Option<String>)> {
    own_github_login_with(gh_github_login, super::git_login::login_here)
}

/// [`own_github_login`] with its two sources given, for tests.
pub(super) fn own_github_login_with(
    gh: impl FnOnce() -> Option<(Zeroizing<String>, Option<String>)>,
    git: impl FnOnce() -> Option<(super::github_login_sync::Local, Zeroizing<String>)>,
) -> Option<(Zeroizing<String>, Option<String>)> {
    if let Some(login) = gh() {
        return Some(login);
    }
    let (local, token) = git()?;
    let super::github_login_sync::Local::Valid { login, .. } = local else { return None };
    Some((token, Some(login)))
}

/// This Mac's gh login for github.com: its token and its login name.
fn gh_github_login() -> Option<(Zeroizing<String>, Option<String>)> {
    let token = gh_line(&["auth", "token", "--hostname", GITHUB_HOST])?;
    if !cmux_remote::secrets::files::is_git_host_token(&token) {
        return None;
    }
    let login = gh_line(&["api", "user", "--hostname", GITHUB_HOST, "--jq", ".login"])
        .map(|login| login.to_string())
        .filter(|login| is_github_login(login));
    Some((token, login))
}

/// A GitHub login as GitHub allows it: 1 to 39 letters, digits and inner dashes.
#[allow(
    clippy::indexing_slicing,
    reason = "positions come from the value's own length or search, so they are in range"
)]
pub(super) fn is_github_login(login: &str) -> bool {
    let bytes = login.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= 39
        && bytes.iter().all(|b| b.is_ascii_alphanumeric() || *b == b'-')
        && bytes[0] != b'-'
        && bytes[bytes.len() - 1] != b'-'
}

#[derive(Deserialize)]
struct Request {
    api: String,
    #[serde(deserialize_with = "zeroizing")]
    credential: Zeroizing<String>,
    #[serde(default)]
    team: Option<String>,
    #[serde(flatten)]
    op: Op,
}

/// The one answer line.
fn failure(code: &str, refusal: Option<&str>, retryable: bool) -> Value {
    let mut line = serde_json::Map::new();
    line.insert("ok".into(), json!(false));
    line.insert("error_code".into(), json!(code));
    if let Some(refusal) = refusal {
        line.insert("refusal".into(), json!(refusal));
    }
    line.insert("retryable".into(), json!(retryable));
    Value::Object(line)
}

/// The daemon's refusal (`secret-refused`, message `"<code>: <name>"`) as its
/// fixed code alone; anything else is `transport`.
fn answer_for(result: Result<WorkspaceResponse, cmux_remote_protocol::RpcError>) -> Value {
    match result {
        Ok(WorkspaceResponse::MachineSecretsReplaced { count }) => {
            json!({ "ok": true, "count": count })
        }
        Ok(WorkspaceResponse::GitHostTokenReplaced { host, present }) => {
            json!({ "ok": true, "host": host, "present": present })
        }
        Ok(_) => failure("transport", None, false),
        Err(error) if error.code == "secret-refused" => {
            // Only a code the daemon's protocol lists; any other text stays out.
            let code = error.message.split(':').next().unwrap_or_default();
            let known = cmux_remote::secrets::REFUSAL_CODES.contains(&code);
            failure("refused", known.then_some(code), error.retryable)
        }
        Err(error) if error.code == "unsupported" => failure("unsupported", None, false),
        Err(error) => failure("transport", None, error.retryable),
    }
}

/// An op ready to seal: what the person's Mac read for `use-github-login`
/// is resolved before the dial, so a Mac with no gh login dials nothing.
enum Ready {
    MachineSecrets(Vec<NamedValue>),
    GitHost { host: String, token: Option<Zeroizing<String>>, login: Option<String> },
}

impl Ready {
    fn capability(&self) -> RemoteCapability {
        match self {
            Self::MachineSecrets(_) => RemoteCapability::SecretsV1,
            Self::GitHost { .. } => RemoteCapability::GitHostTokensV1,
        }
    }

    fn login(&self) -> Option<&str> {
        match self {
            Self::GitHost { login, .. } => login.as_deref(),
            Self::MachineSecrets(_) => None,
        }
    }
}

/// `op` with what it needs from this Mac, or the failure line.
fn ready(
    op: Op,
    own_login: impl FnOnce() -> Option<(Zeroizing<String>, Option<String>)>,
) -> Result<Ready, Value> {
    match op {
        Op::ReplaceMachineSecrets { values } => Ok(Ready::MachineSecrets(values)),
        Op::ReplaceGitHostToken { host, token } => {
            let token_ok = token
                .as_ref()
                .is_none_or(|token| cmux_remote::secrets::files::is_git_host_token(token));
            if !cmux_remote::secrets::files::is_git_host(&host) || !token_ok {
                return Err(failure("bad_request", None, false));
            }
            Ok(Ready::GitHost { host, token, login: None })
        }
        Op::UseGithubLogin {} => {
            let (token, login) = own_login().ok_or_else(|| failure("no_gh_login", None, false))?;
            Ok(Ready::GitHost { host: GITHUB_HOST.to_owned(), token: Some(token), login })
        }
        // Resolved in `run` with the machine id (`github_login_carry`).
        Op::SyncGithubLogin { .. } => Err(failure("bad_request", None, false)),
    }
}

/// What `sync-github-login` records once the machine answers.
struct Sync {
    step: super::github_login_sync::Step,
    carried: Option<super::github_login_sync::Record>,
}

/// `op` ready to seal for `machine`, with the lifecycle's step for
/// `sync-github-login`, or the line to print with no dial.
fn ready_for(machine: &str, op: Op) -> Result<(Ready, Option<Sync>), Value> {
    let Op::SyncGithubLogin { setting, pinned_login, shared } = op else {
        return ready(op, own_github_login).map(|ready| (ready, None));
    };
    let prepared = super::github_login_carry::prepare_here(machine, setting, pinned_login, shared)?;
    let ready = Ready::GitHost {
        host: GITHUB_HOST.to_owned(),
        token: prepared.token,
        login: prepared.login,
    };
    Ok((ready, Some(Sync { step: prepared.step, carried: prepared.carried })))
}

/// `op` and its step once the dial named the person's role on the machine
/// ([`super::github_login_carry::for_role`]): on a teammate's machine a
/// `sync-github-login` carry turns into a forget. Every other op is kept.
fn for_role(op: Ready, sync: Option<Sync>, vmk: Option<contract::Vmk>) -> (Ready, Option<Sync>) {
    let Some(Sync { step, carried }) = sync else { return (op, None) };
    let Ready::GitHost { host, token, login } = op else {
        return (op, Some(Sync { step, carried }));
    };
    let prepared = super::github_login_carry::Prepared { step, token, login, carried };
    let prepared = super::github_login_carry::for_role(prepared, vmk);
    let op = Ready::GitHost { host, token: prepared.token, login: prepared.login };
    (op, Some(Sync { step: prepared.step, carried: prepared.carried }))
}

/// `use-github-login` on a teammate's machine (the grant's `vmk` is `team`):
/// refused with `shared_machine` before anything is sealed, so a person's own
/// login (gh's or git's) never lands where every member runs as one user.
/// `sync-github-login` turns into a forget there instead (`for_role`).
fn shared_machine_refusal(own_login: bool, vmk: Option<contract::Vmk>) -> Option<Value> {
    (own_login && vmk == Some(contract::Vmk::Team)).then(|| failure("shared_machine", None, false))
}

/// Seal `op` to `daemon_key` for `machine`.
fn sealed(daemon_key: &[u8; 32], machine: &str, op: Ready) -> Result<WorkspaceRequest, Value> {
    match op {
        Ready::MachineSecrets(values) => {
            let values: Vec<_> = values.into_iter().map(|v| (v.name, v.value)).collect();
            cmux_remote::secrets::request::replace_machine_secrets(daemon_key, machine, &values)
                .map_err(|_| failure("bad_request", None, false))
        }
        Ready::GitHost { host, token, .. } => {
            cmux_remote::secrets::request::replace_git_host_token(
                daemon_key,
                machine,
                &host,
                token.as_ref(),
            )
            .map_err(|_| failure("bad_request", None, false))
        }
    }
}

fn print(line: &Value) -> i32 {
    let mut stdout = std::io::stdout().lock();
    let _ = writeln!(stdout, "{line}");
    let _ = stdout.flush();
    if line.get("ok") == Some(&json!(true)) { 0 } else { 1 }
}

fn read_request() -> Result<Request, Value> {
    let mut bytes = Zeroizing::new(Vec::new());
    std::io::stdin()
        .lock()
        .take(MAX_REQUEST_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| failure("bad_request", None, false))?;
    if bytes.len() > MAX_REQUEST_BYTES {
        return Err(failure("bad_request", None, false));
    }
    serde_json::from_slice(&bytes).map_err(|_| failure("bad_request", None, false))
}

/// `cmux carrier secrets …`: the exit code.
pub(super) fn run(args: &[String]) -> i32 {
    let Some(args) = parse(args) else {
        return print(&failure("bad_request", None, false));
    };
    let request = match read_request() {
        Ok(request) => request,
        Err(line) => return print(&line),
    };
    let own_login = matches!(request.op, Op::UseGithubLogin {});
    let (op, sync) = match ready_for(&args.machine, request.op) {
        Ok(ready) => ready,
        Err(line) => return print(&line),
    };
    let dial_failed = |failure: &Failure| {
        print(&self::failure(failure.step.error_code(), None, failure.retryable))
    };
    if request.team.as_deref().is_some_and(|team| !contract::valid_team(team)) {
        return print(&failure("bad_request", None, false));
    }
    let source = match cmux_cloud_api::session::secure_origin(request.api.trim())
        .map_err(|why| Failure::fatal(contract::Step::Ticket, why))
        .and_then(|api| {
            answer::HttpSource::new(
                api,
                answer::Credential::Value(request.credential.clone()),
                request.team.clone(),
            )
            .map_err(|why| Failure::fatal(contract::Step::Ticket, why))
        }) {
        Ok(source) => Arc::new(source),
        Err(failure) => return dial_failed(&failure),
    };
    // Sealed to the machine daemon's key, never to this one: a dial key of
    // its own serves as well (`noise_key::dial_identity`).
    let identity = match noise_key::dial_identity() {
        Ok((identity, why)) => {
            if let Some(why) = why {
                eprintln!("cmux carrier: dialing with a key for this session only: {why}");
            }
            identity
        }
        Err(why) => return dial_failed(&Failure::fatal(contract::Step::Handshake, why)),
    };
    let Ok(runtime) = tokio::runtime::Builder::new_multi_thread().enable_all().build() else {
        return print(&failure("transport", None, true));
    };
    let machine = args.machine.clone();
    let sync_machine = args.machine.clone();
    let line = runtime.block_on(async move {
        let plan = client::DialPlan {
            machine: machine.clone(),
            source,
            identity,
            deadline: tokio::time::Instant::now() + args.deadline,
            prefetched: Arc::new(answer::Prefetched::default()),
            // Route lines carry the machine id, the step and the time: no value.
            log: Arc::new(|line| {
                let mut stderr = std::io::stderr().lock();
                let _ = stderr.write_all(line.as_bytes());
            }),
            phases: Arc::new(|_| {}),
            fresh_sessions: Default::default(),
            progress: None,
            ssh: Arc::new(super::ssh::SshSetup::from_env(None)),
            ssh_refusal: super::ssh::SshRefusal::default(),
            drill: false,
        };
        let dialed = match client::dial(&plan).await {
            Ok(dialed) => dialed,
            Err(failure) => {
                return (self::failure(failure.step.error_code(), None, failure.retryable), sync);
            }
        };
        // A teammate's machine (the grant's `vmk`): never this person's login.
        if let Some(refused) = shared_machine_refusal(own_login, dialed.vmk) {
            return (refused, sync);
        }
        let (op, sync) = for_role(op, sync, dialed.vmk);
        // The exchange and the shutdown stay inside the same deadline.
        (exchange(dialed, &machine, op, plan.deadline).await, sync)
    });
    runtime.shutdown_timeout(super::STDIO_SHUTDOWN_TIMEOUT);
    let (line, sync) = line;
    let line = match sync {
        Some(Sync { step, carried }) => {
            let dir = super::github_login_carry::records_dir();
            super::github_login_carry::finish(dir.as_deref(), &sync_machine, &step, carried, line)
        }
        None => line,
    };
    print(&line)
}

/// Send `op` on the dialed session and shut it down, all by `deadline`; past
/// it the answer is `timeout` (retryable).
async fn exchange(
    dialed: client::Dialed,
    machine: &str,
    op: Ready,
    deadline: tokio::time::Instant,
) -> Value {
    let line = within(deadline, send(&dialed, machine, op)).await;
    let client::Dialed { connection, multiplexer, mux, .. } = dialed;
    let _ = tokio::time::timeout_at(deadline, async {
        mux.close().await;
        multiplexer.shutdown().await;
        let _ = connection.close().await;
    })
    .await;
    line
}

/// `answer`'s line, or `timeout` (retryable) once `deadline` passes: a
/// daemon that holds the session open without answering never outlasts it.
async fn within(deadline: tokio::time::Instant, answer: impl Future<Output = Value>) -> Value {
    tokio::time::timeout_at(deadline, answer)
        .await
        .unwrap_or_else(|_| failure("timeout", None, true))
}

async fn send(dialed: &client::Dialed, machine: &str, op: Ready) -> Value {
    let Ok(workspace) = WorkspaceClient::connect(dialed.multiplexer.clone()).await else {
        return failure("transport", None, true);
    };
    let needed = op.capability();
    let login = op.login().map(str::to_owned);
    match workspace.request(WorkspaceRequest::Capabilities).await {
        Ok(WorkspaceResponse::Capabilities { capabilities }) if capabilities.contains(&needed) => {}
        Ok(_) => return failure("unsupported", None, false),
        Err(error) => return failure("transport", None, error.retryable),
    }
    // The key this session's handshake proved: the dial pinned it to the
    // carrier answer's `daemon_key` (a dial with none fails), so only that
    // daemon can open what follows.
    let daemon_key = dialed.connection.daemon_public_key();
    let request = match sealed(&daemon_key, machine, op) {
        Ok(request) => request,
        Err(line) => return line,
    };
    with_login(answer_for(workspace.request(request).await), login.as_deref())
}

/// The answer with the login `use-github-login` carried, when it went through.
fn with_login(mut line: Value, login: Option<&str>) -> Value {
    if let (Some(login), Some(map)) = (login, line.as_object_mut())
        && map.get("ok") == Some(&json!(true))
    {
        map.insert("login".into(), json!(login));
    }
    line
}

#[cfg(test)]
#[path = "secrets_tests.rs"]
mod tests;
