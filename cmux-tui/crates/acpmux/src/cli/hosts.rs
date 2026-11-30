//! `host setup`/`host update`: install or refresh the daemon over ssh, register the peer:
//! launchd on macOS, user unit `acpmux.service` on Linux, else a detached start.
//! Scripts here; checks, rollback: `host_update.rs`; unit migration: `host_migrate.rs`;
//! self-update timer: `host_auto_update.rs`; update lock: `host_lock.rs`.

use crate::cli::output::print_json;
use crate::client::Client;
use anyhow::{Context, Result, anyhow};
use serde_json::{Value, json};
use std::io::Write;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;

#[path = "host_auto_update.rs"]
mod host_auto_update;
#[path = "host_hold.rs"]
pub(crate) mod host_hold;
#[path = "host_lock.rs"]
mod host_lock;
#[path = "host_migrate.rs"]
mod host_migrate;
#[path = "host_update.rs"]
mod host_update;
pub(crate) use host_auto_update::{
    NO_AUTO_UPDATE, UPDATE_SERVICE, UPDATE_TIMER, install_script, take_auto_update_off,
};
pub(crate) use host_hold::hold;
#[cfg(test)]
pub(crate) use host_lock::unfence;
pub(crate) use host_lock::{LockLost, lock_to_install, lock_updates};
use host_migrate::{MIGRATING, REFUSED, UNIT_SHOW, migrate, migrate_back, unit_back};
/// `--if-idle` rule, shared by `machine_update/apply.rs` (cmux#57192).
pub use host_update::busy_sessions;
pub(crate) use host_update::{
    CLOUD_VM_MARK, Caller, Channel, RESTART_WINDOW, ServiceEnv, UpdateOptions, channel_url,
    cloud_vm_check, restart_window_check, self_update, stamp_restart, update, watch_channel,
};

/// Where `host setup` installs acpmux and what its daemon runs.
pub(crate) const DAEMON_BIN: &str = "~/.local/bin/acpmux";

/// The remote acpmux home (shell path): the default there; local home: `config.rs`.
pub(crate) const REMOTE_HOME: &str = "~/.acpmux";

/// Missing [`REMOTE_HOME`] made 0700 despite umask; group-writable is refused (ergo-walk2).
pub(crate) fn make_remote_home() -> String {
    format!("mkdir -p -m 700 {REMOTE_HOME}")
}

/// What a remote command answered.
#[derive(Debug, Clone, Default)]
pub struct RemoteOut {
    pub ok: bool,
    pub stdout: String,
    pub stderr: String,
}

/// ssh, or a test fake; public for `cmux device setup` (devices/setup.rs).
pub trait Remote {
    fn host(&self) -> &str;
    /// Run a fixed script; data only via `stdin`.
    fn exec(&self, script: &str, stdin: Option<&[u8]>) -> Result<RemoteOut>;
    /// Reach check; only Add records new keys.
    fn first_contact(&self, _accept_new_host_key: bool) -> Result<RemoteOut> {
        self.exec("true", None)
    }
    /// Strict reach check, recording nothing; asked only after a bare "Host key verification
    /// failed." (BatchMode's unknown-key text) to prove the key is merely unknown.
    fn strict_host_key_check(&self) -> Result<RemoteOut> {
        self.first_contact(false)
    }
    /// Copy a local file to `remote` (a plain `~/` or absolute path).
    fn push(&self, local: &Path, remote: &str) -> Result<()>;
    /// Start a fixed script, pipes open; [`lock_updates`] holds the lock by it.
    fn spawn(&self, script: &str) -> Result<Child>;
    /// Bounded reach check before taking the lock, so a down host fails fast as `unreachable`.
    fn reachable(&self) -> Result<()> {
        Ok(())
    }
}

/// [`SshRemote::reachable`]'s bound: `ConnectTimeout` plus unbounded kex and login.
const REACH_BOUND: std::time::Duration = std::time::Duration::from_secs(20);

pub struct SshRemote<'a>(pub &'a str);

impl Remote for SshRemote<'_> {
    fn host(&self) -> &str {
        self.0
    }

    fn exec(&self, script: &str, stdin: Option<&[u8]>) -> Result<RemoteOut> {
        self.exec_argv(ssh_argv(self.0, script)?, stdin)
    }

    fn first_contact(&self, accept_new_host_key: bool) -> Result<RemoteOut> {
        self.exec_argv(first_contact_argv(self.0, accept_new_host_key)?, None)
    }

    fn strict_host_key_check(&self) -> Result<RemoteOut> {
        self.exec_argv(strict_host_key_check_argv(self.0)?, None)
    }

    fn spawn(&self, script: &str) -> Result<Child> {
        Command::new("ssh")
            .args(ssh_argv(self.0, script)?)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("ssh {}", self.0))
    }

    fn reachable(&self) -> Result<()> {
        let mut ssh = Command::new("ssh");
        ssh.args(ssh_argv(self.0, "true")?);
        bounded_ok(&mut ssh, REACH_BOUND)
            .map_err(|why| anyhow!("{} is unreachable over ssh: {why}", self.0))
    }

    fn push(&self, local: &Path, remote: &str) -> Result<()> {
        // scp takes a path without `~/` as one under the remote home.
        let remote = remote.strip_prefix("~/").unwrap_or(remote);
        let out = Command::new("scp")
            .args(scp_push_argv(self.0, &local.to_string_lossy(), remote)?)
            .stdin(Stdio::null())
            .output()
            .context("scp")?;
        if !out.status.success() {
            return Err(scp_failed(self.0, &String::from_utf8_lossy(&out.stderr)));
        }
        Ok(())
    }
}

impl SshRemote<'_> {
    fn exec_argv(&self, argv: Vec<String>, stdin: Option<&[u8]>) -> Result<RemoteOut> {
        let mut child = Command::new("ssh")
            .args(argv)
            .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("ssh {}", self.0))?;
        if let (Some(bytes), Some(mut pipe)) = (stdin, child.stdin.take()) {
            pipe.write_all(bytes).with_context(|| format!("ssh {}: stdin", self.0))?;
        }
        let out = child.wait_with_output().with_context(|| format!("ssh {}", self.0))?;
        Ok(RemoteOut {
            ok: out.status.success(),
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
        })
    }
}

fn first_contact_argv(host: &str, accept_new_host_key: bool) -> Result<Vec<String>> {
    let mut argv = Vec::new();
    if accept_new_host_key {
        // New keys only; mismatches still fail.
        argv.extend(["-o", "StrictHostKeyChecking=accept-new"].map(str::to_owned));
    }
    // Recovery depends on SSH's diagnostic, even when the user's config is quiet.
    argv.extend(["-o", "LogLevel=ERROR"].map(str::to_owned));
    argv.extend(ssh_argv(host, "true")?);
    Ok(argv)
}

/// [`Remote::strict_host_key_check`] argv: strict, no updates, errors logged.
pub(crate) fn strict_host_key_check_argv(host: &str) -> Result<Vec<String>> {
    let mut argv: Vec<String> =
        ["-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no", "-o", "LogLevel=ERROR"]
            .map(str::to_owned)
            .to_vec();
    argv.extend(ssh_argv(host, "true")?);
    Ok(argv)
}

