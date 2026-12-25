//! The cmux-tui coding-agent hook installer (`cmux agent hooks`): writes,
//! checks and removes cmux-tui's journal hook entries and plugins in each
//! provider's native config.

mod codex_session_flag;

use codex_session_flag::codex_identity_trust_hash;
#[cfg(all(feature = "full", test))]
use codex_session_flag::codex_normalized_timeout;
pub use codex_session_flag::{
    CodexSessionFlagHook, codex_hook_state_label, codex_session_flag_hook,
    codex_session_flag_hook_settings, codex_session_flag_hooks_settings,
};
#[cfg(feature = "full")]
use codex_session_flag::{codex_event_state_label, codex_trust_hash};

#[cfg(feature = "full")]
use cmux_json::JsonSet as _;

#[cfg(feature = "full")]
#[cfg(test)]
use std::cell::{Cell, RefCell};
#[cfg(feature = "full")]
use std::collections::{BTreeMap, BTreeSet};
#[cfg(feature = "full")]
use std::ffi::OsString;
use std::fs;
#[cfg(feature = "full")]
use std::fs::OpenOptions;
#[cfg(feature = "full")]
use std::io::{self, Read, Write};
#[cfg(feature = "full")]
#[cfg(unix)]
use std::os::fd::AsRawFd;
#[cfg(feature = "full")]
#[cfg(unix)]
use std::os::unix::process::CommandExt;
#[cfg(feature = "full")]
#[cfg(windows)]
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
#[cfg(feature = "full")]
#[cfg(not(unix))]
use std::process::Command;
#[cfg(feature = "full")]
use std::process::{Child, Output, Stdio};
#[cfg(feature = "full")]
use std::sync::{Arc, Mutex};
#[cfg(feature = "full")]
use std::time::{Duration, Instant};

#[cfg(feature = "full")]
use anyhow::Context as _;
#[cfg(feature = "full")]
#[cfg(unix)]
use cmux_tui_platform::unix_process_scope::{UnixChildExitSignal, UnixProcessScope};
#[cfg(feature = "full")]
use serde_json::{Map, Value, json};
#[cfg(feature = "full")]
#[cfg(not(unix))]
use wait_timeout::ChildExt;
#[cfg(feature = "full")]
#[cfg(windows)]
use windows_sys::Win32::Foundation::{CloseHandle, HANDLE, INVALID_HANDLE_VALUE};
#[cfg(feature = "full")]
#[cfg(windows)]
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, TH32CS_SNAPTHREAD, THREADENTRY32, Thread32First, Thread32Next,
};
#[cfg(feature = "full")]
#[cfg(windows)]
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    SetInformationJobObject, TerminateJobObject,
};
#[cfg(feature = "full")]
#[cfg(windows)]
use windows_sys::Win32::System::Threading::{
    CREATE_SUSPENDED, OpenProcess, OpenThread, PROCESS_SET_QUOTA, PROCESS_TERMINATE, ResumeThread,
    THREAD_SUSPEND_RESUME,
};

#[cfg(feature = "full")]
#[cfg(test)]
mod claude_worktree_tests;
#[cfg(feature = "full")]
mod codex_trust;
#[cfg(feature = "full")]
#[cfg(test)]
mod installed_commands_tests;
#[cfg(feature = "full")]
mod kiro_global;
#[cfg(feature = "full")]
mod legacy_hooks;
#[cfg(feature = "full")]
mod message_hooks;
#[cfg(feature = "full")]
mod resume_offer;
#[cfg(feature = "full")]
mod status_conflict;

#[cfg(feature = "full")]
#[cfg(unix)]
use codex_trust::{
    CODEX_CONFIG_FILE, codex_owned_entry_keys, codex_present_expected_trust_entries,
    read_codex_config_text,
};
#[cfg(feature = "full")]
use codex_trust::{
    codex_trust_state_verified, commit_codex_trust_state_or_rollback, prepare_codex_trust_state,
    snapshot_file,
};
#[cfg(feature = "full")]
pub use legacy_hooks::{refresh_all_legacy_hooks, refresh_legacy_hooks};
#[cfg(feature = "full")]
#[cfg(unix)]
use message_hooks::hook_command_with;
#[cfg(feature = "full")]
use message_hooks::{
    delivers_messages, hook_command, journal_hook_command, tmux_only_hook_command,
};
#[cfg(feature = "full")]
pub use resume_offer::{ResumeOfferAgent, resume_offer_agent, resume_offer_needed};
#[cfg(feature = "full")]
use status_conflict::{conflict_row, ensure_replaceable_target};

/// Codex's trust hash for one command handler as written in hooks.json:
/// Codex runs the handler only while its `trusted_hash` equals this.
pub fn codex_hook_trust_hash(
    state_label: &str,
    matcher: Option<&str>,
    command: &str,
    timeout: Option<u64>,
    asynchronous: bool,
    status_message: Option<&str>,
    additional_context_limit: Option<u64>,
) -> String {
    codex_identity_trust_hash(
        state_label,
        matcher,
        command,
        timeout,
        asynchronous,
        status_message,
        additional_context_limit,
    )
}

/// `hooks_path` as Codex writes it into `hooks.state` keys (canonicalized
/// when `CODEX_HOME` came from the environment).
pub fn codex_hook_state_key_path(hooks_path: &Path, from_env_override: bool) -> PathBuf {
    if !from_env_override {
        return hooks_path.to_path_buf();
    }
    let (Some(parent), Some(name)) = (hooks_path.parent(), hooks_path.file_name()) else {
        return hooks_path.to_path_buf();
    };
    match fs::canonicalize(parent) {
        Ok(parent) => parent.join(name),
        Err(_) => hooks_path.to_path_buf(),
    }
}

/// Whether a hook command is one this installer wrote (a journal hook).
pub fn is_owned_hook_command(command: &str) -> bool {
    is_owned_command(command)
}

const COMMAND_MARKER: &str = "cmux-tui-journal-hook";
// Classic cmux used this marker in the per-user Muse hook scripts. Treat those
// entries as ours so upgrading to the environment-independent helper removes
// stale hooks that still point at a retired Classic socket.
const LEGACY_CLASSIC_MUSE_MARKER: &str = "cmux-muse-hook-v1";
#[cfg(feature = "full")]
const PLUGIN_MARKER: &str = "cmux-tui-journal-plugin";
#[cfg(feature = "full")]
const ACTIVATION_NOTE: &str = "Providers load hooks at process start; launch or restart agents inside a cmux-tui terminal so CMUX_TUI_SOCKET and CMUX_TUI_HOOK are inherited.";
#[cfg(feature = "full")]
const MAX_CONFIG_BYTES: u64 = 16 * 1024 * 1024;
#[cfg(feature = "full")]
const MAX_HELPER_BYTES: u64 = 128 * 1024 * 1024;
#[cfg(feature = "full")]
const COMMAND_HOOK_TIMEOUT_SECONDS: u64 = 5;
#[cfg(feature = "full")]
/// codex caps SessionEnd hook timeouts at 3s and warns on every session exit
/// when hooks.json asks for more (`clamping SessionEnd hook timeout to 3s`),
/// so the installer writes the cap instead of the generic 5s.
const CODEX_SESSION_END_TIMEOUT_SECONDS: u64 = 3;
#[cfg(feature = "full")]
const GEMINI_HOOK_TIMEOUT_MILLISECONDS: u64 = 5_000;
#[cfg(feature = "full")]
/// Muse Code hook timeouts are seconds. The helper's own handoff bound is 5s,
/// so 10s keeps Muse from killing a hook that is still handing off.
const MUSE_HOOK_TIMEOUT_SECONDS: u64 = 10;
#[cfg(feature = "full")]
const HERMES_COMMAND_TIMEOUT: Duration = Duration::from_secs(5);
#[cfg(feature = "full")]
const HERMES_COMMAND_OUTPUT_BYTES: u64 = 4 * 1024 * 1024;

#[cfg(feature = "full")]
/// Hidden cmux-tui argument that runs the embedded hook helper. A host that
/// received only the cmux-tui binary (SSH bootstrap, `install-self`) gets a
/// launcher script at the helper path that re-enters cmux-tui with it.
pub const HOOK_MODE_ARG: &str = "__agent-hook";

#[cfg(feature = "full")]
/// Builds the helper command embedded in a provider's native hook config.
/// The command an older installer wrote for the Antigravity, Rovo Dev and Kimi
/// configs: the helper by bare name. No cmux puts a `cmux-tui-hook` on a
/// terminal's PATH (the app's terminals export `CMUX_TUI_HOOK` instead), so it
/// ran whatever `cmux-tui-hook` the PATH held (a stale `cargo install` whose
/// flags differ) or nothing at all: every hook of those agents failed, and their
/// turns never notified. [`legacy_hooks::refresh_legacy_hooks`] rewrites them.
fn legacy_bare_helper_prefix(provider: &str) -> String {
    format!("\"cmux-tui-hook {provider} ")
}

#[cfg(feature = "full")]
#[cfg(test)]
std::thread_local! {
    static FORCE_HERMES_REAPER_SPAWN_FAILURE: Cell<bool> = const { Cell::new(false) };
    static HERMES_TEST_CHILD_SENDER: RefCell<Option<std::sync::mpsc::Sender<u32>>> =
        const { RefCell::new(None) };
}

#[cfg(feature = "full")]
#[cfg(test)]
fn hermes_reaper_spawn_should_fail() -> bool {
    FORCE_HERMES_REAPER_SPAWN_FAILURE.with(Cell::get)
}

#[cfg(feature = "full")]
#[cfg(test)]
fn publish_hermes_test_child(child_id: u32) {
    HERMES_TEST_CHILD_SENDER.with(|sender| {
        if let Some(sender) = sender.borrow().as_ref() {
            let _ = sender.send(child_id);
        }
    });
}

#[cfg(feature = "full")]
#[cfg(not(test))]
fn hermes_reaper_spawn_should_fail() -> bool {
    false
}

#[cfg(feature = "full")]
const CODEX_EVENTS: &[&str] = &[
    "SessionStart",
    "UserPromptSubmit",
    "Stop",
    "PermissionRequest",
    "PreToolUse",
    "PostToolUse",
    "PreCompact",
    "PostCompact",
    "SubagentStart",
    "SubagentStop",
    "SessionEnd",
];

#[cfg(feature = "full")]
/// Only the events cmux-tui-core reads: a lifecycle kind
/// (`agent_hooks::semantic_kind`), presence (`mux::agent_presence`, the
/// pre- and post-tool events) or a question (`agent_hook_question`). Every
/// hook is a process at each firing in every session, so an event nothing
/// reads is pure cost: ConfigChange, CwdChanged, Elicitation(Result),
/// FileChanged, InstructionsLoaded, Setup, UserPromptExpansion,
/// PermissionDenied, PostToolBatch (PostToolUse carries it), Pre/PostCompact,
/// TaskCreated and TeammateIdle are left out, and TaskCompleted too: it marks
/// a task-list item done and was read as a finished turn. A reinstall removes
/// an older build's hooks for them. Also left out: `WorktreeCreate` and
/// `WorktreeRemove`, whose hooks replace Claude Code's own worktree handling.
/// Claude Code reads the new worktree's path from a `WorktreeCreate` hook's
/// stdout, and skips its `git worktree remove` when a `WorktreeRemove` hook
/// exits 0.
const CLAUDE_EVENTS: &[&str] = &[
    "SessionStart",
    "UserPromptSubmit",
    "Stop",
    "StopFailure",
    "SessionEnd",
    "Notification",
    "PermissionRequest",
    "PreToolUse",
    "PostToolUse",
    "PostToolUseFailure",
    "SubagentStart",
    "SubagentStop",
];

#[cfg(feature = "full")]
/// PreCompress is left out: nothing reads it (see [`CLAUDE_EVENTS`]).
const GEMINI_EVENTS: &[&str] = &[
    "SessionStart",
    "BeforeAgent",
    "AfterAgent",
    "BeforeTool",
    "AfterTool",
    "Notification",
    "SessionEnd",
];

