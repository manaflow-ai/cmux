//! Host callbacks installed by `cmux-tui` for the binary-level CLI hooks needed
//! by `ext`, `customize`, `community`, `theme_file`, `theme_scheme`, `wallpaper`,
//! `pack`, and `agent_config`, plus shared CLI arg types and pure helpers.

use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use cmux_tui_platform::platform::transport;
use serde_json::{Value, json};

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
    /// The cmux app's control socket, for the scopes the app owns.
    pub app_socket: Option<PathBuf>,
    /// A GUI chat's daemon socket, read from its selected app and pinned for this call.
    pub paired_daemon_socket: Option<PathBuf>,
    /// `--idempotency-key`: the key a failed mutation printed, reused so a
    /// retry cannot apply the change twice.
    pub idempotency_key: Option<String>,
    /// `--all-sessions`: a list runs on every local session (cli/federation.rs).
    pub all_sessions: bool,
    pub output: OutputMode,
}

/// Callback that parses global CLI flags (`cli::parse_globals` / `cli::parse_action_globals`).
pub type ParseGlobalsFn = fn(&[String]) -> Result<(GlobalArgs, Vec<String>), (String, OutputMode)>;

/// Callback that connects a local daemon control stream for `global`.
pub type ConnectDaemonFn = fn(&GlobalArgs) -> Result<Box<dyn transport::Stream>, String>;

/// Callbacks provided by the enclosing `cmux-tui` library before CLI dispatch.
#[derive(Clone, Copy)]
pub struct HostHooks {
    pub parse_globals: ParseGlobalsFn,
    pub parse_action_globals: ParseGlobalsFn,
    pub scope_usage_failure: fn(OutputMode, &str, &str, &str) -> i32,
    pub print_local_error: fn(&Value, OutputMode, i32) -> i32,
    pub print_local_success: fn(&Value, OutputMode) -> i32,
    pub cli_run: fn(&[String], &str) -> i32,
    pub connect_daemon: ConnectDaemonFn,
    pub reload_app_configuration: fn(&GlobalArgs) -> Result<(), String>,
    pub restart_routed_daemon: fn() -> String,
    pub wait_for_shutdown_signal: fn(),
    pub restore_default_termination_signals: fn() -> std::io::Result<()>,
    pub containing_app_bundle: fn(&Path) -> Option<PathBuf>,
    pub short_form_word: fn(&str) -> bool,
    pub wallpaper_settings_edit: fn(&GlobalArgs, Value, u64) -> Result<(), Value>,
    pub wallpaper_settings_snapshot: fn(&GlobalArgs) -> Result<Value, ()>,
    pub wallpaper_app_debug_themes: fn(&GlobalArgs) -> Option<Value>,
    pub ext_remix_fetch: fn(&Path, &str, &str) -> Result<String, String>,
    pub ext_source_fetch_origin: fn(&Path, &str) -> Result<(), String>,
}

static HOOKS: OnceLock<HostHooks> = OnceLock::new();

/// Installs the host callbacks. A second call is a no-op (keeps the first value).
pub fn install_host(hooks: HostHooks) {
    let _ = HOOKS.set(hooks);
}

fn hooks() -> Option<&'static HostHooks> {
    HOOKS.get()
}

/// The release version carried by this workspace package.
pub fn release_version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

/// Parses global options (`--socket`, `--session`, `--machine`, `--app-socket`,
/// `--idempotency-key`, `--all-sessions`, `--json`, `--jsonl`, `--quiet`) before
/// or alongside command words.
pub(crate) fn parse_globals(
    args: &[String],
) -> Result<(GlobalArgs, Vec<String>), (String, OutputMode)> {
    if let Some(h) = hooks() {
        return (h.parse_globals)(args);
    }
    standalone_scan_globals(args, false)
}

/// Like [`parse_globals`], keeping `--machine` for the command once a command word
/// has been seen.
pub(crate) fn parse_action_globals(
    args: &[String],
) -> Result<(GlobalArgs, Vec<String>), (String, OutputMode)> {
    if let Some(h) = hooks() {
        return (h.parse_action_globals)(args);
    }
    standalone_scan_globals(args, true)
}