/// scp/ssh's words tell offline from broken peers (`AcpmuxPeerUpdateReply`).
fn scp_failed(host: &str, stderr: &str) -> anyhow::Error {
    let why = stderr.split_whitespace().collect::<Vec<_>>().join(" ");
    if why.is_empty() {
        anyhow!("scp to {host} failed")
    } else {
        anyhow!("scp to {host} failed: {why}")
    }
}

/// Runs `cmd` (no stdin/stdout): Ok on exit 0 within `bound`, else last stderr line or
/// timeout. Its process group (ProxyCommand too) is killed and the reader joined after:
/// nothing outlives it.
pub(crate) fn bounded_ok(
    cmd: &mut Command,
    bound: std::time::Duration,
) -> std::result::Result<(), String> {
    use std::io::Read;
    use wait_timeout::ChildExt;
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(cmd, 0);
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| e.to_string())?;
    let reader = child.stderr.take().map(|mut pipe| {
        std::thread::spawn(move || {
            let mut text = String::new();
            let _ = pipe.read_to_string(&mut text);
            text
        })
    });
    let status = child.wait_timeout(bound);
    // Kill the group anyway (stuck ssh, ProxyCommand on stderr), so the reader ends.
    end_group(&mut child);
    let said = reader.and_then(|r| r.join().ok()).unwrap_or_default();
    let status = match status {
        Ok(Some(status)) => status,
        Ok(None) | Err(_) => return Err(format!("no answer within {} s", bound.as_secs())),
    };
    if status.success() {
        return Ok(());
    }
    Err(said
        .lines()
        .rev()
        .find(|l| !l.trim().is_empty())
        .map(|l| l.trim().to_owned())
        .unwrap_or_else(|| format!("it exited with {status}")))
}

/// Ends `child` (already reaped or not) and everything in its process group.
fn end_group(child: &mut Child) {
    #[cfg(unix)]
    if let Ok(pid) = libc::pid_t::try_from(child.id()) {
        // SAFETY: signals the group `bounded_ok` made for the child; its id
        // stays reserved for the group while any member lives.
        unsafe { libc::killpg(pid, libc::SIGKILL) };
    }
    let _ = child.kill();
    let _ = child.wait();
}

/// Safe unquoted in remote sh (`~/` expands) and scp.
pub(crate) fn plain_path(path: &str) -> bool {
    (path.starts_with('/') || path.starts_with("~/"))
        && path.bytes().all(|b| b.is_ascii_alphanumeric() || b"/._-~+".contains(&b))
}

/// An ssh host checked like a peer's (`peer::ssh_target`): never an option.
pub(crate) fn checked_host(host: &str) -> Result<&str> {
    let t = crate::peer::ssh_target(&format!("ssh://{host}"))
        .map_err(|why| anyhow!("refusing that ssh host: {why}"))?;
    if t.destination != host {
        return Err(anyhow!("refusing that ssh host: give the host without a port"));
    }
    Ok(host)
}

/// `--` precedes HOST; the script is fixed.
pub(crate) fn ssh_argv(host: &str, script: &str) -> Result<Vec<String>> {
    let host = checked_host(host)?;
    let command = posix_command(script);
    let mut argv = ssh_options();
    argv.extend(["-o", "ConnectTimeout=15", "--", host, command.as_str()].map(str::to_owned));
    Ok(argv)
}

/// `host` ssh/scp options: no prompt; a quiet link (stalled hop, dropped tailnet) ends in 30 s
/// (3 keepalives x 10 s), not at the app's 900 s deadline (2026-10-29). sshd answers them, so
/// a silent script lives.
fn ssh_options() -> Vec<String> {
    ["-o", "BatchMode=yes", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3"]
        .map(str::to_owned)
        .to_vec()
}

/// Run under `/bin/sh` so zsh (unmatched glob aborts), bash and fish agree.
const POSIX_PREFIX: &str = "exec /bin/sh -c '";

fn posix_command(script: &str) -> String {
    format!("{POSIX_PREFIX}{}'", script.replace('\'', "'\\''"))
}

/// [`ssh_argv`]'s script, for fake ssh.
#[cfg(test)]
pub(crate) fn script_of(command: &str) -> Option<String> {
    let quoted = command.strip_prefix(POSIX_PREFIX)?.strip_suffix('\'')?;
    Some(quoted.replace("'\\''", "'"))
}

/// `scp -q [ssh_options] -o ConnectTimeout=15 -- LOCAL HOST:REMOTE`.
fn scp_push_argv(host: &str, local: &str, remote: &str) -> Result<Vec<String>> {
    let host = checked_host(host)?;
    let mut argv = vec!["-q".to_owned()];
    argv.extend(ssh_options());
    argv.extend(["-o".to_owned(), "ConnectTimeout=15".to_owned(), "--".to_owned()]);
    argv.extend([local.to_owned(), format!("{host}:{remote}")]);
    Ok(argv)
}

/// `scp` fetch argv for a peer's bundle; `remote` must be a plain path (scp may shell it).
pub(crate) fn scp_fetch_argv(peer_url: &str, remote: &str, local: &str) -> Result<Vec<String>> {
    let t =
        crate::peer::ssh_target(peer_url).map_err(|why| anyhow!("refusing that peer: {why}"))?;
    if !plain_path(remote) {
        return Err(anyhow!("refusing the bundle path the peer sent (not a plain path)"));
    }
    let mut argv = vec!["-rq".to_owned()];
    argv.extend(ssh_options());
    argv.extend(["-o".to_owned(), "ConnectTimeout=15".to_owned(), "--".to_owned()]);
    argv.extend([format!("{}:{remote}", t.destination), local.to_owned()]);
    Ok(argv)
}

/// Run `script` on the host; its trimmed output, or an error with its stderr.
pub(crate) fn run(r: &dyn Remote, script: &str) -> Result<String> {
    let out = r.exec(script, None)?;
    if !out.ok {
        return Err(anyhow!("ssh {} failed: {}", r.host(), out.stderr.trim()));
    }
    Ok(out.stdout.trim().to_owned())
}

/// Version command: `acpmux --version`, else (`cmux-tui`) `acp`.
pub(crate) fn version_cmd(bin: &str) -> String {
    if bin.rsplit('/').next() == Some("acpmux") {
        format!("{bin} --version")
    } else {
        format!("{bin} acp --version")
    }
}

/// Copy this binary to `bin` (rm, mv: macOS kills an overwritten running one); its version.
/// Caller holds the lock, `r` fenced ([`lock_updates`]); argv0 picks the mode ([`version_cmd`]).
/// Refused over a newer build ([`downgrade_check`]) unless `allow_downgrade`, or a fresh
/// restart ([`restart_window_check`]) unless `now`.
pub(crate) fn push_binary(
    r: &dyn Remote,
    bin: &str,
    allow_downgrade: bool,
    now: bool,
) -> Result<String> {
    if !plain_path(bin) {
        return Err(anyhow!("refusing that remote binary path (not a plain path)"));
    }
    let exe = crate::self_command::SelfCommand::current()?.exe;
    let dir = bin.rsplit_once('/').map(|(d, _)| d).filter(|d| !d.is_empty()).unwrap_or("/");
    run(r, &format!("mkdir -p {dir} && {}", make_remote_home()))?;
    r.push(&exe, &format!("{bin}.new"))?;
    run(
        r,
        &format!(
            "d={}; acpmux_nw={}\n{}{}{{ ! acpmux_window_refuses || {{ rm -f {bin}.new; exit 1; }}; }} && {{ ! acpmux_downgrade {bin} {bin}.new || {{ rm -f {bin}.new; exit 1; }}; }} && rm -f {bin} && mv {bin}.new {bin} && chmod +x {bin} && {}",
            u8::from(allow_downgrade),
            u8::from(now),
            downgrade_check(),
            restart_window_check(),
            version_cmd(bin)
        ),
    )
}

/// The reason code [`downgrade_check`] refuses a push with.
pub(crate) const NEWER_INSTALLED: &str = "newerInstalled";

/// Shell `acpmux_downgrade INSTALLED PUSHED`, run under the lock before a replace: true
/// (printing [`REFUSED`] [`NEWER_INSTALLED`], why) if INSTALLED's `acpmux-commit-time=<secs>;`
/// stamp (`COMMIT_STAMP`) is newer than PUSHED's. Unstamped pushed = older; unstamped/0
/// installed = unprotected; `$d` 1 (`--allow-downgrade`) disables it. gcp-codex-swarm-08,
/// 2026-11-15: an app's older bundled acpmux kept overwriting the timer's build.
pub(crate) fn downgrade_check() -> String {
    format!(
        r#"acpmux_ct() {{ LC_ALL=C grep -aoE 'acpmux-commit-time=[0-9]+;' "$1" 2>/dev/null | head -n 1 | tr -cd '0-9'; }}
acpmux_at() {{ case "$(uname -s 2>/dev/null)" in Linux*) date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ;; *) date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ;; esac 2>/dev/null || echo "$1"; }}
acpmux_downgrade() {{
  [ "$d" != 1 ] && [ -f "$1" ] || return 1
  acpmux_i=$(acpmux_ct "$1"); case "$acpmux_i" in ''|0) return 1;; esac
  acpmux_n=$(acpmux_ct "$2")
  if [ -z "$acpmux_n" ]; then acpmux_w="a commit from before acpmux stamped commit times"
  elif [ "$acpmux_n" = 0 ] || [ "$acpmux_n" -ge "$acpmux_i" ]; then return 1
  else acpmux_w="a commit of $(acpmux_at "$acpmux_n")"; fi
  echo "{REFUSED}{NEWER_INSTALLED}"
  echo "the installed acpmux is built from a newer commit ($(acpmux_at "$acpmux_i")) than the pushed binary ($acpmux_w), so nothing was changed: pass --allow-downgrade to move it back" >&2
}}
"#
    )
}

