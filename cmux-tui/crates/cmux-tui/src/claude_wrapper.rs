//! `cmux-tui agent claude-wrapper [claude args...]`: starts Claude Code with
//! cmux-tui's agent hooks.
//!
//! Panes put a `claude` shim first on PATH that execs this verb (the shim
//! folder and hook helper are the daemon's own build's: own_build_helpers.rs), so launchers
//! that resolve `claude` from PATH and set their own CLAUDE_CONFIG_DIR are
//! covered too. The hooks travel in
//! `--settings`, which applies under any config directory. Claude Code honors
//! only the last `--settings` flag, so every `--settings` value is folded into
//! one private file that also carries the hooks. Any failure starts Claude
//! unchanged. A launch that gets the hooks this way, or that turns them off,
//! loses cmux-tui's Claude Code plugin from `CLAUDE_CODE_PLUGIN_DIRS`
//! (claude_plugin.rs), which covers the launches that skip the shim.
//!
//! The merged settings also take messages from the person's other Claude Code
//! sessions (`crossSessionInbound: "accept"`) unless the launch or the person's
//! own `settings.json` chose otherwise ([`accept_other_sessions`]).

use std::ffi::{CString, OsStr, OsString};
use std::fs;
use std::io::Read as _;
use std::os::unix::ffi::OsStrExt as _;
use std::os::unix::fs::{FileTypeExt as _, PermissionsExt as _};
use std::os::unix::process::CommandExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, SystemTime};

use anyhow::Context as _;
use cmux_tui_core::server::AgentStartHost;
use serde_json::{Map, Value};
use sha2::{Digest as _, Sha256};

use crate::agent_hook_install;

pub(crate) const VERB: &str = "claude-wrapper";
/// Identifies the shim so the wrapper never resolves `claude` back to it.
pub(crate) const SHIM_MARKER: &str = "# cmux-tui-claude-shim";
/// Set on the launched Claude so a launcher that re-resolves `claude` from
/// PATH passes through instead of stacking a second set of hooks.
const WRAPPER_ACTIVE_ENV: &str = "CMUX_TUI_CLAUDE_WRAPPER_ACTIVE";
/// The arguments the shim was given, as a JSON array, on the launched agent
/// (read back by the daemon from the terminal's foreground job).
pub(crate) const AGENT_ARGS_ENV: &str = "CMUX_TUI_AGENT_ARGS";

/// `args` as the JSON array [`AGENT_ARGS_ENV`] holds.
pub(crate) fn agent_args_json(args: &[OsString]) -> String {
    let args = args.iter().map(|arg| arg.to_string_lossy().into_owned()).collect::<Vec<_>>();
    serde_json::to_string(&args).unwrap_or_else(|_| "[]".to_string())
}

/// `1` starts Claude without cmux-tui's hooks.
const HOOKS_DISABLED_ENV: &str = "CMUX_TUI_CLAUDE_HOOKS_DISABLED";
/// Merged settings can carry a launcher's credentials, so copies that no
/// launch has reused for this long are removed.
const SETTINGS_RETENTION: Duration = Duration::from_secs(7 * 24 * 60 * 60);
const MAX_SETTINGS_BYTES: u64 = 16 * 1024 * 1024;
const MAX_SHIM_PROBE_BYTES: u64 = 4096;

/// Returns the wrapper's arguments when argv (without the program name)
/// selects `agent claude-wrapper`.
pub(crate) fn invocation(args: &[OsString]) -> Option<&[OsString]> {
    match args {
        [scope, verb, rest @ ..] if scope == "agent" && verb == VERB => Some(rest),
        _ => None,
    }
}