fn standalone_scan_globals(
    args: &[String],
    command_owns_machine: bool,
) -> Result<(GlobalArgs, Vec<String>), (String, OutputMode)> {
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
        if command_owns_machine
            && !command.is_empty()
            && (value == "--machine" || value.starts_with("--machine="))
        {
            command.push(value.clone());
            if value == "--machine"
                && let Some(next) = args.get(index + 1)
            {
                command.push(next.clone());
                index += 1;
            }
            index += 1;
            continue;
        }
        if let Some((flag, inline_value)) = value.split_once('=')
            && matches!(
                flag,
                "--socket" | "--session" | "--machine" | "--app-socket" | "--idempotency-key"
            )
        {
            if inline_value.is_empty() {
                return Err((format!("{flag} needs a value"), global.output));
            }
            match flag {
                "--socket" => global.socket = Some(PathBuf::from(inline_value)),
                "--session" => global.session = Some(inline_value.to_owned()),
                "--machine" => global.machine = Some(inline_value.to_owned()),
                "--app-socket" => global.app_socket = Some(PathBuf::from(inline_value)),
                "--idempotency-key" => global.idempotency_key = Some(inline_value.to_owned()),
                _ => {}
            }
            index += 1;
            continue;
        }
        match value.as_str() {
            "--socket" | "--session" | "--machine" | "--app-socket" | "--idempotency-key" => {
                let Some(next) = args.get(index + 1) else {
                    return Err((format!("{value} needs a value"), global.output));
                };
                match value.as_str() {
                    "--socket" => global.socket = Some(PathBuf::from(next)),
                    "--session" => global.session = Some(next.clone()),
                    "--machine" => global.machine = Some(next.clone()),
                    "--app-socket" => global.app_socket = Some(PathBuf::from(next)),
                    "--idempotency-key" => global.idempotency_key = Some(next.clone()),
                    _ => {}
                }
                index += 2;
            }
            "--all-sessions" => {
                global.all_sessions = true;
                index += 1;
            }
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
            _ => {
                command.push(value.clone());
                index += 1;
            }
        }
    }
    Ok((global, command))
}

pub(crate) fn scope_usage_failure(output: OutputMode, scope: &str, what: &str, usage: &str) -> i32 {
    if let Some(h) = hooks() {
        return (h.scope_usage_failure)(output, scope, what, usage);
    }
    let message = format!("{what}; run `cmux {scope} --help` for its usage");
    match output {
        OutputMode::Json | OutputMode::JsonLines => print_local_error(
            &json!({
                "code": "usage.invalid",
                "message": message,
                "details": {"usage": usage.trim_end()},
                "retryable": false,
            }),
            output,
            2,
        ),
        OutputMode::Human | OutputMode::Quiet => {
            eprintln!("error: {message}");
            2
        }
    }
}

pub(crate) fn print_local_error(error: &Value, output: OutputMode, exit_code: i32) -> i32 {
    if let Some(h) = hooks() {
        return (h.print_local_error)(error, output, exit_code);
    }
    match output {
        OutputMode::Json | OutputMode::JsonLines => {
            eprintln!("{}", json!({ "ok": false, "error": error }));
        }
        OutputMode::Human | OutputMode::Quiet => {
            let msg = error.get("message").and_then(Value::as_str).unwrap_or("command failed");
            eprintln!("error: {msg}");
        }
    }
    exit_code
}

pub(crate) fn print_local_success(value: &Value, output: OutputMode) -> i32 {
    if let Some(h) = hooks() {
        return (h.print_local_success)(value, output);
    }
    match output {
        OutputMode::Quiet => {}
        OutputMode::Json | OutputMode::JsonLines => {
            println!("{value}");
        }
        OutputMode::Human => {
            println!("{value}");
        }
    }
    0
}

pub(crate) fn cli_run(args: &[String], stdin: &str) -> i32 {
    match hooks() {
        Some(h) => (h.cli_run)(args, stdin),
        None => 1,
    }
}

pub(crate) fn connect_daemon(global: &GlobalArgs) -> Result<Box<dyn transport::Stream>, String> {
    if let Some(h) = hooks() {
        return (h.connect_daemon)(global);
    }
    let Some(socket) = global.socket.as_deref() else {
        return Err("no cmux daemon socket configured".to_owned());
    };
    transport::connect(socket)
        .map_err(|error| format!("cannot connect to {}: {error}", socket.display()))
}

pub(crate) fn reload_app_configuration(global: &GlobalArgs) -> Result<(), String> {
    match hooks() {
        Some(h) => (h.reload_app_configuration)(global),
        None => Err("app configuration reload hook is not installed".to_owned()),
    }
}

pub(crate) fn restart_routed_daemon() -> String {
    match hooks() {
        Some(h) => (h.restart_routed_daemon)(),
        None => "cmux server restart".to_owned(),
    }
}

pub(crate) fn wait_for_shutdown_signal() {
    if let Some(h) = hooks() {
        (h.wait_for_shutdown_signal)();
    }
}

#[cfg(unix)]
pub(crate) fn restore_default_termination_signals() -> std::io::Result<()> {
    match hooks() {
        Some(h) => (h.restore_default_termination_signals)(),
        None => Ok(()),
    }
}

pub(crate) fn containing_app_bundle(exe: &Path) -> Option<PathBuf> {
    hooks().and_then(|h| (h.containing_app_bundle)(exe))
}

