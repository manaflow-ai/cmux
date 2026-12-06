//! Lifecycle CLI (`cmuxd --session <S> --json server ensure|status|stop`) for `CmuxNextDaemon`.

use crate::compat_v12::tree::CMUXD_BUILD_ID;
use cmuxd_net::connect_local_raw;
use serde_json::{Value, json};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

/// Parsed `server <subcommand>` request from `cmuxd` argv.
#[derive(Debug, Clone)]
pub struct ServerCliCommand {
    pub action: ServerAction,
    pub session: String,
    pub socket: PathBuf,
    pub state_dir: Option<PathBuf>,
    pub json_output: bool,
    pub install_key_stdin: bool,
    pub exit_with_pid: Option<u32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServerAction {
    Ensure,
    Status,
    Stop,
    PremigrateRegistry,
}

/// Deterministic per-session local socket path honoring `TMPDIR` and `CMUX_TUI_RUNTIME_SCOPE`.
pub fn session_socket_path(session: &str) -> PathBuf {
    if let Ok(explicit) = std::env::var("CMUXD_SOCKET_PATH")
        && !explicit.is_empty()
    {
        return PathBuf::from(explicit);
    }
    #[cfg(windows)]
    {
        let clean = sanitize_component(session);
        PathBuf::from(format!(r"\\.\pipe\cmuxd-v2-{clean}"))
    }
    #[cfg(unix)]
    {
        let base = std::env::var("TMPDIR")
            .ok()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "/tmp".to_string());
        let scope = std::env::var("CMUX_TUI_RUNTIME_SCOPE")
            .ok()
            .filter(|s| !s.is_empty())
            .map(|s| format!("{}-", sanitize_component(&s)))
            .unwrap_or_default();
        let clean = sanitize_component(session);
        let dir = PathBuf::from(&base).join("cmuxd-v2");
        let candidate = dir.join(format!("{scope}{clean}.sock"));
        // macOS `sockaddr_un.sun_path` is strictly 104 bytes (including NUL).
        let path = if candidate.as_os_str().len() <= 92 {
            candidate
        } else {
            let digest = short_hash(&format!("{scope}{clean}"));
            let compact = dir.join(format!("c2-{digest}.sock"));
            if compact.as_os_str().len() <= 92 {
                compact
            } else {
                PathBuf::from("/tmp/cmuxd-v2").join(format!("c2-{digest}.sock"))
            }
        };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        path
    }
}

/// Resolve durable state dir from explicit flag, `CMUX_TUI_STATE_DIR`, or `CMUXD_STATE_DIR`.
pub fn resolve_state_dir(explicit: Option<PathBuf>) -> Option<PathBuf> {
    explicit
        .or_else(|| {
            std::env::var("CMUX_TUI_STATE_DIR")
                .ok()
                .filter(|s| !s.is_empty())
                .map(|p| PathBuf::from(p).join("cmuxd-v2"))
        })
        .or_else(|| {
            std::env::var("CMUXD_STATE_DIR")
                .ok()
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
        })
}

/// Print `--version` (plain text or `--json` matching `DaemonBuildStamp`).
pub fn print_version(json_mode: bool) {
    if json_mode {
        println!(
            "{}",
            json!({
                "version": env!("CARGO_PKG_VERSION"),
                "build_commit": CMUXD_BUILD_ID,
                "build_identity": CMUXD_BUILD_ID,
                "daemon": "cmuxd-v2",
                "os": std::env::consts::OS,
                "arch": std::env::consts::ARCH,
            })
        );
    } else {
        println!(
            "cmuxd {} ({CMUXD_BUILD_ID}; protocol v2/v12; {}/{})",
            env!("CARGO_PKG_VERSION"),
            std::env::consts::OS,
            std::env::consts::ARCH
        );
    }
}

/// Print `--help` (explicitly listing `--terminal-reap-grace-seconds` for capability probes).
pub fn print_help() {
    println!(
        "cmuxd {} — cross-platform unified v2 microkernel daemon\n\n\
         USAGE:\n\
           cmuxd [--socket <path>] [--state-dir <dir>] [--session <name>]\n\
           cmuxd --session <name> --json server <ensure|status|stop>\n\n\
         OPTIONS:\n\
           --socket <path>                       Local IPC socket or named pipe\n\
           --state-dir <dir>                     Durable journal & snapshot directory\n\
           --session <name>                      Session name (default: cmux-app)\n\
           --terminal-reap-grace-seconds <secs>  Reap grace period for unattached terminals\n\
           --exit-with-pid <pid>                 Stop daemon when parent PID exits\n\
           --install-key-stdin                   Accept frontend install key on stdin\n\
           --restore-progress                    Emit restore progress lines\n\
           --json                                Emit machine-readable JSON\n\
           --version                             Print version information\n",
        env!("CARGO_PKG_VERSION")
    );
}