#[cfg(feature = "full")]
/// Muse Code uses Claude Code's hook schema. Left out: PreLLMCall and
/// PostLLMCall (they carry the whole conversation and fire per model call),
/// PostToolBatch, and SubagentStart/SubagentStop (Muse's background observer
/// agents fire them on every turn, with the child's id as `session_id`).
const MUSE_EVENTS: &[&str] = &[
    "SessionStart",
    "UserPromptSubmit",
    "PreToolUse",
    "PermissionRequest",
    "PostToolUse",
    "PostToolUseFailure",
    "Notification",
    "Stop",
    "StopFailure",
    "PreCompact",
    "PostCompact",
    "SessionEnd",
];

#[cfg(feature = "full")]
const CURSOR_EVENTS: &[&str] = &[
    "sessionStart",
    "beforeSubmitPrompt",
    "beforeShellExecution",
    "afterShellExecution",
    "beforeMCPExecution",
    "afterMCPExecution",
    "beforeReadFile",
    "afterFileEdit",
    "afterAgentThought",
    "afterAgentResponse",
    "preToolUse",
    "postToolUse",
    "postToolUseFailure",
    "preCompact",
    "subagentStart",
    "subagentStop",
    "stop",
    "sessionEnd",
];

#[cfg(feature = "full")]
const GROK_EVENTS: &[&str] = &[
    "SessionStart",
    "UserPromptSubmit",
    "PreToolUse",
    "PostToolUse",
    "PostToolUseFailure",
    "PermissionDenied",
    "Stop",
    "StopFailure",
    "Notification",
    "SubagentStart",
    "SubagentStop",
    "PreCompact",
    "PostCompact",
    "SessionEnd",
];

#[cfg(feature = "full")]
const KIRO_EVENTS: &[&str] = &["SessionStart", "UserPromptSubmit", "Stop", "SessionEnd"];
#[cfg(feature = "full")]
const ANTIGRAVITY_EVENTS: &[&str] =
    &["SessionStart", "PreInvocation", "Stop", "turn-completion", "Notification", "SessionEnd"];
#[cfg(feature = "full")]
const ROVODEV_EVENTS: &[&str] = &["on_complete", "on_error", "on_tool_permission"];
#[cfg(feature = "full")]
const COPILOT_EVENTS: &[&str] =
    &["SessionStart", "Stop", "Notification", "SessionEnd", "PreToolUse"];
#[cfg(feature = "full")]
const CODEBUDDY_EVENTS: &[&str] = COPILOT_EVENTS;
#[cfg(feature = "full")]
const FACTORY_EVENTS: &[&str] = COPILOT_EVENTS;
#[cfg(feature = "full")]
const QODER_EVENTS: &[&str] = &["SessionStart", "Stop", "SessionEnd", "PreToolUse"];
#[cfg(feature = "full")]
const KIMI_EVENTS: &[&str] = &[
    "SessionStart",
    "UserPromptSubmit",
    "Notification",
    "Stop",
    "StopFailure",
    "SessionEnd",
    "PreToolUse",
    "PostToolUse",
];

#[cfg(feature = "full")]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    Install,
    Uninstall,
    Status,
}

#[cfg(feature = "full")]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Plan {
    pub action: Action,
    pub providers: Vec<String>,
}

#[cfg(feature = "full")]
#[derive(Debug)]
pub struct RunResult {
    pub value: Value,
    pub failed: bool,
}

#[cfg(feature = "full")]
#[derive(Clone, Copy)]
enum Format {
    Nested { timeout: u64, asynchronous: bool },
    Flat { timeout: u64 },
    Plugin { template: &'static str },
    HermesPlugin { module: &'static str, manifest: &'static str },
    RovoYaml,
    KimiToml,
    AntigravityJson,
    KiroGlobalJson { timeout: u64 },
}

#[cfg(feature = "full")]
#[derive(Clone, Copy)]
struct Provider {
    id: &'static str,
    binary: &'static str,
    default_path: &'static str,
    override_env: Option<&'static str>,
    override_relative_path: &'static str,
    format: Format,
    events: &'static [&'static str],
}

#[cfg(feature = "full")]
macro_rules! journal_plugin {
    ($file:literal) => {
        Format::Plugin {
            template: concat!(
                include_str!("../assets/agent-hooks/plugin-stream.js"),
                "\n",
                include_str!(concat!("../assets/agent-hooks/", $file))
            ),
        }
    };
}

#[cfg(feature = "full")]
const PROVIDERS: &[Provider] = &[
    Provider {
        id: "codex",
        binary: "codex",
        default_path: ".codex/hooks.json",
        override_env: Some("CODEX_HOME"),
        override_relative_path: "hooks.json",
        format: Format::Nested { timeout: COMMAND_HOOK_TIMEOUT_SECONDS, asynchronous: false },
        events: CODEX_EVENTS,
    },
    Provider {
        id: "claude",
        binary: "claude",
        default_path: ".claude/settings.json",
        override_env: Some("CLAUDE_CONFIG_DIR"),
        override_relative_path: "settings.json",
        format: Format::Nested { timeout: COMMAND_HOOK_TIMEOUT_SECONDS, asynchronous: true },
        events: CLAUDE_EVENTS,
    },
    Provider {
        id: "gemini",
        binary: "gemini",
        default_path: ".gemini/settings.json",
        override_env: None,
        override_relative_path: "settings.json",
        format: Format::Nested { timeout: GEMINI_HOOK_TIMEOUT_MILLISECONDS, asynchronous: false },
        events: GEMINI_EVENTS,
    },
    // Muse Code runs hooks through `$SHELL -c` with a cleared environment, so
    // its commands call the installed helper by absolute path (see
    // `muse_hook_command`) and the helper finds the terminal from the muse
    // process. `settings.json` must carry `"schema_version": 1`.
    Provider {
        id: "muse",
        binary: "muse",
        default_path: ".config/muse/settings.json",
        override_env: Some("XDG_CONFIG_HOME"),
        override_relative_path: "muse/settings.json",
        format: Format::Nested { timeout: MUSE_HOOK_TIMEOUT_SECONDS, asynchronous: false },
        events: MUSE_EVENTS,
    },
    Provider {
        id: "cursor",
        binary: "cursor-agent",
        default_path: ".cursor/hooks.json",
        override_env: None,
        override_relative_path: "hooks.json",
        format: Format::Flat { timeout: COMMAND_HOOK_TIMEOUT_SECONDS },
        events: CURSOR_EVENTS,
    },
    Provider {
        id: "grok",
        binary: "grok",
        default_path: ".grok/hooks/cmux-tui-journal.json",
        override_env: Some("GROK_HOME"),
        override_relative_path: "hooks/cmux-tui-journal.json",
        format: Format::Nested { timeout: COMMAND_HOOK_TIMEOUT_SECONDS, asynchronous: false },
        events: GROK_EVENTS,
    },
    Provider {
        id: "hermes-agent",
        binary: "hermes",
        default_path: ".hermes/plugins/cmux-tui-journal",
        override_env: Some("HERMES_HOME"),
        override_relative_path: "plugins/cmux-tui-journal",
        format: Format::HermesPlugin {
            module: include_str!("../assets/agent-hooks/hermes.py"),
            manifest: include_str!("../assets/agent-hooks/hermes.yaml"),
        },
        events: &[],
    },
    Provider {
        id: "omp",
        binary: "omp",
        default_path: ".omp/agent/config.json",
        override_env: None,
        override_relative_path: "config.json",
        format: journal_plugin!("omp.ts"),
        events: &[],
    },
    Provider {
        id: "campfire",
        binary: "campfire",
        default_path: ".campfire/agent/config.json",
        override_env: None,
        override_relative_path: "config.json",
        format: journal_plugin!("campfire.ts"),
        events: &[],
    },
    Provider {
        id: "kiro",
        binary: "kiro-cli",
        default_path: ".kiro/hooks/cmux.json",
        override_env: Some("KIRO_HOME"),
        override_relative_path: "hooks/cmux.json",
        format: Format::KiroGlobalJson { timeout: COMMAND_HOOK_TIMEOUT_SECONDS },
        events: KIRO_EVENTS,
    },
    Provider {
        id: "antigravity",
        binary: "agy",
        default_path: ".gemini/config/hooks.json",
        override_env: None,
        override_relative_path: "hooks.json",
        format: Format::AntigravityJson,
        events: ANTIGRAVITY_EVENTS,
    },
    Provider {
        id: "rovodev",
        binary: "acli",
        default_path: ".rovodev/config.yml",
        override_env: None,
        override_relative_path: "config.yml",
        format: Format::RovoYaml,
        events: ROVODEV_EVENTS,
    },
    Provider {
        id: "copilot",
        binary: "copilot",
        default_path: ".copilot/config.json",
        override_env: Some("COPILOT_HOME"),
        override_relative_path: "config.json",
        format: Format::Nested { timeout: COMMAND_HOOK_TIMEOUT_SECONDS, asynchronous: false },
        events: COPILOT_EVENTS,
    },
    Provider {
        id: "codebuddy",
        binary: "codebuddy",
        default_path: ".codebuddy/settings.json",
        override_env: Some("CODEBUDDY_CONFIG_DIR"),
        override_relative_path: "settings.json",
        format: Format::Nested { timeout: COMMAND_HOOK_TIMEOUT_SECONDS, asynchronous: false },
        events: CODEBUDDY_EVENTS,
    },
    Provider {
        id: "factory",
        binary: "droid",
        default_path: ".factory/settings.json",
        override_env: None,
        override_relative_path: "settings.json",
        format: Format::Nested { timeout: COMMAND_HOOK_TIMEOUT_SECONDS, asynchronous: false },
        events: FACTORY_EVENTS,
    },
    Provider {
        id: "qoder",
        binary: "qodercli",
        default_path: ".qoder/settings.json",
        override_env: Some("QODER_CONFIG_DIR"),
        override_relative_path: "settings.json",
        format: Format::Nested { timeout: COMMAND_HOOK_TIMEOUT_SECONDS, asynchronous: false },
        events: QODER_EVENTS,
    },
    Provider {
        id: "kimi",
        binary: "kimi",
        default_path: ".kimi/config.toml",
        override_env: None,
        override_relative_path: "config.toml",
        format: Format::KimiToml,
        events: KIMI_EVENTS,
    },
    Provider {
        id: "opencode",
        binary: "opencode",
        default_path: ".config/opencode/plugins/cmux-tui-journal.js",
        override_env: Some("OPENCODE_CONFIG_DIR"),
        override_relative_path: "plugins/cmux-tui-journal.js",
        format: journal_plugin!("opencode.js"),
        events: &[],
    },
    Provider {
        id: "amp",
        binary: "amp",
        default_path: ".config/amp/plugins/cmux-tui-journal.ts",
        override_env: None,
        override_relative_path: "plugins/cmux-tui-journal.ts",
        format: journal_plugin!("amp.ts"),
        events: &[],
    },
    Provider {
        id: "pi",
        binary: "pi",
        default_path: ".pi/agent/extensions/cmux-tui-journal.ts",
        override_env: Some("PI_CODING_AGENT_DIR"),
        override_relative_path: "extensions/cmux-tui-journal.ts",
        format: journal_plugin!("pi.ts"),
        events: &[],
    },
];

#[cfg(feature = "full")]
struct Context {
    home: PathBuf,
    data_home: PathBuf,
    helper_source: Option<PathBuf>,
    /// This cmux-tui binary, which runs the helper through `HOOK_MODE_ARG`
    /// when no standalone `cmux-tui-hook` ships beside it.
    helper_launcher: Option<PathBuf>,
    path: Option<OsString>,
    environment: BTreeMap<String, OsString>,
}

