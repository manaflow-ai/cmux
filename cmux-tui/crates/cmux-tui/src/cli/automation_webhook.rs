//! `cmux automation create NAME --webhook --on cloud --from MACHINE --repo OWNER/REPO --prompt TEXT`
//! (cmuxterm-hq docs/rfd/0001-webhooks.md, section 5): a GitHub repository webhook that starts an
//! agent on a fork of one of the person's machines.
//!
//! As the signed-in person (`CMUX_CLOUD_ACCESS_TOKEN`, else a token the app mints), against the
//! cmux platform, in order:
//!
//! 1. `POST /v1/machines/{from}/fork` with a `clientKey` derived from the automation, so a
//!    retried create reaches the same fork;
//! 2. `POST /v1/workspaces/auto-<slug>/machine/import` binds a workspace to that fork (a
//!    trigger's target must be a workspace bound to its machine, cmux-platform
//!    src/server/triggers/Access.ts); a retry with generation 0 replays the finished import;
//! 3. `POST /v1/triggers` registers a repository webhook (no `installation`) that starts a
//!    session on the fork for each delivery.
//!
//! No `x-cmux-team` header: the fork, the binding and the trigger all live in the person's
//! personal team, where the trigger's access check reads the binding.
//!
//! It prints the trigger id, the fork, the URL to paste into GitHub and the secret, which the
//! platform shows only once. `--target cloud --webhook` (a Chief job) is unchanged.

use std::time::Duration;

use cmux_cloud_client::types;
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use super::{Args, Failure, Out, Outcome, OutputMode, messages, parse_duration, usage};
use crate::cli::{GlobalArgs, Platform, PlatformCallError as CallError};

pub(super) const TRIGGERS_PATH: &str = "/v1/triggers";
/// A fork is a snapshot and its restore, which can take a minute or more.
const TIMEOUT: Duration = Duration::from_secs(180);
const DEFAULT_COOLDOWN_SECONDS: u64 = 600;
const MAX_COOLDOWN_SECONDS: u64 = 86_400;
const DEFAULT_MAX_RUNS: u64 = 24;
const MAX_RUNS: u64 = 1_000;
const SLUG_MAX: usize = 48;
const CLIENT_KEY_PREFIX: &str = "auto-webhook-";

const VALUED: &[&str] = &[
    "on", "from", "repo", "prompt", "cwd", "harness", "events", "cooldown", "max-runs", "platform",
    "match", "source",
    // Refused below with a reason: a Cloud webhook runs its prompt, on its own schedule.
    "if", "watch", "every", "command", "daily", "weekdays", "weekly", "at", "in", "cron", "when",
    "debounce",
];
const FLAGS: &[&str] = &["webhook", "yes", "hourly", "manual"];
const PROMPT_ONLY_VALUED: &[&str] = &[
    "if", "watch", "every", "command", "daily", "weekdays", "weekly", "at", "in", "cron", "when",
    "debounce",
];
const PROMPT_ONLY_FLAGS: &[&str] = &["hourly", "manual"];

/// The stored trigger kinds, and RFD 5.2's class names for them.
const EVENTS: &[(&str, &str)] = &[
    ("ci_failure", "github.workflow_run.failed"),
    ("pr_opened", "github.pull_request.opened"),
    ("pr_review_comment", "github.pull_request.review_comment"),
    ("pr_comment", "github.pull_request.comment"),
];

/// `create|new|add … --on …`: this module's create, before `--target` is read.
pub(super) fn wants(args: &[String]) -> bool {
    let Some((verb, rest)) = args.split_first() else { return false };
    matches!(verb.as_str(), "create" | "new" | "add")
        && rest.iter().any(|arg| arg == "--on" || arg.starts_with("--on="))
}

