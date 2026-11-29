//! The session host's exact command line and environment, pure.
//!
//! Must stay equal to `cmuxTuiDaemonCommand()` in
//! `web/services/vms/drivers/cmuxTuiDaemon.ts` and to `start_daemon` in
//! `cmux-devbox-boot`: the driver's probes read `/proc/<pid>/cmdline`,
//! `comm` and `environ` of this process, and a Cloud machine upgrades the
//! session host in place under whatever supervisor started it
//! (docs/cloud-guest-upgrades.md). The shell version `exec`s the binary
//! after `setpriv`, so the session host is the supervisor's direct child;
//! the agent spawns it the same way without a shell.

use std::path::{Path, PathBuf};

use crate::remote_entry::RemoteEntry;

/// The session name every Cloud machine uses.
pub const SESSION: &str = "cloud";
/// argv[1] of a terminal host process (cmux-tui `__terminal-host`).
pub const TERMINAL_HOST_ARG: &str = "__terminal-host";
/// The work user of the image (`DEVBOX_WORK_USER`).
pub const WORK_USER: &str = "cmux";
pub const WORK_HOME: &str = "/home/cmux";
pub const ROOT_HOME: &str = "/root";
/// The first argv elements after the binary that identify the session host.
const IDENTITY_ARGS: [&str; 4] = ["server", "start", "--session", SESSION];

/// Which home and user the session host runs as (`daemon-layout` marker).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LayoutKind {
    /// The image's work user with passwordless sudo.
    User,
    /// A machine from an image baked before the work user existed.
    Root,
}

impl LayoutKind {
    pub fn as_str(self) -> &'static str {
        match self {
            LayoutKind::User => "user",
            LayoutKind::Root => "root",
        }
    }
}

/// The selected layout with resolved ids.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DaemonLayout {
    pub kind: LayoutKind,
    pub user: String,
    pub uid: u32,
    pub gid: u32,
    /// Supplementary groups (`setpriv --init-groups`).
    pub groups: Vec<u32>,
    pub home: PathBuf,
    pub bin: PathBuf,
}

/// The binary path for a daemon home (`cmuxTuiBinaryPath`).
pub fn binary_path(home: &Path) -> PathBuf {
    home.join(".cmux/bin/cmux-tui")
}

/// Tells the session host it is a Cloud machine's (cmux-tui `startup_env`
/// takes it out of its environment at start, so no terminal inherits it).
pub const CLOUD_SESSION_BOOTSTRAP_ENV: &str = "CMUX_TUI_CLOUD_SESSION_BOOTSTRAP";

/// Everything needed to spawn the session host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DaemonSpec {
    pub program: PathBuf,
    pub args: Vec<String>,
    pub cwd: PathBuf,
    /// Set on top of [`inherited_env`] (the rest of the agent's
    /// environment is cleared), in this order.
    pub set_env: Vec<(String, String)>,
    pub uid: u32,
    pub gid: u32,
    pub groups: Vec<u32>,
}

/// The spec for `layout`. `template_bound_file` is `/run/cmux/bound`
/// (under the agent's root).
pub fn daemon_spec(
    layout: &DaemonLayout,
    remote_entry: &RemoteEntry,
    template_bound_file: &Path,
) -> DaemonSpec {
    let mut set_env: Vec<(String, String)> = vec![
        // Warm template terminal (cmux-devbox-boot exports these; the
        // session host strips them from its own environment at start).
        ("CMUX_TUI_ADOPT_TEMPLATE_TERMINAL".into(), "1".into()),
        ("CMUX_TUI_TEMPLATE_BOUND_FILE".into(), template_bound_file.display().to_string()),
        ("CMUX_TUI_TEMPLATE_WORKSPACE_NAME".into(), "Cloud".into()),
        ("HOME".into(), layout.home.display().to_string()),
    ];
    if layout.kind == LayoutKind::User {
        set_env.push(("USER".into(), layout.user.clone()));
        set_env.push(("LOGNAME".into(), layout.user.clone()));
        set_env.push(("SHELL".into(), "/bin/bash".into()));
    }
    // CMUX_TUI_DAEMON_TERMINAL_ENV. No TERM_PROGRAM_VERSION: the daemon sets
    // cmux's own on every terminal child (`cmux_pty::TERMINAL_IDENTITY`).
    set_env.push(("TERM".into(), "xterm-256color".into()));
    set_env.push(("TERM_PROGRAM".into(), "cmux".into()));
    // A Cloud edge entry (enrolled or the old trusted carrier) owns the Cloud
    // session shape: workspace-1 and ~/work at start. This used to ride the
    // trusted-carrier flag, which tied a session bootstrap to network-reach
    // authority; the enrolled entry needs the bootstrap without that authority.
    if remote_entry.is_cloud_edge() {
        set_env.push((CLOUD_SESSION_BOOTSTRAP_ENV.into(), "1".into()));
    }
    let mut args: Vec<String> = IDENTITY_ARGS.iter().map(|s| (*s).to_owned()).collect();
    args.extend(remote_entry.args());
    DaemonSpec {
        program: layout.bin.clone(),
        args,
        cwd: layout.home.clone(),
        set_env,
        uid: layout.uid,
        gid: layout.gid,
        groups: layout.groups.clone(),
    }
}