#[cfg(feature = "full")]
impl Context {
    fn runtime() -> anyhow::Result<Self> {
        let home = std::env::var_os("HOME")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .context("HOME is required to install coding-agent hooks")?;
        let data_home = runtime_data_home(&home);
        let current_exe = std::env::current_exe().ok();
        let helper_source = locate_helper_source(current_exe.as_deref());
        let environment = PROVIDERS
            .iter()
            .filter_map(|provider| provider.override_env)
            .filter_map(|name| std::env::var_os(name).map(|value| (name.to_string(), value)))
            .collect();
        Ok(Self {
            home,
            data_home,
            helper_source,
            helper_launcher: current_exe,
            path: std::env::var_os("PATH"),
            environment,
        })
    }

    /// This context with only the helper that ships beside this binary (or
    /// the launcher of this binary), never one found on PATH: a repair cmux
    /// starts on its own must not install a stale `cargo install` of the
    /// helper over the installed one.
    #[cfg_attr(not(unix), allow(dead_code))]
    fn with_bundled_helper_only(mut self) -> Self {
        self.helper_source = self
            .helper_launcher
            .as_deref()
            .and_then(Path::parent)
            .map(|parent| parent.join("cmux-tui-hook"))
            .filter(|path| is_executable_file(path));
        self
    }

    fn installed_helper(&self) -> PathBuf {
        self.data_home.join("cmux-tui/bin/cmux-tui-hook")
    }

    fn provider_path(&self, provider: Provider) -> PathBuf {
        if let Some(root) = provider
            .override_env
            .and_then(|name| self.environment.get(name))
            .filter(|value| !value.is_empty())
        {
            return PathBuf::from(root).join(provider.override_relative_path);
        }
        self.home.join(provider.default_path)
    }

    /// Whether `provider_path` came from the provider's environment override.
    /// codex canonicalizes an explicit `CODEX_HOME` but not the default
    /// `~/.codex`, and its hook trust keys embed the resolved path.
    fn provider_path_from_env_override(&self, provider: Provider) -> bool {
        provider
            .override_env
            .and_then(|name| self.environment.get(name))
            .filter(|value| !value.is_empty())
            .is_some()
    }
}

#[cfg(feature = "full")]
/// The XDG data home. A relative value (a quoted `"~/.local/share"`) is
/// ignored as the XDG spec says; it would resolve against the agent's project.
fn runtime_data_home(home: &Path) -> PathBuf {
    std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .unwrap_or_else(|| home.join(".local/share"))
}

#[cfg(feature = "full")]
/// The native events `agent hook install` wires for provider `id`, if it knows it.
pub fn provider_events(id: &str) -> Option<&'static [&'static str]> {
    PROVIDERS.iter().find(|provider| provider.id == id).map(|provider| provider.events)
}

#[cfg(feature = "full")]
#[cfg(unix)]
/// cmux-tui's own directory under the XDG data home (`~/.local/share/cmux-tui`).
pub fn runtime_cmux_tui_data_home() -> Option<PathBuf> {
    let home = std::env::var_os("HOME").filter(|value| !value.is_empty()).map(PathBuf::from)?;
    Some(runtime_data_home(&home).join("cmux-tui"))
}

#[cfg(feature = "full")]
/// Where `agent hook install` places the detached `cmux-tui-hook` helper.
#[cfg(unix)]
pub fn runtime_helper_path() -> Option<PathBuf> {
    Some(runtime_cmux_tui_data_home()?.join("bin/cmux-tui-hook"))
}

#[cfg(feature = "full")]
/// Where `agent hook install` places the detached `cmux-tui-hook` helper.
#[cfg(not(unix))]
pub fn runtime_helper_path() -> Option<PathBuf> {
    None
}

#[cfg(feature = "full")]
#[cfg(unix)]
pub fn run(plan: &Plan) -> RunResult {
    match Context::runtime() {
        Ok(context) => run_with_context(plan, &context),
        Err(error) => RunResult {
            value: json!({"action":action_name(plan.action),"errors":[error.to_string()]}),
            failed: true,
        },
    }
}

#[cfg(feature = "full")]
#[cfg(not(unix))]
pub fn run(plan: &Plan) -> RunResult {
    RunResult {
        value: json!({
            "action":action_name(plan.action),
            "errors":[format!(
                "coding-agent hook management is unsupported on {}",
                std::env::consts::OS
            )]
        }),
        failed: true,
    }
}

#[cfg(feature = "full")]
fn run_with_context(plan: &Plan, context: &Context) -> RunResult {
    let selected = match select_providers(plan, context) {
        Ok(selected) => selected,
        Err(error) => {
            return RunResult {
                value: json!({"action":action_name(plan.action),"errors":[error.to_string()]}),
                failed: true,
            };
        }
    };
    let helper = context.installed_helper();
    let mut results = Vec::new();
    let mut errors = Vec::new();

    if plan.action == Action::Install {
        match (context.helper_source.as_deref(), context.helper_launcher.as_deref()) {
            (Some(source), _) => {
                if let Err(error) = install_helper(source, &helper) {
                    errors.push(format!("helper: {error:#}"));
                }
            }
            (None, Some(executable)) => {
                if let Err(error) = install_helper_launcher(executable, &helper) {
                    errors.push(format!("helper: {error:#}"));
                }
            }
            (None, None) => {
                errors
                    .push("helper: cmux-tui-hook was not found beside cmux-tui or on PATH".into());
            }
        }
    }

    if errors.is_empty() || plan.action != Action::Install {
        for provider in selected {
            let path = context.provider_path(provider);
            let from_env_override = context.provider_path_from_env_override(provider);
            if plan.action == Action::Status
                && let Some(row) = conflict_row(provider, &path)
            {
                results.push(row);
                continue;
            }
            let outcome = if provider.id == "hermes-agent" {
                run_hermes_provider(plan.action, provider, &path, context)
            } else {
                match plan.action {
                    Action::Install => {
                        install_provider(provider, &path, from_env_override, Some(&helper))
                    }
                    Action::Uninstall => uninstall_provider(provider, &path, from_env_override),
                    Action::Status => provider_status(provider, &path, from_env_override),
                }
            };
            match outcome {
                Ok((state, changed)) => results.push(json!({
                    "provider":provider.id,
                    "path":path,
                    "state":state,
                    "changed":changed,
                })),
                // A read-only status reports one provider's unreadable
                // config on that provider's row (the `unavailable` /
                // `unreadable` shape of status_conflict.rs, which the app's
                // Settings card already reads); the others still answer.
                Err(error) if plan.action == Action::Status => results.push(json!({
                    "provider":provider.id,
                    "path":path,
                    "state":"unavailable",
                    "reason":"unreadable",
                    "detail":format!("{error:#}"),
                    "changed":false,
                })),
                Err(error) => errors.push(format!("{}: {error:#}", provider.id)),
            }
        }
    }

    let skipped = if plan.action == Action::Install && plan.providers.is_empty() {
        PROVIDERS
            .iter()
            .filter(|provider| !binary_on_path(provider.binary, context.path.as_deref()))
            .map(|provider| provider.id)
            .collect::<Vec<_>>()
    } else {
        Vec::new()
    };
    let mut value = json!({
        "action":action_name(plan.action),
        "helper":helper,
        "providers":results,
        "skipped":skipped,
        "errors":errors,
    });
    if plan.action != Action::Uninstall {
        value.set("activation", Value::String(ACTIVATION_NOTE.into()));
    }
    RunResult { failed: !errors.is_empty(), value }
}

#[cfg(feature = "full")]
fn action_name(action: Action) -> &'static str {
    match action {
        Action::Install => "install",
        Action::Uninstall => "uninstall",
        Action::Status => "status",
    }
}

#[cfg(feature = "full")]
fn select_providers(plan: &Plan, context: &Context) -> anyhow::Result<Vec<Provider>> {
    if plan.providers.is_empty() {
        return Ok(match plan.action {
            Action::Install => PROVIDERS
                .iter()
                .copied()
                .filter(|provider| binary_on_path(provider.binary, context.path.as_deref()))
                .collect(),
            Action::Uninstall | Action::Status => PROVIDERS.to_vec(),
        });
    }
    let mut selected = Vec::new();
    let mut seen = BTreeSet::new();
    for requested in &plan.providers {
        let requested = match requested.as_str() {
            "claude-code" => "claude",
            "hermes" => "hermes-agent",
            "agy" => "antigravity",
            "rovo" => "rovodev",
            value => value,
        };
        let provider = PROVIDERS
            .iter()
            .copied()
            .find(|provider| provider.id == requested)
            .with_context(|| format!("unsupported coding-agent provider {requested:?}"))?;
        if seen.insert(provider.id) {
            selected.push(provider);
        }
    }
    Ok(selected)
}

#[cfg(feature = "full")]
fn run_hermes_provider(
    action: Action,
    provider: Provider,
    path: &Path,
    context: &Context,
) -> anyhow::Result<(&'static str, bool)> {
    match action {
        Action::Install => {
            let (_, files_changed) = install_provider(provider, path, false, None)?;
            let legacy_changed = migrate_hermes_cmux_irc_tee(path)?;
            let enabled = hermes_plugin_enabled(context)?;
            if !enabled {
                set_hermes_plugin_enabled(context, true)?;
            }
            Ok(("installed", files_changed || legacy_changed || !enabled))
        }
        Action::Uninstall => {
            let enabled = hermes_plugin_enabled(context)?;
            if enabled {
                set_hermes_plugin_enabled(context, false)?;
            }
            let (_, files_changed) = uninstall_provider(provider, path, false)?;
            Ok(("absent", files_changed || enabled))
        }
        Action::Status => {
            let (files, _) = provider_status(provider, path, false)?;
            if files == "absent" {
                return Ok(("absent", false));
            }
            let enabled = hermes_plugin_enabled(context)?;
            Ok((if files == "installed" && enabled { "installed" } else { "partial" }, false))
        }
    }
}

#[cfg(feature = "full")]
fn migrate_hermes_cmux_irc_tee(journal_path: &Path) -> anyhow::Result<bool> {
    let plugins = journal_path.parent().context("Hermes journal plugin has no plugin root")?;
    let path = plugins.join("cmux-irc/__init__.py");
    let bytes = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error).with_context(|| format!("read {}", path.display())),
    };
    let text = String::from_utf8(bytes).context("Hermes cmux-irc plugin is not UTF-8")?;
    if !text.contains("cmux-tui-cmux-irc") {
        return Ok(false);
    }
    anyhow::ensure!(
        text.contains("Generated by cmux-irc"),
        "refusing to migrate an unowned Hermes cmux-irc plugin"
    );
    let migrated = text.replace("cmux-tui-cmux-irc", "cmux-irc");
    atomic_write(&path, migrated.as_bytes(), Some(0o600))?;
    Ok(true)
}

#[cfg(feature = "full")]
#[cfg(windows)]
struct HermesWindowsJob {
    handle: HANDLE,
}

#[cfg(feature = "full")]
#[cfg(windows)]
impl HermesWindowsJob {
    fn assign_and_resume(child: &std::process::Child) -> io::Result<Self> {
        let handle = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
        if handle.is_null() {
            return Err(io::Error::last_os_error());
        }
        let job = Self { handle };
        let mut information = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        information.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let information_size =
            u32::try_from(std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>())
                .expect("Windows job information fits in u32");
        if unsafe {
            SetInformationJobObject(
                job.handle,
                JobObjectExtendedLimitInformation,
                std::ptr::from_ref(&information).cast(),
                information_size,
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        let process = unsafe { OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, 0, child.id()) };
        if process.is_null() {
            return Err(io::Error::last_os_error());
        }
        let assigned = unsafe { AssignProcessToJobObject(job.handle, process) };
        let assign_error = (assigned == 0).then(io::Error::last_os_error);
        unsafe {
            CloseHandle(process);
        }
        if let Some(error) = assign_error {
            return Err(error);
        }
        resume_hermes_child(child)?;
        Ok(job)
    }

    fn terminate(&self) {
        unsafe {
            TerminateJobObject(self.handle, 1);
        }
    }
}

#[cfg(feature = "full")]
#[cfg(windows)]
impl Drop for HermesWindowsJob {
    fn drop(&mut self) {
        unsafe {
            CloseHandle(self.handle);
        }
    }
}

#[cfg(feature = "full")]
#[cfg(windows)]
fn resume_hermes_child(child: &std::process::Child) -> io::Result<()> {
    let snapshot = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0) };
    if snapshot == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    let result = (|| {
        let mut entry = THREADENTRY32 {
            dwSize: u32::try_from(std::mem::size_of::<THREADENTRY32>())
                .expect("Windows thread entry size fits in u32"),
            ..THREADENTRY32::default()
        };
        if unsafe { Thread32First(snapshot, &mut entry) } == 0 {
            return Err(io::Error::last_os_error());
        }
        loop {
            if entry.th32OwnerProcessID == child.id() {
                let thread = unsafe { OpenThread(THREAD_SUSPEND_RESUME, 0, entry.th32ThreadID) };
                if thread.is_null() {
                    return Err(io::Error::last_os_error());
                }
                let resumed = unsafe { ResumeThread(thread) };
                unsafe {
                    CloseHandle(thread);
                }
                if resumed == u32::MAX {
                    return Err(io::Error::last_os_error());
                }
                return Ok(());
            }
            if unsafe { Thread32Next(snapshot, &mut entry) } == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::NotFound,
                    "Hermes child thread not found",
                ));
            }
        }
    })();
    unsafe {
        CloseHandle(snapshot);
    }
    result
}