/// A checked create: everything the three requests need.
#[derive(Debug, PartialEq)]
pub(super) struct Plan {
    pub name: String,
    pub slug: String,
    pub from: String,
    pub repository: String,
    pub prompt: String,
    pub cwd: String,
    pub harness: String,
    /// `github` (a repository webhook) or `webhook` (any sender that signs with the secret).
    pub source: &'static str,
    /// GitHub's stored kinds, or a `webhook` source's own event names.
    pub events: Vec<String>,
    pub cooldown_seconds: u64,
    pub max_runs: u64,
    pub platform: Option<String>,
    /// `--match` conditions, as the platform's trigger takes them; every one must hold.
    pub conditions: Vec<Value>,
}

impl Plan {
    /// The workspace bound to the fork.
    fn workspace(&self) -> String {
        format!("auto-{}", self.slug)
    }

    /// The name prefix of the chat each delivery starts.
    fn session(&self) -> String {
        format!("auto-{}", self.slug)
    }

    /// The same for the same automation (its name, repository and source machine), so a retried
    /// create reaches the same fork and the same import.
    fn client_key(&self) -> String {
        let mut hasher = Sha256::new();
        hasher.update(self.name.as_bytes());
        hasher.update(b"\n");
        let mut lower_buf = [0u8; 64];
        for chunk in self.repository.as_bytes().chunks(lower_buf.len()) {
            for (dst, &src) in lower_buf.iter_mut().zip(chunk) {
                *dst = src.to_ascii_lowercase();
            }
            if let Some(slice) = lower_buf.get(..chunk.len()) {
                hasher.update(slice);
            }
        }
        hasher.update(b"\n");
        hasher.update(self.from.as_bytes());
        let digest = hasher.finalize();
        let mut out = String::with_capacity(CLIENT_KEY_PREFIX.len() + 32);
        out.push_str(CLIENT_KEY_PREFIX);
        crate::text_encode::push_hex_lower(&mut out, digest.get(..16).unwrap_or(digest.as_slice()));
        out
    }
}

/// The words after `create`, checked before any request.
fn plan(args: &[String]) -> Result<Plan, Failure> {
    let a = Args::parse(args, VALUED, FLAGS)?;
    let m = messages();
    if let Some(flag) = PROMPT_ONLY_VALUED
        .iter()
        .find(|f| a.value(f).is_some())
        .or_else(|| PROMPT_ONLY_FLAGS.iter().find(|f| a.flag(f)))
    {
        return usage(m.webhook_prompt_only.replace("{flag}", flag));
    }
    match a.value("on") {
        Some("cloud") => {}
        Some(other) => return usage(m.webhook_bad_on.replace("{value}", other)),
        None => return usage(m.webhook_missing.replace("{flag}", "on")),
    }
    if !a.flag("webhook") {
        return usage(m.webhook_needs_webhook);
    }
    let name = a.one_word("NAME")?.to_string();
    let required = |flag: &str| -> Result<String, Failure> {
        match a.value(flag) {
            Some(v) if flag != "prompt" || !v.trim().is_empty() => Ok(v.to_string()),
            _ => usage(m.webhook_missing.replace("{flag}", flag)),
        }
    };
    let repository = required("repo")?;
    let from = required("from")?;
    let prompt = required("prompt")?;
    if !valid_repo(&repository) {
        return usage(m.webhook_bad_repo.replace("{value}", &repository));
    }
    if !valid_machine(&from) {
        return usage(m.webhook_bad_machine.replace("{value}", &from));
    }
    let slug = slug(&name);
    if slug.is_empty() {
        return usage(m.webhook_bad_name.replace("{value}", &name));
    }
    let harness = a.value("harness").unwrap_or("claude");
    if !matches!(harness, "claude" | "codex") {
        return usage(m.webhook_bad_harness.replace("{value}", harness));
    }
    let source = match a.value("source") {
        None | Some("github") => "github",
        Some("webhook") => "webhook",
        Some(other) => return usage(m.webhook_bad_source.replace("{value}", other)),
    };
    let events = match (source, a.value("events")) {
        ("webhook", Some(list)) => parse_hook_events(list)?,
        ("webhook", None) => vec!["webhook".to_string()],
        (_, Some(list)) => parse_events(list)?.into_iter().map(str::to_string).collect(),
        (_, None) => vec!["ci_failure".to_string()],
    };
    let cwd = match a.value("cwd") {
        Some(cwd) if cwd.starts_with('/') && cwd.len() <= 4096 => cwd.to_string(),
        Some(cwd) => return usage(m.webhook_bad_cwd.replace("{value}", cwd)),
        None => format!("/root/{}", repository.split('/').nth(1).unwrap_or_default()),
    };
    let cooldown_seconds = match a.value("cooldown") {
        Some(text) => {
            let seconds = parse_duration(text)?;
            if seconds > MAX_COOLDOWN_SECONDS {
                return usage(m.webhook_bad_cooldown.replace("{value}", text));
            }
            seconds
        }
        None => DEFAULT_COOLDOWN_SECONDS,
    };
    let max_runs = match a.value("max-runs") {
        Some(text) => match text.trim().parse::<u64>() {
            Ok(n) if n <= MAX_RUNS => n,
            _ => return usage(m.bad_max_runs.replace("{value}", text)),
        },
        None => DEFAULT_MAX_RUNS,
    };
    let conditions = a
        .values_of("match")
        .into_iter()
        .map(|text| parse_match(text, source == "webhook"))
        .collect::<Result<Vec<_>, _>>()?;
    if conditions.len() > MAX_CONDITIONS {
        return usage(
            m.webhook_bad_match.replace("{value}", &format!("{} conditions", conditions.len())),
        );
    }
    // RFD 5.5: the fork carries everything on the source machine; the person says so first.
    if !a.flag("yes") {
        return usage(m.webhook_consent_needed.replace("{consent}", &consent_line(&from)));
    }
    Ok(Plan {
        name,
        slug,
        from,
        repository,
        prompt,
        cwd,
        harness: harness.to_string(),
        source,
        events,
        cooldown_seconds,
        max_runs,
        platform: a.value("platform").map(str::to_string),
        conditions,
    })
}