/// The session host's mux socket for the work user `uid`: cmux-tui's default
/// socket of [`SESSION`] (`<runtime base>/cmux-tui-<uid>/cloud.sock`) with the
/// runtime base `/tmp`, because neither `XDG_RUNTIME_DIR` nor `TMPDIR` reaches
/// the session host ([`inherited_env`]) and [`daemon_spec`] passes no
/// `--socket`.
pub fn session_socket(uid: u32) -> PathBuf {
    PathBuf::from(format!("/tmp/cmux-tui-{uid}/{SESSION}.sock"))
}

/// The ssh backup carrier's forced command: cmux-platform writes it as the
/// carrier key's `command=` (cmux-platform#1032), and must keep it equal to
/// this. `remote-link` attaches to [`session_socket`] (never starting a
/// second owner there) and, with the session host's `HOME` and no state
/// override, to the link socket of the remote daemon running inside the
/// session host. That is the daemon the relay carrier (`--relay`,
/// [`crate::carrier_entry`]) lands on, with its acpmux bridge, so a client
/// that fails over from the relay to ssh resumes the same acpmux sessions by
/// seq. ssh logs in as the work user, so only the user layout has one.
pub fn ssh_carrier_command(layout: &DaemonLayout) -> Option<Vec<String>> {
    (layout.kind == LayoutKind::User).then(|| {
        vec![
            layout.bin.display().to_string(),
            "remote-link".to_owned(),
            "--stdio".to_owned(),
            "--session".to_owned(),
            SESSION.to_owned(),
            "--mux-socket".to_owned(),
            session_socket(layout.uid).display().to_string(),
        ]
    })
}

/// The default `PATH` when the agent has none.
pub const DEFAULT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

/// The agent environment the session host (and so every pane) may see:
/// `PATH`, `LANG`, `LANGUAGE`, `LC_*`, `TZ`, `CMUX_TUI_*` settings except
/// `CMUX_TUI_REMOTE_WS*` (the remote entry comes only from the host config),
/// and the image's agent tool settings `CMUX_AGENT_TOOLS_*` and
/// `CMUX_BROWSER_HOST_*` (the baked unit sets them for every terminal).
/// The three non-secret `CMUX_PLATFORM_*` scope fields come from trusted host provisioning;
/// keep the logical machine identity through daemon spawn, never infer it from a carrier ID.
/// Service-manager variables (`INVOCATION_ID`, `JOURNAL_STREAM`,
/// `NOTIFY_SOCKET`, `LISTEN_*`) and `CMUX_SERVER_MODE` never pass.
pub fn inherited_env(vars: impl IntoIterator<Item = (String, String)>) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = vars
        .into_iter()
        .filter(|(k, _)| {
            matches!(
                k.as_str(),
                "PATH"
                    | "LANG"
                    | "LANGUAGE"
                    | "TZ"
                    | "CMUX_PLATFORM_ORIGIN"
                    | "CMUX_PLATFORM_WORKSPACE_ID"
                    | "CMUX_PLATFORM_MACHINE_ID"
            ) || k.starts_with("LC_")
                || (k.starts_with("CMUX_TUI_") && !k.starts_with("CMUX_TUI_REMOTE_WS"))
                || k.starts_with("CMUX_AGENT_TOOLS_")
                || k.starts_with("CMUX_BROWSER_HOST_")
        })
        .collect();
    if !out.iter().any(|(k, _)| k == "PATH") {
        out.push(("PATH".to_owned(), DEFAULT_PATH.to_owned()));
    }
    out
}

/// `argv` is a session host started from `bin`: an element equal to `bin`
/// at index 0 (the binary itself) or 1 (an interpreter running it),
/// followed by exactly `server start --session cloud`. Element-wise, never
/// a substring match of the joined command line.
pub fn is_session_host_argv(argv: &[String], bin: &Path) -> bool {
    let Some(bin) = bin.to_str() else { return false };
    (0..=1).any(|i| {
        argv.get(i).is_some_and(|a| a == bin)
            && argv
                .get(i + 1..i + 1 + IDENTITY_ARGS.len())
                .is_some_and(|args| args.iter().zip(IDENTITY_ARGS).all(|(a, b)| a == b))
    })
}

/// `argv` is a terminal host process: a `cmux-tui` binary (any build,
/// any path: hosts outlive in-place upgrades) with `__terminal-host` as
/// its first argument.
pub fn is_terminal_host_argv(argv: &[String]) -> bool {
    let binary = argv.first().and_then(|a| Path::new(a).file_name()).and_then(|n| n.to_str());
    binary == Some("cmux-tui") && argv.get(1).is_some_and(|a| a == TERMINAL_HOST_ARG)
}

/// Splits `/proc/<pid>/cmdline`.
pub fn split_cmdline(raw: &[u8]) -> Vec<String> {
    raw.split(|b| *b == 0)
        .filter(|part| !part.is_empty())
        .map(|part| String::from_utf8_lossy(part).into_owned())
        .collect()
}

/// `host_pid` of a terminal host record (`TerminalHostRecord`).
pub fn record_host_pid(json: &str) -> Option<u32> {
    let value: serde_json::Value = serde_json::from_str(json).ok()?;
    let pid = value.get("host_pid")?.as_u64()?;
    u32::try_from(pid).ok().filter(|pid| *pid > 1)
}

#[cfg(test)]
#[path = "daemon_spec_tests.rs"]
mod tests;
