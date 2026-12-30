//! Host callbacks installed by `cmux-tui` for the binary-level CLI hooks needed
//! by `cloud_start_chat`, `chat_start`, `chat_cd`, `chat_send`, `last_chat`,
//! `vm_words`, `vm_ready`, and `vm_cleanup`, plus shared CLI arg types and
//! pure standalone helpers.

use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use serde_json::{Map, Value, json};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum OutputMode {
    #[default]
    Human,
    Json,
    JsonLines,
    Quiet,
}

#[derive(Clone, Debug, Default)]
pub struct GlobalArgs {
    pub socket: Option<PathBuf>,
    pub session: Option<String>,
    pub machine: Option<String>,
    pub app_socket: Option<PathBuf>,
    pub paired_daemon_socket: Option<PathBuf>,
    pub idempotency_key: Option<String>,
    pub all_sessions: bool,
    pub output: OutputMode,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UsageError(pub String);

impl UsageError {
    pub fn new(message: impl Into<String>) -> Self {
        Self(message.into())
    }
}

impl std::fmt::Display for UsageError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

/// Mirror of `cmux_tui::cli::agents::turn::Begin`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TurnBegin {
    New(Vec<String>),
    Send { session: String, text: String },
    Wait { session: String },
}

/// Mirror of `cmux_tui::cli::agents::turn::Outcome`.
#[derive(Clone, Debug, PartialEq)]
pub enum TurnOutcome {
    Done(Value),
    Failed { error: Value, exit: i32 },
}

/// Mirror of `cmux_tui::cli::agents::chat::ChatCommand::Read`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChatReadCommand {
    pub target: String,
    pub after: u64,
    pub limit: usize,
}

/// Mirror of `cmux_tui::cli::cloud_machine_auth::Route`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AuthRoute {
    App,
    Direct { team: Option<String> },
}

/// Mirror of `cmux_tui::cli::cloud_client_session::ExecAnswer`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExecAnswer {
    pub exit_code: i64,
    pub stdout: String,
    pub stderr: String,
}

/// Mirror of `cmux_tui::cli::start_stages::Marks`.
#[derive(Debug, Clone)]
pub struct StartMarks {
    began: Instant,
    at: Map<String, Value>,
}

impl StartMarks {
    pub fn new(began: Instant) -> Self {
        Self { began, at: Map::new() }
    }

    pub fn began(&self) -> Instant {
        self.began
    }

    pub fn at_map(&self) -> &Map<String, Value> {
        &self.at
    }

    pub fn mark(&mut self, name: &str, now: Instant) {
        self.set(name, now.saturating_duration_since(self.began));
    }

    pub fn set(&mut self, name: &str, since: Duration) {
        let ms = u64::try_from(since.as_millis()).unwrap_or(u64::MAX);
        self.at.entry(name.to_owned()).or_insert_with(|| json!(ms));
    }

    pub fn get(&self, name: &str) -> Option<u64> {
        self.at.get(name).and_then(Value::as_u64)
    }

    pub fn finish(mut self, now: Instant) -> Value {
        let ms = u64::try_from(now.saturating_duration_since(self.began).as_millis())
            .unwrap_or(u64::MAX);
        self.at.insert("total".into(), json!(ms));
        Value::Object(self.at)
    }
}