/// Execute `server ensure | status | stop | premigrate-registry` and return process exit code.
pub async fn run_server_cli(cmd: ServerCliCommand) -> i32 {
    if cmd.install_key_stdin {
        let mut sink = Vec::new();
        let _ = std::io::stdin().read_to_end(&mut sink);
    }

    match cmd.action {
        ServerAction::PremigrateRegistry => {
            if cmd.json_output {
                println!("{}", json!({ "status": "ok", "migrated": false }));
            }
            0
        }
        ServerAction::Status => match probe_identify(&cmd.socket).await {
            Some((pid, generation)) => {
                emit_result(
                    cmd.json_output,
                    "running",
                    &cmd.session,
                    &cmd.socket,
                    pid,
                    &generation,
                );
                0
            }
            None => {
                if cmd.json_output {
                    println!(
                        "{}",
                        json!({
                            "status": "stopped",
                            "session": cmd.session,
                            "socket": cmd.socket.display().to_string(),
                        })
                    );
                }
                1
            }
        },
        ServerAction::Stop => {
            let stopped = send_shutdown(&cmd.socket).await;
            if cmd.json_output {
                println!(
                    "{}",
                    json!({
                        "status": if stopped { "stopped" } else { "not_running" },
                        "session": cmd.session,
                        "socket": cmd.socket.display().to_string(),
                    })
                );
            }
            0
        }
        ServerAction::Ensure => {
            if let Some((pid, generation)) = probe_identify(&cmd.socket).await {
                emit_result(
                    cmd.json_output,
                    "running",
                    &cmd.session,
                    &cmd.socket,
                    pid,
                    &generation,
                );
                return 0;
            }
            if let Err(err) = spawn_detached_daemon(&cmd) {
                eprintln!(
                    "{}",
                    json!({ "code": "server.spawn_failed", "message": err.to_string() })
                );
                return 1;
            }
            let deadline = Instant::now() + Duration::from_secs(10);
            while Instant::now() < deadline {
                if let Some((pid, generation)) = probe_identify(&cmd.socket).await {
                    emit_result(
                        cmd.json_output,
                        "started",
                        &cmd.session,
                        &cmd.socket,
                        pid,
                        &generation,
                    );
                    return 0;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            eprintln!(
                "{}",
                json!({
                    "code": "server.start_timeout",
                    "message": format!("cmuxd did not answer identify on {}", cmd.socket.display()),
                })
            );
            1
        }
    }
}

fn spawn_detached_daemon(cmd: &ServerCliCommand) -> std::io::Result<()> {
    let exe = std::env::current_exe()?;
    let mut child = Command::new(exe);
    child
        .arg("--socket")
        .arg(&cmd.socket)
        .arg("--session")
        .arg(&cmd.session);
    if let Some(ref dir) = cmd.state_dir {
        let _ = std::fs::create_dir_all(dir);
        child.arg("--state-dir").arg(dir);
    }
    if let Some(pid) = cmd.exit_with_pid {
        child.arg("--exit-with-pid").arg(pid.to_string());
    }
    child
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());

    #[cfg(unix)]
    crate::detach_unix::configure_detached(&mut child);
    #[cfg(windows)]
    crate::detach_windows::configure_detached(&mut child);

    let _ = child.spawn()?;
    Ok(())
}

async fn probe_identify(socket: &Path) -> Option<(u32, String)> {
    let stream = connect_local_raw(socket).await.ok()?;
    let (r, mut w) = tokio::io::split(stream);
    w.write_all(b"{\"id\":1,\"cmd\":\"identify\"}\n")
        .await
        .ok()?;
    w.flush().await.ok()?;
    let mut line = String::new();
    let mut br = BufReader::new(r);
    let n = tokio::time::timeout(Duration::from_secs(2), br.read_line(&mut line))
        .await
        .ok()?
        .ok()?;
    if n == 0 {
        return None;
    }
    let val: Value = serde_json::from_str(&line).ok()?;
    if val.get("ok").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let data = val.get("data")?;
    let pid = data.get("pid").and_then(Value::as_u64)? as u32;
    let generation = data
        .get("generation")
        .and_then(|v| {
            v.as_str()
                .map(ToOwned::to_owned)
                .or_else(|| v.as_u64().map(|n| n.to_string()))
        })
        .unwrap_or_else(|| "1".to_string());
    Some((pid, generation))
}

async fn send_shutdown(socket: &Path) -> bool {
    let Ok(stream) = connect_local_raw(socket).await else {
        return false;
    };
    let (r, mut w) = tokio::io::split(stream);
    if w.write_all(b"{\"id\":1,\"cmd\":\"shutdown-daemon\"}\n")
        .await
        .is_err()
    {
        return false;
    }
    let _ = w.flush().await;
    let mut line = String::new();
    let mut br = BufReader::new(r);
    let _ = tokio::time::timeout(Duration::from_secs(2), br.read_line(&mut line)).await;
    true
}

fn emit_result(
    json_output: bool,
    status: &str,
    session: &str,
    socket: &Path,
    pid: u32,
    generation: &str,
) {
    if json_output {
        println!(
            "{}",
            json!({
                "status": status,
                "session": session,
                "socket": socket.display().to_string(),
                "pid": pid,
                "generation": generation,
            })
        );
    } else {
        println!("{status} pid={pid} socket={}", socket.display());
    }
}

#[cfg(unix)]
fn short_hash(input: &str) -> String {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in input.bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{h:016x}")
}

fn sanitize_component(s: &str) -> String {
    let cleaned: String = s
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '-'
            }
        })
        .collect();
    if cleaned.is_empty() {
        "default".to_string()
    } else {
        cleaned
    }
}
