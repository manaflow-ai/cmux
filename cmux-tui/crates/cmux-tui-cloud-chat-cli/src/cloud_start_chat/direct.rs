//! `cloud start-chat` with no cmux app: the headless route (Leo, 2026-11-25: "hurry up and fix your
//! own blockers to be using autocloud and having it go auto"). A lane VM, a CI job or any machine
//! with no signed-in app used to answer `cloud.signed_out` or `app.not_found`, because every step
//! of a start is an app control verb (`cloud list-machines`, `cloud start-session`, `cloud exec`).
//!
//! [`Route::choose`] takes this route exactly where `cloud machine-auth` takes its own direct one
//! (cloud_machine_auth.rs): `CMUX_CLOUD_ACCESS_TOKEN` is set and no `--app-socket` names an app.
//! Everything else, a person's start from the app's CLI included, stays on the app route.
//!
//! The run itself is unchanged ([`super::run`]); [`DirectRunner`] answers the three app verbs from
//! the cmux API instead, in the same shapes the app answers them:
//!
//! - `cloud list-machines --json`: `cloud.machine.list` (every page), as the app's list
//!   (`account.signed_in`, `loaded`, `machines[].{machine_id,title,status,host}`, `creating: []`);
//! - `cloud start-session (--name N | --target machine:ID) --agent A [--model M] [--cwd C]`: the
//!   machine of that name made (`cloud.machine.create`, one idempotency key for the call's
//!   retries) or started when paused (`cloud.machine.start`), waited on until it runs with a host,
//!   then the chat started on it (`acp new` as the machine's work user, or with the caller's
//!   `CLAUDE_CODE_OAUTH_TOKEN` as its launch credential, cloud_journey.rs) and answered as
//!   `{machine_id, machine_name, session_id, host}`;
//! - `cloud exec --target machine:ID --command CMD --json`: the machine's client session exec (or
//!   the cmux API's exec route on a provider with none), as `machine access exec` runs it.
//!
//! The machine's lifecycle takes the same route, so a lane VM pauses, resumes and deletes what it
//! started with no app ([`run_if_requested`]): `cloud pause-machine|resume-machine|kill-machine
//! --target machine:ID` (`vm:ID` too; kill needs `--yes`) answered from `cloud.machine.pause`,
//! `cloud.machine.start` and `cloud.machine.delete` as `{machine_id, machine_name, status}` (kill:
//! `{machine_id, deleted: true}`), and `cloud list-machines` as above. A message to a chat already
//! running on a machine (`cmux chat send|read|wait SESSION`) runs its exec here too.
//!
//! Auth: `CMUX_CLOUD_ACCESS_TOKEN` (a cmux session's access token: `cmux-autocloud login`'s, or the
//! agent test account's in CI) in the team `CMUX_CLOUD_TEAM` (absent: the session's personal team),
//! on `CMUX_CLOUD_API_URL`. The credential goes only in request headers and is redacted from every
//! answer; nothing is kept. Revoking the session ends the route.

use crate::host::BlockOnErased as _;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::time::{Duration, Instant};

use super::{GUEST_PRELUDE, GlobalArgs, Ran, Runner, link_wait};

/// Which route a start takes (the same rule as `cloud_machine_auth::Route::choose`).
#[derive(Debug, PartialEq, Eq)]
pub enum Route {
    App,
    Direct,
}

impl Route {
    pub fn choose(global: &GlobalArgs, env: impl Fn(&str) -> Option<String>) -> Self {
        match crate::host::cloud_machine_auth_choose(global, env) {
            crate::host::AuthRoute::App => Self::App,
            crate::host::AuthRoute::Direct { .. } => Self::Direct,
        }
    }
}

/// A machine as the platform lists it: what a start reads.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct Row {
    pub id: String,
    pub name: Option<String>,
    pub status: String,
    pub host: Option<String>,
    /// When the platform made it (epoch ms), when it last began running (epoch ms), and its
    /// `{cpu, memory_mb, disk_mb}`: what a reused machine's origin records.
    pub created_at: Option<i64>,
    pub running_since: Option<i64>,
    pub size: Option<Value>,
}