/// What a GitHub trigger's condition may read (cmux-platform src/server/triggers/Conditions.ts).
const MATCH_FACTS: &[&str] = &[
    "branch",
    "base",
    "workflow",
    "conclusion",
    "event",
    "actor",
    "author_association",
    "labels",
    "draft",
    "pull_request",
];
const MAX_CONDITIONS: usize = 16;
const MAX_MATCH_LIST: usize = 32;
const MAX_MATCH_TEXT: usize = 256;

/// A `--source webhook` condition's path into the JSON body: up to 8 dotted segments of letters,
/// digits, `_` and `-` (`level`, `data.service`, `alerts.0.status`), as the platform takes it.
fn hook_path_ok(path: &str) -> bool {
    let segments: Vec<&str> = path.split('.').collect();
    segments.len() <= 8
        && segments.iter().all(|s| {
            !s.is_empty()
                && s.len() <= 64
                && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        })
}

/// `--match` in the local webhook's form, with the platform's operators: `branch=main`,
/// `branch=main,release` (any of them), `actor!=dependabot`, `workflow^=ci` (starts with),
/// `labels~=agent` (contains), `pull_request>=100`, `draft?` (set) and `!draft` (unset).
/// A `--source webhook` trigger reads its body by dotted path instead (`data.level=error`).
fn parse_match(text: &str, hook: bool) -> Result<Value, Failure> {
    let bad = || {
        let m = messages();
        usage(
            if hook { m.webhook_bad_hook_match } else { m.webhook_bad_match }
                .replace("{value}", text),
        )
    };
    let text_ok =
        |v: &str| !v.is_empty() && v.len() <= MAX_MATCH_TEXT && !v.chars().any(char::is_control);
    let fact = |path: &str| if hook { hook_path_ok(path) } else { MATCH_FACTS.contains(&path) };
    let trimmed = text.trim();
    if let Some(path) = trimmed.strip_prefix('!').filter(|p| fact(p)) {
        return Ok(json!({"path": path, "op": "missing"}));
    }
    if let Some(path) = trimmed.strip_suffix('?').filter(|p| fact(p)) {
        return Ok(json!({"path": path, "op": "exists"}));
    }
    let in_path =
        |c: char| c.is_ascii_alphanumeric() || c == '_' || (hook && (c == '.' || c == '-'));
    let end = trimmed.find(|c: char| !in_path(c)).unwrap_or(trimmed.len());
    let (path, rest) = trimmed.split_at(end);
    if !fact(path) {
        return bad();
    }
    const OPS: &[(&str, &str)] = &[
        ("!=", "not_equals"),
        ("^=", "prefix"),
        ("~=", "contains"),
        (">=", "gte"),
        ("<=", "lte"),
        ("=", "equals"),
        (">", "gt"),
        ("<", "lt"),
    ];
    let Some((op, value)) =
        OPS.iter().find_map(|&(sign, op)| rest.strip_prefix(sign).map(|value| (op, value.trim())))
    else {
        return bad();
    };
    match op {
        "gt" | "gte" | "lt" | "lte" => match value.parse::<i64>() {
            Ok(n) => Ok(json!({"path": path, "op": op, "value": n})),
            Err(_) => bad(),
        },
        "equals" | "not_equals" if value.contains(',') => {
            let list: Vec<&str> = value.split(',').map(str::trim).collect();
            if list.len() > MAX_MATCH_LIST || !list.iter().all(|v| text_ok(v)) {
                return bad();
            }
            let op = if op == "equals" { "in" } else { "not_in" };
            Ok(json!({"path": path, "op": op, "value": list}))
        }
        _ if text_ok(value) => Ok(json!({"path": path, "op": op, "value": value})),
        _ => bad(),
    }
}