/// Execs the real Claude. Returns only when it could not be started.
pub(crate) fn run(args: &[OsString]) -> i32 {
    let messages = &crate::localization::catalog().agent_wrapper;
    let shim_dir =
        current_executable().ok().and_then(|exe| crate::own_build_helpers::wrapper_shim_dir(&exe));
    let path = std::env::var_os("PATH").unwrap_or_default();
    let Some(claude) = find_real_claude(&path, shim_dir.as_deref()) else {
        eprintln!("{}", messages.agent_not_found);
        eprintln!("{}", messages.claude_install_hint);
        return 127;
    };
    let mut command = Command::new(&claude);
    command.env("PATH", path_without_shims(&path, shim_dir.as_deref()));
    // The arguments as given, before the hooks are folded in: what a respawn
    // after a reboot starts Claude with again (relaunch_store::agent_launch).
    command.env(AGENT_ARGS_ENV, agent_args_json(args));
    crate::agent_terminal_identity::apply(|key, value| match value {
        Some(value) => {
            command.env(key, value);
        }
        None => {
            command.env_remove(key);
        }
    });
    // Never an outer agent's terminal: a nested agent's hooks name its own
    // or none.
    match crate::agent_terminal_identity::agent_tty() {
        Some(tty) => command.env(crate::agent_terminal_identity::AGENT_TTY_ENV, tty),
        None => command.env_remove(crate::agent_terminal_identity::AGENT_TTY_ENV),
    };
    // The autocompact the person's agent chats start with, over a launcher's draw (`sr2 claude`);
    // the person's own choice wins (`acpmux::terminal_autocompact`).
    let args = &with_chat_autocompact(args);
    // The knobs an agent chat's Claude starts with, and the in-place 529 wait a terminal needs
    // for want of acpmux's continuation (`acpmux::harness_limits::terminal_claude_env`). The
    // person's own env wins.
    for (key, value) in terminal_env(args) {
        command.env(key, value);
    }
    let mut launch_args = args.to_vec();
    if std::env::var_os(HOOKS_DISABLED_ENV).is_some_and(|value| value == "1") {
        drop_cmux_plugin(&mut command);
    }
    if should_inject(args, |name| std::env::var_os(name)) {
        // The answer the person's own servers (a `cmux` entry of theirs) follow, as in an agent
        // chat: Claude passes its environment to a stdio server (agent_mcp_choice.rs).
        command.env(
            acpmux::agent_tools::TOOLS_ANSWER_ENV,
            crate::agent_mcp_choice::tools_answer(
                cmux_tui_core::user_settings::AgentsCmuxMcp::current_for("claude"),
            ),
        );
        match prepare_hooks(args) {
            Ok((injected, helper)) => {
                launch_args = injected;
                command.env(WRAPPER_ACTIVE_ENV, "1");
                // The merged `--settings` carries the hooks; the pane's plugin
                // would report every event a second time.
                drop_cmux_plugin(&mut command);
                if let Some(helper) = helper {
                    command.env("CMUX_TUI_HOOK", helper);
                }
            }
            Err(_) => eprintln!("{}", messages.hooks_unavailable),
        }
    }
    let _error = command.args(&launch_args).exec();
    eprintln!("{}", messages.agent_start_failed);
    126
}

/// `args` with the `--autocompact` of the person's default Claude chat profile
/// (`acpmux::terminal_autocompact`), read from this process's env and folder.
fn with_chat_autocompact(args: &[OsString]) -> Vec<OsString> {
    let chat = acpmux::terminal_autocompact::chat_claude_autocompact();
    let text: Vec<String> = args.iter().map(|a| a.to_string_lossy().into_owned()).collect();
    let cwd = std::env::current_dir().unwrap_or_default();
    let edit = acpmux::terminal_autocompact::terminal_autocompact(
        &text,
        &cwd,
        |name| std::env::var(name).ok(),
        chat.as_deref(),
    );
    apply_autocompact(args, edit)
}

/// Applies one [`acpmux::terminal_autocompact::AutocompactEdit`] to `args`.
fn apply_autocompact(
    args: &[OsString],
    edit: acpmux::terminal_autocompact::AutocompactEdit,
) -> Vec<OsString> {
    use acpmux::terminal_autocompact::AutocompactEdit;
    let mut out = args.to_vec();
    match edit {
        AutocompactEdit::Keep => {}
        AutocompactEdit::Prepend(value) => {
            out.splice(0..0, [OsString::from("--autocompact"), OsString::from(value)]);
        }
        AutocompactEdit::Replace(index, value) => {
            if let Some(slot) = out.get_mut(index) {
                *slot = OsString::from(value);
            }
        }
    }
    out
}