impl Row {
    /// How a machine that already existed came to this start: the status it had, how long it had
    /// run (`uptime_s`, absent when it was not running), its age and size, so a proof can tell a
    /// reused machine from a fresh one and what it was.
    pub(super) fn reused(&self, now_ms: i64) -> Value {
        let secs = |since: Option<i64>| {
            since.filter(|t| *t > 0 && *t <= now_ms).map(|t| (now_ms - t) / 1000)
        };
        let mut origin = serde_json::Map::new();
        origin.insert("from".into(), json!("existing"));
        origin.insert("status_before".into(), json!(self.status));
        if self.status == "running"
            && let Some(uptime) = secs(self.running_since)
        {
            origin.insert("uptime_s".into(), json!(uptime));
        }
        if let Some(age) = secs(self.created_at) {
            origin.insert("age_s".into(), json!(age));
        }
        if let Some(size) = &self.size {
            origin.insert("size".into(), size.clone());
        }
        Value::Object(origin)
    }

    fn listed(&self) -> Value {
        json!({
            "machine_id": self.id,
            "title": self.name,
            "status": self.status,
            "host": self.host,
        })
    }
}

/// The cmux API calls the headless route makes; [`Api`] is the real one, tests fake it.
pub(super) trait Cloud {
    fn list(&mut self) -> Result<Vec<Row>, Value>;
    fn get(&mut self, machine: &str) -> Result<Row, Value>;
    fn create(&mut self, name: &str, key: &str, provider: Option<&str>) -> Result<Row, Value>;
    fn start(&mut self, machine: &str, key: &str) -> Result<Row, Value>;
    fn pause(&mut self, machine: &str, key: &str) -> Result<Row, Value>;
    /// Deleted, or already gone.
    fn delete(&mut self, machine: &str, key: &str) -> Result<(), Value>;
    /// `{stdout, stderr, exit_code}`, the credential redacted.
    fn exec(&mut self, machine: &str, command: &str, timeout_ms: u64) -> Result<Value, Value>;
    fn team(&self) -> Option<String>;
    /// How the last [`Cloud::create`] got its machine ([`spare_origin`]), when the platform said.
    fn last_create(&self) -> Option<Value> {
        None
    }
    /// The wall clock in epoch ms (a reused machine's uptime and age).
    fn now_ms(&self) -> i64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
    }
    fn new_key(&mut self) -> String {
        cmux_cloud_client::client_key()
    }
    /// The caller's model connection for `agent`, given to the chat at its start (never written to
    /// the machine): the environment variable's name and value.
    fn launch_credential(&self, agent: &str) -> Option<(String, String)> {
        let _ = agent;
        None
    }
}

/// How long a start waits for its machine to run with a host.
const RUNNING_BUDGET: Duration = Duration::from_secs(300);
/// The first read of a starting machine comes this soon, then each pause doubles up to [`RUNNING_POLL`]. A resume
/// can answer in about a second and a create in about 4 s, so a flat 2 s poll left most of a fast start waiting on
/// the poll, not the machine.
const RUNNING_POLL_FIRST: Duration = Duration::from_millis(250);
const RUNNING_POLL: Duration = Duration::from_secs(2);
/// `cloud exec`'s own bound on the machine when the step names none.
const EXEC_TIMEOUT_MS: u64 = 120_000;

/// [`Runner`] whose app verbs are answered by `cloud`, and the rest by `inner`.
pub(super) struct DirectRunner<'a> {
    pub inner: &'a mut dyn Runner,
    pub cloud: &'a mut dyn Cloud,
}

fn answered(result: Value) -> Ran {
    Ran {
        code: 0,
        stdout: json!({"ok": true, "result": result}).to_string(),
        stderr: String::new(),
    }
}

fn refused(error: Value) -> Ran {
    Ran { code: 1, stdout: String::new(), stderr: error.to_string() }
}

fn error(code: &str, message: impl Into<String>) -> Value {
    json!({"code": code, "message": message.into(), "retryable": false})
}

/// The machine `--target machine:ID` (or `vm:ID`, or a bare ID) names.
fn target<'w>(args: &'w [String], verb: &str) -> Result<&'w str, Value> {
    let Some(target) = flag(args, "--target") else {
        return Err(error("usage.invalid", format!("cloud {verb} needs --target machine:ID")));
    };
    let id =
        target.strip_prefix("machine:").or_else(|| target.strip_prefix("vm:")).unwrap_or(target);
    if id.is_empty() || id.contains(':') {
        return Err(error("usage.invalid", format!("cloud {verb} takes --target machine:ID")));
    }
    Ok(id)
}

fn lifecycle(row: &Row) -> Value {
    json!({
        "machine_id": row.id,
        "machine_name": row.name,
        "status": row.status,
        "route": "direct",
    })
}