fn standalone_builtin_first_word(word: &str) -> bool {
    static FIRST: OnceLock<std::collections::HashSet<&str>> = OnceLock::new();
    FIRST
        .get_or_init(|| {
            let mut words: std::collections::HashSet<&str> = cmux_action_catalog::actions()
                .filter_map(|action| {
                    let cli = action.cli_name;
                    (!cli.is_empty()).then(|| cli.split(' ').next()).flatten()
                })
                .collect();
            words.extend(["share", "agent"]);
            words
        })
        .contains(word)
}

pub(crate) fn short_form_word(word: &str) -> bool {
    if let Some(h) = hooks() {
        return (h.short_form_word)(word);
    }
    !word.starts_with('-')
        && !cmux_app_manifest::is_reserved_cli_name(word)
        && !standalone_builtin_first_word(word)
}

/// Installs the `ring` crypto provider for rustls (idempotent).
#[allow(deprecated)]
pub(crate) fn install_rustls_provider() {
    let _ = rustls::crypto::ring::default_provider().install_default();
}

pub(crate) fn wallpaper_settings_edit(
    global: &GlobalArgs,
    edits: Value,
    revision: u64,
) -> Result<(), Value> {
    match hooks() {
        Some(h) => (h.wallpaper_settings_edit)(global, edits, revision),
        None => Err(json!({
            "code": "settings.unavailable",
            "message": "wallpaper settings hook is not installed",
        })),
    }
}

pub(crate) fn wallpaper_settings_snapshot(global: &GlobalArgs) -> Result<Value, ()> {
    match hooks() {
        Some(h) => (h.wallpaper_settings_snapshot)(global),
        None => Err(()),
    }
}

pub(crate) fn wallpaper_app_debug_themes(global: &GlobalArgs) -> Option<Value> {
    hooks().and_then(|h| (h.wallpaper_app_debug_themes)(global))
}

pub(crate) fn ext_remix_fetch(work: &Path, url: &str, rev: &str) -> Option<Result<String, String>> {
    hooks().map(|h| (h.ext_remix_fetch)(work, url, rev))
}

pub(crate) fn ext_source_fetch_origin(clone: &Path, url: &str) -> Option<Result<(), String>> {
    hooks().map(|h| (h.ext_source_fetch_origin)(clone, url))
}

/// Serializes `global` back into CLI global flags for child invocations.
pub(crate) fn global_words(global: &GlobalArgs) -> Vec<String> {
    let mut words = Vec::new();
    let paths = [("--socket", &global.socket), ("--app-socket", &global.app_socket)];
    for (flag, value) in paths {
        if let Some(value) = value {
            words.extend([flag.to_owned(), value.to_string_lossy().into_owned()]);
        }
    }
    let texts = [
        ("--session", &global.session),
        ("--machine", &global.machine),
        ("--idempotency-key", &global.idempotency_key),
    ];
    for (flag, value) in texts {
        words.extend(value.iter().flat_map(|value| [flag.to_owned(), value.clone()]));
    }
    if global.all_sessions {
        words.push("--all-sessions".to_owned());
    }
    match global.output {
        OutputMode::Human => {}
        OutputMode::Json => words.push("--json".to_owned()),
        OutputMode::JsonLines => words.push("--jsonl".to_owned()),
        OutputMode::Quiet => words.push("--quiet".to_owned()),
    }
    words
}

/// Levenshtein edit distance between two strings (zero-index-panic implementation).
pub(crate) fn edit_distance(left: &str, right: &str) -> usize {
    let right = right.chars().collect::<Vec<_>>();
    let mut previous = (0..=right.len()).collect::<Vec<_>>();
    for (row, left_ch) in left.chars().enumerate() {
        let mut current = Vec::with_capacity(right.len() + 1);
        current.push(row + 1);
        for (column, right_ch) in right.iter().enumerate() {
            let ins = current.get(column).copied().unwrap_or(usize::MAX).saturating_add(1);
            let del = previous.get(column + 1).copied().unwrap_or(usize::MAX).saturating_add(1);
            let sub = previous
                .get(column)
                .copied()
                .unwrap_or(usize::MAX)
                .saturating_add(usize::from(left_ch != *right_ch));
            current.push(ins.min(del).min(sub));
        }
        previous = current;
    }
    previous.last().copied().unwrap_or(0)
}

/// Type-erased `tokio::runtime::Runtime::block_on` bridge so cold call sites
/// share a single monomorphized `block_on` entry point.
pub(crate) trait BlockOnErased {
    fn block_on_erased<F: Future>(&self, future: F) -> F::Output;
}

impl BlockOnErased for tokio::runtime::Runtime {
    #[inline]
    fn block_on_erased<F: Future>(&self, future: F) -> F::Output {
        self.block_on(future)
    }
}