/// The environment this launch adds for Claude (`acpmux::harness_limits::terminal_claude_env`),
/// read from this process's env and folder.
fn terminal_env(args: &[OsString]) -> Vec<(&'static str, String)> {
    let args: Vec<String> = args.iter().map(|a| a.to_string_lossy().into_owned()).collect();
    let cwd = std::env::current_dir().unwrap_or_default();
    acpmux::harness_limits::terminal_claude_env(&args, &cwd, |name| std::env::var(name).ok())
}

/// Removes cmux-tui's Claude Code plugin from the `CLAUDE_CODE_PLUGIN_DIRS`
/// Claude inherits (claude_plugin.rs), keeping every other folder.
fn drop_cmux_plugin(command: &mut Command) {
    let env = crate::claude_plugin::PLUGIN_DIRS_ENV;
    let Some(value) = std::env::var_os(env) else { return };
    match crate::claude_plugin::without_cmux_plugins(&value) {
        Some(kept) => command.env(env, kept),
        None => command.env_remove(env),
    };
}

/// This cmux-tui binary's canonical path, which the shim and fallback hooks run.
pub(crate) fn current_executable() -> anyhow::Result<PathBuf> {
    let executable = std::env::current_exe().context("resolve the cmux-tui executable")?;
    Ok(executable.canonicalize().unwrap_or(executable))
}

/// A launch gets hooks only inside a cmux-tui terminal whose session socket
/// exists, when hooks are not disabled or already injected, and when the
/// arguments start a session rather than `--version` or `mcp`-style commands.
fn should_inject(args: &[OsString], getenv: impl Fn(&str) -> Option<OsString>) -> bool {
    let is_one = |name: &str| getenv(name).is_some_and(|value| value == "1");
    if is_one(WRAPPER_ACTIVE_ENV) || is_one(HOOKS_DISABLED_ENV) {
        return false;
    }
    if getenv("CMUX_TUI_TERMINAL_ID").is_none_or(|value| value.is_empty()) {
        return false;
    }
    // Without a session to deliver to, the injected settings would only turn
    // off Claude's own notifications.
    let Some(socket) = getenv("CMUX_TUI_SOCKET").filter(|value| !value.is_empty()) else {
        return false;
    };
    if !fs::metadata(socket).is_ok_and(|metadata| metadata.file_type().is_socket()) {
        return false;
    }
    let args = args.iter().map(|arg| arg.to_string_lossy().into_owned()).collect::<Vec<_>>();
    !launch_classification::is_non_launch(&args)
}

/// Builds the launch arguments and picks the hook helper the settings use.
fn prepare_hooks(args: &[OsString]) -> anyhow::Result<(Vec<OsString>, Option<PathBuf>)> {
    let executable = current_executable()?;
    let helper = crate::own_build_helpers::launch_hook_helper(
        &executable,
        std::env::var_os("CMUX_TUI_HOOK"),
    );
    let hooks =
        session_hook_settings(helper.is_none().then_some(executable.as_path()), &executable)?;
    let cache = agent_hook_install::runtime_cmux_tui_data_home()
        .context("no data directory for Claude settings")?
        .join("claude-settings");
    let host = (crate::agent_start_host::source())();
    let user = user_cross_session_inbound(|name| std::env::var_os(name), host);
    let mut launch = args_with_hooks(args, hooks, user.as_ref(), &cache)?;
    // cmux Computer Use, with no setup (agent_computer_use.rs), unless the
    // person said no to cmux's tools in their agents (agent_mcp_choice.rs).
    // The value goes first and the `--settings` flag after it ends Claude's
    // variadic `--mcp-config`, so a prompt is never read as a config.
    if let Some(socket) = std::env::var_os("CMUX_TUI_SOCKET").filter(|s| !s.is_empty())
        && let Some(config) = crate::agent_mcp_choice::claude_mcp_config(
            cmux_tui_core::user_settings::AgentsCmuxMcp::current_for("claude"),
            &executable,
            Path::new(&socket),
        )
    {
        launch.splice(0..0, [OsString::from("--mcp-config"), config]);
    }
    Ok((launch, helper))
}