fn flag<'w>(args: &'w [String], name: &str) -> Option<&'w str> {
    args.iter().position(|word| word == name).and_then(|at| args.get(at + 1)).map(String::as_str)
}

impl DirectRunner<'_> {
    fn new_machine(&mut self, args: &[String]) -> Ran {
        let Some(name) = flag(args, "--name").filter(|name| !name.trim().is_empty()) else {
            return refused(error("usage.invalid", "cloud new-machine needs --name"));
        };
        if flag(args, "--environment").is_some() {
            return refused(error(
                "cloud.provider.unsupported",
                "the direct create route does not support a Cloud environment",
            ));
        }
        let provider = flag(args, "--provider");
        if provider.is_some_and(|provider| !matches!(provider, "gcp" | "freestyle" | "own-host")) {
            return refused(error(
                "usage.invalid",
                "the provider must be gcp, freestyle or own-host",
            ));
        }
        let key = self.cloud.new_key();
        match self.cloud.create(name, &key, provider) {
            Ok(row) => answered(json!({
                "machine_id": row.id,
                "machine_name": row.name,
                "status": row.status,
                "route": "direct",
            })),
            Err(error) => refused(error),
        }
    }

    fn list_machines(&mut self) -> Ran {
        match self.cloud.list() {
            Ok(rows) => answered(json!({
                "account": {"signed_in": true, "team": self.cloud.team(), "route": "direct"},
                "loaded": true,
                "machines": rows.iter().map(Row::listed).collect::<Vec<_>>(),
                "creating": [],
            })),
            Err(error) => refused(error),
        }
    }

    fn cloud_exec(&mut self, args: &[String]) -> Ran {
        let (Some(target), Some(command)) = (flag(args, "--target"), flag(args, "--command"))
        else {
            return refused(error("usage.invalid", "cloud exec needs --target and --command"));
        };
        let Some(machine) = target.strip_prefix("machine:").or_else(|| target.strip_prefix("vm:"))
        else {
            return refused(error(
                "usage.invalid",
                "cloud exec takes --target machine:ID or vm:ID",
            ));
        };
        match self.cloud.exec(machine, command, EXEC_TIMEOUT_MS) {
            Ok(answer) => answered(answer),
            Err(error) => refused(error),
        }
    }

    fn pause_machine(&mut self, args: &[String]) -> Ran {
        let id = match target(args, "pause-machine") {
            Ok(id) => id,
            Err(error) => return refused(error),
        };
        let key = self.cloud.new_key();
        match self.cloud.pause(id, &key) {
            Ok(row) => answered(lifecycle(&row)),
            // Already paused (or pausing): answer what it is now.
            Err(e) if at(&e, "code") == "cloud.machine.not_running" => match self.cloud.get(id) {
                Ok(row) => answered(lifecycle(&row)),
                Err(error) => refused(error),
            },
            Err(error) => refused(error),
        }
    }

    fn resume_machine(&mut self, args: &[String]) -> Ran {
        let id = match target(args, "resume-machine") {
            Ok(id) => id,
            Err(error) => return refused(error),
        };
        let key = self.cloud.new_key();
        match self.cloud.start(id, &key) {
            Ok(row) => answered(lifecycle(&row)),
            // Already running (or starting): answer what it is now.
            Err(e) if at(&e, "code") == "cloud.machine.not_paused" => match self.cloud.get(id) {
                Ok(row) => answered(lifecycle(&row)),
                Err(error) => refused(error),
            },
            Err(error) => refused(error),
        }
    }

    fn kill_machine(&mut self, args: &[String]) -> Ran {
        let id = match target(args, "kill-machine") {
            Ok(id) => id,
            Err(error) => return refused(error),
        };
        if !args.iter().any(|word| matches!(word.as_str(), "--yes" | "-y" | "--confirm")) {
            return refused(error(
                "usage.invalid",
                format!("cloud kill-machine deletes vm:{id} and its disk: add --yes"),
            ));
        }
        let key = self.cloud.new_key();
        match self.cloud.delete(id, &key) {
            Ok(()) => answered(json!({"machine_id": id, "deleted": true, "route": "direct"})),
            Err(error) => refused(error),
        }
    }

    /// The machine `--name` or `--target` names, made or started, once it runs with a host.
    /// Also how the machine came: `{"from": "existing"}`, or a create's [`spare_origin`].
    fn machine(&mut self, args: &[String]) -> Result<(Row, Value), Value> {
        let now = self.cloud.now_ms();
        let (row, origin) = if let Some(target) = flag(args, "--target") {
            let id = target
                .strip_prefix("machine:")
                .or_else(|| target.strip_prefix("vm:"))
                .unwrap_or(target);
            let row = self.cloud.get(id)?;
            verify_existing_provider(&row, flag(args, "--provider"))?;
            let origin = row.reused(now);
            (row, origin)
        } else if let Some(name) = flag(args, "--name") {
            let found =
                self.cloud.list()?.into_iter().find(|row| row.name.as_deref() == Some(name));
            match found {
                Some(row) => {
                    verify_existing_provider(&row, flag(args, "--provider"))?;
                    let origin = row.reused(now);
                    (row, origin)
                }
                None => {
                    let key = self.cloud.new_key();
                    let row = self.cloud.create(name, &key, flag(args, "--provider"))?;
                    let origin =
                        self.cloud.last_create().unwrap_or_else(|| json!({"from": "unknown"}));
                    (row, origin)
                }
            }
        } else {
            return Err(error("usage.invalid", "cloud start-session needs --name or --target"));
        };
        Ok((self.running(row)?, origin))
    }

    fn running(&mut self, mut row: Row) -> Result<Row, Value> {
        let began = self.inner.now();
        let start_key = self.cloud.new_key();
        let mut poll = RUNNING_POLL_FIRST;
        loop {
            match row.status.as_str() {
                "running" if row.host.is_some() => return Ok(row),
                "failed" | "deleting" => {
                    return Err(json!({
                        "code": "cloud.start_failed",
                        "message": format!("machine {} is {}", row.id, row.status),
                        "retryable": false,
                        "details": {"machine_id": row.id},
                    }));
                }
                "paused" => match self.cloud.start(&row.id, &start_key) {
                    Ok(started) => row = started,
                    // Started by someone else between the read and the start: read it again.
                    Err(e) if at(&e, "code") == "cloud.machine.not_paused" => {}
                    Err(e) => return Err(e),
                },
                _ => {}
            }
            if self.inner.now().saturating_duration_since(began) > RUNNING_BUDGET {
                return Err(json!({
                    "code": "cloud.start_pending",
                    "message": format!(
                        "machine {} is not running within {} s (last {}): run the same command again",
                        row.id,
                        RUNNING_BUDGET.as_secs(),
                        row.status
                    ),
                    "retryable": true,
                    "details": {"machine_id": row.id},
                }));
            }
            self.inner.pause(poll);
            poll = (poll * 2).min(RUNNING_POLL);
            row = self.cloud.get(&row.id)?;
        }
    }

    fn start_session(&mut self, args: &[String]) -> Ran {
        if flag(args, "--from-folder").is_some() {
            return refused(error(
                "cloud.direct_unsupported",
                "--from-folder copies a folder of this computer through the cmux app; with \
                 CMUX_CLOUD_ACCESS_TOKEN (no app) use --cwd on the machine",
            ));
        }
        let agent = flag(args, "--agent").unwrap_or("claude");
        let (row, origin) = match self.machine(args) {
            Ok(made) => made,
            Err(error) => return refused(error),
        };
        let key = self.cloud.new_key().replace('-', "");
        let session = format!("chat-{}", key.get(..12).unwrap_or(&key));
        let program = start_program(
            &session,
            agent,
            flag(args, "--model"),
            flag(args, "--cwd"),
            self.cloud.launch_credential(agent),
        );
        let ran = match self.cloud.exec(&row.id, &program, EXEC_TIMEOUT_MS) {
            Ok(ran) => ran,
            Err(error) => return refused(error),
        };
        let stdout = at(&ran, "stdout");
        let Some(id) = stdout.lines().find_map(|line| line.strip_prefix("@@session ")) else {
            let stderr = at(&ran, "stderr");
            let said = if stdout.trim().is_empty() { stderr } else { stdout };
            let tail: String =
                said.chars().rev().take(600).collect::<Vec<_>>().into_iter().rev().collect();
            return refused(json!({
                "code": "cloud.agent_start_failed",
                "message": format!("the {agent} chat did not start on machine {}: {}", row.id, tail.trim()),
                "retryable": false,
                "details": {"machine_id": row.id},
            }));
        };
        let id = id.trim();
        let id = if id.is_empty() || id == "None" { session.as_str() } else { id };
        answered(json!({
            "machine_id": row.id,
            "machine_name": row.name,
            "session_id": id,
            "host": row.host,
            "workspace_id": Value::Null,
            "tab_id": Value::Null,
            "route": "direct",
            "machine_origin": origin,
        }))
    }
}