#[cfg(feature = "full")]
#[cfg(unix)]
fn read_hermes_output(mut pipe: impl Read + AsRawFd, deadline: Instant) -> io::Result<Vec<u8>> {
    let fd = pipe.as_raw_fd();
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    let mut bytes = Vec::new();
    let mut chunk = [0_u8; 8192];
    loop {
        match pipe.read(&mut chunk) {
            Ok(0) => return Ok(bytes),
            Ok(count) => {
                bytes.extend_from_slice(&chunk[..count]);
                if bytes.len() as u64 > HERMES_COMMAND_OUTPUT_BYTES {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "Hermes output exceeds 4 MiB",
                    ));
                }
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "Hermes output pipe did not close before the command deadline",
                    ));
                }
                let timeout_ms =
                    remaining.as_millis().max(1).min(libc::c_int::MAX as u128) as libc::c_int;
                let mut descriptor =
                    libc::pollfd { fd, events: libc::POLLIN | libc::POLLHUP, revents: 0 };
                let ready = unsafe { libc::poll(&mut descriptor, 1, timeout_ms) };
                if ready < 0 {
                    let error = io::Error::last_os_error();
                    if error.kind() != io::ErrorKind::Interrupted {
                        return Err(error);
                    }
                } else if ready == 0 {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "Hermes output pipe did not close before the command deadline",
                    ));
                }
            }
            Err(error) => return Err(error),
        }
    }
}

#[cfg(feature = "full")]
#[cfg(not(unix))]
fn read_hermes_output(mut pipe: impl Read, _deadline: Instant) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    pipe.by_ref().take(HERMES_COMMAND_OUTPUT_BYTES + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > HERMES_COMMAND_OUTPUT_BYTES {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "Hermes output exceeds 4 MiB"));
    }
    Ok(bytes)
}

#[cfg(feature = "full")]
fn run_hermes_command(binary: &Path, args: &[&str]) -> anyhow::Result<Output> {
    run_hermes_command_with_timeout(binary, args, HERMES_COMMAND_TIMEOUT)
}

#[cfg(feature = "full")]
type HermesOutputReader = std::thread::JoinHandle<io::Result<Vec<u8>>>;

#[cfg(feature = "full")]
struct HermesReapState {
    child: Mutex<Option<Child>>,
    #[cfg(unix)]
    child_exit: Mutex<Option<UnixChildExitSignal>>,
}

#[cfg(feature = "full")]
impl HermesReapState {
    fn new(child: Child, #[cfg(unix)] child_exit: Option<UnixChildExitSignal>) -> Self {
        Self {
            child: Mutex::new(Some(child)),
            #[cfg(unix)]
            child_exit: Mutex::new(child_exit),
        }
    }

    fn reap(&self) {
        #[cfg(unix)]
        if let Some(child_exit) =
            self.child_exit.lock().expect("Hermes exit observer mutex poisoned").take()
        {
            child_exit.finish();
        }
        let child = self.child.lock().expect("Hermes reaper mutex poisoned").take();
        if let Some(mut child) = child {
            let _ = child.wait();
        }
    }

    fn handoff_reap(&self) {
        #[cfg(unix)]
        let child_exit =
            self.child_exit.lock().expect("Hermes exit observer mutex poisoned").take();
        let child = self.child.lock().expect("Hermes reaper mutex poisoned").take();

        #[cfg(unix)]
        if let Some(child_exit) = child_exit {
            // The exit observer already owns the child's PID wait path. It
            // can block in waitpid without extending this timeout caller.
            child_exit.reap();
            drop(child);
            return;
        }

        // This is only a defensive path. Unix commands install an exit
        // observer before reaching the timeout branch. On Windows, closing
        // the process handle after a nonblocking probe leaves termination to
        // the kernel without making the timeout caller wait.
        if let Some(mut child) = child {
            let _ = child.try_wait();
        }
    }
}

#[cfg(feature = "full")]
fn spawn_hermes_reaper(state: Arc<HermesReapState>) -> io::Result<()> {
    let reaper_state = Arc::clone(&state);
    if hermes_reaper_spawn_should_fail() {
        drop(reaper_state);
        return Err(io::Error::other("forced Hermes reaper spawn failure"));
    }
    std::thread::Builder::new()
        .name("hermes-command-reaper".into())
        .spawn(move || reaper_state.reap())
        .map(|_| ())
}

#[cfg(feature = "full")]
#[cfg(unix)]
fn cleanup_hermes_start_failure(
    child: &mut Child,
    tree: &mut UnixProcessScope,
    child_exit: &mut Option<UnixChildExitSignal>,
    reader: Option<HermesOutputReader>,
) {
    tree.terminate();
    let _ = child.kill();
    if let Some(child_exit) = child_exit.take() {
        child_exit.finish();
    }
    let _ = child.wait();
    if let Some(reader) = reader {
        let _ = reader.join();
    }
}

#[cfg(feature = "full")]
#[cfg(windows)]
fn cleanup_hermes_start_failure(
    child: &mut Child,
    job: &HermesWindowsJob,
    reader: Option<HermesOutputReader>,
) {
    job.terminate();
    let _ = child.kill();
    let _ = child.wait();
    if let Some(reader) = reader {
        let _ = reader.join();
    }
}

#[cfg(feature = "full")]
fn run_hermes_command_with_timeout(
    binary: &Path,
    args: &[&str],
    timeout: Duration,
) -> anyhow::Result<Output> {
    let deadline = Instant::now() + timeout;
    #[cfg(unix)]
    let mut tree = UnixProcessScope::prepare().context("prepare Hermes process scope")?;
    #[cfg(unix)]
    let mut command = UnixProcessScope::suspended_command(binary);
    #[cfg(not(unix))]
    let mut command = Command::new(binary);
    command.args(args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    #[cfg(unix)]
    command.process_group(0);
    #[cfg(windows)]
    command.creation_flags(CREATE_SUSPENDED);
    #[cfg(unix)]
    tree.configure(&mut command);
    let mut child = command.spawn().with_context(|| format!("run {}", binary.display()))?;
    #[cfg(test)]
    publish_hermes_test_child(child.id());
    #[cfg(unix)]
    if let Err(error) = tree.bind(child.id()) {
        tree.terminate_until(deadline);
        let _ = child.kill();
        let _ = child.wait();
        return Err(error).context("track Hermes process scope");
    }
    #[cfg(unix)]
    let mut child_exit = match UnixChildExitSignal::observe(child.id()) {
        Ok(child_exit) => Some(child_exit),
        Err(error) => {
            tree.terminate_until(deadline);
            let _ = child.kill();
            let _ = child.wait();
            return Err(error).context("observe Hermes process exit");
        }
    };
    #[cfg(windows)]
    let job = match HermesWindowsJob::assign_and_resume(&child) {
        Ok(job) => job,
        Err(error) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(error).context("isolate Hermes process tree");
        }
    };
    let stdout_pipe = match child.stdout.take() {
        Some(stdout) => stdout,
        None => {
            #[cfg(unix)]
            cleanup_hermes_start_failure(&mut child, &mut tree, &mut child_exit, None);
            #[cfg(windows)]
            cleanup_hermes_start_failure(&mut child, &job, None);
            anyhow::bail!("Hermes stdout pipe is unavailable");
        }
    };
    let stderr_pipe = match child.stderr.take() {
        Some(stderr) => stderr,
        None => {
            #[cfg(unix)]
            cleanup_hermes_start_failure(&mut child, &mut tree, &mut child_exit, None);
            #[cfg(windows)]
            cleanup_hermes_start_failure(&mut child, &job, None);
            anyhow::bail!("Hermes stderr pipe is unavailable");
        }
    };
    let stdout = match std::thread::Builder::new()
        .name("hermes-command-stdout".into())
        .spawn(move || read_hermes_output(stdout_pipe, deadline))
    {
        Ok(stdout) => stdout,
        Err(error) => {
            #[cfg(unix)]
            cleanup_hermes_start_failure(&mut child, &mut tree, &mut child_exit, None);
            #[cfg(windows)]
            cleanup_hermes_start_failure(&mut child, &job, None);
            return Err(error).context("start Hermes stdout reader");
        }
    };
    let stderr = match std::thread::Builder::new()
        .name("hermes-command-stderr".into())
        .spawn(move || read_hermes_output(stderr_pipe, deadline))
    {
        Ok(stderr) => stderr,
        Err(error) => {
            #[cfg(unix)]
            cleanup_hermes_start_failure(&mut child, &mut tree, &mut child_exit, Some(stdout));
            #[cfg(windows)]
            cleanup_hermes_start_failure(&mut child, &job, Some(stdout));
            return Err(error).context("start Hermes stderr reader");
        }
    };
    #[cfg(unix)]
    let status = match child_exit.as_ref().expect("Unix child exit observer").wait_until(deadline) {
        Ok(true) => {
            tree.terminate_until(deadline);
            child_exit.take().expect("Unix child exit observer").finish();
            Some(child.wait()?)
        }
        Ok(false) => {
            tree.terminate_until(deadline);
            None
        }
        Err(error) => {
            tree.terminate_until(deadline);
            let _ = child.kill();
            child_exit.take().expect("Unix child exit observer").finish();
            let _ = child.wait();
            return Err(error).context("wait for Hermes process exit");
        }
    };
    #[cfg(not(unix))]
    let status = {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() { None } else { child.wait_timeout(remaining)? }
    };
    #[cfg(windows)]
    job.terminate();
    let timed_out = status.is_none();
    if timed_out {
        let _ = child.kill();
        // Keep normal reaping detached so it does not extend the command's
        // absolute deadline. The process scope or Windows job has already
        // issued exact termination. If the OS cannot create that thread, the
        // state below keeps ownership for a nonblocking fallback handoff.
        #[cfg(unix)]
        let reap_state = Arc::new(HermesReapState::new(child, child_exit.take()));
        #[cfg(not(unix))]
        let reap_state = Arc::new(HermesReapState::new(child));
        if spawn_hermes_reaper(Arc::clone(&reap_state)).is_err() {
            // Keep the already-running Unix observer as the owner when the
            // OS cannot create the detached reaper. The handoff is
            // nonblocking, so thread exhaustion cannot extend the deadline.
            reap_state.handoff_reap();
        }
    }
    let stdout = stdout.join().map_err(|_| anyhow::anyhow!("Hermes stdout reader panicked"))?;
    let stderr = stderr.join().map_err(|_| anyhow::anyhow!("Hermes stderr reader panicked"))?;
    if timed_out {
        anyhow::bail!("Hermes command timed out after {} ms", timeout.as_millis());
    }
    let status = status.expect("timed-out Hermes command returned above");
    let stdout = stdout?;
    let stderr = stderr?;
    anyhow::ensure!(Instant::now() <= deadline, "Hermes command output timed out");
    Ok(Output { status, stdout, stderr })
}

