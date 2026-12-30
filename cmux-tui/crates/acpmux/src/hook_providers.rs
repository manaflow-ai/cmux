//! Hook providers: endpoints the person registers once per machine that answer Claude Code hook
//! events for every chat the daemon starts, served by the daemon on the chat's own control stream
//! (Leo, 2026-12-06: "why not put it into the product? share the servers").
//!
//! A person's guards used to reach each chat through the user's Claude settings, as command hooks
//! (a shell, then an interpreter, on every tool call of every chat) or as `"type": "http"` hooks to
//! a server of theirs. Either way each chat read them from a settings file at its start, so one
//! change to that file (a sync that wrote the command form back) multiplied process starts across
//! every chat on the machine at once.
//!
//! A provider speaks Claude Code's own http-hook contract, so an endpoint that already serves
//! `"type": "http"` hooks registers unchanged: the hook's input JSON is POSTed to `url`, and a 2xx
//! answer's JSON body is the hook's output (an empty body is no decision). It is registered with
//! `acpmux hooks provider add` and kept 0600 in `$ACPMUX_HOME/hook-providers/<name>.json`. At each
//! chat's start the daemon adds one `hookCallbackIds` entry per provider and event to Claude Code's
//! `initialize` ([`add_to_initialize`]); each callback is POSTed over the daemon's one pooled
//! client, with no process of the chat's ([`answer`]).
//!
//! Failure is the provider's to choose, as Claude Code's own http hooks behave today by default:
//! an endpoint that cannot be reached, answers late or answers non-2xx gives no decision
//! ([`OnError::Allow`]); a provider registered `--on-error deny` blocks the call instead, and its
//! entry carries `"onFailure": "block"` so a callback the daemon never answers (a daemon that
//! restarts mid-call) blocks too. Every answer comes by four fifths of the provider's timeout
//! ([`crate::claude_stdio`] `deadline`): Claude Code drops a tool call whose callback is late.
//!
//! The registry is read at each chat's start, so a change reaches new chats with no daemon
//! restart, and read again by name for a callback whose provider the chat does not hold (a chat
//! a new daemon adopted).

use cmux_tui_util::sort::SliceSortErased as _;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The prefix of a provider's callback id in Claude Code's `initialize`.
pub const CALLBACK_PREFIX: &str = "acpmux-provider:";
/// The folder of the registry under the daemon's home.
pub const DIR: &str = "hook-providers";
/// A provider's timeout when it names none, in seconds (Claude Code's http hook default).
pub const DEFAULT_TIMEOUT_S: u64 = 60;
/// The events a provider may serve: those Claude Code fires as callbacks on its control stream.
pub const EVENTS: &[&str] = &[
    "PreToolUse",
    "PostToolUse",
    "PostToolUseFailure",
    "UserPromptSubmit",
    "Stop",
    "SubagentStop",
    "Notification",
    "PreCompact",
];

/// What a provider's failure means for the call.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum OnError {
    /// No decision: the call goes on (Claude Code's http hook default).
    #[default]
    Allow,
    /// The call is blocked, with the failure as the reason.
    Deny,
}

/// One registered provider.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Provider {
    pub name: String,
    pub url: String,
    pub events: Vec<String>,
    /// Claude Code's matcher for tool events (a tool name regex); none matches every tool.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub matcher: Option<String>,
    #[serde(default = "default_timeout")]
    pub timeout_s: u64,
    #[serde(default)]
    pub on_error: OnError,
    /// Request headers; `${VAR}` in a value is the chat's env value of `VAR` when `VAR` is in
    /// `env`, else empty (Claude Code's `allowedEnvVars`).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub env: Vec<String>,
    /// The entries of Claude Code's user settings this provider replaces, left out of the
    /// settings of every Claude Code chat the daemon starts (`hook_owned_settings.rs`): a URL
    /// prefix (`http://…`) for `"type": "http"` entries, else a glob over a command entry.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub owns: Vec<String>,
}

fn default_timeout() -> u64 {
    DEFAULT_TIMEOUT_S
}

impl Provider {
    /// Why this provider cannot be registered, if it cannot.
    pub fn invalid(&self) -> Option<String> {
        if self.name.is_empty()
            || !self.name.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        {
            return Some(format!("name {:?}: letters, digits, - and _ only", self.name));
        }
        if !(self.url.starts_with("http://") || self.url.starts_with("https://")) {
            return Some(format!("url {:?}: http:// or https:// only", self.url));
        }
        if self.events.is_empty() {
            return Some("no events: name at least one with --events".into());
        }
        if let Some(e) = self.events.iter().find(|e| !EVENTS.contains(&e.as_str())) {
            return Some(format!("event {e:?}: one of {}", EVENTS.join(", ")));
        }
        if self.timeout_s == 0 || self.timeout_s > 600 {
            return Some(format!("timeout {} s: 1 to 600", self.timeout_s));
        }
        if self.owns.iter().any(|o| o.trim().is_empty()) {
            return Some("--owns: an empty pattern".into());
        }
        if let Some(m) = &self.matcher
            && regex::Regex::new(m).is_err()
        {
            return Some(format!("matcher {m:?} is not a regex"));
        }
        None
    }