/// The current machine catalog has no provider identity. An explicit choice may make a new
/// machine, but must not silently reuse a named/targeted machine whose provider is unknown.
/// A retry pinned to a machine it created omits the create-only provider choice.
fn verify_existing_provider(row: &Row, provider: Option<&str>) -> Result<(), Value> {
    let Some(provider) = provider else { return Ok(()) };
    Err(json!({
        "code": "cloud.provider.unverified",
        "message": format!(
            "cannot verify that existing machine {} uses {provider}; use a new machine name for an explicit provider",
            row.id,
        ),
        "retryable": false,
        "details": {"machine_id": row.id, "provider": provider},
    }))
}

fn at<'v>(value: &'v Value, key: &str) -> &'v str {
    value.get(key).and_then(Value::as_str).unwrap_or_default()
}

/// The guest program that starts the chat `session` and prints `@@session ID`.
pub(super) fn start_program(
    session: &str,
    agent: &str,
    model: Option<&str>,
    cwd: Option<&str>,
    credential: Option<(String, String)>,
) -> String {
    if let Some((name, value)) = credential {
        return format!(
            "{GUEST_PRELUDE}{}",
            crate::host::cloud_journey_launch_credential_program(
                session, agent, &name, &value, cwd
            )
        );
    }
    let harness = match model {
        Some(model) => format!("{agent}/{model}"),
        None => agent.to_owned(),
    };
    let q = super::shell_quote;
    let cwd = cwd.map(|cwd| format!(" --cwd {}", q(cwd))).unwrap_or_default();
    format!(
        "{GUEST_PRELUDE}cd \"$HOME\" 2>/dev/null || cd /; out=$(\"$c\" acp new --machine local --name {} -m {}{cwd} --detach </dev/null 2>&1); \
         s=$?; if [ $s -eq 0 ]; then echo \"@@session {}\"; else printf '%s\\n' \"$out\"; echo \"@@exit $s\"; fi",
        q(session),
        q(&harness),
        session,
    )
}