#[cfg(feature = "full")]
fn hermes_plugin_enabled(context: &Context) -> anyhow::Result<bool> {
    let binary = find_executable("hermes", context.path.as_deref())
        .context("Hermes Agent executable is unavailable")?;
    let output = run_hermes_command(
        &binary,
        &["plugins", "list", "--enabled", "--user", "--no-bundled", "--json"],
    )?;
    anyhow::ensure!(
        output.status.success(),
        "Hermes plugin status failed: {}",
        String::from_utf8_lossy(&output.stderr).trim()
    );
    let plugins: Value = serde_json::from_slice(&output.stdout).context("decode Hermes plugins")?;
    Ok(plugins.as_array().is_some_and(|plugins| {
        plugins
            .iter()
            .any(|plugin| plugin.get("name").and_then(Value::as_str) == Some("cmux-tui-journal"))
    }))
}

#[cfg(feature = "full")]
fn set_hermes_plugin_enabled(context: &Context, enabled: bool) -> anyhow::Result<()> {
    let binary = find_executable("hermes", context.path.as_deref())
        .context("Hermes Agent executable is unavailable")?;
    let action = if enabled { "enable" } else { "disable" };
    let output = run_hermes_command(&binary, &["plugins", action, "cmux-tui-journal"])
        .with_context(|| format!("run {} plugins {action}", binary.display()))?;
    anyhow::ensure!(
        output.status.success(),
        "Hermes plugin {action} failed: {}",
        String::from_utf8_lossy(&output.stderr).trim()
    );
    Ok(())
}

#[cfg(feature = "full")]
/// A `cmux-tui-hook` beside `current_exe`, else the first one on `PATH`.
pub fn locate_helper_source(current_exe: Option<&Path>) -> Option<PathBuf> {
    current_exe
        .and_then(Path::parent)
        .map(|parent| parent.join("cmux-tui-hook"))
        .filter(|path| is_executable_file(path))
        .or_else(|| find_executable("cmux-tui-hook", std::env::var_os("PATH").as_deref()))
}

#[cfg(feature = "full")]
fn binary_on_path(binary: &str, path: Option<&std::ffi::OsStr>) -> bool {
    find_executable(binary, path).is_some()
}

#[cfg(feature = "full")]
fn find_executable(binary: &str, path: Option<&std::ffi::OsStr>) -> Option<PathBuf> {
    std::env::split_paths(path?)
        .map(|directory| directory.join(binary))
        .find(|candidate| is_executable_file(candidate))
}

#[cfg(feature = "full")]
/// Whether `path` is a regular file with an execute bit (any regular file off Unix).
pub fn is_executable_file(path: &Path) -> bool {
    let Ok(metadata) = fs::metadata(path) else {
        return false;
    };
    if !metadata.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

#[cfg(feature = "full")]
fn install_helper(source: &Path, destination: &Path) -> anyhow::Result<()> {
    let metadata = fs::metadata(source)
        .with_context(|| format!("inspect helper source {}", source.display()))?;
    anyhow::ensure!(metadata.is_file(), "helper source is not a regular file");
    anyhow::ensure!(
        metadata.len() > 0 && metadata.len() <= MAX_HELPER_BYTES,
        "helper source size is invalid"
    );
    let bytes = fs::read(source).with_context(|| format!("read {}", source.display()))?;
    install_helper_bytes(&bytes, destination)
}

#[cfg(feature = "full")]
/// Writes the helper unless an executable copy with these bytes is in place.
fn install_helper_bytes(bytes: &[u8], destination: &Path) -> anyhow::Result<()> {
    ensure_replaceable_target(destination)?;
    if fs::read(destination).ok().as_deref() == Some(bytes) {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;
            if fs::metadata(destination)?.permissions().mode() & 0o111 != 0 {
                return Ok(());
            }
        }
        #[cfg(not(unix))]
        return Ok(());
    }
    atomic_write(destination, bytes, Some(0o755))
}

#[cfg(feature = "full")]
/// The helper script for a host without a standalone `cmux-tui-hook`.
fn helper_launcher_script(executable: &Path) -> anyhow::Result<String> {
    let executable = executable.to_str().context("cmux-tui path is not valid UTF-8")?;
    Ok(format!("#!/bin/sh\nexec {} {HOOK_MODE_ARG} \"$@\"\n", shell_quote(executable)))
}

#[cfg(feature = "full")]
fn install_helper_launcher(executable: &Path, destination: &Path) -> anyhow::Result<()> {
    install_helper_bytes(helper_launcher_script(executable)?.as_bytes(), destination)
}

#[cfg(feature = "full")]
/// `helper` is the installed `cmux-tui-hook` path, which Muse Code's hook
/// commands name directly.
fn install_provider(
    provider: Provider,
    path: &Path,
    from_env_override: bool,
    helper: Option<&Path>,
) -> anyhow::Result<(&'static str, bool)> {
    match provider.format {
        Format::Nested { timeout, .. } | Format::Flat { timeout } => {
            ensure_replaceable_target(path)?;
            let nested = matches!(provider.format, Format::Nested { .. });
            let mut root = read_json_object(path)?;
            let previous_root = root.clone();
            let before = serde_json::to_vec(&root)?;
            rewrite_json_hooks_with_helper(&mut root, provider, nested, timeout, true, helper)?;
            if provider.id == "cursor" && !root.contains_key("version") {
                root.insert("version".into(), Value::from(1));
            }
            // Muse Code refuses every command when settings.json has no
            // schema_version; a file this install creates must carry it.
            if provider.id == "muse" && !root.contains_key("schema_version") {
                root.insert("schema_version".into(), Value::from(1));
            }
            let after = serde_json::to_vec(&root)?;
            let files_changed = !(before == after && path.exists());
            // codex refuses to execute the hooks.json entries until config.toml
            // trusts each one, so installing means keeping both files in sync.
            // Preflight that edit completely BEFORE touching hooks.json: a
            // malformed or unwritable config must fail the install while
            // hooks.json stays byte-identical to its pre-install state.
            let trust = if provider.id == "codex" {
                prepare_codex_trust_state(
                    path,
                    from_env_override,
                    &root,
                    &previous_root,
                    /*install*/ true,
                )?
            } else {
                None
            };
            let previous_hooks = if files_changed { Some(snapshot_file(path)?) } else { None };
            if files_changed {
                let mut encoded = serde_json::to_vec_pretty(&Value::Object(root))?;
                encoded.push(b'\n');
                atomic_write(path, &encoded, Some(0o600))?;
            }
            let trust_changed = match &trust {
                Some(write) => {
                    commit_codex_trust_state_or_rollback(write, path, previous_hooks)?;
                    true
                }
                None => false,
            };
            Ok(("installed", files_changed || trust_changed))
        }
        Format::Plugin { template } => {
            ensure_replaceable_target(path)?;
            if let Ok(existing) = fs::read(path) {
                anyhow::ensure!(
                    is_owned_plugin(&existing),
                    "{} exists and is not owned by cmux-tui",
                    path.display()
                );
                if existing == template.as_bytes() {
                    return Ok(("installed", false));
                }
            }
            atomic_write(path, template.as_bytes(), Some(0o600))?;
            Ok(("installed", true))
        }
        Format::HermesPlugin { module, manifest } => {
            ensure_owned_plugin_directory(path)?;
            let module_path = path.join("__init__.py");
            let manifest_path = path.join("plugin.yaml");
            let before_module = fs::read(&module_path).ok();
            let before_manifest = fs::read(&manifest_path).ok();
            for existing in [&module_path, &manifest_path] {
                if let Ok(content) = fs::read(existing) {
                    anyhow::ensure!(
                        is_owned_plugin(&content),
                        "{} exists and is not owned by cmux-tui",
                        existing.display()
                    );
                }
            }
            // Each install pass writes only a file whose bytes differ, as the Plugin arm does; an
            // unchanged file is still checked as a target atomic_write would replace.
            ensure_replaceable_target(&module_path)?;
            ensure_replaceable_target(&manifest_path)?;
            let module_changed = before_module.as_deref() != Some(module.as_bytes());
            let manifest_changed = before_manifest.as_deref() != Some(manifest.as_bytes());
            if module_changed {
                atomic_write(&module_path, module.as_bytes(), Some(0o600))?;
            }
            if manifest_changed {
                atomic_write(&manifest_path, manifest.as_bytes(), Some(0o600))?;
            }
            Ok(("installed", module_changed || manifest_changed))
        }
        Format::RovoYaml => {
            let existing = fs::read_to_string(path).unwrap_or_default();
            let marker_start = "# cmux hooks rovodev begin";
            let marker_end = "# cmux hooks rovodev end";
            let mut lines: Vec<&str> = existing.lines().collect();
            if let Some(start) = lines.iter().position(|line| line.trim() == marker_start)
                && let Some(end_rel) =
                    lines[start..].iter().position(|line| line.trim() == marker_end)
            {
                lines.drain(start..=start + end_rel);
            }
            if !lines.is_empty() {
                lines.push("");
            }
            lines.push(marker_start);
            lines.push("eventHooks:");
            lines.push("  events:");
            let mut owned = lines.iter().map(|line| (*line).to_string()).collect::<Vec<_>>();
            for event in provider.events {
                let command = hook_command(provider.id, event);
                owned.push(format!("    - name: {event}"));
                owned.push("      commands:".into());
                owned.push(format!("        - command: {command:?}"));
            }
            owned.push(marker_end.into());
            let output = owned.join("\n") + "\n";
            let changed = output.as_bytes() != existing.as_bytes();
            if changed {
                atomic_write(path, output.as_bytes(), Some(0o600))?;
            }
            Ok(("installed", changed))
        }
        Format::KimiToml => {
            let existing = fs::read_to_string(path).unwrap_or_default();
            let start = "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f begin";
            let end = "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f end";
            let mut lines = existing.lines().map(str::to_owned).collect::<Vec<_>>();
            if let Some(index) = lines.iter().position(|line| line.trim() == start)
                && let Some(end_rel) = lines[index..].iter().position(|line| line.trim() == end)
            {
                lines.drain(index..=index + end_rel);
            }
            if !lines.is_empty() && lines.last().is_some_and(|line| !line.is_empty()) {
                lines.push(String::new());
            }
            lines.push(start.into());
            for event in provider.events {
                lines.push("[[hooks]]".into());
                lines.push(format!("event = \"{event}\""));
                lines.push(format!(
                    "command = \"{}\"",
                    hook_command(provider.id, event).replace('\\', "\\\\").replace('"', "\\\"")
                ));
                lines.push("timeout = 5".into());
                lines.push(String::new());
            }
            lines.push(end.into());
            let output = lines.join("\n") + "\n";
            let changed = output.as_bytes() != existing.as_bytes();
            if changed {
                atomic_write(path, output.as_bytes(), Some(0o600))?;
            }
            Ok(("installed", changed))
        }
        Format::AntigravityJson => {
            ensure_replaceable_target(path)?;
            let mut root = read_json_object(path)?;
            let existing = root.clone();
            let mut group = Map::new();
            for event in provider.events {
                let command = hook_command(provider.id, event);
                let hook = json!({"type": "command", "command": command, "timeout": 10});
                let entry = if *event == "PreToolUse" || *event == "PostToolUse" {
                    json!({"matcher": "*", "hooks": [hook]})
                } else {
                    hook
                };
                group.insert((*event).into(), Value::Array(vec![entry]));
            }
            root.insert("cmux".into(), Value::Object(group));
            let output = serde_json::to_vec_pretty(&Value::Object(root))?;
            let old = serde_json::to_vec_pretty(&Value::Object(existing))?;
            let changed = output != old;
            if changed {
                atomic_write(
                    path,
                    &(output.iter().copied().chain(std::iter::once(b'\n')).collect::<Vec<_>>()),
                    Some(0o600),
                )?;
            }
            Ok(("installed", changed))
        }
        Format::KiroGlobalJson { timeout } => {
            ensure_replaceable_target(path)?;
            kiro_global::install(path, timeout)
        }
    }
}