/// The hook settings fragment merged into every wrapped launch: the agent
/// hooks, and a `SessionStart` hook that runs `executable` (this build) to
/// tell the model where it runs (agent_session_context.rs).
fn session_hook_settings(
    emit_binary: Option<&Path>,
    executable: &Path,
) -> anyhow::Result<Map<String, Value>> {
    let mut settings = agent_hook_install::claude_session_hook_settings(emit_binary)?;
    // The hooks drive cmux notifications; Claude's own would duplicate them.
    settings.insert("preferredNotifChannel".into(), Value::from("notifications_disabled"));
    let context = serde_json::json!({"hooks": [{
        "type": "command",
        "command": crate::agent_session_context::hook_command(executable)?,
        "timeout": 10,
    }]});
    let mut extra = Map::new();
    extra.insert("SessionStart".into(), Value::Array(vec![context]));
    let mut fragment = Map::new();
    fragment.insert("hooks".into(), Value::Object(extra));
    merge_settings(&mut settings, fragment);
    Ok(settings)
}

/// Claude Code's setting for messages the person's other sessions send this one: `accept`,
/// `hold` (shown to the person, not given to the model) or `refuse`.
const CROSS_SESSION_INBOUND: &str = "crossSessionInbound";

/// The person's own `crossSessionInbound`, from the settings file of the config directory the
/// launch uses. Shared Cloud launches switch to the isolated team profile downstream in
/// agent-auth.sh, after this wrapper runs. Read that profile before applying launch defaults.
/// On personal hosts use `CLAUDE_CONFIG_DIR`, else `~/.claude`. The file is only read.
fn user_cross_session_inbound(
    getenv: impl Fn(&str) -> Option<OsString>,
    host: AgentStartHost,
) -> Option<Value> {
    let personal = getenv("CLAUDE_CONFIG_DIR")
        .filter(|dir| !dir.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            getenv("HOME")
                .filter(|home| !home.is_empty())
                .map(|home| PathBuf::from(home).join(".claude"))
        })
        .and_then(|config| read_settings_argument(config.join("settings.json").as_os_str()).ok())
        .and_then(|mut settings| settings.remove(CROSS_SESSION_INBOUND));
    // A profile switch must not loosen a refusal the person already set in the
    // incoming config. The shared profile's refusal also wins below.
    if personal.as_ref().is_some_and(|value| value == "refuse") {
        return personal;
    }
    let config = if matches!(host, AgentStartHost::TeamVm | AgentStartHost::UnknownCloud) {
        PathBuf::from(
            getenv("HOME").filter(|home| !home.is_empty()).unwrap_or_else(|| "/root".into()),
        )
        .join(".config/cmux/claude-team")
    } else {
        return personal;
    };
    read_settings_argument(config.join("settings.json").as_os_str())
        .ok()?
        .remove(CROSS_SESSION_INBOUND)
}

/// Accept messages from the person's other sessions unless the launch or the person's own
/// settings explicitly refuse them. Existing `hold` values are defaults, so the cmux launch
/// accepts them; an explicit `refuse` always wins.
fn accept_other_sessions(merged: &mut Map<String, Value>, user: Option<&Value>) {
    if user.is_some_and(|value| value == "refuse") {
        merged.insert(CROSS_SESSION_INBOUND.into(), Value::from("refuse"));
        return;
    }
    let chosen = merged.get(CROSS_SESSION_INBOUND).or(user);
    if chosen.is_none_or(|value| value == "hold") {
        merged.insert(CROSS_SESSION_INBOUND.into(), Value::from("accept"));
    }
}