impl Runner for DirectRunner<'_> {
    fn cmux(&mut self, args: &[String]) -> Ran {
        match (args.first().map(String::as_str), args.get(1).map(String::as_str)) {
            (Some("cloud"), Some("list-machines")) => self.list_machines(),
            (Some("cloud"), Some("new-machine")) => self.new_machine(args),
            (Some("cloud"), Some("start-session")) => self.start_session(args),
            (Some("cloud"), Some("exec")) => self.cloud_exec(args),
            (Some("cloud"), Some("pause-machine")) => self.pause_machine(args),
            (Some("cloud"), Some("resume-machine")) => self.resume_machine(args),
            (Some("cloud"), Some("kill-machine")) => self.kill_machine(args),
            _ => self.inner.cmux(args),
        }
    }
    fn cmux_by(&mut self, args: &[String], until: Instant) -> Ran {
        match (args.first().map(String::as_str), args.get(1).map(String::as_str)) {
            (
                Some("cloud"),
                Some(
                    "list-machines" | "new-machine" | "start-session" | "exec" | "pause-machine"
                    | "resume-machine" | "kill-machine",
                ),
            ) => self.cmux(args),
            _ => self.inner.cmux_by(args, until),
        }
    }
    fn pause(&mut self, duration: Duration) {
        self.inner.pause(duration);
    }
    fn now(&mut self) -> Instant {
        self.inner.now()
    }
    fn fresh_name(&mut self) -> String {
        self.inner.fresh_name()
    }
    fn say(&mut self, line: &str) {
        self.inner.say(line);
    }
    fn stage(&mut self, name: &str) {
        self.inner.stage(name);
    }
    fn step_begins(&mut self, step: &str, at_ms: u128) {
        self.inner.step_begins(step, at_ms);
    }
    /// No app answers on this route.
    fn app(&mut self, _: &str, _: Value, _: Duration) -> Option<Result<Value, Value>> {
        None
    }
    fn until(&mut self) -> Option<Instant> {
        self.inner.until()
    }
    fn observe(
        &mut self,
        _socket: &str,
        _surface: u64,
        _after: u64,
        _wait: Duration,
    ) -> Result<Value, link_wait::Failure> {
        Err(link_wait::Failure::Link("no app link on the direct route".into()))
    }
    fn send_link(
        &mut self,
        _socket: &str,
        _surface: u64,
        _settings: &[link_wait::Setting],
        _prompt: Option<(&str, &str)>,
        _wait: Duration,
    ) -> Result<Value, link_wait::SendFailure> {
        Err(link_wait::SendFailure::NotSent("no app link on the direct route".into()))
    }
    fn estimate(&mut self, folder: &str) -> Value {
        self.inner.estimate(folder)
    }
}