#[cfg(feature = "full")]
fn uninstall_provider(
    provider: Provider,
    path: &Path,
    from_env_override: bool,
) -> anyhow::Result<(&'static str, bool)> {
    match provider.format {
        Format::Nested { .. } | Format::Flat { .. } => {
            ensure_replaceable_target(path)?;
            // Render the cleaned hooks.json without writing it yet, keeping
            // the pre-rewrite content: the trust entries of exactly the hooks
            // being removed are deleted by positional key, whatever hash a
            // codex re-review may have stored for them.
            let mut previous_root = Map::new();
            let pending_hooks = if path.exists() {
                let nested = matches!(provider.format, Format::Nested { .. });
                let mut root = read_json_object(path)?;
                previous_root = root.clone();
                let before = serde_json::to_vec(&root)?;
                rewrite_json_hooks(&mut root, provider, nested, 0, false)?;
                let after = serde_json::to_vec(&root)?;
                if before == after {
                    None
                } else {
                    let mut encoded = serde_json::to_vec_pretty(&Value::Object(root))?;
                    encoded.push(b'\n');
                    Some(encoded)
                }
            } else {
                None
            };
            // Preflight the trust-state cleanup BEFORE touching hooks.json so a
            // malformed config fails the uninstall with hooks.json intact
            // instead of removing hooks while their trust entries linger.
            let trust = if provider.id == "codex" {
                prepare_codex_trust_state(
                    path,
                    from_env_override,
                    &Map::new(),
                    &previous_root,
                    /*install*/ false,
                )?
            } else {
                None
            };
            let files_changed = pending_hooks.is_some();
            let previous_hooks = if files_changed { Some(snapshot_file(path)?) } else { None };
            if let Some(encoded) = &pending_hooks {
                atomic_write(path, encoded, Some(0o600))?;
            }
            let trust_changed = match &trust {
                Some(write) => {
                    commit_codex_trust_state_or_rollback(write, path, previous_hooks)?;
                    true
                }
                None => false,
            };
            Ok(("absent", files_changed || trust_changed))
        }
        Format::Plugin { .. } => {
            ensure_replaceable_target(path)?;
            let Ok(existing) = fs::read(path) else {
                return Ok(("absent", false));
            };
            anyhow::ensure!(
                is_owned_plugin(&existing),
                "{} exists and is not owned by cmux-tui",
                path.display()
            );
            fs::remove_file(path).with_context(|| format!("remove {}", path.display()))?;
            Ok(("absent", true))
        }
        Format::HermesPlugin { .. } => {
            if !path.exists() {
                return Ok(("absent", false));
            }
            remove_owned_plugin_directory(path)?;
            Ok(("absent", true))
        }
        Format::RovoYaml | Format::KimiToml => {
            let Ok(existing) = fs::read_to_string(path) else {
                return Ok(("absent", false));
            };
            let (start, end) = if matches!(provider.format, Format::RovoYaml) {
                ("# cmux hooks rovodev begin", "# cmux hooks rovodev end")
            } else {
                (
                    "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f begin",
                    "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f end",
                )
            };
            let mut lines = existing.lines().map(str::to_owned).collect::<Vec<_>>();
            let mut changed = false;
            if let Some(index) = lines.iter().position(|line| line.trim() == start)
                && let Some(end_rel) = lines[index..].iter().position(|line| line.trim() == end)
            {
                lines.drain(index..=index + end_rel);
                changed = true;
            }
            if changed {
                let output = if lines.is_empty() { String::new() } else { lines.join("\n") + "\n" };
                atomic_write(path, output.as_bytes(), Some(0o600))?;
            }
            Ok(("absent", changed))
        }
        Format::AntigravityJson => {
            let mut root = read_json_object(path)?;
            let changed = root.remove("cmux").is_some();
            if changed {
                let mut output = serde_json::to_vec_pretty(&Value::Object(root))?;
                output.push(b'\n');
                atomic_write(path, &output, Some(0o600))?;
            }
            Ok(("absent", changed))
        }
        Format::KiroGlobalJson { timeout } => {
            ensure_replaceable_target(path)?;
            kiro_global::uninstall(path, timeout)
        }
    }
}

#[cfg(feature = "full")]
fn provider_status(
    provider: Provider,
    path: &Path,
    from_env_override: bool,
) -> anyhow::Result<(&'static str, bool)> {
    let state = match provider.format {
        Format::Nested { .. } | Format::Flat { .. } => {
            if !path.exists() {
                "absent"
            } else {
                let root = read_json_object(path)?;
                let mut state = json_hook_state(&root, provider);
                // hooks.json alone is inert for codex; report partial until the
                // sibling config.toml trusts every installed handler.
                if provider.id == "codex"
                    && state == "installed"
                    && !codex_trust_state_verified(path, from_env_override, &root)
                {
                    state = "partial";
                }
                state
            }
        }
        Format::Plugin { template } => match fs::read(path) {
            Ok(content) if content == template.as_bytes() => "installed",
            Ok(content) if is_owned_plugin(&content) => "partial",
            _ => "absent",
        },
        Format::HermesPlugin { module: expected_module, manifest: expected_manifest } => {
            let module = fs::read(path.join("__init__.py"));
            let manifest = fs::read(path.join("plugin.yaml"));
            match (module, manifest) {
                (Ok(module), Ok(manifest))
                    if module == expected_module.as_bytes()
                        && manifest == expected_manifest.as_bytes() =>
                {
                    "installed"
                }
                (Ok(module), Ok(manifest))
                    if is_owned_plugin(&module) || is_owned_plugin(&manifest) =>
                {
                    "partial"
                }
                _ => "absent",
            }
        }
        Format::RovoYaml => match fs::read_to_string(path) {
            Ok(content) if legacy_hooks::holds_legacy_helper(provider, &content) => "partial",
            Ok(content)
                if content.contains("# cmux hooks rovodev begin")
                    && content.contains("# cmux hooks rovodev end") =>
            {
                "installed"
            }
            Ok(content) if content.contains("cmux hooks rovodev") => "partial",
            _ => "absent",
        },
        Format::KimiToml => match fs::read_to_string(path) {
            Ok(content) if legacy_hooks::holds_legacy_helper(provider, &content) => "partial",
            Ok(content)
                if content
                    .contains("# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f begin")
                    && content
                        .contains("# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f end") =>
            {
                "installed"
            }
            _ => "absent",
        },
        Format::AntigravityJson => match read_json_object(path) {
            Ok(root)
                if root.get("cmux").is_some_and(|group| {
                    legacy_hooks::part_holds_legacy_helper(provider, &group.to_string())
                }) =>
            {
                "partial"
            }
            Ok(root) if root.contains_key("cmux") => "installed",
            _ => "absent",
        },
        Format::KiroGlobalJson { .. } => return kiro_global::status(path),
    };
    Ok((state, false))
}

#[cfg(feature = "full")]
fn read_json_object(path: &Path) -> anyhow::Result<Map<String, Value>> {
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Map::new()),
        Err(error) => return Err(error).with_context(|| format!("read {}", path.display())),
    };
    anyhow::ensure!(bytes.len() as u64 <= MAX_CONFIG_BYTES, "configuration exceeds 16 MiB");
    let value: Value = serde_json::from_slice(&bytes)
        .with_context(|| format!("{} is not valid JSON", path.display()))?;
    value
        .as_object()
        .cloned()
        .with_context(|| format!("{} must contain a JSON object", path.display()))
}

#[cfg(feature = "full")]
fn rewrite_json_hooks(
    root: &mut Map<String, Value>,
    provider: Provider,
    nested: bool,
    timeout: u64,
    install: bool,
) -> anyhow::Result<()> {
    rewrite_json_hooks_with_helper(root, provider, nested, timeout, install, None)
}

#[cfg(feature = "full")]
fn rewrite_json_hooks_with_helper(
    root: &mut Map<String, Value>,
    provider: Provider,
    nested: bool,
    timeout: u64,
    install: bool,
    helper: Option<&Path>,
) -> anyhow::Result<()> {
    let hooks = root.entry("hooks").or_insert_with(|| json!({}));
    let hooks = hooks.as_object_mut().context("agent hooks field must be a JSON object")?;
    // Where each event's first fully-owned group was, so a reinstall puts our
    // group back in that slot instead of behind every other producer's: codex
    // keys hook trust by position, and moving ours shifts theirs off their
    // trusted keys.
    let mut owned_slots = BTreeMap::new();
    for (event, entries) in hooks.iter_mut() {
        if nested {
            if let Some(slot) = rewrite_nested_entries(entries)? {
                owned_slots.insert(event.clone(), slot);
            }
        } else {
            rewrite_flat_entries(entries)?;
        }
    }
    hooks.retain(|_, entries| entries.as_array().is_none_or(|entries| !entries.is_empty()));
    if !install {
        return Ok(());
    }
    for event in provider.events {
        let command = if provider.id == "muse" {
            let helper = helper.context("Muse Code hooks need the installed helper path")?;
            muse_hook_command(helper, event)?
        } else {
            hook_command(provider.id, event)
        };
        let timeout = installed_hook_timeout(provider, event, timeout);
        let entry = if nested {
            let command = if matches!(provider.format, Format::Nested { asynchronous: true, .. })
                && !delivers_messages(provider.id, event)
                && !sync_barrier_event(event)
            {
                json!({"type":"command","command":command,"timeout":timeout,"async":true})
            } else {
                json!({"type":"command","command":command,"timeout":timeout})
            };
            json!({"hooks":[command]})
        } else {
            json!({"command":command,"timeout":timeout})
        };
        hooks.entry(*event).or_insert_with(|| json!([]));
        let entries = hooks
            .get_mut(*event)
            .and_then(Value::as_array_mut)
            .with_context(|| format!("hook event {event:?} must be an array"))?;
        match owned_slots.get(*event) {
            Some(slot) if *slot <= entries.len() => entries.insert(*slot, entry),
            _ => entries.push(entry),
        }
    }
    Ok(())
}

#[cfg(feature = "full")]
/// Removes the owned commands from every group, dropping groups left empty.
/// Returns the position, among the kept groups, of the first group that held
/// only owned commands.
fn rewrite_nested_entries(value: &mut Value) -> anyhow::Result<Option<usize>> {
    let Some(groups) = value.as_array_mut() else {
        return Ok(None);
    };
    let mut rewritten = Vec::with_capacity(groups.len());
    let mut owned_slot = None;
    for mut group in std::mem::take(groups) {
        let Some(group_object) = group.as_object_mut() else {
            rewritten.push(group);
            continue;
        };
        let Some(commands) = group_object.get_mut("hooks").and_then(Value::as_array_mut) else {
            rewritten.push(group);
            continue;
        };
        let was_empty = commands.is_empty();
        rewrite_command_entries(commands);
        if !commands.is_empty() {
            rewritten.push(group);
        } else if !was_empty && owned_slot.is_none() {
            owned_slot = Some(rewritten.len());
        }
    }
    *groups = rewritten;
    Ok(owned_slot)
}

#[cfg(feature = "full")]
fn rewrite_flat_entries(value: &mut Value) -> anyhow::Result<()> {
    if let Some(entries) = value.as_array_mut() {
        rewrite_command_entries(entries);
    }
    Ok(())
}

#[cfg(feature = "full")]
fn rewrite_command_entries(entries: &mut Vec<Value>) {
    let mut rewritten = Vec::with_capacity(entries.len());
    for mut entry in std::mem::take(entries) {
        let command = entry.get("command").and_then(Value::as_str).map(str::to_owned);
        match command.as_deref() {
            Some(command) if is_owned_command(command) => {}
            Some(command) if command.contains("cmux-tui-cmux-irc") => {
                if let Some(object) = entry.as_object_mut() {
                    object.insert(
                        "command".into(),
                        Value::String(command.replace("cmux-tui-cmux-irc", "cmux-irc")),
                    );
                }
                rewritten.push(entry);
            }
            _ => rewritten.push(entry),
        }
    }
    *entries = rewritten;
}