/// Mirror of `cmux_tui::cli::chat_start::Route` for the `auto_place` hook.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AutoPlaceRoute {
    Here,
    CloudNew,
    CloudTarget(String),
    Peer(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StartedChat {
    pub id: String,
}

pub(crate) trait BlockOnErased {
    fn block_on_erased<F: Future>(&self, future: F) -> F::Output;
}

impl BlockOnErased for tokio::runtime::Runtime {
    fn block_on_erased<F: Future>(&self, future: F) -> F::Output {
        self.block_on(future)
    }
}

pub const TURN_DEFAULT_TIMEOUT: Duration = Duration::from_secs(900);
pub const TURN_MAX_TIMEOUT: Duration = Duration::from_secs(4 * 60 * 60);
pub const ACCESS_TOKEN_ENV: &str = "CMUX_CLOUD_ACCESS_TOKEN";
pub const API_TOKEN_ENV: &str = "CMUX_TOKEN";
pub const MACHINES_METHOD: &str = "machine.list";
pub const APP_READ_TIMEOUT: Duration = Duration::from_secs(5);
pub const DAEMON_TAB_KEY: &str = "daemon_tab";

pub const CREDENTIAL_ENV: &[&str] = &[
    "CMUX_JOIN",
    "CMUX_CLOUD_ACCESS_TOKEN",
    "CMUX_ACCESS_TOKEN",
    "CMUX_API_TOKEN",
    "CMUX_TOKEN",
    "CMUX_VM_API_KEY",
    "CMUX_MACHINE_PROVIDER_TOKEN",
    "CMUX_AUTH_CREDENTIALS_FILE",
    "CMUX_RELAY_TICKET_KEY",
];

pub const TAKES_VALUE: &[&str] =
    &["--socket", "-S", "--session", "--machine", "--app-socket", "--idempotency-key"];

pub const START_CHAT_USAGE: &str = "\
usage: cmux cloud start-chat [--prompt TEXT] [--agent AGENT] [--model MODEL]
                             [--effort EFFORT] [--mode MODE]
                             [--cwd DIR | --from-folder PATH [--allow-large] | --no-folder
                              | --repo OWNER/NAME[@REF] [--ref REF]]
                             [--environment ENV]
                             [--account ACCOUNT] [--connection CONNECTION]
                             [--provider PROVIDER]
                             [--size SIZE | --snapshot ID] [--team TEAM]
                             [--name VM | --target vm:VM_ID]
                             [--chat-name NAME [--force]]
                             [--wait] [--timeout SECONDS] [--make-room]
                             [--no-focus] [--json]

Starts an agent chat on a Cloud machine and sends it a prompt, in one step.
The chat opens as a tab in the machine's workspace in the cmux app.
The machine's agents reach models through the Cloud service's model route;
no login is copied from this Mac (`cmux cloud machine-auth --machine ID` checks it).
This is `cmux chat --on vm:ID|NAME|new` (`cmux chat --help`), by its
older name; both run the same start.
";

pub type ParseGlobalsFn =
    fn(&[String]) -> Result<(GlobalArgs, Vec<String>), (UsageError, OutputMode)>;

/// Callbacks provided by the enclosing `cmux-tui` library before CLI dispatch.
#[derive(Clone, Copy)]
#[allow(clippy::type_complexity)]
pub struct HostHooks {
    pub start_chat_usage: &'static str,
    pub parse_globals: ParseGlobalsFn,
    pub print_local_error: fn(&Value, OutputMode, i32) -> i32,
    pub print_local_success: fn(&Value, OutputMode) -> i32,
    pub sanitize_remote_text: fn(&str) -> String,
    pub sanitize_remote_cell: fn(&str) -> String,
    pub app_failure: fn(&str, &str, OutputMode, i32) -> i32,
    pub app_socket_path: fn(&GlobalArgs) -> Result<PathBuf, String>,
    pub app_caller_absolute: fn(&str) -> Option<String>,
    pub app_request: fn(
        &GlobalArgs,
        &str,
        Value,
        Option<Duration>,
        Option<Instant>,
    ) -> Result<Result<Value, Value>, Value>,
    pub app_connect_ok: fn(&GlobalArgs) -> bool,
    pub app_action_help_append: fn(&str, &str) -> Option<String>,
    pub wire_resolve_socket_with_origin: fn(&GlobalArgs) -> Result<(PathBuf, bool), String>,
    pub wire_resolve_socket_with_env:
        fn(&GlobalArgs, &dyn Fn(&str) -> Option<String>) -> Result<(PathBuf, bool), String>,
    pub default_socket_path: fn(&str) -> Option<PathBuf>,
    pub restore_default_termination_signals: fn() -> std::io::Result<()>,
    pub reap_own_children: fn(),
    pub fault_drill_run_if_requested: fn(&GlobalArgs, &[String]) -> Option<i32>,
    pub state_push_wait: fn(&GlobalArgs, &str, Option<&str>, Duration) -> Option<String>,
    pub start_stages_print_table: fn(bool, &Value),
    pub start_stages_traced:
        fn(crate::cloud_start_chat::Outcome) -> crate::cloud_start_chat::Outcome,
    pub start_stages_claim_to_bound: fn(&Value) -> Option<Value>,
    pub start_stages_chat: fn(&Value, &StartMarks, &Value, Option<u64>) -> StartMarks,
    pub link_split_mark: fn() -> Option<u64>,
    pub link_split_since: fn(Option<u64>, &str) -> Option<(Option<u64>, Value)>,
    pub account_limit_explain: fn(&mut Value, &str, &str),
    pub account_limit_explain_outcome:
        fn(crate::cloud_start_chat::Outcome, &str) -> crate::cloud_start_chat::Outcome,
    pub acpmux_validate_session_name: fn(&str) -> Result<(), String>,
    pub acpmux_valid_role: fn(&str) -> bool,
    pub acpmux_transient_cause: fn(&str) -> Option<&'static str>,
    pub acpmux_retry_after_ms: fn(&str) -> Option<u64>,
    pub acpmux_transcript_stop_and_reply: fn(&[Value]) -> (Option<String>, Option<String>),
    pub acpmux_auto_cloud_on: fn() -> bool,
    pub auto_place_route: fn(&GlobalArgs, &crate::chat_start::Start) -> AutoPlaceRoute,
    pub auto_place_agent_vm_for_cloud: fn(&Value) -> Option<crate::cloud_start_chat::Machine>,
    pub agents_run_if_requested: fn(&[String]) -> Option<i32>,
    pub agents_chat_page_of_events: fn(&str, &[Value], u64, usize, bool) -> Value,
    pub agents_chat_peers: fn(&GlobalArgs) -> Result<Value, String>,
    pub agents_chat_parse_read: fn(&[&str]) -> Result<Option<ChatReadCommand>, UsageError>,
    pub agents_chat_control_checked_attachments: fn(&[String]) -> Result<Vec<PathBuf>, Value>,
    pub agents_chat_control_parse_new: fn(&[&str]) -> Result<(), UsageError>,
    pub agents_turn_run: fn(&GlobalArgs, &TurnBegin, Duration) -> TurnOutcome,
    pub agents_turn_report: fn(&TurnOutcome, OutputMode) -> i32,
    pub mcp_agent_app: fn(&GlobalArgs, &str, Value, Duration) -> Result<Value, Value>,
    pub hybrid_read_plan_answer: fn() -> Option<Value>,
    pub auth_token_request: fn(Option<&str>) -> Map<String, Value>,
    pub auth_token_line: fn(&Value) -> Option<String>,
    pub machine_join_device_credential: fn(Option<PathBuf>, bool) -> Result<Option<String>, String>,
    pub joined_machine_rows: fn(Option<&str>, Option<String>) -> Option<Result<Vec<Value>, String>>,
    pub joined_machine_credential: fn(Option<PathBuf>, bool) -> Result<Option<String>, String>,
    pub link_live_stop_chat: fn(&str) -> Result<bool, String>,
    pub feature_hybrid_attach_enabled: fn(&dyn Fn(&str) -> Option<String>) -> bool,
    pub feature_hybrid_chat_start_flag: fn(&dyn Fn(&str) -> Option<String>) -> Option<bool>,
    pub cloud_journey_launch_credential_program: fn(&str, &str, &str, &str, Option<&str>) -> String,
    pub cloud_journey_start_size_from_env: fn() -> (i64, i64, i64),
    pub cloud_machines_unread_why: fn(&Value) -> Option<String>,
    pub cloud_machines_app_found: fn() -> bool,
    pub cloud_client_session_exec: fn(
        &tokio::runtime::Runtime,
        &reqwest::Client,
        &cmux_cloud_api::session::Session,
        &str,
        u64,
    ) -> Result<ExecAnswer, String>,
    pub cloud_client_session_exec_route: fn(
        &tokio::runtime::Runtime,
        &reqwest::Client,
        &cmux_cloud_client::machine::Scope,
        &str,
        &cmux_cloud_client::machine::Machine,
        &str,
        u64,
    ) -> Result<ExecAnswer, String>,
    pub command_resolve_alias: fn(&str) -> &str,
    pub vm_machine_verbs_contains: fn(&str) -> bool,
    pub vm_runs_cloud_verb: fn(&str) -> bool,
    pub vm_app_present: fn(bool, bool, &dyn Fn() -> bool, fn() -> bool) -> bool,
    pub vm_split_raw: fn(&[String]) -> Option<(GlobalArgs, bool, Vec<String>)>,
    pub vm_without_json: fn(Vec<String>) -> (Vec<String>, bool),
    pub vm_has_own_credential: fn(&dyn Fn(&str) -> Option<String>) -> bool,
    pub vm_pin_cleanup: fn(&mut GlobalArgs) -> Result<bool, i32>,
    pub vm_api_call: fn(&[String]) -> Result<crate::cloud_start_chat::Ran, String>,
    #[cfg(unix)]
    pub app_connect_command: fn(&GlobalArgs) -> Result<std::os::unix::net::UnixStream, Value>,
    #[cfg(unix)]
    pub app_connect_path: fn(&Path) -> Result<std::os::unix::net::UnixStream, String>,
    #[cfg(unix)]
    pub app_request_stream_by: fn(
        &mut std::os::unix::net::UnixStream,
        &str,
        Value,
        Option<Duration>,
        Option<Instant>,
    ) -> Result<Result<Value, Value>, String>,
    pub agents_chat_app_acpmux: fn(&GlobalArgs) -> Option<PathBuf>,
    pub agents_chat_last_started: fn() -> Option<StartedChat>,
    pub agents_chat_acp_harnesses: fn(Option<&Path>, Duration) -> Result<Value, String>,
    pub agents_chat_acp_wait_until:
        fn(&str, &[&str], Duration, Option<&Path>) -> Result<Value, String>,
    pub agents_chat_acp_follow_updates:
        fn(&str, Option<&Path>, Instant, &mut dyn FnMut(&Value) -> bool) -> Result<(), String>,
    pub agents_chat_acp_set_tags: fn(&str, &Value, u64, Option<&Path>) -> Result<Value, String>,
    pub vm_api_not_found_exit: i32,
}

static HOOKS: OnceLock<HostHooks> = OnceLock::new();

pub fn install_host(hooks: HostHooks) {
    let _ = HOOKS.set(hooks);
}

pub(crate) fn start_chat_usage() -> &'static str {
    hooks().map(|h| h.start_chat_usage).unwrap_or(START_CHAT_USAGE)
}