/// `OWNER/REPO`, as the platform's trigger schema takes it.
fn valid_repo(repo: &str) -> bool {
    let part = |s: &str| {
        !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
    };
    matches!(repo.split_once('/'), Some((owner, name)) if part(owner) && part(name))
}

/// A machine id that is safe in a path: letters, digits, `_` and `-`.
fn valid_machine(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 256
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// `--events a,b`: each a stored kind or its RFD class name, repeats dropped, in order.
fn parse_events(list: &str) -> Result<Vec<&'static str>, Failure> {
    let mut out: Vec<&'static str> = Vec::new();
    for word in list.split(',').map(str::trim).filter(|w| !w.is_empty()) {
        let Some(&(kind, _)) = EVENTS.iter().find(|&&(kind, class)| kind == word || class == word)
        else {
            return usage(messages().webhook_bad_event.replace("{value}", word));
        };
        if !out.contains(&kind) {
            out.push(kind);
        }
    }
    if out.is_empty() {
        return usage(messages().webhook_bad_event.replace("{value}", list));
    }
    Ok(out)
}

/// A `--source webhook` event name, as the platform takes it.
pub(super) fn hook_event_ok(name: &str) -> bool {
    let bytes = name.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= 64
        && bytes.first().is_some_and(u8::is_ascii_alphanumeric)
        && bytes.iter().all(|b| b.is_ascii_alphanumeric() || b"_.:-".contains(b))
}

/// `--events a,b` for `--source webhook`: the sender's own names (the body's `event`), at most 32.
fn parse_hook_events(list: &str) -> Result<Vec<String>, Failure> {
    let mut out: Vec<String> = Vec::new();
    for word in list.split(',').map(str::trim).filter(|w| !w.is_empty()) {
        if !hook_event_ok(word) {
            return usage(messages().webhook_bad_hook_event.replace("{value}", word));
        }
        if !out.iter().any(|w| w == word) {
            out.push(word.to_string());
        }
    }
    if out.is_empty() || out.len() > 32 {
        return usage(messages().webhook_bad_hook_event.replace("{value}", list));
    }
    Ok(out)
}

/// Lowercase letters and digits, other runs turned into one `-`, at most [`SLUG_MAX`].
fn slug(name: &str) -> String {
    let mut out = String::new();
    for c in name.chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c.to_ascii_lowercase());
        } else if !out.is_empty() && !out.ends_with('-') {
            out.push('-');
        }
    }
    out.truncate(SLUG_MAX);
    while out.ends_with('-') {
        out.pop();
    }
    out
}