/// The host refused a push of an older build ([`downgrade_check`]): why.
#[derive(Debug)]
pub(crate) struct NewerInstalled(pub String);

impl std::fmt::Display for NewerInstalled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for NewerInstalled {}

/// [`restart_window_check`] refused (why); no change.
#[derive(Debug)]
pub(crate) struct RestartWindow(pub String);

impl std::fmt::Display for RestartWindow {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for RestartWindow {}

/// `host update`'s push: rename `local` onto the remote [`DAEMON_BIN`]
/// (macOS kills an overwritten running binary); answers its `--version`.
/// Staged as `.acpmux-new/acpmux` (argv0) for [`INSTALL_PUSHED`]. `running`:
/// the answering daemon's commit. The host refuses, changing nothing, an older
/// commit without `allow_downgrade` ([`NewerInstalled`]) and the restart
/// window without `now` ([`RestartWindow`]).
fn push_update(
    r: &dyn Remote,
    local: &Path,
    running: Option<&str>,
    allow_downgrade: bool,
    now: bool,
) -> Result<String> {
    run(
        r,
        &format!(
            "mkdir -p ~/.local/bin && {} && rm -rf ~/.local/bin/.acpmux-new ~/.local/bin/acpmux.new && mkdir ~/.local/bin/.acpmux-new",
            make_remote_home()
        ),
    )?;
    r.push(local, "~/.local/bin/.acpmux-new/acpmux")?;
    let running = running.filter(|c| c.bytes().all(|b| b.is_ascii_hexdigit())).unwrap_or("");
    let script = format!(
        "c={running}; d={}; acpmux_nw={}\n{}{}{INSTALL_PUSHED}",
        u8::from(allow_downgrade),
        u8::from(now),
        downgrade_check(),
        restart_window_check()
    );
    let out = r.exec(&script, None)?;
    if !out.ok {
        let held = format!("{REFUSED}{RESTART_WINDOW}");
        if out.stdout.lines().any(|l| l.trim() == held) {
            let why = out.stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or_default();
            return Err(RestartWindow(why.trim().to_owned()).into());
        }
        let refused = format!("{REFUSED}{NEWER_INSTALLED}");
        if out.stdout.lines().any(|l| l.trim() == refused) {
            let why = out.stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or_default();
            return Err(NewerInstalled(format!("{}: {}", r.host(), why.trim())).into());
        }
        return Err(anyhow!("ssh {} failed: {}", r.host(), out.stderr.trim()));
    }
    Ok(out.stdout.trim().to_owned())
}

/// Install the pushed `.acpmux-new/acpmux` if its `--version` runs and the
/// window and downgrade checks pass, else delete it. The replaced binary
/// becomes `acpmux.prev` (hard link, else a copy renamed in: a running one
/// can't be overwritten) only if known to run, i.e. the answering daemon (`$c`)
/// runs it; else the last-run `acpmux.prev` stays (review of #24232). Prints
/// the version. Once in place nothing fails; a stuck staging dir waits.
const INSTALL_PUSHED: &str = "cd ~/.local/bin && chmod +x .acpmux-new/acpmux && { v=$(.acpmux-new/acpmux --version) || { rm -rf .acpmux-new; echo 'the pushed acpmux does not run on this host' >&2; exit 1; }; } && { ! acpmux_window_refuses || { rm -rf .acpmux-new; exit 1; }; } && { ! acpmux_downgrade acpmux .acpmux-new/acpmux || { rm -rf .acpmux-new; exit 1; }; } && if [ -x acpmux ] && cmp -s acpmux .acpmux-new/acpmux; then rm -rf .acpmux-new; printf '%s\n' \"$v\"; else { if [ ! -e acpmux ]; then rm -f acpmux.prev; elif [ -f acpmux.prev ] && ! { [ -n \"$c\" ] && grep -qaF \"($c\" acpmux; }; then :; else ln -f acpmux acpmux.prev 2>/dev/null || { cp -p acpmux .acpmux.prev.new && mv -f .acpmux.prev.new acpmux.prev; } || { rm -f .acpmux.prev.new; false; }; fi; } && mv -f .acpmux-new/acpmux acpmux && { rmdir .acpmux-new 2>/dev/null; printf '%s\n' \"$v\"; }; fi";

/// Put `acpmux.prev` back as `~/.local/bin/acpmux`; fails without one.
const RESTORE_PREV: &str = "(cd ~/.local/bin && [ -f acpmux.prev ] && rm -f acpmux && { ln acpmux.prev acpmux 2>/dev/null || cp -p acpmux.prev acpmux; })";

pub(crate) const PLIST: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.acpmux.daemon</string>
  <key>ProgramArguments</key><array><string>__HOME__/.local/bin/acpmux</string><string>daemon</string><string>run</string></array>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>__HOME__/.local/bin:__HOME__/.bun/bin:__HOME__/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string><key>HOME</key><string>__HOME__</string></dict>
  <key>WorkingDirectory</key><string>__HOME__</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>__HOME__/.acpmux/launchd.log</string>
  <key>StandardErrorPath</key><string>__HOME__/.acpmux/launchd.log</string>
</dict></plist>
"#;

/// `cmd`'s output cut by `limit` (e.g. `head -3`), with `cmd`'s exit
/// status, not head's.
fn capped(cmd: &str, limit: &str) -> String {
    format!("out=$({cmd}); rc=$?; printf '%s\\n' \"$out\" | {limit}; exit $rc")
}

/// Restart outside launchd: `shutdown --keep-agents` (agents adopted) returns
/// once the lock is free, `start` once accepting; no timers.
fn restart_detached(json: bool) -> String {
    let start = if json {
        capped("~/.local/bin/acpmux --json daemon start", "head -c 400")
    } else {
        capped("~/.local/bin/acpmux daemon start", "head -3")
    };
    format!("{SHUTDOWN_KEEPING_AGENTS}; {start}")
}

/// Old CLIs retry sans a flag clap rejects (plain shutdown keeps agents).
const SHUTDOWN_KEEPING_AGENTS: &str = "out=$(~/.local/bin/acpmux daemon shutdown --keep-agents --restart 2>&1) || case \"$out\" in *\"unexpected argument '--restart'\"*) out=$(~/.local/bin/acpmux daemon shutdown --keep-agents 2>&1) || case \"$out\" in *\"unexpected argument '--keep-agents'\"*) ~/.local/bin/acpmux daemon shutdown >/dev/null 2>&1 ;; esac ;; *\"unexpected argument '--keep-agents'\"*) ~/.local/bin/acpmux daemon shutdown >/dev/null 2>&1 ;; esac";

/// Status after a launchd start; not running is an error.
fn launchd_status(r: &dyn Remote, json: bool) -> Result<String> {
    let host = r.host();
    let status = if json {
        run(r, &capped("~/.local/bin/acpmux --json daemon status", "head -c 400"))?
    } else {
        run(r, &capped("~/.local/bin/acpmux daemon status", "head -3"))?
    };
    let stopped = status.starts_with("daemon not running")
        || serde_json::from_str::<Value>(&status)
            .ok()
            .and_then(|v| v.get("running").and_then(Value::as_bool))
            == Some(false);
    if stopped {
        return Err(anyhow!("the daemon on {host} did not start: {status}"));
    }
    Ok(status)
}

/// launchd has no readiness callback: wait this before reading status.
const LAUNCHD_START_GRACE: std::time::Duration = std::time::Duration::from_secs(2);

/// (Re)start the launchd job: `bootout`, wait for the old pid, `bootstrap`.
/// Never `kickstart -k`: macOS 27 kills a restarted new ad-hoc signed build
/// (`OS_REASON_CODESIGNING`). `bootout` (SIGTERM, agents kept; fails harmlessly
/// if unloaded) may return before exit, leaving `daemon.lock` held, so the pid
/// (`launchctl print`) gets up to 30 s (20 s `ExitTimeOut`, then SIGKILL).
///
/// Nothing stops unless launchd would take the job: a probe job
/// (`/usr/bin/true`), label not disabled (`launchctl print-disabled` must
/// answer), plist parses (`plutil -lint`); else [`REFUSED`] `launchdRefused`,
/// exit 3. A bootstrap failing after bootout starts in place ([`restart_detached`]).
///
/// A daemon not the job's (in-place start before login, #24474's login-session
/// job) is shut down keeping agents first, so the job gets `daemon.lock`;
/// else `daemonStillRuns`, launchd untouched.
///
/// No screen login means no GUI domain (bootstrap: `125: Domain does not
/// support specified action`): restart in place as ssh starts do
/// (`daemon/login_placement.rs`, `NoGuiLogin`), printing [`IN_PLACE`].
pub(crate) fn launchd_reload(json: bool) -> String {
    let detached = restart_detached(json);
    format!(
        r#"acpmux_uid=$(id -u); acpmux_job=gui/$acpmux_uid/com.acpmux.daemon; acpmux_plist=~/Library/LaunchAgents/com.acpmux.daemon.plist
acpmux_refuse() {{ echo "{REFUSED}$1"; echo "$2, so the daemon was left running as it was" >&2; exit 3; }}
if launchctl print gui/$acpmux_uid >/dev/null 2>&1; then
acpmux_pd=$(mktemp -d "${{TMPDIR:-/tmp}}/acpmux-probe.XXXXXX") || exit 1
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict><key>Label</key><string>com.acpmux.probe</string><key>ProgramArguments</key><array><string>/usr/bin/true</string></array></dict></plist>' > "$acpmux_pd/probe.plist"
launchctl bootout gui/$acpmux_uid/com.acpmux.probe >/dev/null 2>&1
if ! acpmux_why=$(launchctl bootstrap gui/$acpmux_uid "$acpmux_pd/probe.plist" 2>&1); then rm -rf "$acpmux_pd"; acpmux_refuse launchdRefused "launchd refuses to start jobs in gui/$acpmux_uid ($acpmux_why)"; fi
launchctl bootout gui/$acpmux_uid/com.acpmux.probe >/dev/null 2>&1; rm -rf "$acpmux_pd"
acpmux_dis=$(launchctl print-disabled gui/$acpmux_uid 2>&1) || acpmux_refuse launchdRefused "launchd did not say whether com.acpmux.daemon is disabled in gui/$acpmux_uid ($acpmux_dis)"
case "$acpmux_dis" in *'"com.acpmux.daemon" => disabled'*|*'"com.acpmux.daemon" => true'*) acpmux_refuse launchdRefused "launchd has com.acpmux.daemon disabled in gui/$acpmux_uid (launchctl enable $acpmux_job turns it on)";; esac
if ! acpmux_why=$(plutil -lint "$acpmux_plist" 2>&1); then acpmux_refuse launchdRefused "launchd cannot start the daemon from $acpmux_plist ($acpmux_why; acpmux machine setup writes it again)"; fi
acpmux_old=$(launchctl print "$acpmux_job" 2>/dev/null | sed -n 's/^[[:space:]]*pid = \([0-9][0-9]*\)$/\1/p' | head -n 1)
acpmux_p=$(~/.local/bin/acpmux --json daemon status 2>/dev/null | sed -n 's/^ *"pid": *\([0-9][0-9]*\).*/\1/p' | head -n 1)
if [ -n "$acpmux_p" ] && [ "$acpmux_p" != "$acpmux_old" ]; then {SHUTDOWN_KEEPING_AGENTS}
acpmux_q=$(~/.local/bin/acpmux --json daemon status 2>/dev/null | sed -n 's/^ *"pid": *\([0-9][0-9]*\).*/\1/p' | head -n 1)
if [ "$acpmux_q" = "$acpmux_p" ]; then acpmux_refuse daemonStillRuns "the daemon (pid $acpmux_p) runs outside launchd's com.acpmux.daemon and did not shut down"; fi; fi
launchctl bootout "$acpmux_job" 2>/dev/null || true
if [ -n "$acpmux_old" ]; then acpmux_i=0; while ps -p "$acpmux_old" >/dev/null 2>&1 && [ "$acpmux_i" -lt 150 ]; do sleep 0.2; acpmux_i=$((acpmux_i+1)); done; fi
launchctl bootstrap gui/$acpmux_uid "$acpmux_plist" || {{ echo {IN_PLACE}bootstrapFailed; {detached}; }}
else echo {IN_PLACE}noGuiLogin; {detached}; fi"#
    )
}