    /// This provider's callback id.
    pub fn callback_id(&self) -> String {
        format!("{CALLBACK_PREFIX}{}", self.name)
    }

    /// The headers of one request, `${VAR}` expanded from `env` for the allowed names only.
    pub fn request_headers(&self, env: &BTreeMap<String, String>) -> Vec<(String, String)> {
        self.headers.iter().map(|(k, v)| (k.clone(), expand(v, &self.env, env))).collect()
    }

    /// The output that blocks the call for `event`, with `reason`.
    pub fn denial(event: &str, reason: &str) -> Value {
        if event == "PreToolUse" {
            json!({"hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": reason,
            }})
        } else {
            json!({"decision": "block", "reason": reason})
        }
    }
}

/// `${NAME}` in `text`, for names in `allowed`, from `env`; any other `${...}` is empty, as in
/// Claude Code's http hook headers.
fn expand(text: &str, allowed: &[String], env: &BTreeMap<String, String>) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some((before, after)) = rest.split_once("${") {
        out.push_str(before);
        match after.split_once('}') {
            Some((name, tail)) => {
                if allowed.iter().any(|a| a == name)
                    && let Some(v) = env.get(name)
                {
                    out.push_str(v);
                }
                rest = tail;
            }
            None => {
                out.push_str("${");
                out.push_str(after);
                rest = "";
            }
        }
    }
    out.push_str(rest);
    out
}

/// The registry folder under `home` (the daemon's `$ACPMUX_HOME`).
pub fn dir(home: &Path) -> PathBuf {
    home.join(DIR)
}

/// Every provider registered under `home`, by name. An unreadable entry is skipped with a warning:
/// one bad file never costs the others.
pub fn load(home: &Path) -> Vec<Provider> {
    let Ok(entries) = std::fs::read_dir(dir(home)) else { return Vec::new() };
    let mut out: Vec<Provider> = entries
        .filter_map(Result::ok)
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "json"))
        .filter_map(|p| match read(&p) {
            Ok(provider) => Some(provider),
            Err(error) => {
                tracing::warn!(path = %p.display(), %error, "hook provider skipped");
                None
            }
        })
        .collect();
    out.sort_by_erased(|a, b| a.name.cmp(&b.name));
    out
}

fn read(path: &Path) -> Result<Provider, String> {
    let text = std::fs::read_to_string(path).map_err(|e| e.to_string())?;
    let provider: Provider = serde_json::from_str(&text).map_err(|e| e.to_string())?;
    match provider.invalid() {
        Some(why) => Err(why),
        None => Ok(provider),
    }
}

/// The provider `name` under `home`, read now.
pub fn find(home: &Path, name: &str) -> Option<Provider> {
    read(&dir(home).join(format!("{name}.json"))).ok().filter(|p| p.name == name)
}

/// Registers `provider` under `home` (0600), replacing one of the same name.
pub fn save(home: &Path, provider: &Provider) -> Result<PathBuf, String> {
    if let Some(why) = provider.invalid() {
        return Err(why);
    }
    let dir = dir(home);
    crate::home_fs::create_dir_all(&dir, 0o777).map_err(|e| format!("{}: {e}", dir.display()))?;
    let path = dir.join(format!("{}.json", provider.name));
    let text = serde_json::to_string_pretty(provider).map_err(|e| e.to_string())?;
    crate::agent_login::write_private(&path, text.as_bytes())
        .map_err(|e| format!("{}: {e}", path.display()))?;
    Ok(path)
}

/// Removes provider `name` under `home`; whether there was one.
pub fn remove(home: &Path, name: &str) -> Result<bool, String> {
    let path = dir(home).join(format!("{name}.json"));
    match crate::home_fs::remove_file(&path) {
        Ok(()) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(format!("{}: {e}", path.display())),
    }
}

/// Every `owns` pattern of `providers`: the user-settings hook entries they replace.
pub fn owned_patterns(providers: &[Provider]) -> Vec<String> {
    providers.iter().flat_map(|p| p.owns.iter().cloned()).collect()
}