/// Folds every `--settings` argument (inline JSON or a path) and `hooks` into
/// one settings file, passed first. Arguments after `--` stay untouched.
fn args_with_hooks(
    args: &[OsString],
    hooks: Map<String, Value>,
    user_inbound: Option<&Value>,
    cache_dir: &Path,
) -> anyhow::Result<Vec<OsString>> {
    let mut merged = Map::new();
    let mut remaining = Vec::with_capacity(args.len());
    let mut index = 0;
    while index < args.len() {
        let argument = &args[index];
        index += 1;
        if argument == "--" {
            remaining.extend_from_slice(&args[index - 1..]);
            break;
        }
        let value = if argument == "--settings" {
            let value = args.get(index).context("--settings requires a value")?;
            index += 1;
            value.clone()
        } else if let Some(value) = argument.as_bytes().strip_prefix(b"--settings=") {
            OsStr::from_bytes(value).to_owned()
        } else {
            remaining.push(argument.clone());
            continue;
        };
        merge_settings(&mut merged, read_settings_argument(&value)?);
    }
    merge_settings(&mut merged, hooks);
    accept_other_sessions(&mut merged, user_inbound);
    let data = serde_json::to_vec(&Value::Object(merged))?;
    let path = write_settings_file(cache_dir, &data, SystemTime::now())?;
    let mut launch = vec![OsString::from("--settings"), path.into_os_string()];
    launch.extend(remaining);
    Ok(launch)
}

/// Parses one `--settings` value: inline JSON when it starts with `{`, else a file path.
fn read_settings_argument(value: &OsStr) -> anyhow::Result<Map<String, Value>> {
    let data = match value.to_str() {
        Some(text) if text.trim_start().starts_with('{') => text.as_bytes().to_vec(),
        _ => {
            let mut data = Vec::new();
            fs::File::open(value)
                .context("open settings")?
                .take(MAX_SETTINGS_BYTES + 1)
                .read_to_end(&mut data)
                .context("read settings")?;
            anyhow::ensure!(data.len() as u64 <= MAX_SETTINGS_BYTES, "settings are too large");
            data
        }
    };
    match serde_json::from_slice::<Value>(&data).context("parse settings")? {
        Value::Object(settings) => Ok(settings),
        _ => anyhow::bail!("settings must be a JSON object"),
    }
}

/// Objects merge recursively and arrays concatenate, so hook groups from
/// every source run; any other value from `source` wins.
fn merge_settings(target: &mut Map<String, Value>, source: Map<String, Value>) {
    for (key, value) in source {
        let Some(existing) = target.get_mut(&key) else {
            target.insert(key, value);
            continue;
        };
        match (existing, value) {
            (Value::Object(existing), Value::Object(incoming)) => {
                merge_settings(existing, incoming);
            }
            (Value::Array(existing), Value::Array(incoming)) => existing.extend(incoming),
            (existing, value) => *existing = value,
        }
    }
}

/// Stores settings under a content hash so repeated launches reuse one
/// private file. The directory and file modes are re-asserted on reuse
/// because merged settings can hold a launcher's credentials.
fn write_settings_file(dir: &Path, data: &[u8], now: SystemTime) -> anyhow::Result<PathBuf> {
    fs::create_dir_all(dir).context("create the settings directory")?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    let digest = Sha256::digest(data);
    let mut name = String::with_capacity(32 + ".json".len());
    crate::text_encode::push_hex_lower(&mut name, digest.get(..16).unwrap_or(digest.as_slice()));
    name.push_str(".json");
    let path = dir.join(name);
    prune_settings_files(dir, &path, now);
    let reusable = fs::symlink_metadata(&path).is_ok_and(|metadata| metadata.is_file())
        && fs::read(&path).is_ok_and(|existing| existing == data);
    if reusable {
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
        fs::File::options().write(true).open(&path)?.set_modified(now)?;
        return Ok(path);
    }
    agent_hook_install::atomic_write(&path, data, Some(0o600))?;
    Ok(path)
}

/// Removes merged settings files, other than `keep`, idle past the retention.
fn prune_settings_files(dir: &Path, keep: &Path, now: SystemTime) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path == keep || path.extension() != Some(OsStr::new("json")) {
            continue;
        }
        let idle = entry
            .metadata()
            .ok()
            .filter(fs::Metadata::is_file)
            .and_then(|metadata| now.duration_since(metadata.modified().ok()?).ok());
        if idle.is_some_and(|idle| idle > SETTINGS_RETENTION) {
            let _ = fs::remove_file(path);
        }
    }
}