/// What a run on a fork of `from` can see (RFD 5.5).
fn consent_line(from: &str) -> String {
    messages().webhook_consent.replace("{machine}", from)
}

/// The GitHub webhook settings that send `events`.
fn github_events(events: &[String]) -> Vec<&'static str> {
    let mut out = Vec::new();
    for kind in events {
        let names: &[&'static str] = match kind.as_str() {
            "ci_failure" => &["Workflow runs"],
            "pr_opened" => &["Pull requests"],
            "pr_review_comment" => &["Pull request reviews", "Pull request review comments"],
            "pr_comment" => &["Issue comments"],
            _ => &[],
        };
        for name in names {
            if !out.contains(name) {
                out.push(*name);
            }
        }
    }
    out
}

/// Adopts the fork for the workspace: generation 0 for a workspace with no machine yet (a retry
/// replays the finished import).
fn bind(platform: &Platform, plan: &Plan, fork: &str) -> Result<String, CallError> {
    let workspace = typed(plan.workspace())?;
    let body: types::WorkspaceMachinesImportBody = typed(
        json!({"carrierMachine": fork, "expectedGeneration": 0, "clientKey": plan.client_key()}),
    )?;
    let bound = platform
        .send(|client| async move { client.workspace_machines_import(&workspace, &body).await })?;
    Ok(bound.machine_id.to_string())
}

/// A copy of the source machine: its id. The key makes a retried create reach the same one.
fn fork(platform: &Platform, plan: &Plan) -> Result<String, CallError> {
    let from = typed(&plan.from)?;
    let body: types::MachinesForkBody = typed(json!({"clientKey": plan.client_key()}))?;
    let fork = platform.send(|client| async move { client.machines_fork(&from, &body).await })?;
    Ok(fork.id.to_string())
}

/// `value` as the platform's own type for it.
fn typed<T: serde::de::DeserializeOwned>(value: impl serde::Serialize) -> Result<T, CallError> {
    serde_json::to_value(value)
        .and_then(serde_json::from_value)
        .map_err(|e| CallError::Unreachable(format!("the platform takes no such value: {e}")))
}

fn trigger_body(plan: &Plan, fork: &str) -> Value {
    let mut body = json!({
        "repository": plan.repository,
        "prompt": plan.prompt,
        "events": plan.events,
        "target": {
            "machine": fork,
            "workspace": plan.workspace(),
            "session": plan.session(),
            "cwd": plan.cwd,
            "harness": plan.harness,
            "policy": "start_session",
        },
        "guardrails": {"cooldownSeconds": plan.cooldown_seconds, "maxRunsPerDay": plan.max_runs},
    });
    if let Some(fields) = body.as_object_mut() {
        if plan.source == "webhook" {
            fields.insert("source".into(), json!("webhook"));
        }
        if !plan.conditions.is_empty() {
            fields.insert("conditions".into(), Value::Array(plan.conditions.clone()));
        }
    }
    body
}

struct Registered {
    machine: String,
    trigger: String,
    secret: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Step {
    Fork,
    Bind,
    Trigger,
    Remove,
}

impl Step {
    fn code(self) -> &'static str {
        match self {
            Step::Fork => "fork",
            Step::Bind => "bind",
            Step::Trigger => "trigger",
            Step::Remove => "remove",
        }
    }

    fn words(self) -> &'static str {
        let m = messages();
        match self {
            Step::Fork => m.webhook_step_fork,
            Step::Bind => m.webhook_step_bind,
            Step::Trigger => m.webhook_step_trigger,
            Step::Remove => m.webhook_step_remove,
        }
    }
}

enum Why {
    Call(CallError),
    /// The workspace is bound to this other machine.
    Bound(String),
}

/// Where a create stopped, and the fork when it was made.
struct Stopped {
    step: Step,
    machine: Option<String>,
    why: Why,
}

fn stopped(step: Step, machine: Option<&str>, why: Why) -> Box<Stopped> {
    Box::new(Stopped { step, machine: machine.map(str::to_owned), why })
}