fn hooks() -> Option<&'static HostHooks> {
    HOOKS.get()
}

pub(crate) fn parse_globals(
    args: &[String],
) -> Result<(GlobalArgs, Vec<String>), (UsageError, OutputMode)> {
    if let Some(h) = hooks() {
        return (h.parse_globals)(args);
    }
    standalone_parse_globals(args)
}

fn standalone_parse_globals(
    args: &[String],
) -> Result<(GlobalArgs, Vec<String>), (UsageError, OutputMode)> {
    let mut global = GlobalArgs::default();
    let mut command = Vec::new();
    let mut index = 0;
    let mut after_separator = false;
    while let Some(value) = args.get(index) {
        if after_separator {
            command.push(value.clone());
            index += 1;
            continue;
        }
        if value == "--" {
            after_separator = true;
            command.push(value.clone());
            index += 1;
            continue;
        }
        let command_owns_session = command.get(..2).is_some_and(|w| w == ["cloud", "repo"]);
        match value.as_str() {
            "--json" => {
                global.output = OutputMode::Json;
                index += 1;
            }
            "--jsonl" => {
                global.output = OutputMode::JsonLines;
                index += 1;
            }
            "--quiet" => {
                global.output = OutputMode::Quiet;
                index += 1;
            }
            "--all-sessions" => {
                global.all_sessions = true;
                index += 1;
            }
            "--socket" | "-S" => {
                let next = args.get(index + 1).ok_or_else(|| {
                    (UsageError::new(format!("missing value for {value}")), global.output)
                })?;
                global.socket = Some(PathBuf::from(next));
                index += 2;
            }
            "--session" if !command_owns_session => {
                let next = args.get(index + 1).ok_or_else(|| {
                    (UsageError::new("missing value for --session"), global.output)
                })?;
                global.session = Some(next.clone());
                index += 2;
            }
            "--machine" => {
                let next = args.get(index + 1).ok_or_else(|| {
                    (UsageError::new("missing value for --machine"), global.output)
                })?;
                global.machine = Some(next.clone());
                index += 2;
            }
            "--app-socket" => {
                let next = args.get(index + 1).ok_or_else(|| {
                    (UsageError::new("missing value for --app-socket"), global.output)
                })?;
                global.app_socket = Some(PathBuf::from(next));
                index += 2;
            }
            "--idempotency-key" => {
                let next = args.get(index + 1).ok_or_else(|| {
                    (UsageError::new("missing value for --idempotency-key"), global.output)
                })?;
                global.idempotency_key = Some(next.clone());
                index += 2;
            }
            _ if value.starts_with("--socket=") => {
                if let Some(rest) = value.strip_prefix("--socket=") {
                    global.socket = Some(PathBuf::from(rest));
                }
                index += 1;
            }
            _ if !command_owns_session && value.starts_with("--session=") => {
                if let Some(rest) = value.strip_prefix("--session=") {
                    global.session = Some(rest.to_owned());
                }
                index += 1;
            }
            _ if value.starts_with("--machine=") => {
                if let Some(rest) = value.strip_prefix("--machine=") {
                    global.machine = Some(rest.to_owned());
                }
                index += 1;
            }
            _ if value.starts_with("--app-socket=") => {
                if let Some(rest) = value.strip_prefix("--app-socket=") {
                    global.app_socket = Some(PathBuf::from(rest));
                }
                index += 1;
            }
            _ if value.starts_with("--idempotency-key=") => {
                if let Some(rest) = value.strip_prefix("--idempotency-key=") {
                    global.idempotency_key = Some(rest.to_owned());
                }
                index += 1;
            }
            _ => {
                command.push(value.clone());
                index += 1;
            }
        }
    }
    Ok((global, command))
}

#[path = "host_agents.rs"]
mod agents_ops;
#[path = "host_app.rs"]
mod app_ops;
#[path = "host_cloud.rs"]
mod cloud_ops;

pub(crate) use agents_ops::*;
pub(crate) use app_ops::*;
pub(crate) use cloud_ops::*;