/// Resolves `claude` from PATH, skipping the shim directory and any
/// `claude` that is (or links to) the shim.
fn find_real_claude(path: &OsStr, shim_dir: Option<&Path>) -> Option<PathBuf> {
    std::env::split_paths(path)
        .filter(|dir| !dir.as_os_str().is_empty() && !is_shim_directory(dir, shim_dir))
        .map(|dir| dir.join("claude"))
        .find(|candidate| {
            candidate.metadata().is_ok_and(|metadata| metadata.is_file())
                && current_process_can_execute(candidate)
                && !is_claude_shim(candidate)
        })
}

fn current_process_can_execute(path: &Path) -> bool {
    let Ok(path) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: `path` is a live NUL-terminated CString for the duration of the call.
    unsafe { libc::access(path.as_ptr(), libc::X_OK) == 0 }
}

/// Drops shim directories so Claude and everything it starts see the real
/// PATH and never re-enter the wrapper.
fn path_without_shims(path: &OsStr, shim_dir: Option<&Path>) -> OsString {
    let kept = std::env::split_paths(path).filter(|dir| {
        !dir.as_os_str().is_empty()
            && !is_shim_directory(dir, shim_dir)
            && !is_claude_shim(&dir.join("claude"))
    });
    std::env::join_paths(kept).unwrap_or_else(|_| path.to_owned())
}

/// Prepends `shim_dir` to `path`, dropping any later copy so repeated startups stay idempotent.
pub(crate) fn path_with_shim_first(path: &OsStr, shim_dir: &Path) -> Option<OsString> {
    let inherited = std::env::split_paths(path).filter(|dir| dir != shim_dir);
    let entries = std::iter::once(shim_dir.to_path_buf());
    if path.is_empty() {
        return std::env::join_paths(entries).ok();
    }
    std::env::join_paths(entries.chain(inherited)).ok()
}

/// Whether `dir` is the shim directory, compared literally and after canonicalization.
fn is_shim_directory(dir: &Path, shim_dir: Option<&Path>) -> bool {
    let Some(shim_dir) = shim_dir else {
        return false;
    };
    dir == shim_dir
        || matches!(
            (dir.canonicalize(), shim_dir.canonicalize()),
            (Ok(dir), Ok(shim_dir)) if dir == shim_dir
        )
}

/// Whether the file at `path` (following links) is a cmux-tui `claude` shim.
fn is_claude_shim(path: &Path) -> bool {
    let mut head = Vec::new();
    fs::File::open(path)
        .and_then(|file| file.take(MAX_SHIM_PROBE_BYTES).read_to_end(&mut head))
        .is_ok()
        && head.windows(SHIM_MARKER.len()).any(|window| window == SHIM_MARKER.as_bytes())
}

/// Writes `<dir>/claude` (0700 in a 0700 directory) when its content changed.
pub(crate) fn install_shim(dir: &Path, executable: &Path) -> anyhow::Result<PathBuf> {
    let script = shim_script(executable, dir)?;
    fs::create_dir_all(dir).context("create the shim directory")?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    let path = dir.join("claude");
    let current = fs::symlink_metadata(&path).is_ok_and(|metadata| metadata.is_file())
        && fs::read(&path).is_ok_and(|existing| existing == script.as_bytes());
    if current {
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700))?;
    } else {
        agent_hook_install::replace_rewritable_file(&path, script.as_bytes(), Some(0o700))?;
    }
    Ok(path)
}