fn is_owned_command(command: &str) -> bool {
    command.contains(COMMAND_MARKER)
        || command.contains(LEGACY_CLASSIC_MUSE_MARKER)
        || command.contains("cmux-tui-agent-hook")
        || (command.contains("cmux-tui-hook") && command.contains("--source"))
}

#[cfg(feature = "full")]
fn is_owned_plugin(content: &[u8]) -> bool {
    [PLUGIN_MARKER.as_bytes(), b"cmux-tui-agent-hook".as_slice(), b"cmux-tui-cmux-irc".as_slice()]
        .into_iter()
        .any(|needle| content.windows(needle.len()).any(|window| window == needle))
}

#[cfg(feature = "full")]
fn ensure_owned_plugin_directory(path: &Path) -> anyhow::Result<()> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error).with_context(|| format!("inspect {}", path.display())),
    };
    anyhow::ensure!(
        !metadata.file_type().is_symlink() && metadata.is_dir(),
        "refusing to replace non-directory {}",
        path.display()
    );
    for entry in fs::read_dir(path).with_context(|| format!("inspect {}", path.display()))? {
        let entry = entry?;
        let name = entry.file_name();
        anyhow::ensure!(
            matches!(name.to_str(), Some("__init__.py" | "plugin.yaml" | "__pycache__")),
            "{} contains an unowned entry",
            path.display()
        );
    }
    Ok(())
}

#[cfg(feature = "full")]
fn remove_owned_plugin_directory(path: &Path) -> anyhow::Result<()> {
    ensure_owned_plugin_directory(path)?;
    for file in [path.join("__init__.py"), path.join("plugin.yaml")] {
        let content = match fs::read(&file) {
            Ok(content) => content,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => {
                return Err(error).with_context(|| format!("read {}", file.display()));
            }
        };
        anyhow::ensure!(is_owned_plugin(&content), "{} is not owned by cmux-tui", file.display());
        fs::remove_file(&file).with_context(|| format!("remove {}", file.display()))?;
    }
    let cache = path.join("__pycache__");
    if cache.exists() {
        let metadata = fs::symlink_metadata(&cache)?;
        anyhow::ensure!(
            !metadata.file_type().is_symlink() && metadata.is_dir(),
            "{} is not an owned cache directory",
            cache.display()
        );
        for entry in fs::read_dir(&cache)? {
            let entry = entry?;
            let name = entry.file_name();
            let name = name.to_str().context("Hermes cache contains a non-UTF-8 entry")?;
            let metadata = entry.metadata()?;
            anyhow::ensure!(
                metadata.is_file() && name.starts_with("__init__.") && name.ends_with(".pyc"),
                "{} contains an unowned entry",
                cache.display()
            );
            fs::remove_file(entry.path())?;
        }
        fs::remove_dir(&cache)?;
    }
    fs::remove_dir(path).with_context(|| format!("remove {}", path.display()))?;
    if let Some(parent) = path.parent() {
        fs::File::open(parent).and_then(|directory| directory.sync_all())?;
    }
    Ok(())
}

#[cfg(feature = "full")]
fn json_hook_state(root: &Map<String, Value>, provider: Provider) -> &'static str {
    let Some(hooks) = root.get("hooks").and_then(Value::as_object) else {
        return "absent";
    };
    let owned = |value: &Value| {
        visit_strings(value, &mut |value| {
            value.contains(COMMAND_MARKER)
                || value.contains(LEGACY_CLASSIC_MUSE_MARKER)
                || value.contains("cmux-tui-agent-hook")
                || value.contains("cmux-tui-cmux-irc")
        })
    };
    let installed =
        provider.events.iter().filter(|event| hooks.get(**event).is_some_and(&owned)).count();
    if installed == provider.events.len() {
        "installed"
    } else if installed == 0 {
        "absent"
    } else {
        "partial"
    }
}

#[cfg(feature = "full")]
fn visit_strings(value: &Value, predicate: &mut impl FnMut(&str) -> bool) -> bool {
    match value {
        Value::String(value) => predicate(value),
        Value::Array(values) => values.iter().any(|value| visit_strings(value, predicate)),
        Value::Object(values) => values.values().any(|value| visit_strings(value, predicate)),
        _ => false,
    }
}

#[cfg(feature = "full")]
/// Muse Code's hook command: the installed helper by absolute path, because
/// Muse clears the hook environment (no `CMUX_TUI_HOOK`), and plain enough
/// for any login shell Muse runs it with (`$SHELL -c`: sh, bash, zsh, fish,
/// nushell). A path of only portable characters stays bare; any other path is
/// single-quoted (every shell above except nushell reads that). The trailing
/// comment carries the ownership marker without an extra argument.
fn muse_hook_command(helper: &Path, event: &str) -> anyhow::Result<String> {
    let helper = helper.to_str().context("the cmux-tui-hook path is not UTF-8")?;
    anyhow::ensure!(
        !helper.contains(['\'', '\\', '\n', '\r']),
        "the cmux-tui-hook path {helper:?} cannot be quoted for every shell"
    );
    let portable =
        helper.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"/._-+".contains(&byte));
    let program = if portable { helper.to_owned() } else { format!("'{helper}'") };
    Ok(format!("{program} muse {event} #{COMMAND_MARKER}"))
}

#[cfg(feature = "full")]
/// How long `provider` waits for the hook command this installer writes for
/// `event` before it gives up on it (and Claude Code shows "A hook didn't
/// answer in time"): the `timeout` written, in the provider's own unit, as a
/// duration. 5 s for a provider or file shape that writes none, the shortest
/// any of them is given. The helper answers inside it (cmux-tui-hook
/// `answer_deadline`).
pub fn installed_hook_wait(provider: &str, event: &str) -> Duration {
    let Some(entry) = PROVIDERS.iter().find(|entry| entry.id == provider) else {
        return Duration::from_secs(COMMAND_HOOK_TIMEOUT_SECONDS);
    };
    match entry.format {
        Format::Nested { timeout, .. } if entry.id == "gemini" => {
            Duration::from_millis(installed_hook_timeout(*entry, event, timeout))
        }
        Format::Nested { timeout, .. } | Format::Flat { timeout } => {
            Duration::from_secs(installed_hook_timeout(*entry, event, timeout))
        }
        Format::AntigravityJson => Duration::from_secs(10),
        _ => Duration::from_secs(COMMAND_HOOK_TIMEOUT_SECONDS),
    }
}

#[cfg(feature = "full")]
/// Pre-tool gates allow time for repo sync. Codex SessionEnd stays below its 3s cap.
fn installed_hook_timeout(provider: Provider, event: &str, timeout: u64) -> u64 {
    if provider.id == "codex" {
        codex_hook_timeout(event)
    } else if provider.id == "claude" && sync_barrier_event(event) {
        90
    } else {
        timeout
    }
}

#[cfg(feature = "full")]
fn codex_hook_timeout(event: &str) -> u64 {
    if sync_barrier_event(event) {
        90
    } else if event == "SessionEnd" {
        CODEX_SESSION_END_TIMEOUT_SECONDS
    } else {
        COMMAND_HOOK_TIMEOUT_SECONDS
    }
}

#[cfg(feature = "full")]
#[cfg(unix)]
/// Claude's hook groups in exactly the shape `agent hook install claude`
/// writes, for a launcher that passes them through `--settings`. With the
/// detached helper available the commands are byte-identical to the installed
/// ones, so Claude Code deduplicates them against a copy in the user's
/// settings. `emit_binary` replaces each command with the CLI's
/// `agent hook emit` for hosts that have no helper.
pub fn claude_session_hook_settings(
    emit_binary: Option<&Path>,
) -> anyhow::Result<Map<String, Value>> {
    let provider = *PROVIDERS
        .iter()
        .find(|provider| provider.id == "claude")
        .context("the claude hook provider is missing")?;
    let Format::Nested { timeout, .. } = provider.format else {
        anyhow::bail!("the claude hook provider must use nested hooks");
    };
    let mut root = Map::new();
    rewrite_json_hooks(&mut root, provider, true, timeout, true)?;
    let Some(binary) = emit_binary else {
        return Ok(root);
    };
    let binary = shell_quote(binary.to_str().context("the cmux-tui path is not UTF-8")?);
    let hooks = root.get_mut("hooks").and_then(Value::as_object_mut).context("hooks missing")?;
    for (event, groups) in hooks.iter_mut() {
        for group in groups.as_array_mut().into_iter().flatten() {
            let handlers = group.get_mut("hooks").and_then(Value::as_array_mut);
            for handler in handlers.into_iter().flatten() {
                if let Some(handler) = handler.as_object_mut() {
                    let timeout = handler.get("timeout").and_then(Value::as_u64).unwrap_or(timeout);
                    let command = emit_hook_command(&binary, provider.id, event, timeout);
                    handler.insert("command".into(), Value::String(command));
                    // The pre-tool helper is synchronous; journal-only events are asynchronous.
                    handler.insert("async".into(), Value::Bool(!sync_barrier_event(event)));
                }
            }
        }
    }
    Ok(root)
}

#[cfg(feature = "full")]
/// Set to [`CLAUDE_PLUGIN_ORIGIN`] by the hook commands of the Claude Code
/// plugin a cmux-tui pane names in `CLAUDE_CODE_PLUGIN_DIRS`, so the helper
/// can tell that copy from the installed one and run only one of them.
pub const CLAUDE_PLUGIN_ORIGIN_ENV: &str = "CMUX_TUI_HOOK_ORIGIN";
#[cfg(feature = "full")]
/// The value of [`CLAUDE_PLUGIN_ORIGIN_ENV`] in the plugin's hook commands.
pub const CLAUDE_PLUGIN_ORIGIN: &str = "claude-plugin";

#[cfg(feature = "full")]
#[cfg(unix)]
/// Claude's hook groups for the cmux-tui Claude Code plugin
/// (`hooks/hooks.json`): the events, timeouts and command shapes of
/// `agent hook install claude`, marked with [`CLAUDE_PLUGIN_ORIGIN_ENV`] and
/// falling back to `helper` (this build's hook helper) when the agent's
/// environment has no `CMUX_TUI_HOOK`. Claude Code runs plugin hooks beside
/// settings hooks without merging identical commands, so the helper skips the
/// plugin copy when the installed copy also runs.
pub fn claude_plugin_hook_settings(helper: &Path) -> anyhow::Result<Map<String, Value>> {
    let helper = helper.to_str().context("the hook helper path is not UTF-8")?;
    let fallback = double_quote(helper);
    let prefix = format!("export {CLAUDE_PLUGIN_ORIGIN_ENV}={CLAUDE_PLUGIN_ORIGIN};");
    let mut root = claude_session_hook_settings(None)?;
    let hooks = root.get_mut("hooks").and_then(Value::as_object_mut).context("hooks missing")?;
    for (event, groups) in hooks.iter_mut() {
        let command = hook_command_with("claude", event, &prefix, &fallback);
        for group in groups.as_array_mut().into_iter().flatten() {
            let handlers = group.get_mut("hooks").and_then(Value::as_array_mut);
            for handler in handlers.into_iter().flatten() {
                if let Some(handler) = handler.as_object_mut() {
                    handler.insert("command".into(), Value::String(command.clone()));
                }
            }
        }
    }
    Ok(root)
}

#[cfg(feature = "full")]
/// `value` as one double-quoted shell word.
#[cfg(unix)]
fn double_quote(value: &str) -> String {
    let mut quoted = String::new();
    quoted.push('"');
    for character in value.chars() {
        if matches!(character, '"' | '\\' | '$' | '`') {
            quoted.push('\\');
        }
        quoted.push(character);
    }
    quoted.push('"');
    quoted
}

#[cfg(feature = "full")]
fn sync_barrier_event(event: &str) -> bool {
    event == "PreToolUse"
}