fn text_at<'a>(v: &'a Value, path: &[&str]) -> Option<&'a str> {
    path.iter().try_fold(v, |v, key| v.get(key)).and_then(Value::as_str).filter(|s| !s.is_empty())
}

/// The three calls, in order; each is safe to repeat (the fork and the import by their key).
fn register(platform: &Platform, plan: &Plan) -> Result<Registered, Box<Stopped>> {
    let unreadable =
        |step, machine: Option<&str>| stopped(step, machine, Why::Call(CallError::Unreadable(200)));
    let machine = fork(platform, plan).map_err(|e| stopped(Step::Fork, None, Why::Call(e)))?;
    let bound = bind(platform, plan, &machine)
        .map_err(|e| stopped(Step::Bind, Some(&machine), Why::Call(e)))?;
    if bound != machine {
        return Err(stopped(Step::Bind, Some(&machine), Why::Bound(bound)));
    }
    let answer = platform
        .post(TRIGGERS_PATH, trigger_body(plan, &machine))
        .map_err(|e| stopped(Step::Trigger, Some(&machine), Why::Call(e)))?;
    let trigger = text_at(&answer, &["trigger", "id"]).or_else(|| text_at(&answer, &["id"]));
    let secret = text_at(&answer, &["secret"]);
    match (trigger, secret) {
        (Some(trigger), Some(secret)) => {
            Ok(Registered { machine, trigger: trigger.to_owned(), secret: secret.to_owned() })
        }
        _ => Err(unreadable(Step::Trigger, Some(&machine))),
    }
}

/// The answer: one object, printed whole by `--json`.
fn created(plan: &Plan, origin: &str, done: &Registered) -> Value {
    json!({
        "id": done.trigger,
        "name": plan.name,
        "machine": done.machine,
        "from": plan.from,
        "workspace": plan.workspace(),
        "session": plan.session(),
        "repository": plan.repository,
        "events": plan.events,
        "conditions": plan.conditions,
        "source": plan.source,
        "url": format!("{origin}{TRIGGERS_PATH}/{}/{}", done.trigger, if plan.source == "webhook" { "webhook" } else { "github" }),
        "content_type": "application/json",
        "github_events": if plan.source == "webhook" { Vec::new() } else { github_events(&plan.events) },
        "secret": done.secret,
        "secret_shown_once": true,
    })
}

fn field<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

fn human_lines(plan: &Plan, created: &Value) -> Vec<String> {
    let m = messages();
    let github = created
        .get("github_events")
        .and_then(Value::as_array)
        .map(|names| names.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", "))
        .unwrap_or_default();
    let id = field(created, "id");
    let mut lines = vec![
        m.webhook_created.replace("{name}", &plan.name).replace("{id}", id),
        m.webhook_machine
            .replace("{machine}", field(created, "machine"))
            .replace("{from}", &plan.from)
            .replace("{workspace}", field(created, "workspace")),
        consent_line(&plan.from),
        m.webhook_url.replace("{url}", field(created, "url")),
        m.webhook_content_type.to_string(),
    ];
    if plan.source == "webhook" {
        lines.push(m.webhook_hook_sign.to_string());
        lines.push(m.webhook_hook_fire.replace("{id}", id));
    } else {
        lines.push(m.webhook_github_events.replace("{events}", &github));
    }
    lines.push(m.webhook_secret.replace("{secret}", field(created, "secret")));
    lines.push(
        if plan.source == "webhook" { m.webhook_hook_secret_once } else { m.webhook_secret_once }
            .to_string(),
    );
    lines
}

/// `--quiet` still prints what cannot be read again.
fn quiet_lines(created: &Value) -> Vec<String> {
    let m = messages();
    vec![
        m.webhook_url.replace("{url}", field(created, "url")),
        m.webhook_secret.replace("{secret}", field(created, "secret")),
    ]
}