/// [`launchd_reload`] via `bin`, the job's acpmux (`daemon service install`;
/// app-only Macs lack `~/.local/bin/acpmux`).
pub(crate) fn launchd_reload_with(json: bool, bin: &Path) -> String {
    launchd_reload(json)
        .replace(DAEMON_BIN, &crate::run_elsewhere::shell_quote(&bin.display().to_string()))
}

/// In-place start marker + `noGuiLogin` or `bootstrapFailed`.
const IN_PLACE: &str = "ACPMUX_IN_PLACE=";

/// A Linux host's user systemd unit: one daemon per user at `~/.acpmux`
/// (cmuxterm-hq plans/cmux-next/acpmux-one-daemon.md). `KillMode=process`:
/// SIGTERM reaches only the daemon, which keeps agents for the next one;
/// `control-group` would kill every agent host.
///
/// Never gives up (`Restart=always`, `StartLimitIntervalSec=0`): huge-blue
/// (2026-10-25) hit the old 5-in-60 s limit on a full disk, down 33 min.
/// `RestartPreventExitStatus`: exit 75 (`daemon.lock` owned) is a clean
/// handover. `--take-over` asks a client-started daemon to hand over; a
/// refusal exits 1, retried. Delay: `RestartSec=3` to `RestartMaxDelaySec=60`
/// over `RestartSteps=5` (systemd 254+; older warn, retry every 3 s).
/// `host update` rewrites [`OLD_SYSTEMD_UNITS`] to this.
///
/// `NotifyAccess=main`: the daemon arms the watchdog, pinging only while it
/// answers hello (`daemon/watchdog.rs`), so a hung daemon restarts (huge-blue,
/// 2026-11-20: 16.5 GB, no hello). No `WatchdogSec`: unarmed binaries live.
/// `WatchdogSignal=SIGTERM`: a handoff, not SIGABRT's core dump; then
/// `TimeoutStopSec` kills.
///
/// `CPUWeight=1000`, `IOWeight=1000`: 10x `app.slice` siblings, 20x+ a session
/// scope (`session_scope.rs`), so the daemon answers under load
/// (`daemon_priority.rs`). Managers without `cpu`/`io` ignore the keys.
pub(crate) const SYSTEMD_UNIT: &str = "[Unit]
Description=acpmux daemon
After=default.target
StartLimitIntervalSec=0