/// Adds one callback entry per provider and event to Claude Code's `initialize` `request`.
pub fn add_to_initialize(request: &mut Value, providers: &[Provider]) {
    let Some(request) = request.as_object_mut() else {
        return;
    };
    for provider in providers {
        for event in &provider.events {
            let mut entry = serde_json::Map::new();
            entry.insert("hookCallbackIds".into(), json!([provider.callback_id()]));
            entry.insert("timeout".into(), json!(provider.timeout_s));
            if let Some(m) = &provider.matcher {
                entry.insert("matcher".into(), json!(m));
            }
            if provider.on_error == OnError::Deny {
                entry.insert("onFailure".into(), json!("block"));
            }
            let hooks = request.entry("hooks").or_insert_with(|| json!({}));
            if !hooks.is_object() {
                *hooks = json!({});
            }
            let Some(hooks) = hooks.as_object_mut() else {
                continue;
            };
            let list = hooks.entry(event.as_str()).or_insert_with(|| json!([]));
            match list.as_array_mut() {
                Some(list) => list.push(Value::Object(entry)),
                None => *list = json!([entry]),
            }
        }
    }
}

/// The daemon's one client for every provider: keep-alive connections, through the egress gate
/// (docs/privacy.md, Egress gate). A provider's host is the person's own (usually loopback):
/// [`post`] names it to the gate before it sends. Err only where reqwest has no TLS backend.
fn client() -> Result<&'static reqwest::Client, String> {
    static CLIENT: OnceLock<Result<reqwest::Client, String>> = OnceLock::new();
    CLIENT
        .get_or_init(|| {
            cmux_egress::client_builder("acpmux::hook_providers")
                .pool_idle_timeout(Duration::from_secs(90))
                .pool_max_idle_per_host(32)
                .build()
                .map_err(|e| e.to_string())
        })
        .as_ref()
        .map_err(Clone::clone)
}

/// What one request to a provider came to, before [`OnError`] decides a failure.
#[derive(Debug, Clone, PartialEq)]
pub enum Reply {
    /// A 2xx answer: its JSON output (`{}` for an empty body).
    Output(Value),
    /// No usable answer, and why.
    Failed(String),
}

/// POSTs `input` to `provider` with the chat's `env` for its headers, bounded by `bound`.
pub async fn post(
    provider: &Provider,
    input: &Value,
    env: &BTreeMap<String, String>,
    bound: Duration,
) -> Reply {
    let client = match client() {
        Ok(c) => c,
        Err(e) => return Reply::Failed(format!("no HTTP client: {e}")),
    };
    // The provider's URL is one the person registered: its host passes the gate.
    cmux_egress::allow_named(&provider.url);
    let mut request = client.post(&provider.url).timeout(bound).json(input);
    for (k, v) in provider.request_headers(env) {
        request = request.header(k, v);
    }
    let response = match request.send().await {
        Ok(r) => r,
        Err(e) if e.is_timeout() => {
            return Reply::Failed(format!("no answer within {} ms", bound.as_millis()));
        }
        Err(e) => return Reply::Failed(format!("unreachable: {e}")),
    };
    let status = response.status();
    if !status.is_success() {
        return Reply::Failed(format!("answered {status}"));
    }
    match response.bytes().await {
        Ok(body) if body.iter().all(u8::is_ascii_whitespace) => Reply::Output(json!({})),
        Ok(body) => match serde_json::from_slice::<Value>(&body) {
            Ok(v) if v.is_object() => Reply::Output(v),
            _ => Reply::Failed("answered with a body that is not a JSON object".into()),
        },
        Err(e) => Reply::Failed(format!("body cut off: {e}")),
    }
}

/// The hook output for `input` from `provider`: its answer, or its failure as [`OnError`] says.
pub async fn answer(
    provider: &Provider,
    input: &Value,
    env: &BTreeMap<String, String>,
    bound: Duration,
) -> Value {
    let started = std::time::Instant::now();
    match post(provider, input, env, bound).await {
        Reply::Output(v) => {
            crate::gauges::hook_providers().answered(started.elapsed());
            v
        }
        Reply::Failed(why) => {
            crate::gauges::hook_providers().missed();
            tracing::warn!(provider = %provider.name, %why, "hook provider failed");
            match provider.on_error {
                OnError::Allow => json!({}),
                OnError::Deny => {
                    let event = input.get("hook_event_name").and_then(Value::as_str).unwrap_or("");
                    Provider::denial(
                        event,
                        &format!(
                            "hook provider {} {why}; it is registered to block on failure \
                             (`acpmux hooks provider check {}`)",
                            provider.name, provider.name
                        ),
                    )
                }
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hook_providers_tests.rs"]
mod tests;