#[cfg(feature = "full")]
#[cfg(unix)]
/// The fallback for `claude_session_hook_settings`. Pre-tool decisions are
/// preserved; journal receipts from other events are discarded. The emit
/// ends itself at [`emit_deadline_ms`] of the hook's installed `timeout`
/// (seconds), so a stalled daemon never runs the hook past it.
fn emit_hook_command(quoted_binary: &str, provider: &str, event: &str, timeout: u64) -> String {
    if sync_barrier_event(event) {
        return format!(
            "{quoted_binary} {HOOK_MODE_ARG} {provider} {event}||exit 2;#{COMMAND_MARKER}"
        );
    }
    format!(
        "{quoted_binary} agent hook emit --source {} --event {} --deadline-ms {} >/dev/null 2>&1||:;echo {{}};#{COMMAND_MARKER}",
        shell_quote(provider),
        shell_quote(event),
        emit_deadline_ms(timeout),
    )
}

#[cfg(feature = "full")]
/// When a hook installed with `timeout_seconds` answers: the timeout minus a
/// tenth, the margin held between 1.5 s and 5 s (5 s gives 3.5 s, 3 s gives
/// 1.5 s, 90 s gives 85 s), the rule the hook helper and leo-workspace#10655 use.
pub fn emit_deadline_ms(timeout_seconds: u64) -> u64 {
    let timeout = timeout_seconds.saturating_mul(1000);
    let margin = (timeout / 10).clamp(1500, 5000);
    timeout.saturating_sub(margin).max(500)
}

#[cfg(feature = "full")]
/// Codex's shared app-server may run hooks without the launching terminal's
/// environment. Carry that route in the command (`CMUX_TUI_HOOK_ROUTE=launch`
/// marks it as this launch's own, which the helper still trusts below the
/// daemon), using the embedded helper
/// so hosts deployed with only the cmux-tui binary work too. Like
/// `hook_command`, an event that delivers messages lets the helper print the
/// reply itself and echoes `{}` only when the helper fails.
#[cfg(unix)]
fn codex_contextual_hook_command(
    event: &str,
    socket: &Path,
    terminal: &str,
    launcher: &Path,
) -> String {
    // SessionStart prints the session context (cmux-tui-hook
    // session_context.rs) for this launch's hooks only, so only these
    // commands let the helper answer it.
    let reply = if sync_barrier_event(event) {
        "||exit 2"
    } else if delivers_messages("codex", event) || event == "SessionStart" {
        "||echo {}"
    } else {
        "||:;echo {}"
    };
    let stderr = if sync_barrier_event(event) { "" } else { " 2>/dev/null" };
    format!(
        "CMUX_TUI_HOOK_ROUTE=launch CMUX_TUI_SOCKET={} CMUX_TUI_TERMINAL_ID={} {} {HOOK_MODE_ARG} codex {}{stderr}{reply};#{COMMAND_MARKER}",
        shell_quote(&socket.to_string_lossy()),
        shell_quote(terminal),
        shell_quote(&launcher.to_string_lossy()),
        shell_quote(event),
    )
}

#[cfg(feature = "full")]
/// Session flags have their own config layer in Codex 0.162. Trust only the
/// commands generated here, leaving all other hooks' trust decisions intact.
/// Codex appends hooks from lower layers, so disable the installed cmux copies
/// for this invocation instead of sending each event twice.
///
/// Codex splits a `-c` key on every `.`, even inside TOML quotes
/// (codex-rs/config/src/overrides.rs `apply_toml_override`), and every state
/// key contains one (`config.toml`, `hooks.json`). The whole state therefore
/// goes in one inline-table value at `hooks.state`, which Codex merges with
/// the persistent config's trust instead of replacing it.
#[cfg(unix)]
pub fn codex_session_hook_settings(
    socket: &Path,
    terminal: &str,
    launcher: &Path,
) -> anyhow::Result<Vec<String>> {
    let context = Context::runtime()?;
    codex_session_hook_settings_with_context(socket, terminal, launcher, &context)
}

#[cfg(feature = "full")]
#[cfg(unix)]
fn codex_session_hook_settings_with_context(
    socket: &Path,
    terminal: &str,
    launcher: &Path,
    context: &Context,
) -> anyhow::Result<Vec<String>> {
    let mut settings = Vec::new();
    let provider = PROVIDERS
        .iter()
        .copied()
        .find(|provider| provider.id == "codex")
        .ok_or_else(|| anyhow::anyhow!("the codex hook provider is missing"))?;
    let path = context.provider_path(provider);
    let root = read_json_object(&path)?;
    let key_path =
        codex_hook_state_key_path(&path, context.provider_path_from_env_override(provider));
    // Codex 0.162 treats each `hooks.state` override as the complete state
    // entry.  The disabled entries below therefore replace (rather than
    // merge with) the persisted table, and would otherwise discard the
    // trusted hash for every installed hook.  Preserve a hash only when it
    // still matches the current hooks.json identity: a user edit must keep
    // prompting for review instead of inheriting trust for the old command.
    let expected_trust = codex_present_expected_trust_entries(&key_path, &root)?;
    let persisted_trust = codex_persisted_trust_hashes(
        &path.parent().context("codex hooks path has no parent")?.join(CODEX_CONFIG_FILE),
        &expected_trust,
    );
    let mut state = toml_edit::InlineTable::new();
    for key in codex_owned_entry_keys(&key_path, &root) {
        let mut entry = toml_edit::InlineTable::new();
        entry.insert("enabled", false.into());
        if let Some(hash) = persisted_trust.get(&key) {
            entry.insert("trusted_hash", hash.clone().into());
        }
        state.insert(&key, entry.into());
    }
    for event in CODEX_EVENTS {
        let command = codex_contextual_hook_command(event, socket, terminal, launcher);
        let flag = codex_session_flag_hook(event, &command, codex_hook_timeout(event))?;
        settings.push(flag.setting);
        let mut entry = toml_edit::InlineTable::new();
        entry.insert("trusted_hash", flag.trusted_hash.into());
        state.insert(flag.state_key, entry.into());
    }
    settings.push(format!("hooks.state={state}"));
    Ok(settings)
}

#[cfg(feature = "full")]
/// Returns persisted trust hashes for the current cmux-owned hook identities.
/// Invalid or inaccessible config is ignored: the wrapper can still launch,
/// and Codex will show its normal review prompt for entries it cannot prove.
#[cfg(unix)]
fn codex_persisted_trust_hashes(
    config_path: &Path,
    expected: &BTreeMap<String, String>,
) -> BTreeMap<String, String> {
    let Ok(Some(text)) = read_codex_config_text(config_path) else {
        return BTreeMap::new();
    };
    let Ok(document) = text.parse::<toml_edit::DocumentMut>() else {
        return BTreeMap::new();
    };
    let Some(state) = document
        .as_table()
        .get("hooks")
        .and_then(toml_edit::Item::as_table_like)
        .and_then(|hooks| hooks.get("state"))
        .and_then(toml_edit::Item::as_table_like)
    else {
        return BTreeMap::new();
    };
    expected
        .iter()
        .filter_map(|(key, expected_hash)| {
            let hash = state
                .get(key)
                .and_then(toml_edit::Item::as_table_like)
                .and_then(|entry| entry.get("trusted_hash"))
                .and_then(toml_edit::Item::as_str)?;
            (hash == expected_hash).then(|| (key.clone(), hash.to_owned()))
        })
        .collect()
}

#[cfg(feature = "full")]
/// The command shape before the tmux fallback. Its codex trust hashes stay
/// cmux-owned so an upgrade replaces them instead of leaving them behind.
fn legacy_hook_command(provider: &str, event: &str) -> String {
    format!(
        "\"${{CMUX_TUI_HOOK:-:}}\" {} {} 2>/dev/null||:;echo {{}};#{COMMAND_MARKER}",
        shell_quote(provider),
        shell_quote(event),
    )
}

#[cfg(feature = "full")]
/// Single-quotes a value for a POSIX shell command line.
pub fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

#[cfg(feature = "full")]
/// The durable syncs [`atomic_write`] makes, counted per thread for tests.
mod durable_syncs {
    use std::cell::Cell;
    use std::fs::File;
    use std::io;

    thread_local! {
        /// Durable syncs made on this thread (a file or its folder each).
        static SYNCS: Cell<u64> = const { Cell::new(0) };
    }

    pub(super) fn on_this_thread() -> u64 {
        SYNCS.with(Cell::get)
    }

    pub(super) fn sync(file: &File) -> io::Result<()> {
        SYNCS.with(|syncs| syncs.set(syncs.get() + 1));
        file.sync_all()
    }
}

#[cfg(feature = "full")]
/// The durable syncs [`atomic_write`] made on this thread so far: a test reads it around a
/// write path to tell a durable write from a replaceable one.
#[doc(hidden)]
pub fn durable_syncs_on_this_thread() -> u64 {
    durable_syncs::on_this_thread()
}

#[cfg(feature = "full")]
/// Replaces `path` through a synced temporary file and rename, with an optional Unix mode.
pub fn atomic_write(path: &Path, bytes: &[u8], mode: Option<u32>) -> anyhow::Result<()> {
    replace_file(path, bytes, mode, true)
}

#[cfg(feature = "full")]
/// [`atomic_write`] for a file its writer checks and rewrites when it differs (a build's
/// launchers, shims and plugin, written at every start): replaced through a rename, so a
/// reader sees the old or the new file, but not synced. A crash can leave it empty or old,
/// and the next start rewrites it. A durable sync is a full fsync of the drive on macOS,
/// which waits for every other write the drive has queued: one took 2.2 s of a 2.3 s
/// first start on a fleet Mac (2026-11-09).
pub fn replace_rewritable_file(path: &Path, bytes: &[u8], mode: Option<u32>) -> anyhow::Result<()> {
    replace_file(path, bytes, mode, false)
}

#[cfg(feature = "full")]
fn replace_file(path: &Path, bytes: &[u8], mode: Option<u32>, durable: bool) -> anyhow::Result<()> {
    ensure_replaceable_target(path)?;
    let parent = path.parent().context("installation path has no parent")?;
    fs::create_dir_all(parent).with_context(|| format!("create {}", parent.display()))?;
    let mut random = [0_u8; 8];
    getrandom::fill(&mut random).context("allocate atomic file identity")?;
    let suffix = random.iter().map(|byte| format!("{byte:02x}")).collect::<String>();
    let name = path.file_name().and_then(|name| name.to_str()).context("invalid file name")?;
    let temporary = parent.join(format!(".{name}.cmux-tui-{suffix}"));
    let result = (|| -> anyhow::Result<()> {
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        if let Some(mode) = mode {
            use std::os::unix::fs::OpenOptionsExt as _;
            options.mode(mode);
        }
        let mut file =
            options.open(&temporary).with_context(|| format!("create {}", temporary.display()))?;
        file.write_all(bytes)?;
        if durable {
            durable_syncs::sync(&file)?;
        }
        drop(file);
        #[cfg(unix)]
        if let Some(mode) = mode {
            use std::os::unix::fs::PermissionsExt as _;
            fs::set_permissions(&temporary, fs::Permissions::from_mode(mode))?;
        }
        fs::rename(&temporary, path).with_context(|| format!("replace {}", path.display()))?;
        if durable {
            fs::File::open(parent)
                .and_then(|directory| durable_syncs::sync(&directory))
                .with_context(|| format!("sync {}", parent.display()))?;
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

#[cfg(test)]
mod lean_codex_helpers_tests {
    use std::path::Path;

    #[test]
    fn codex_markers_and_trust_hash_work_without_full_feature() {
        assert!(crate::is_owned_hook_command("cmux-tui-journal-hook --event stop"));
        assert!(!crate::is_owned_hook_command("echo hello"));
        let hash =
            crate::codex_hook_trust_hash("Stop", None, "echo hi", Some(5), false, None, None);
        assert!(hash.starts_with("sha256:") && hash.len() == 71, "unexpected hash: {hash}");
        let path = Path::new("/tmp/codex-hooks.json");
        assert_eq!(crate::codex_hook_state_key_path(path, false), path);
    }
}

#[cfg(feature = "full")]
#[cfg(test)]
mod tests;