[Service]
Type=simple
Environment=PATH=%h/.local/bin:%h/.bun/bin:%h/.cargo/bin:%h/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/.local/bin/acpmux daemon run --take-over
WorkingDirectory=%h
Restart=always
RestartPreventExitStatus=75
RestartSec=3
RestartSteps=5
RestartMaxDelaySec=60
KillMode=process
TimeoutStopSec=30
NotifyAccess=main
WatchdogSignal=SIGTERM
CPUWeight=1000
IOWeight=1000

[Install]
WantedBy=default.target
";

/// Older acpmux's exact unit texts, which [`unit_refresh`] replaces; any
/// other is left alone.
pub(crate) const OLD_SYSTEMD_UNITS: [&str; 5] = [
    // #22899 (2026-10-21): gave up after 5 failed starts in 60 s.
    "[Unit]
Description=acpmux daemon
After=default.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
Environment=PATH=%h/.local/bin:%h/.bun/bin:%h/.cargo/bin:%h/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/.local/bin/acpmux daemon run
WorkingDirectory=%h
Restart=on-failure
RestartSec=3
KillMode=process
TimeoutStopSec=30

[Install]
WantedBy=default.target
",
    // #24232: restarted even with daemon.lock held; kept so it migrates.
    "[Unit]
Description=acpmux daemon
After=default.target
StartLimitIntervalSec=0

[Service]
Type=simple
Environment=PATH=%h/.local/bin:%h/.bun/bin:%h/.cargo/bin:%h/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/.local/bin/acpmux daemon run
WorkingDirectory=%h
Restart=always
RestartSec=3
RestartSteps=5
RestartMaxDelaySec=60
KillMode=process
TimeoutStopSec=30

[Install]
WantedBy=default.target
",
    // #24232 guard, no take-over: a racing client daemon failed it (2026-11-03).
    "[Unit]
Description=acpmux daemon
After=default.target
StartLimitIntervalSec=0

[Service]
Type=simple
Environment=PATH=%h/.local/bin:%h/.bun/bin:%h/.cargo/bin:%h/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/.local/bin/acpmux daemon run
WorkingDirectory=%h
Restart=always
RestartPreventExitStatus=75
RestartSec=3
RestartSteps=5
RestartMaxDelaySec=60
KillMode=process
TimeoutStopSec=30

[Install]
WantedBy=default.target
",
    // Pre-watchdog take-over unit (2026-11-20).
    "[Unit]
Description=acpmux daemon
After=default.target
StartLimitIntervalSec=0

[Service]
Type=simple
Environment=PATH=%h/.local/bin:%h/.bun/bin:%h/.cargo/bin:%h/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/.local/bin/acpmux daemon run --take-over
WorkingDirectory=%h
Restart=always
RestartPreventExitStatus=75
RestartSec=3
RestartSteps=5
RestartMaxDelaySec=60
KillMode=process
TimeoutStopSec=30

[Install]
WantedBy=default.target
",
    // Pre-RFD 0049 R3 (2026-11-22): no weights.
    "[Unit]
Description=acpmux daemon
After=default.target
StartLimitIntervalSec=0

[Service]
Type=simple
Environment=PATH=%h/.local/bin:%h/.bun/bin:%h/.cargo/bin:%h/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/.local/bin/acpmux daemon run --take-over
WorkingDirectory=%h
Restart=always
RestartPreventExitStatus=75
RestartSec=3
RestartSteps=5
RestartMaxDelaySec=60
KillMode=process
TimeoutStopSec=30
NotifyAccess=main
WatchdogSignal=SIGTERM

[Install]
WantedBy=default.target
",
];