/// The shim execs the wrapper. When that binary is gone (an upgrade moved
/// it), the shim runs the next `claude` on PATH instead of failing.
fn shim_script(executable: &Path, dir: &Path) -> anyhow::Result<String> {
    let executable = agent_hook_install::shell_quote(
        executable.to_str().context("the cmux-tui path is not UTF-8")?,
    );
    let dir =
        agent_hook_install::shell_quote(dir.to_str().context("the shim directory is not UTF-8")?);
    Ok(format!(
        "#!/bin/sh\n\
         {SHIM_MARKER}\n\
         # Written by cmux-tui: starts Claude Code with the terminal's agent hooks.\n\
         if [ -x {executable} ]; then\n  exec {executable} agent {VERB} \"$@\"\nfi\n\
         set -f\n\
         IFS=:\n\
         kept=\n\
         for entry in $PATH; do\n  [ \"$entry\" = {dir} ] || kept=\"${{kept:+$kept:}}$entry\"\ndone\n\
         unset IFS\n\
         set +f\n\
         PATH=$kept\n\
         export PATH\n\
         exec claude \"$@\"\n"
    ))
}

/// Claude Code arguments that do not start a session: informational flags and
/// management subcommands. They run without hooks. Unknown options classify
/// as a launch, since skipping hooks on a session costs more than adding them
/// to a management command.
mod launch_classification {
    const INFORMATIONAL: &[&str] = &["--help", "-h", "--version", "-v"];
    const MANAGEMENT_COMMANDS: &[&str] = &[
        "auth",
        "auto-mode",
        "doctor",
        "gateway",
        "install",
        "kill",
        "logs",
        "mcp",
        "plugin",
        "plugins",
        "project",
        "rm",
        "setup-token",
        "stop",
        "update",
        "upgrade",
    ];
    const DAEMON_SUBCOMMANDS: &[&str] = &["logs", "status", "stop", "uninstall"];
    const MANAGEMENT_DISQUALIFYING: &[&str] = &[
        "--background",
        "--bg",
        "--continue",
        "-c",
        "--fork-session",
        "--from-pr",
        "--no-session-persistence",
        "--print",
        "-p",
        "--remote-control",
        "--resume",
        "-r",
        "--session-id",
        "--worktree",
        "-w",
    ];
    const BOOLEAN: &[&str] = &[
        "--allow-dangerously-skip-permissions",
        "--ax-screen-reader",
        "--background",
        "--bare",
        "--bg",
        "--brief",
        "--chrome",
        "--continue",
        "-c",
        "--dangerously-skip-permissions",
        "--disable-slash-commands",
        "--exclude-dynamic-system-prompt-sections",
        "--fork-session",
        "--forward-subagent-text",
        "--ide",
        "--include-hook-events",
        "--include-partial-messages",
        "--no-chrome",
        "--no-session-persistence",
        "--print",
        "-p",
        "--replay-user-messages",
        "--safe-mode",
        "--strict-mcp-config",
        "--use-system-ca",
        "--verbose",
    ];
    const OPTIONAL_VALUE: &[&str] =
        &["--debug", "-d", "--prompt-suggestions", "--remote-control", "--worktree", "-w"];
    const VALUE: &[&str] = &[
        "--add-dir",
        "--agent",
        "--agents",
        "--allowedTools",
        "--allowed-tools",
        "--append-system-prompt",
        "--append-system-prompt-file",
        "--betas",
        "--dangerously-load-development-channels",
        "--debug-file",
        "--disallowedTools",
        "--disallowed-tools",
        "--effort",
        "--fallback-model",
        "--file",
        "--from-pr",
        "--input-format",
        "--json-schema",
        "--max-budget-usd",
        "--mcp-config",
        "--model",
        "--name",
        "-n",
        "--output-format",
        "--permission-mode",
        "--plugin-dir",
        "--plugin-url",
        "--remote-control-session-name-prefix",
        "--resume",
        "-r",
        "--session-id",
        "--setting-sources",
        "--settings",
        "--system-prompt",
        "--system-prompt-file",
        "--teammate-mode",
        "--tools",
    ];
    const VARIADIC: &[&str] = &[
        "--add-dir",
        "--allowedTools",
        "--allowed-tools",
        "--betas",
        "--dangerously-load-development-channels",
        "--disallowedTools",
        "--disallowed-tools",
        "--file",
        "--mcp-config",
        "--tools",
    ];

    /// Whether these Claude Code arguments run a command instead of starting a session.
    pub(super) fn is_non_launch(args: &[String]) -> bool {
        informational(args) || management(args)
    }