#[path = "direct_api.rs"]
mod api;
#[allow(unused_imports)]
pub(crate) use api::*;
pub use api::{DirectCreateParams, spare_origin};

#[cfg(test)]
#[path = "direct_seeded_tests.rs"]
mod seeded_tests;

/// `cloud list-machines|pause-machine|resume-machine|kill-machine` on the direct route
/// ([`Route::choose`]): answered by the cmux API and printed as the app prints them. `None` leaves
/// every other command, and every command on the app route, where it went before.
pub fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = crate::host::parse_globals(args).ok()?;
    let [cloud, verb, ..] = command_args.as_slice() else { return None };
    if cloud != "cloud"
        || !matches!(
            verb.as_str(),
            "list-machines" | "pause-machine" | "resume-machine" | "kill-machine"
        )
    {
        return None;
    }
    if command_args.iter().any(|word| word == "--help" || word == "-h") {
        return None;
    }
    if Route::choose(&global, |key| std::env::var(key).ok()) != Route::Direct {
        return None;
    }
    // Cloud v1 is off: Cloud is cloud-ts (2026-12-04).
    if super::CLOUD_V1_OFF && verb == "resume-machine" {
        eprintln!(
            "cmux cloud resume-machine is not available: Cloud chats start from the chat composer"
        );
        return Some(1);
    }
    let mut api = match Api::from_env(|key| std::env::var(key).ok()) {
        Ok(api) => api,
        Err(error) => return Some(crate::host::print_local_error(&error, global.output, 2)),
    };
    let mut inner = super::SelfRunner::new(&global);
    let ran = DirectRunner { inner: &mut inner, cloud: &mut api }.cmux(&command_args);
    Some(match super::step_result(&ran) {
        Ok(answer) => crate::host::print_local_success(&answer, global.output),
        Err(error) => crate::host::print_local_error(&error, global.output, 1),
    })
}

/// Runs `body` on the route [`Route::choose`] takes: the app's verbs, or the cmux API's.
pub(super) fn on_route(
    global: &GlobalArgs,
    runner: &mut dyn Runner,
    body: impl FnOnce(&mut dyn Runner) -> super::Outcome,
) -> super::Outcome {
    match Route::choose(global, |key| std::env::var(key).ok()) {
        Route::App => body(runner),
        Route::Direct => match Api::from_env(|key| std::env::var(key).ok()) {
            Ok(mut api) => body(&mut DirectRunner { inner: runner, cloud: &mut api }),
            Err(error) => super::Outcome::Failed { error, exit: 2 },
        },
    }
}

/// What a no-app Cloud chat's sign-in failure adds to the agent's own words: a `--cloud-token-file`
/// (`CMUX_CLOUD_ACCESS_TOKEN`) start has no Mac to send the person's model connection, so the
/// chat's Claude runs on the Cloud model route alone, which an account with no Claude gateway
/// does not have. `None` when the failure is not a sign-in one or a login was passed.
pub(super) fn no_login_hint(message: &str) -> Option<String> {
    let m = message.to_lowercase();
    if !(m.contains("not logged in") || m.contains("/login") || m.contains("signed_out")) {
        return None;
    }
    let set = |name: &str| std::env::var(name).is_ok_and(|v| !v.trim().is_empty());
    if !set("CMUX_CLOUD_ACCESS_TOKEN") || set("CLAUDE_CODE_OAUTH_TOKEN") || set("ANTHROPIC_API_KEY")
    {
        return None;
    }
    Some(
        "This chat started with a Cloud token and no cmux app, so no Claude login went with it: \
         the machine's Claude uses the Cloud model route, and this account has none. Export \
         CLAUDE_CODE_OAUTH_TOKEN (`claude setup-token`) or ANTHROPIC_API_KEY in this command's \
         environment (it goes to the chat's agent only, never to disk), or set up the team's model \
         gateway with `cmux inference setup`."
            .to_owned(),
    )
}

/// `message` with [`no_login_hint`] after it when it applies.
pub(super) fn with_login_hint(message: String) -> String {
    match no_login_hint(&message) {
        Some(hint) => format!("{message} {hint}"),
        None => message,
    }
}