/// `acpmux_is_old FILE`: `acpmux_ours=yes` if FILE is in [`OLD_SYSTEMD_UNITS`];
/// no `mktemp` or a full disk answers no.
fn old_unit_check() -> String {
    let mut out = "acpmux_is_old() { acpmux_ours=; acpmux_o=$(mktemp) || return 0\n".to_owned();
    for old in OLD_SYSTEMD_UNITS {
        out += &format!(
            "if cat > \"$acpmux_o\" <<'ACPMUX_OLD_UNIT'\n{old}ACPMUX_OLD_UNIT\nthen cmp -s \"$acpmux_o\" \"$1\" && acpmux_ours=yes; else rm -f \"$acpmux_o\"; acpmux_ours=; return 0; fi\n"
        );
    }
    out + "rm -f \"$acpmux_o\"; }\n"
}

/// `host update` with a live user manager: an older acpmux's `acpmux.service`
/// gets this text (written beside, renamed over: no cut unit on a full disk)
/// and systemd reloads it. A failed reload restores the old text and the update
/// goes on under it. A changed unit systemd hasn't read (cut-off update, hand
/// edit) is reloaded first; failing that, exit 1 before the restart. Drop-ins
/// and other texts are left alone.
fn unit_refresh() -> String {
    let check = old_unit_check();
    format!(
        r#"{check}acpmux_unit=$HOME/.config/systemd/user/acpmux.service; acpmux_ours=
if [ -f "$acpmux_unit" ] && {SYSTEMD_MANAGER}; then acpmux_is_old "$acpmux_unit"
if [ -n "$acpmux_ours" ]; then
if cat > "$acpmux_unit.acpmux-new" <<'ACPMUX_UNIT' && cp -p "$acpmux_unit" "$acpmux_unit.acpmux-old" && mv -f "$acpmux_unit.acpmux-new" "$acpmux_unit"
{SYSTEMD_UNIT}ACPMUX_UNIT
then
if ! systemctl --user daemon-reload >/dev/null 2>&1; then mv -f "$acpmux_unit.acpmux-old" "$acpmux_unit"; systemctl --user daemon-reload >/dev/null 2>&1; echo "systemd did not reload the new acpmux.service; it keeps the old one" >&2; fi
else echo "could not write the new acpmux.service; it keeps the old one" >&2; fi
rm -f "$acpmux_unit.acpmux-new" "$acpmux_unit.acpmux-old"
else acpmux_nr=$(systemctl --user show acpmux.service -p NeedDaemonReload --value 2>/dev/null) || {{ echo "could not ask systemd whether it has read acpmux.service, so its daemon is not restarted" >&2; exit 1; }}
if [ "$acpmux_nr" = yes ]; then systemctl --user daemon-reload >/dev/null 2>&1 || {{ echo "systemd did not reload acpmux.service, so its daemon is not restarted under settings it has not read" >&2; exit 1; }}; fi
fi; fi
"#
    )
}

/// Printed when systemd started the daemon: read status after a grace.
const SYSTEMD_STARTED: &str = "ACPMUX_SYSTEMD_STARTED";

/// Sets `$p` to the daemon's pid (`daemon status`) and `$u` to its acpmux
/// unit: the user manager's `MainPID` (works when `/proc/$p/cgroup` is hidden),
/// else the cgroup. A daemon of another service (`ssh.service`, CI, `tmux.service`,
/// a detached self-update start) has no `$u` and is shut down keeping agents.
///
/// With no daemon, `$u` is the one stopped hand-written `acpmux*.service`
/// (not `acpmux.service`/`acpmux-update.service`) whose effective command
/// ([`UNIT_SHOW`]) runs `daemon run` for this home, so [`migrate`] moves it
/// to `acpmux.service`: earlyoom killed a daemon under a disabled unit with no
/// `Restart=` and an update started it detached (2026-11-06). Zero or two
/// such units leave `$u` empty.
pub(super) fn daemon_unit() -> String {
    format!(
        r#"p=$(~/.local/bin/acpmux --json daemon status 2>/dev/null | sed -n 's/^ *"pid": *\([0-9][0-9]*\).*/\1/p' | head -1); u=
if [ -n "$p" ]; then
  acpmux_main=$(systemctl --user show acpmux.service -p MainPID --value 2>/dev/null) || acpmux_main=
  [ "$acpmux_main" = "$p" ] && u=acpmux.service
  if [ -z "$u" ] && [ -r "/proc/$p/cgroup" ]; then u=$(sed -n 's|.*/\(acpmux[^/]*\.service\)$|\1|p' "/proc/$p/cgroup" | head -1); fi
else acpmux_c=
  {UNIT_SHOW}  for acpmux_f in "$HOME"/.config/systemd/user/acpmux*.service; do
    acpmux_n=${{acpmux_f##*/}}
    case "$acpmux_n" in acpmux.service|acpmux-update.service) continue;; esac
    [ -f "$acpmux_f" ] || continue
    case "$(acpmux_show "$acpmux_n" ActiveState)" in inactive|failed) ;; *) continue;; esac
    acpmux_runs_daemon "$acpmux_n" || continue
    acpmux_h=$(acpmux_show "$acpmux_n" Environment | tr ' ' '\n' | sed -n 's/^ACPMUX_HOME=//p' | tail -1)
    [ -z "$acpmux_h" ] || [ "$(cd -P "$acpmux_h" 2>/dev/null && pwd)" = "$(cd -P {REMOTE_HOME} 2>/dev/null && pwd)" ] || continue
    acpmux_c="$acpmux_c $acpmux_n"
  done
  case "$acpmux_c" in " "*" "*) ;; " "*) systemctl --user show-environment >/dev/null 2>&1 && u=${{acpmux_c# }};; esac
fi
if [ "$u" = acpmux-update.service ]; then u=; fi
"#
    )
}

/// Setup refuses (exit 3) a daemon running under another acpmux unit: its
/// cgroup would take the agents, and units would fight for the lock.
/// [`migrate`] moves it on update, or at setup once stopped.
const FOREIGN_UNIT_REFUSAL: &str = r#"if [ -n "$p" ] && [ -n "$u" ] && [ "$u" != acpmux.service ]; then echo "the daemon of ~/.acpmux runs under the systemd unit $u: stop and disable it (systemctl --user disable --now $u), then run this again" >&2; exit 3; fi
"#;

/// Whether a user systemd manager answers in this ssh session.
const SYSTEMD_MANAGER: &str = "systemctl --user show-environment >/dev/null 2>&1";

/// Linger (manager outlives ssh), else the detached start. Asked once the
/// unit is used.
pub(crate) const SYSTEMD_LINGERING: &str = r#"{ [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" = yes ] || loginctl enable-linger >/dev/null 2>&1; }"#;