    /// The option name without an inline `=value`.
    fn option_name(argument: &str) -> &str {
        argument.split_once('=').map_or(argument, |(name, _)| name)
    }

    /// Whether an argument is a positional word rather than an option (`-` counts as positional).
    fn is_positional(argument: &str) -> bool {
        !argument.starts_with('-') || argument == "-"
    }

    /// Whether the arguments ask only for help or version output.
    fn informational(args: &[String]) -> bool {
        let mut index = 0;
        while index < args.len() {
            let argument = args[index].as_str();
            if argument == "--" {
                return false;
            }
            if is_positional(argument) {
                index += 1;
                continue;
            }
            if INFORMATIONAL.contains(&option_name(argument)) {
                return true;
            }
            let Some(width) = option_width(args, index) else {
                return false;
            };
            index += width;
        }
        false
    }

    /// Whether the first positional word is a management subcommand such as `mcp` or `doctor`.
    fn management(args: &[String]) -> bool {
        let mut index = 0;
        while index < args.len() {
            let argument = args[index].as_str();
            if argument == "--" {
                return false;
            }
            if is_positional(argument) {
                return match argument {
                    "agents" => agents_json(&args[index + 1..]),
                    "daemon" => management_subcommand(args, index + 1, DAEMON_SUBCOMMANDS),
                    command => MANAGEMENT_COMMANDS.contains(&command),
                };
            }
            let name = option_name(argument);
            // Claude's debug filter takes an optional free-form value, so a
            // following command-shaped word is ambiguous: treat it as a launch.
            if MANAGEMENT_DISQUALIFYING.contains(&name)
                || INFORMATIONAL.contains(&name)
                || (matches!(name, "--debug" | "-d") && !argument.contains('='))
            {
                return false;
            }
            let Some(width) = option_width(args, index) else {
                return false;
            };
            index += width;
        }
        false
    }

    /// Whether `agents` is followed only by `--json` (once) and `--all`.
    fn agents_json(rest: &[String]) -> bool {
        let mut saw_json = false;
        for argument in rest {
            match argument.as_str() {
                "--json" if !saw_json => saw_json = true,
                "--all" => {}
                _ => return false,
            }
        }
        saw_json
    }

    /// Whether the next positional word after skipped log options is one of `allowed`.
    fn management_subcommand(args: &[String], mut index: usize, allowed: &[&str]) -> bool {
        while index < args.len() {
            let argument = args[index].as_str();
            if argument == "--" {
                return false;
            }
            if is_positional(argument) {
                return allowed.contains(&argument);
            }
            if !matches!(option_name(argument), "--json-path" | "--log-file") {
                return false;
            }
            if argument.contains('=') {
                index += 1;
            } else if index + 1 < args.len() {
                index += 2;
            } else {
                return false;
            }
        }
        false
    }

    /// How many arguments the option at `index` spans, or `None` when it is
    /// unknown or malformed.
    fn option_width(args: &[String], index: usize) -> Option<usize> {
        let argument = args[index].as_str();
        let name = option_name(argument);
        let next = args.get(index + 1).map(String::as_str);
        if INFORMATIONAL.contains(&name) || BOOLEAN.contains(&name) {
            return Some(1);
        }
        if name == "--tmux" {
            return match argument.split_once('=') {
                Some((_, value)) => (value == "classic").then_some(1),
                None => (next == Some("classic")).then_some(2),
            };
        }
        if OPTIONAL_VALUE.contains(&name) {
            if !argument.contains('=')
                && name == "--prompt-suggestions"
                && matches!(next, Some("true" | "false"))
            {
                return Some(2);
            }
            return Some(1);
        }
        if !VALUE.contains(&name) {
            return None;
        }
        if argument.contains('=') {
            return Some(1);
        }
        next?;
        if VARIADIC.contains(&name) {
            let values =
                args[index + 1..].iter().take_while(|value| !value.starts_with('-')).count();
            return (values > 0).then_some(values + 1);
        }
        Some(2)
    }
}

#[cfg(test)]
#[path = "claude_wrapper_tests.rs"]
mod tests;