/// A failed call's error: its value, exit code (1 refused, 3 signed out or unreachable) and
/// whether it may have applied.
fn call_error(step: Step, error: &CallError) -> (Value, i32, bool) {
    let m = messages();
    let (code, message, exit, unknown) = match error {
        CallError::Status { status: 401, code, .. } => (
            "automation.signed_out",
            m.webhook_signed_out.replace("{reason}", format!("401 {code}").trim_end()),
            3,
            false,
        ),
        CallError::Status { status, code, facts } => (
            "automation.webhook.refused",
            m.webhook_refused.replace("{step}", step.words()).replace(
                "{status}",
                &format!(
                    "{}{}",
                    format!("{status} {code}").trim_end(),
                    crate::cli::platform_refusal_reason(code, facts.as_ref())
                ),
            ),
            1,
            false,
        ),
        CallError::Unreachable(reason) => (
            "automation.webhook.unreachable",
            m.webhook_unreachable.replace("{step}", step.words()).replace("{reason}", reason),
            3,
            true,
        ),
        CallError::Unreadable(status) => (
            "automation.webhook.unreadable",
            m.webhook_unreadable
                .replace("{step}", step.words())
                .replace("{status}", &status.to_string()),
            1,
            true,
        ),
    };
    let retryable = matches!(error, CallError::Unreachable(_));
    (
        json!({"code": code, "message": message, "details": {"step": step.code()}, "retryable": retryable}),
        exit,
        unknown,
    )
}

fn stopped_error(plan: &Plan, stop: &Stopped) -> (Value, i32, bool) {
    let (mut error, exit, unknown) = match &stop.why {
        Why::Call(e) => call_error(stop.step, e),
        Why::Bound(other) => (
            json!({
                "code": "automation.webhook.workspace_taken",
                "message": messages()
                    .webhook_workspace_taken
                    .replace("{workspace}", &plan.workspace())
                    .replace("{bound}", other)
                    .replace("{machine}", stop.machine.as_deref().unwrap_or("")),
                "details": {"step": stop.step.code(), "workspace": plan.workspace(), "bound": other},
                "retryable": false,
            }),
            1,
            false,
        ),
    };
    if let Some(machine) = &stop.machine
        && let Some(object) = error.as_object_mut()
    {
        let message = format!(
            "{}; {}",
            object.get("message").and_then(Value::as_str).unwrap_or(""),
            messages().webhook_rerun.replace("{machine}", machine)
        );
        object.insert("message".into(), json!(message));
        match object.get_mut("details").and_then(Value::as_object_mut) {
            Some(details) => {
                details.insert("machine".into(), json!(machine));
            }
            None => {
                object.insert("details".into(), json!({ "machine": machine }));
            }
        }
    }
    (error, exit, unknown)
}

fn signed_out(reason: &str) -> Value {
    json!({
        "code": "automation.signed_out",
        "message": messages().webhook_signed_out.replace("{reason}", reason),
        "details": {},
        "retryable": false,
    })
}

/// Why there is no signed-in platform.
enum Unconnected {
    /// `--platform` (or `CMUX_PLATFORM_URL`) is not an origin a credential may go to.
    Origin(String),
    SignedOut(String),
    Client,
}

/// The platform at `flag` (or `CMUX_PLATFORM_URL`), signed in as the person: with
/// `CMUX_CLOUD_ACCESS_TOKEN`, else a token the app mints (`auth.token`), as
/// `chat_start::joined::account_rows` does.
fn signed_in(global: &GlobalArgs, flag: Option<&str>) -> Result<(Platform, String), Unconnected> {
    let origin = crate::cli::platform_origin(flag, &|key: &str| std::env::var(key).ok())
        .map_err(Unconnected::Origin)?;
    let credential = match crate::cli::joined_machine_credential(None, false) {
        Ok(Some(credential)) => credential,
        Ok(None) => {
            crate::cli::chat_start::joined::app_token(global).map_err(Unconnected::SignedOut)?
        }
        Err(reason) => return Err(Unconnected::SignedOut(reason)),
    };
    let platform =
        Platform::new(origin.clone(), credential, TIMEOUT).map_err(|_| Unconnected::Client)?;
    Ok((platform, origin))
}