/// Exit 4 if `$p` ([`daemon_unit`]) still answers after shutdown (status has a
/// `pid`) or a daemon not run by `acpmux.service` does: it holds the lock. A new
/// daemon that is the unit's main process is a finished takeover (old one saw
/// its binary replaced and restarted the unit). Fleet host, 2026-11-23 10:53Z:
/// misreading that (pid 326107) rolled a good build back.
pub(super) const STILL_RUNNING_CHECK: &str = r#"acpmux_q=$(~/.local/bin/acpmux --json daemon status 2>/dev/null | sed -n 's/^ *"pid": *\([0-9][0-9]*\).*/\1/p' | head -1)
if [ -n "$acpmux_q" ] && [ "$acpmux_q" = "$p" ]; then echo "the daemon of ~/.acpmux did not shut down, so acpmux.service cannot take over: stop it, then run this again" >&2; exit 4; fi
if [ -n "$acpmux_q" ] && [ "$acpmux_q" != "$(systemctl --user show acpmux.service -p MainPID --value 2>/dev/null)" ]; then echo "another daemon of ~/.acpmux (pid $acpmux_q) started outside acpmux.service, so acpmux.service cannot take over: stop it, then run this again" >&2; exit 4; fi"#;

/// Linux (re)start: `acpmux.service` if [`SYSTEMD_LINGERING`] (`install`
/// writes it; a missing unit means detached). A running unit restarts; else
/// another daemon stops keeping agents ([`STILL_RUNNING_CHECK`]), then the
/// unit starts, else detached. See [`FOREIGN_UNIT_REFUSAL`], [`migrate`].
/// Then [`host_auto_update`] adds the self-update timer.
fn linux_restart(install: bool, json: bool) -> String {
    let unit = if install {
        format!(
            "mkdir -p ~/.config/systemd/user && {{ cat > ~/.config/systemd/user/acpmux.service.acpmux-new <<'ACPMUX_UNIT' && mv -f ~/.config/systemd/user/acpmux.service.acpmux-new ~/.config/systemd/user/acpmux.service || {{ rm -f ~/.config/systemd/user/acpmux.service.acpmux-new; false; }}; }} && systemctl --user daemon-reload &&\n{SYSTEMD_UNIT}ACPMUX_UNIT\n"
        )
    } else {
        String::new()
    };
    let has_unit = format!("{{ {unit}systemctl --user cat acpmux.service >/dev/null 2>&1; }}");
    // Setup lingers first; updates need the unit.
    let usable = if install {
        format!("{SYSTEMD_MANAGER} && {SYSTEMD_LINGERING} && {has_unit}")
    } else {
        format!("{SYSTEMD_MANAGER} && {has_unit} && {SYSTEMD_LINGERING}")
    };
    let detached = restart_detached(json);
    let foreign =
        if install { format!("{FOREIGN_UNIT_REFUSAL}{}", migrate(false)) } else { migrate(false) };
    let refresh = if install { String::new() } else { unit_refresh() };
    let auto_update = host_auto_update::install_script();
    format!(
        "{refresh}{}{foreign}if {usable}; then
acpmux_auto_update() {{
{auto_update}}}
if systemctl --user is-active --quiet acpmux.service && {{ [ -z \"$p\" ] || [ \"$u\" = acpmux.service ]; }}; then systemctl --user restart acpmux.service && acpmux_auto_update && echo {SYSTEMD_STARTED}
else {SHUTDOWN_KEEPING_AGENTS}; {STILL_RUNNING_CHECK}
systemctl --user enable --now acpmux.service && acpmux_auto_update && echo {SYSTEMD_STARTED}; fi
else {detached}; fi",
        daemon_unit()
    )
}

/// Setup's [`linux_restart`]; a failed [`migrate`] that changed things
/// goes back ([`migrate_back`]), never leaving it renamed.
pub(super) fn setup_restart(r: &dyn Remote, json: bool) -> Result<String> {
    let out = r.exec(&linux_restart(true, json), None)?;
    if out.ok {
        return Ok(out.stdout.trim().to_owned());
    }
    let mut why = format!("ssh {} failed: {}", r.host(), out.stderr.trim());
    if let Some(unit) = out.stdout.lines().find_map(|l| l.strip_prefix(MIGRATING)) {
        match unit_back(unit).map(|back| run(r, &back)) {
            Some(Ok(_)) => why.push_str(&format!("; the daemon was moved back to {unit}")),
            Some(Err(e)) => {
                why.push_str(&format!("; moving the daemon back to {unit} failed: {e}"))
            }
            None => why.push_str(&format!("; cannot move the daemon back to {unit}")),
        }
    }
    Err(anyhow!(why))
}

fn linux_status(r: &dyn Remote, out: String, json: bool) -> Result<String> {
    if out.lines().any(|l| l.trim() == SYSTEMD_STARTED) {
        std::thread::sleep(LAUNCHD_START_GRACE);
        return launchd_status(r, json);
    }
    Ok(out)
}

/// Connect now and wait: add/replace at `url`, else reconnect (restarted).
async fn connect_peer(client: &Client, name: &str, url: Option<&str>) -> Result<Value> {
    match url {
        Some(url) => {
            client
                .request("_acpmux/peer_add", json!({"name": name, "url": url, "wait": true}))
                .await
        }
        None => {
            client
                .request(
                    "_acpmux/peer_reconnect",
                    json!({"name": name, "wait": true, "force": true}),
                )
                .await
        }
    }
}

/// Port included only when not the default.
pub(crate) fn ssh_peer_url(host: &str, port: u16) -> String {
    if port == crate::peer::SSH_PEER_PORT {
        format!("ssh://{host}")
    } else {
        format!("ssh://{host}:{port}")
    }
}

/// The peer name a host gets by default: its first label, without `user@`.
pub(crate) fn short_name(host: &str) -> String {
    host.split('@').next_back().unwrap_or(host).split('.').next().unwrap_or(host).to_owned()
}

/// `host setup`'s choices, past the host and its name.
pub(crate) struct SetupOptions {
    /// The port the daemon listens on.
    pub port: u16,
    /// False: `--no-auto-update`, off the timer.
    pub auto_update: bool,
    /// Replace a binary of a newer commit too (`--allow-downgrade`).
    pub allow_downgrade: bool,
    /// Restart the daemon even inside the host's restart window (`--now`).
    pub now: bool,
}

/// `host setup`'s install, holding the update lock and fence.
/// [`restart_window_check`] refuses before any copy (the install step
/// re-checks); else push, start and [`stamp_restart`] to keep the window.
/// Answers version, status, why auto-update is off. Runs with [`ServiceEnv`]
/// (window, home, socket) to ask the unit's daemon.
pub(crate) fn setup_locked(
    remote: &dyn Remote,
    opts: &SetupOptions,
) -> Result<(String, String, Option<String>)> {
    let service = &ServiceEnv(remote);
    let ask = format!(
        "acpmux_nw={}\n{}if acpmux_window; then printf '%s\\n' \"$acpmux_why\"; fi",
        u8::from(opts.now),
        restart_window_check()
    );
    let held = run(service, &ask)?;
    if !held.is_empty() {
        return Err(RestartWindow(format!("{}: {held}", remote.host())).into());
    }
    let version = push_binary(service, DAEMON_BIN, opts.allow_downgrade, opts.now)?;
    if !opts.auto_update {
        let mark = host_auto_update::NO_AUTO_UPDATE;
        run(remote, &format!("mkdir -p {REMOTE_HOME} && touch {REMOTE_HOME}/{mark}"))?;
    }
    let (status, auto_update_off) = install_daemon(remote, opts.port, false)?;
    // A stamp that cannot be written only loses the window.
    let _ = run(remote, &stamp_restart());
    Ok((version, status, auto_update_off))
}

/// Install on `host`, add peer `name` ([`setup_locked`]).
pub(crate) async fn setup(
    client: Arc<Client>,
    host: &str,
    name: Option<String>,
    opts: SetupOptions,
    json_out: bool,
) -> Result<()> {
    let name = name.unwrap_or_else(|| short_name(host));
    let port = opts.port;
    let ssh = SshRemote(host);
    let lock = lock_to_install(&ssh)?;
    let remote = lock.fence(&ssh);
    let (version, status, auto_update_off) = setup_locked(&remote, &opts)?;
    drop(lock);
    // Register (or re-register) the peer.
    let url = ssh_peer_url(host, port);
    // Always with the url: a known peer takes the host and port given now.
    let peers = connect_peer(&client, &name, Some(url.as_str())).await?;
    if json_out {
        let mut row = json!({"host": host, "name": name, "remoteVersion": version, "status": status, "peers": peers.get("peers")});
        if let Some(why) = auto_update_off {
            row["autoUpdateOff"] = json!(why);
        }
        print_json(&row);
    } else {
        println!("{host}: {version}");
        for l in status.lines() {
            println!("  {l}");
        }
        if let Some(why) = auto_update_off {
            println!("  auto-update off: {why}");
        }
        let p = peers.get("peers").and_then(Value::as_array).and_then(|a| {
            a.iter().find(|p| p.get("name").and_then(Value::as_str) == Some(name.as_str())).cloned()
        });
        println!(
            "peer {name}: {}",
            p.as_ref()
                .and_then(|p| p.get("connected"))
                .and_then(Value::as_bool)
                .map(|c| if c { "connected" } else { "connecting…" })
                .unwrap_or("unknown")
        );
    }
    Ok(())
}

/// `existing` with the listener on `127.0.0.1:port`: its token kept, else `fresh`,
/// `tokenRotated` 1 (a new token never rotates). Store, policy: only if missing.
fn daemon_config(existing: &str, port: u16, fresh: &str) -> Value {
    let mut cfg: Value = serde_json::from_str(existing).unwrap_or_else(|_| json!({}));
    if !cfg.is_object() {
        cfg = json!({});
    }
    let kept = cfg.pointer("/websocket/token").and_then(Value::as_str).map(str::to_owned);
    let mut websocket =
        cfg.get("websocket").cloned().filter(Value::is_object).unwrap_or_else(|| json!({}));
    websocket["listen"] = json!(format!("127.0.0.1:{port}"));
    websocket["token"] = json!(kept.clone().unwrap_or_else(|| fresh.to_owned()));
    if kept.is_none() {
        websocket["tokenRotated"] = json!(1);
    }
    cfg["websocket"] = websocket;
    if cfg.get("store").is_none() {
        cfg["store"] = json!({"mode": "local"});
    }
    if cfg.get("permissionPolicy").is_none() {
        cfg["permissionPolicy"] = json!("ask");
    }
    cfg
}

/// Config via stdin: the token stays off command lines (`ps`, remote shell).
/// Owner-only whatever the umask; one rename.
fn config_write_script() -> String {
    format!(
        "mkdir -p {REMOTE_HOME} && chmod 700 {REMOTE_HOME} && umask 077 && cat > {REMOTE_HOME}/config.json.new && chmod 600 {REMOTE_HOME}/config.json.new && mv -f {REMOTE_HOME}/config.json.new {REMOTE_HOME}/config.json"
    )
}

/// Write `cfg_text` as the remote daemon config, over stdin.
fn write_config(r: &dyn Remote, cfg_text: &str) -> Result<()> {
    let out = r.exec(&config_write_script(), Some(cfg_text.as_bytes()))?;
    if !out.ok {
        return Err(anyhow!(
            "writing the daemon config on {} failed: {}",
            r.host(),
            out.stderr.trim()
        ));
    }
    Ok(())
}

/// (Re)start [`DAEMON_BIN`]'s daemon, ensuring its `port` listener and token
/// ([`daemon_config`]); launchd, else [`linux_restart`]. Returns status. `r`
/// is fenced under the update lock ([`lock_updates`]).
pub(crate) fn install_daemon(
    r: &dyn Remote,
    port: u16,
    json: bool,
) -> Result<(String, Option<String>)> {
    let existing = run(r, &format!("cat {REMOTE_HOME}/config.json 2>/dev/null || echo '{{}}'"))?;
    let mut fresh = [0u8; 24];
    getrandom_fill(&mut fresh)?;
    let fresh: String = fresh.iter().map(|x| format!("{x:02x}")).collect();
    let cfg = daemon_config(&existing, port, &fresh);
    write_config(r, &serde_json::to_string_pretty(&cfg)?)?;
    let os = run(r, "uname -s")?;
    if os != "Darwin" {
        let out = setup_restart(r, json)?;
        let (out, auto_update_off) = host_auto_update::take_auto_update_off(&out);
        return Ok((linux_status(r, out, json)?, auto_update_off));
    }
    let home = run(r, "echo $HOME")?;
    // An app's LaunchAgent stays its own; a rewrite would be retaken.
    use crate::cli::daemon_service;
    let existing = run(r, "cat ~/Library/LaunchAgents/com.acpmux.daemon.plist 2>/dev/null; true")?;
    let held = daemon_service::plist_program(&existing).filter(|program| {
        daemon_service::app_bin_dir(program).is_some()
            && run(
                r,
                &format!(
                    "[ -x {} ] && echo yes || true",
                    crate::run_elsewhere::shell_quote(&program.display().to_string())
                ),
            )
            .is_ok_and(|out| out == "yes")
    });
    let home_path = Path::new(&home);
    let program = daemon_service::launchd_program(
        home_path,
        Path::new(DAEMON_BIN),
        held.is_some().then_some(existing.as_str()),
        &|_| true,
    );
    let (plist, reload) = if held.is_some() {
        (daemon_service::plist_for(home_path, &program), launchd_reload_with(json, &program))
    } else {
        (PLIST.replace("__HOME__", &home), launchd_reload(json))
    };
    run(
        r,
        &format!(
            "mkdir -p ~/Library/LaunchAgents && cat > ~/Library/LaunchAgents/com.acpmux.daemon.plist <<'ACPMUX_PLIST'\n{plist}\nACPMUX_PLIST\n{reload}"
        ),
    )?;
    std::thread::sleep(LAUNCHD_START_GRACE);
    Ok((launchd_status(r, json)?, None))
}

/// Only a numeric suffix is a port, so bracketed IPv6 stays whole.
fn ssh_host(url: &str) -> Option<String> {
    crate::peer::ssh_target(url).ok().map(|t| t.destination)
}

/// A failure aborts: no weak token.
fn getrandom_fill(buf: &mut [u8]) -> Result<()> {
    getrandom::fill(buf)
        .map_err(|e| anyhow!("the OS random generator for the WebSocket token: {e}"))
}

#[cfg(test)]
#[path = "hosts_tests.rs"]
mod tests;

#[cfg(all(test, unix))]
#[path = "hosts_first_contact_tests.rs"]
mod first_contact_tests;