/// `create NAME --webhook --on cloud …` (the words after the verb).
pub(super) fn create(args: &[String], global: &GlobalArgs, out: &Out) -> Outcome {
    let plan = plan(args)?;
    let (platform, origin) = match connect(global, plan.platform.as_deref(), out) {
        Ok(found) => found,
        Err(done) => return done,
    };
    match register(&platform, &plan) {
        Ok(done) => {
            let v = created(&plan, &origin, &done);
            match out.mode {
                OutputMode::Json | OutputMode::JsonLines => out.value(&v),
                OutputMode::Quiet => quiet_lines(&v).iter().for_each(|l| println!("{l}")),
                OutputMode::Human => human_lines(&plan, &v).iter().for_each(|l| println!("{l}")),
            }
            Ok(0)
        }
        Err(stop) => {
            let (error, exit, unknown) = stopped_error(&plan, &stop);
            Ok(out.error(&error, exit, unknown))
        }
    }
}

/// [`signed_in`], a missing sign-in answered as exit 3 and a bad `--platform` as a usage error.
fn connect(
    global: &GlobalArgs,
    flag: Option<&str>,
    out: &Out,
) -> Result<(Platform, String), Outcome> {
    match signed_in(global, flag) {
        Ok(found) => Ok(found),
        Err(Unconnected::Origin(message)) => Err(usage(message)),
        Err(Unconnected::SignedOut(reason)) => Err(Ok(out.error(&signed_out(&reason), 3, false))),
        Err(Unconnected::Client) => Err(Ok(out.error(
            &json!({"code": "internal", "message": "the HTTP client could not start", "details": {}, "retryable": false}),
            1,
            false,
        ))),
    }
}

/// A trigger id: the platform's UUID shape, so it is safe in a path.
pub(super) fn trigger_id(word: &str) -> Result<&str, Failure> {
    let groups: Vec<&str> = word.split('-').collect();
    let shaped = groups.len() == 5
        && groups
            .iter()
            .zip([8, 4, 4, 4, 12])
            .all(|(group, len)| group.len() == len && group.bytes().all(|b| b.is_ascii_hexdigit()));
    if shaped { Ok(word) } else { usage(messages().webhook_bad_trigger.replace("{value}", word)) }
}

/// `automation webhook rm TRIGGER`: `DELETE /v1/triggers/{id}` (the fork stays; delete it with
/// `cmux cloud`).
pub(super) fn webhook(args: &[String], global: &GlobalArgs, out: &Out) -> Outcome {
    let Some((verb, rest)) = args.split_first() else {
        print!("{}", messages().webhook_usage);
        return Ok(0);
    };
    match verb.as_str() {
        "help" | "-h" | "--help" => {
            print!("{}", messages().webhook_usage);
            Ok(0)
        }
        "fire" => super::automation_webhook_fire::fire(rest, out),
        "rm" | "delete" | "remove" => {
            let a = Args::parse(rest, &["platform"], &[])?;
            let id = trigger_id(a.one_word("TRIGGER")?)?.to_owned();
            let (platform, _) = match connect(global, a.value("platform"), out) {
                Ok(found) => found,
                Err(done) => return done,
            };
            match platform.delete(&format!("{TRIGGERS_PATH}/{id}")) {
                Ok(answer) => {
                    let removed = answer.get("removed").and_then(Value::as_bool).unwrap_or(true);
                    match out.mode {
                        OutputMode::Json | OutputMode::JsonLines => {
                            out.value(&json!({"id": id, "removed": removed}));
                        }
                        OutputMode::Quiet => {}
                        OutputMode::Human => {
                            println!("{}", messages().webhook_removed.replace("{id}", &id));
                        }
                    }
                    Ok(0)
                }
                Err(e) => {
                    let (error, exit, unknown) = call_error(Step::Remove, &e);
                    Ok(out.error(&error, exit, unknown))
                }
            }
        }
        other => usage(messages().unknown_verb.replace("{verb}", other)),
    }
}

#[cfg(test)]
#[path = "automation_webhook_tests.rs"]
mod tests;
