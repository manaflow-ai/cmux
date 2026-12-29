//! Durable agent sessions (plans/cmux-next/durable-sessions.md): with agent
//! hosts on, killing or upgrading the acpmux daemon mid-turn neither stops
//! the agent nor loses its output, and a permission prompt shown before the
//! restart is still answerable after the new daemon adopts the host.
#[path = "../durable_agents/adopted_overload.rs"]
mod adopted_overload;
#[path = "../durable_agents/adopted_shell_reads.rs"]
mod adopted_shell_reads;
#[path = "../durable_agents/adoption_unlogged_tail.rs"]
mod adoption_unlogged_tail;
#[path = "../durable_agents/ancestor_answer.rs"]
mod ancestor_answer;
#[path = "../durable_agents/answer_link_down.rs"]
mod answer_link_down;
#[path = "../durable_agents/bg_caller_restart.rs"]
mod bg_caller_restart;
#[path = "../durable_agents/bg_cli_stop.rs"]
mod bg_cli_stop;
#[cfg(target_os = "linux")]
#[path = "../durable_agents/bg_replaced_binary.rs"]
mod bg_replaced_binary;
#[path = "../durable_agents/caller_identity_restart.rs"]
mod caller_identity_restart;
#[path = "../durable_agents/carried_overload.rs"]
mod carried_overload;
#[path = "../durable_agents/carried_restart.rs"]
mod carried_restart;
#[path = "../durable_agents/claude_launch_auth.rs"]
mod claude_launch_auth;
#[cfg(debug_assertions)]
#[path = "../durable_agents/claude_recovery.rs"]
mod claude_recovery;
#[cfg(target_os = "linux")]
#[path = "../durable_agents/credential_restart.rs"]
mod credential_restart;
#[cfg(debug_assertions)]
#[path = "../durable_agents/credential_withdrawal.rs"]
mod credential_withdrawal;
use crate::daemon_env;
#[cfg(target_os = "linux")]
#[path = "../durable_agents/daemon_turn_scope.rs"]
mod daemon_turn_scope;
#[path = "../durable_agents/grant_cleared.rs"]
mod grant_cleared;
#[path = "../durable_agents/handoff_gap.rs"]
mod handoff_gap;
#[path = "../durable_agents/host_crash.rs"]
mod host_crash;
#[path = "../durable_agents/host_level_move.rs"]
mod host_level_move;
#[path = "../durable_agents/host_reboot.rs"]
mod host_reboot;
#[path = "../durable_agents/idle_adopted.rs"]
mod idle_adopted;
#[path = "../durable_agents/idle_subsessions_restart.rs"]
mod idle_subsessions_restart;
#[path = "../durable_agents/late_hello_adoption.rs"]
mod late_hello_adoption;
#[path = "../durable_agents/loop_panic.rs"]
mod loop_panic;
#[path = "../durable_agents/lost_link_turn.rs"]
mod lost_link_turn;
#[path = "../durable_agents/overload_duress.rs"]
mod overload_duress;
#[path = "../durable_agents/queue_edit_parts.rs"]
mod queue_edit_parts;
#[path = "../durable_agents/queue_restore.rs"]
mod queue_restore;
#[path = "../durable_agents/reconnect_priority.rs"]
mod reconnect_priority;
#[path = "../durable_agents/restart_exactly_once.rs"]
mod restart_exactly_once;
#[path = "../durable_agents/restart_fence.rs"]
mod restart_fence;
#[path = "../durable_agents/restart_reattach.rs"]
mod restart_reattach;
#[path = "../durable_agents/retry_restore.rs"]
mod retry_restore;
#[path = "../durable_agents/stalled_turn.rs"]
mod stalled_turn;
#[path = "../durable_agents/stop_if_idle_unadopted.rs"]
mod stop_if_idle_unadopted;
#[path = "../durable_agents/streaming_restart_gap.rs"]
mod streaming_restart_gap;
#[path = "../durable_agents/take_over_dark_time.rs"]
mod take_over_dark_time;
#[path = "../durable_agents/take_over_replaced_binary.rs"]
mod take_over_replaced_binary;
#[path = "../durable_agents/take_over_under_load.rs"]
mod take_over_under_load;
#[path = "../durable_agents/transfer_authority.rs"]
mod transfer_authority;
#[path = "../durable_agents/translator_panic.rs"]
mod translator_panic;
#[path = "../durable_agents/unread_store.rs"]
mod unread_store;
#[path = "../durable_agents/unrecorded_token_restart.rs"]
mod unrecorded_token_restart;
#[path = "../durable_agents/update_tool_call.rs"]
mod update_tool_call;
// This process runs stand-in agents (the fake agents under tests/). The restart harness's sizes
// and budget (`restart_reattach.rs`) are test-runner knobs that hold no credential.

use serde_json::{Value, json};
use std::io::{BufRead, BufReader};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");

struct Daemon {
    child: Option<Child>,
    /// The binary each start runs (a test's copy it then replaces).
    exe: PathBuf,
    home: PathBuf,
    socket: PathBuf,
    /// Extra daemon environment (the idle harness period).
    env: Vec<(String, String)>,
    /// The person key each start passes on `--person-key-fd 3`, as the app's launcher does.
    key: Option<String>,
}

impl Daemon {
    fn new(tag: &str, policy: &str) -> Self {
        Self::with_env(tag, policy, &[])
    }

    fn with_env(tag: &str, policy: &str, env: &[(&str, &str)]) -> Self {
        // Short: socket paths must stay under the macOS limit.
        let home = std::env::temp_dir().join(format!("amd-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).unwrap();
        std::fs::write(
            home.join("config.json"),
            json!({"harnesses": {"fake": {"argv": ["python3", FAKE]}}, "defaultHarness": "fake", "permissionPolicy": policy}).to_string(),
        )
        .unwrap();
        let socket = home.join("s.sock");
        let env = env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        let exe = daemon_env::bin().to_path_buf();
        let mut daemon = Self { child: None, exe, home, socket, env, key: None };
        daemon.start();
        daemon
    }

    /// A daemon whose fake agent steers as Claude Code does (`FAKE_CLAUDE_STEER`).
    fn claude_steering(tag: &str) -> Self {
        Self::claude_steering_with(tag, &[])
    }

    /// [`Self::claude_steering`], with more `NAME=value` settings for the fake agent.
    fn claude_steering_with(tag: &str, agent_env: &[&str]) -> Self {
        let mut daemon = Self::with_env(tag, "approve-all", &[]);
        daemon.sigterm();
        let mut argv = vec!["/usr/bin/env", "FAKE_CLAUDE_STEER=1"];
        argv.extend_from_slice(agent_env);
        argv.extend_from_slice(&["python3", FAKE]);
        std::fs::write(
            daemon.home.join("config.json"),
            json!({"harnesses": {"fake": {"argv": argv}}, "defaultHarness": "fake", "permissionPolicy": "approve-all"}).to_string(),
        )
        .unwrap();
        daemon.start();
        daemon
    }

    /// A daemon whose default harness is `cmux`, the model router's profile:
    /// Claude Code (claude-stdio, fake_claude.py) under a name that is not `claude*`,
    /// with `env` on top. Its "fg-shell" waits two minutes for Ctrl-B, past any restart.
    fn claude_router(tag: &str, env: &[(&str, &str)]) -> Self {
        let mut daemon = Self::with_env(tag, "approve-all", &[]);
        daemon.sigterm();
        let claude_home = daemon.home.join("claude");
        std::fs::create_dir_all(&claude_home).unwrap();
        let mut harness_env =
            json!({"CLAUDE_CONFIG_DIR": claude_home, "FAKE_CLAUDE_FG_WAIT_S": "120"});
        for (k, v) in env {
            harness_env[*k] = json!(v);
        }
        std::fs::write(
            daemon.home.join("config.json"),
            json!({"harnesses": {"cmux": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio", "env": harness_env}}, "defaultHarness": "cmux", "permissionPolicy": "approve-all"}).to_string(),
        )
        .unwrap();
        daemon.start();
        daemon
    }

    /// A daemon that gets `key` on `--person-key-fd` at each start.
    fn keyed(tag: &str, policy: &str, key: &str) -> Self {
        let mut daemon = Self::with_env(tag, policy, &[]);
        daemon.sigterm();
        daemon.key = Some(key.to_owned());
        daemon.start();
        daemon
    }

    fn start(&mut self) {
        self.start_with(&[]);
    }

    /// A new daemon takes this home over while this one runs (`daemon run --take-over`, as each
    /// cmux NIGHTLY install starts one): the running one hands over and exits, its agents kept.
    fn take_over(&mut self) {
        let mut old = self.child.take().expect("a daemon runs");
        self.start_with(&["--take-over"]);
        let status = old.wait().unwrap();
        assert!(status.success(), "the daemon taken over exited badly: {status}");
    }

    fn start_with(&mut self, extra: &[&str]) {
        assert!(self.child.is_none());
        let mut child = self.spawn_daemon(extra);
        // The ready line, after any log line the daemon printed first (a catalog refresh warning).
        let ready = ready_line(&mut child);
        assert!(ready.contains("\"ready\":true"), "daemon not ready");
        // The socket it bound: a short alias when the configured path is past
        // the Unix limit (a long TMPDIR).
        if let Some(bound) = serde_json::from_str::<Value>(&ready)
            .ok()
            .and_then(|v| v["socket"].as_str().map(PathBuf::from))
        {
            self.socket = bound;
        }
        self.child = Some(child);
    }

    /// `daemon run` of this home with `extra`, its stdout piped for the ready line ([`ready_line`]).
    fn spawn_daemon(&self, extra: &[&str]) -> Child {
        let mut command = std::process::Command::new(&self.exe);
        daemon_env::apply(&mut command, &self.home, daemon_env::Agents::StandIn, &[]);
        command
            .args(["daemon", "run", "--listen", "127.0.0.1:0", "--ready-fd", "1", "--log", "warn"])
            .args(extra)
            .env("ACPMUX_HOME", &self.home)
            .env("ACPMUX_SOCKET", &self.socket)
            // No catalog fetch: a test never reaches the network, and the fetch's
            // warning (a catalog server 404) came on stdout before the ready line.
            .env("ACPMUX_CATALOG_FETCH", "0")
            .env("ACPMUX_LOGIN_ENV", "0")
            .envs(self.env.iter().map(|(k, v)| (k, v)))
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());
        let mut fds = [-1i32; 2];
        if let Some(key) = &self.key {
            command.args(["--person-key-fd", "3"]);
            // SAFETY: a fresh pipe; both ends are owned here.
            assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
            let line = format!("{key}\n");
            // SAFETY: the write end is open; the line fits the pipe buffer.
            let n = unsafe { libc::write(fds[1], line.as_ptr().cast(), line.len()) };
            assert_eq!(n as usize, line.len());
            // SAFETY: closing our own write end.
            unsafe { libc::close(fds[1]) };
            let read_end = fds[0];
            // SAFETY: only dup2 between fork and exec (async-signal-safe).
            unsafe {
                command.pre_exec(move || {
                    if libc::dup2(read_end, 3) < 0 {
                        return Err(std::io::Error::last_os_error());
                    }
                    Ok(())
                });
            }
        }
        let child = command.spawn().expect("start daemon");
        if fds[0] >= 0 {
            // SAFETY: the child has its own copy on fd 3.
            unsafe { libc::close(fds[0]) };
        }
        child
    }

    /// The daemon dies without any chance to clean up (a crash).
    fn sigkill(&mut self) {
        let mut child = self.child.take().unwrap();
        child.kill().unwrap();
        child.wait().unwrap();
    }

    /// `session`'s `session.json` as the next daemon reads it, with this daemon down. After a
    /// kill the event journal may hold a change no checkpoint wrote yet (a new chat's file is
    /// written by a checkpoint): its lines go to the files first, as the next open's replay
    /// writes them (`store::catch_up_journal`). An edit of the file afterwards is what an older
    /// build or a lagging writer left: the journal then holds nothing older to replay over it.
    fn saved_meta_path(&self, session: &str) -> PathBuf {
        assert!(self.child.is_none(), "the daemon still runs");
        acpmux::store::catch_up_journal(&acpmux::config::StoreConfig::default(), &self.home)
            .unwrap_or_else(|e| panic!("catch up the event journal: {e:#}"));
        self.home.join("sessions").join(session).join("session.json")
    }

    /// The daemon is stopped the way an update or the supervisor stops it.
    fn sigterm(&mut self) {
        let mut child = self.child.take().unwrap();
        // SAFETY: signalling this test's own child process.
        assert_eq!(unsafe { libc::kill(child.id() as i32, libc::SIGTERM) }, 0);
        let status = child.wait().unwrap();
        assert!(status.success(), "daemon exited badly on SIGTERM: {status}");
    }

    /// The daemon stopped by itself (`_acpmux/shutdown`).
    fn wait_exit(&mut self) {
        let mut child = self.child.take().unwrap();
        let status = child.wait().unwrap();
        assert!(status.success(), "daemon exited badly after _acpmux/shutdown: {status}");
    }

    async fn rpc(&self) -> Rpc {
        Rpc::connect(&self.socket).await
    }

    fn events(&self, session: &str) -> Vec<Value> {
        let dir = self.home.join("sessions").join(session).join("events");
        let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)
            .map(|d| d.filter_map(|e| e.ok().map(|e| e.path())).collect())
            .unwrap_or_default();
        files.sort();
        files
            .iter()
            .flat_map(|f| {
                std::fs::read_to_string(f)
                    .unwrap_or_default()
                    .lines()
                    .map(str::to_owned)
                    .collect::<Vec<_>>()
            })
            .filter_map(|l| serde_json::from_str(&l).ok())
            .collect()
    }

    /// Waits (test polling) until the session log has a record `pred` accepts.
    fn wait_event(&self, session: &str, what: &str, pred: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            if let Some(e) = self.events(session).into_iter().find(|e| pred(e)) {
                return e;
            }
            assert!(Instant::now() < deadline, "no {what} in the log: {:#?}", self.events(session));
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn host_record(&self, session: &str) -> Value {
        let path = self.home.join("hosts").join(format!("{session}.json"));
        serde_json::from_slice(&std::fs::read(&path).expect("host record")).unwrap()
    }
}

/// A started daemon's ready line (`"ready":true`), past any log line it printed first; empty when
/// its stdout closed without one.
fn ready_line(child: &mut Child) -> String {
    let mut stdout = BufReader::new(child.stdout.take().unwrap());
    let mut ready = String::new();
    while stdout.read_line(&mut ready).unwrap() > 0 && !ready.contains("\"ready\":true") {
        ready.clear();
    }
    ready
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        // End every host this test started.
        if let Ok(dir) = std::fs::read_dir(self.home.join("hosts")) {
            for path in dir.filter_map(|e| e.ok().map(|e| e.path())) {
                if path.extension().and_then(|e| e.to_str()) != Some("json") {
                    continue;
                }
                if let Ok(r) =
                    serde_json::from_slice::<Value>(&std::fs::read(&path).unwrap_or_default())
                {
                    for pid in
                        [r["harness_pid"].as_i64(), r["host_pid"].as_i64()].into_iter().flatten()
                    {
                        // SAFETY: process groups this test's daemon created.
                        unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
                    }
                }
            }
        }
        let _ = std::fs::remove_dir_all(&self.home);
    }
}

struct Rpc {
    lines: tokio::io::Lines<tokio::io::BufReader<tokio::net::unix::OwnedReadHalf>>,
    wr: tokio::net::unix::OwnedWriteHalf,
    next: i64,
}

impl Rpc {
    async fn connect(path: &Path) -> Self {
        let s = tokio::net::UnixStream::connect(path).await.expect("connect to daemon socket");
        let (rd, wr) = s.into_split();
        Self { lines: tokio::io::BufReader::new(rd).lines(), wr, next: 0 }
    }

    async fn send(&mut self, method: &str, params: Value) -> i64 {
        self.next += 1;
        let line = json!({"jsonrpc": "2.0", "id": self.next, "method": method, "params": params});
        self.wr.write_all(format!("{line}\n").as_bytes()).await.unwrap();
        self.next
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        let v = self.reply(method, params).await;
        assert!(v.get("error").is_none(), "{method} failed: {v}");
        v["result"].clone()
    }

    /// The whole reply (result or error).
    async fn reply(&mut self, method: &str, params: Value) -> Value {
        let id = self.send(method, params).await;
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.lines.next_line())
                .await
                .expect("daemon answered in time")
                .unwrap()
                .expect("daemon closed the socket");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }
}

fn make_fifo(path: &Path) {
    let c = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: valid NUL-terminated path.
    assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
}

fn alive(pid: i64) -> bool {
    // SAFETY: signal 0 only checks existence.
    let exists = unsafe { libc::kill(pid as i32, 0) == 0 };
    exists && !ended(pid)
}

/// Whether `pid` has ended but is still in the process table: exiting (macOS `ps` state `E`) or
/// a zombie no parent reaped yet (`Z`; `X` on Linux). A killed process whose parent is gone waits
/// for launchd to run its exit and reap it, which takes seconds on a loaded Mac: that is the
/// OS's reaper, not the product (the full-run failure "its MCP server outlived the hibernation").
fn ended(pid: i64) -> bool {
    let Ok(out) =
        std::process::Command::new("ps").args(["-o", "stat=", "-p", &pid.to_string()]).output()
    else {
        return false;
    };
    let stat = String::from_utf8_lossy(&out.stdout);
    let stat = stat.trim();
    stat.starts_with('Z')
        || stat.starts_with('X')
        || (cfg!(target_os = "macos") && stat.contains('E'))
}

/// Whether `pid` is gone within `within`: exited, or exiting with no way back (`ended`).
fn gone_within(pid: i64, within: Duration) -> bool {
    let deadline = Instant::now() + within;
    while alive(pid) {
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    true
}

fn chunk(e: &Value, text: &str) -> bool {
    e["msg"]["params"]["update"]["sessionUpdate"] == "agent_message_chunk"
        && e["msg"]["params"]["update"]["content"]["text"] == text
}

async fn new_session(daemon: &Daemon) -> String {
    let mut rpc = daemon.rpc().await;
    let created = rpc.call("session/new", json!({"cwd": daemon.home, "mcpServers": []})).await;
    created["sessionId"].as_str().expect("session id").to_owned()
}

#[tokio::test]
async fn agent_turn_survives_a_daemon_crash_and_completes_after_adoption() {
    let mut daemon = Daemon::new("crash", "approve-all");
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));
    let host = daemon.host_record(&session);
    let harness_pid = host["harness_pid"].as_i64().unwrap();

    daemon.sigkill();
    drop(client);
    assert!(alive(harness_pid), "the agent died with the daemon");
    // The agent finishes its turn while no daemon runs.
    std::fs::write(&gate, b"go").unwrap();

    daemon.start();
    let result = daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
    assert_eq!(result["msg"]["status"], "completed", "{result}");
    let events = daemon.events(&session);
    assert!(events.iter().any(|e| e["kind"] == "host_adopted"), "no host_adopted record");
    assert_eq!(events.iter().filter(|e| chunk(e, "before-gate")).count(), 1, "repeated output");
    assert_eq!(
        events.iter().filter(|e| chunk(e, "after-gate")).count(),
        1,
        "output produced while no daemon ran was lost or repeated"
    );
    assert!(
        !events.iter().any(|e| e["msg"]["detail"] == "outcome_unknown"),
        "the adopted turn was marked lost"
    );

    // The adopted agent keeps working, with fresh request ids.
    let mut rpc = daemon.rpc().await;
    let reply = rpc
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "hello again"}]}),
        )
        .await;
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    assert!(alive(harness_pid), "a second agent replaced the adopted one");
}

/// A live agent host says its build, the host record's (`hostBuild`): this daemon's own here, so
/// neither the chat (`hostBuildDiffers`) nor `daemon status` (`hostsOnOtherBuilds`) says it differs.
#[tokio::test]
async fn a_live_host_on_the_daemons_build_does_not_differ() {
    let daemon = Daemon::new("hostbuild", "approve-all");
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let reply = rpc
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "hello"}]}),
        )
        .await;
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    let host = daemon.host_record(&session);
    let status = rpc.call("_acpmux/status", json!({})).await;
    let info = rpc.call("_acpmux/info", json!({"sessionId": session})).await;
    assert_eq!(info["hostBuild"], host["host_build"], "{info}");
    assert_eq!(info["hostBuild"], status["build"], "the host runs the daemon's build");
    assert_eq!(info["hostBuildDiffers"], false, "{info}");
    assert_eq!(status["hostsOnOtherBuilds"], 0, "{status}");
    assert_eq!(status["liveAgents"], 1, "{status}");
}

/// A daemon whose turns stall after 300 ms (`stalledTurnMs`) runs `mode: GATE` (fake_agent.py)
/// until `ready` logs, is killed and started again, and adopts the turn: the chat's summary
/// 600 ms after that, with the daemon, the chat and the gate that ends the turn.
async fn adopted_after(
    tag: &str,
    mode: &str,
    ready: impl Fn(&Value) -> bool,
) -> (Daemon, String, PathBuf, Value) {
    let mut daemon = Daemon::new(tag, "approve-all");
    daemon.sigterm();
    std::fs::write(
        daemon.home.join("config.json"),
        json!({"harnesses": {"fake": {"argv": ["python3", FAKE]}}, "defaultHarness": "fake", "permissionPolicy": "approve-all", "stalledTurnMs": 300}).to_string(),
    )
    .unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("{mode}: {}", gate.display())}]}),
        )
        .await;
    daemon.wait_event(&session, "the running tool call", ready);

    daemon.sigkill();
    drop(client);
    daemon.start();
    until_turn_restored(&daemon, &session).await;
    tokio::time::sleep(Duration::from_millis(600)).await;
    let all = daemon.rpc().await.call("_acpmux/sessions", json!({})).await;
    let entry = all["sessions"]
        .as_array()
        .and_then(|all| all.iter().find(|s| s["sessionId"] == session))
        .cloned()
        .unwrap_or(Value::Null);
    (daemon, session, gate, entry)
}

/// Opens `gate` and waits for the turn to complete.
fn ends_its_turn(daemon: &Daemon, session: &str, gate: &Path) {
    std::fs::write(gate, b"go").unwrap();
    let result = daemon.wait_event(session, "turn_result", |e| e["kind"] == "turn_result");
    assert_eq!(result["msg"]["status"], "completed", "{result}");
}

/// Goal 8 (`lane.stalledSince`, hub/activity.rs): a tool call still running across a daemon
/// restart is still in flight once the next daemon adopts its host, so the turn waiting on it
/// does not read as stalled. The adopting daemon rebuilt the turn with no tool calls in flight.
#[tokio::test]
async fn a_tool_call_running_across_a_restart_keeps_its_turn_from_stalling() {
    let (daemon, session, gate, entry) =
        adopted_after("stall-up", "work-gate", |e| e["kind"] == "tool_call").await;
    assert_eq!(entry["lane"]["state"], "working", "{entry}");
    assert!(entry["lane"]["stalledSince"].is_null(), "its tool call still runs: {entry}");
    assert_eq!(entry["turn"]["activity"], "Run cargo test", "its tool call, from the log: {entry}");
    ends_its_turn(&daemon, &session, &gate);
}

/// A subagent's tool call is not its parent turn's: rebuilt after a restart, the parent turn
/// still stalls while only its subagent's tool call runs, and does not take its activity. The
/// log's own subagents say whose an update is, not the update's `_meta`: a tool call of the
/// turn's own that names a subagent there is still the turn's.
#[tokio::test]
async fn a_subagents_tool_call_across_a_restart_is_not_its_parent_turns() {
    let (daemon, session, gate, entry) = adopted_after("stall-sub", "child-gate", |e| {
        e["kind"] == "tool_call" && e["msg"].pointer("/params/_meta/acpmux/subagent").is_some()
    })
    .await;
    assert!(entry["lane"]["stalledSince"].is_u64(), "only its subagent's call runs: {entry}");
    assert!(entry["turn"]["activity"].is_null(), "the subagent's activity: {entry}");
    ends_its_turn(&daemon, &session, &gate);

    let (daemon, session, gate, entry) =
        adopted_after("stall-meta", "meta-gate", |e| e["kind"] == "tool_call").await;
    assert!(entry["lane"]["stalledSince"].is_null(), "its own call runs: {entry}");
    assert_eq!(entry["turn"]["activity"], "Own build", "{entry}");
    ends_its_turn(&daemon, &session, &gate);
}

/// A subagent that runs across a restart is still the chat's subagent once the next daemon adopts
/// its host: its next line is tagged with its session id and the summary still counts it. The
/// adopting daemon started with no subagents, so the child's line after `host_adopted` reached
/// clients untagged and read as the chat's own call (Leo: "why does it say you're still running
/// grep" after a finished turn).
#[tokio::test]
async fn a_subagent_running_across_a_restart_keeps_its_tag_after_adoption() {
    let (daemon, session, gate, entry) = adopted_after("adopt-sub", "child-gate", |e| {
        e["kind"] == "tool_call" && e["msg"].pointer("/params/_meta/acpmux/subagent").is_some()
    })
    .await;
    assert_eq!(entry["subagentsRunning"], 1, "its subagent still runs: {entry}");
    assert_eq!(entry["subagentNames"], json!(["Child"]), "{entry}");
    std::fs::write(&gate, b"go").unwrap();
    let update = daemon.wait_event(&session, "the child's call ending", |e| {
        e["kind"] == "tool_call_update"
            && e["msg"].pointer("/params/update/toolCallId") == Some(&json!("cg-1"))
    });
    assert_eq!(
        update["msg"].pointer("/params/_meta/acpmux/subagent"),
        Some(&json!("child-1")),
        "the subagent's line after adoption is tagged with its session: {update}"
    );
    let result = daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
    assert_eq!(result["msg"]["status"], "completed", "{result}");
}

/// An update restarts acpmux while a turn runs that took a steer (the Chief's `tell`). Claude
/// Code answers a steer "steered" at once and the turn runs on. The adopting daemon must keep
/// the turn open until the turn's own prompt is answered; it settled the turn on the steer's
/// answer instead, so every steered subagent read as finished after the 2026-10-19 nightly
/// update while it kept working (update-keeps-sessions.md).
#[tokio::test]
async fn a_steered_turn_stays_open_across_an_update_restart_until_the_agent_ends_it() {
    let mut daemon = Daemon::claude_steering("steer-up");
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));
    let mut steerer = daemon.rpc().await;
    let steered = steerer
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "a tell"}], "_meta": {"acpmux": {"steer": true}}}),
        )
        .await;
    assert_eq!(steered["stopReason"], "steered", "{steered}");
    let turn_id = daemon.wait_event(&session, "turn_started", |e| e["kind"] == "turn_started")["msg"]
        ["turnId"]
        .clone();
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    daemon.sigterm();
    drop((client, steerer));
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    assert!(alive(harness_pid), "the agent died with the update restart");
    std::fs::write(&gate, b"go").unwrap();
    daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
    let events = daemon.events(&session);
    let after_gate = events.iter().find(|e| chunk(e, "after-gate")).map(|e| e["seq"].as_u64());
    let results: Vec<&Value> = events
        .iter()
        .filter(|e| e["kind"] == "turn_result" && e["msg"]["turnId"] == turn_id)
        .collect();
    assert_eq!(results.len(), 1, "the turn settled more than once: {results:#?}");
    assert_eq!(
        results[0]["msg"]["stopReason"], "end_turn",
        "settled on the steer's answer: {:#?}",
        results[0]
    );
    assert!(
        after_gate.flatten().is_some_and(|g| results[0]["seq"].as_u64().unwrap() > g),
        "the turn settled before the agent ended it: {events:#?}"
    );
}

/// An update restarts acpmux while a turn holds a steer its agent has not read (Claude Code holds
/// a message for the turn's next tool step). The turn ends before that step, and the agent
/// answers the steer "no turn is running". The daemon that wrote the steer runs it as the next
/// turn then, but it is gone; the adopting daemon dropped the answer, so a message the sender was
/// told was steered in never reached the agent.
#[tokio::test]
async fn a_steer_its_turn_never_read_runs_next_after_an_update_restart() {
    let mut daemon = Daemon::claude_steering_with("steer-lost", &["FAKE_STEER_NO_TURN_AT_END=1"]);
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));
    let mut steerer = daemon.rpc().await;
    steerer
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "a tell"}], "_meta": {"acpmux": {"steer": true}}}),
        )
        .await;
    daemon.wait_event(&session, "the steer written to the agent", |e| {
        e["kind"] == "session/prompt" && e["msg"]["params"]["_meta"]["steer"] == true
    });

    daemon.sigterm();
    drop((client, steerer));
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    std::fs::write(&gate, b"go").unwrap();
    let tell = |e: &Value| {
        e["kind"] == "user_message" && e["msg"]["text"] == "a tell" && e["msg"]["steer"] != true
    };
    let turn =
        daemon.wait_event(&session, "the steer run as a turn of its own", tell)["msg"]["turnId"]
            .clone();
    daemon.wait_event(&session, "the steer's turn result", |e| {
        e["kind"] == "turn_result" && e["msg"]["turnId"] == turn
    });
    let runs = daemon.events(&session).iter().filter(|e| tell(e)).count();
    assert_eq!(runs, 1, "the steer ran more than once: {:#?}", daemon.events(&session));
}

/// [`a_steer_its_turn_never_read_runs_next_after_an_update_restart`], when the turn ends while
/// no daemon runs: the agent's `STEER_NO_TURN` answer is in the host's log when the next daemon
/// adopts it, as it is when a shutdown cancels the daemon's watch of the answer before it came
/// (`unread_steer.rs`). The steer still runs next, once.
#[tokio::test]
async fn a_steer_answered_unread_while_no_daemon_runs_runs_next_after_the_restart() {
    let mut daemon = Daemon::claude_steering_with("steer-down", &["FAKE_STEER_NO_TURN_AT_END=1"]);
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));
    let mut steerer = daemon.rpc().await;
    steerer
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "a tell"}], "_meta": {"acpmux": {"steer": true}}}),
        )
        .await;
    daemon.wait_event(&session, "the steer written to the agent", |e| {
        e["kind"] == "session/prompt" && e["msg"]["params"]["_meta"]["steer"] == true
    });

    daemon.sigterm();
    drop((client, steerer));
    // The turn ends, and the steer is answered unread, while no daemon runs.
    std::fs::write(&gate, b"go").unwrap();
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    let tell = |e: &Value| {
        e["kind"] == "user_message" && e["msg"]["text"] == "a tell" && e["msg"]["steer"] != true
    };
    let turn =
        daemon.wait_event(&session, "the steer run as a turn of its own", tell)["msg"]["turnId"]
            .clone();
    daemon.wait_event(&session, "the steer's turn result", |e| {
        e["kind"] == "turn_result" && e["msg"]["turnId"] == turn
    });
    let runs = daemon.events(&session).iter().filter(|e| tell(e)).count();
    assert_eq!(runs, 1, "the steer ran more than once: {:#?}", daemon.events(&session));
}

/// An update restarts acpmux while another agent's message runs as a turn of its own (an inbox
/// notice). The daemon that started the notice writes `inbox_answered` when it ends, and a
/// sender's resend of the message is answered from it. The adopting daemon ended the turn and
/// wrote nothing: the message stayed in the inbox unanswered, and its sender's resend waited
/// for an answer that never came.
#[tokio::test]
async fn a_notice_turn_adopted_across_an_update_restart_answers_its_senders() {
    let mut daemon = Daemon::new("notice-up", "approve-all");
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let from = |prompt_id: &str, text: String, resend: bool| {
        let meta = json!({"promptId": prompt_id, "fromAgent": "coordinator", "class": "block",
                          "steer": false, "resend": resend});
        json!({"sessionId": session, "prompt": [{"type": "text", "text": text}], "_meta": {"acpmux": meta}})
    };
    // The chat's first work runs as its prompt; the next message from another agent is an inbox
    // item, and the notice that carries it is a turn of its own.
    let mut sender = daemon.rpc().await;
    let first = sender.call("session/prompt", from("w-first", "hello".into(), false)).await;
    assert_eq!(first["stopReason"], "end_turn", "{first:#}");
    sender
        .send("session/prompt", from("m-1", format!("notice-gate: {}", gate.display()), false))
        .await;
    daemon.wait_event(&session, "the notice written", |e| {
        e["kind"] == "inbox_noticed"
            && e["msg"]["promptIds"].as_array().is_some_and(|ids| ids.contains(&json!("m-1")))
    });
    daemon.wait_event(&session, "the notice's turn", |e| chunk(e, "before-gate"));

    daemon.sigterm();
    drop(sender);
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    std::fs::write(&gate, b"go").unwrap();
    daemon.wait_event(&session, "the notice's inbox_answered", |e| {
        e["kind"] == "inbox_answered"
            && e["msg"]["promptIds"].as_array().is_some_and(|ids| ids.contains(&json!("m-1")))
    });
    let mut sender = daemon.rpc().await;
    let resend = sender
        .call("session/prompt", from("m-1", format!("notice-gate: {}", gate.display()), true));
    let answer = tokio::time::timeout(Duration::from_secs(20), resend)
        .await
        .expect("the resend was never answered");
    assert_eq!(
        answer["stopReason"], "end_turn",
        "the resend was not answered by its turn: {answer:#}"
    );
}

/// An update restart adopts a running Claude chat without initializing its agent again, so the
/// agent's `steering` capability came back false: every prompt sent into its turns then stopped
/// the turn ("Sent now · stopped the turn") instead of steering, and the composer's hint flipped
/// to "⌘↵ to interrupt" (Leo, 2026-10-20: seven live claude-sr2 chats read steering=false).
#[tokio::test]
async fn an_adopted_chat_still_steers_after_an_update_restart() {
    let mut daemon = Daemon::claude_steering("steer-adopt");
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));

    daemon.sigterm();
    drop(client);
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    let mut rpc = daemon.rpc().await;
    let listed = rpc.call("session/list", json!({})).await;
    let entry = listed["sessions"]
        .as_array()
        .and_then(|all| all.iter().find(|s| s["sessionId"] == session.as_str()))
        .cloned()
        .unwrap_or(Value::Null);
    let steering = &entry["_meta"]["acpmux"]["steering"];
    assert_eq!(steering, true, "the adopted chat lost its steering: {entry}");
    let steered = rpc
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "a tell"}], "_meta": {"acpmux": {"steer": true}}}),
        )
        .await;
    assert_eq!(steered["stopReason"], "steered", "the steer stopped the adopted turn: {steered}");
    std::fs::write(&gate, b"go").unwrap();
    daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
}

/// A chat saved by a build that did not keep `steering` (cc5bd5f68, the daemon that adopted every
/// open chat three times on 2026-10-20) and adopted since never initializes its agent again, so it
/// read steering=false for good: all 57 open chats then stopped their turn for every prompt sent
/// into it (agent-message-steer). A chat whose saved agent is Claude Code's adapter steers: that
/// adapter always does.
#[tokio::test]
async fn a_claude_chat_saved_without_steering_steers_once_adopted() {
    let mut daemon = Daemon::claude_steering("steer-unsaved");
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));

    daemon.sigterm();
    drop(client);
    // The chat as the older build saved it: Claude Code's adapter, no `steering`.
    let path = daemon.saved_meta_path(&session);
    let mut meta: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    meta.as_object_mut().unwrap().remove("steering");
    meta["agentInfo"] = json!({"name": "claude-stdio", "title": "Claude Code"});
    std::fs::write(&path, serde_json::to_vec_pretty(&meta).unwrap()).unwrap();
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");

    let mut rpc = daemon.rpc().await;
    let listed = rpc.call("session/list", json!({})).await;
    let entry = listed["sessions"]
        .as_array()
        .and_then(|all| all.iter().find(|s| s["sessionId"] == session.as_str()))
        .cloned()
        .unwrap_or(Value::Null);
    assert_eq!(
        entry["_meta"]["acpmux"]["steering"], true,
        "the adopted chat does not steer: {entry}"
    );
    let steered = rpc
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "a tell"}], "_meta": {"acpmux": {"steer": true}}}),
        )
        .await;
    assert_eq!(steered["stopReason"], "steered", "the prompt stopped the adopted turn: {steered}");
    std::fs::write(&gate, b"go").unwrap();
    daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
}

/// An update restart adopts a running Claude Code chat's host without starting its agent again,
/// so Ctrl-B goes by what the adopted host runs, not by the chat's saved `agentInfo` (a build that
/// never saved it, or a crash before it did): its summary says `backgroundsWork` and Ctrl-B moves
/// the turn's foreground shell. It read false, so Ctrl-B and subagent Stop were hidden and
/// `_acpmux/process/background` refused until the chat's next fresh start.
#[tokio::test]
async fn an_adopted_claude_chat_still_moves_its_work_after_an_update_restart() {
    let mut daemon = Daemon::claude_router("bg-adopt", &[]);
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "fg-shell"}]}),
        )
        .await;
    daemon.wait_event(&session, "the foreground shell", |e| {
        e["msg"]["params"]["update"]["toolCallId"] == "toolu_fg"
    });

    daemon.sigterm();
    drop(client);
    let path = daemon.saved_meta_path(&session);
    let mut meta: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    meta.as_object_mut().unwrap().remove("agentInfo");
    std::fs::write(&path, serde_json::to_vec_pretty(&meta).unwrap()).unwrap();
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    until_turn_restored(&daemon, &session).await;

    let mut rpc = daemon.rpc().await;
    let listed = rpc.call("session/list", json!({})).await;
    let entry = listed["sessions"]
        .as_array()
        .and_then(|all| all.iter().find(|s| s["sessionId"] == session.as_str()))
        .cloned()
        .unwrap_or(Value::Null);
    assert_eq!(
        entry["_meta"]["acpmux"]["backgroundsWork"], true,
        "the adopted chat hides Ctrl-B: {entry}"
    );
    let moved = rpc.call("_acpmux/process/background", json!({"sessionId": session})).await;
    assert_eq!(moved, json!({"backgrounded": true}));
    daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
}

/// A fresh folder holding the fifo `gate` that fake_claude's backlog waits on (`flood`).
fn flood_gate_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("amd-{tag}-gate-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    make_fifo(&dir.join("gate"));
    dir
}

/// Opens `gate` and waits (test polling) until the agent streamed its backlog: with the daemon
/// down, the agent's host holds every entry for the next one.
fn flood_while_down(gate: &Path) {
    std::fs::write(gate, b"go").unwrap();
    let done = gate.with_extension("done");
    let deadline = Instant::now() + Duration::from_secs(30);
    while !done.exists() {
        assert!(Instant::now() < deadline, "the agent never streamed its backlog");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// Waits until the adopted chat holds its turn again (`_acpmux/sessions` `turn`, which only
/// the running daemon sets).
/// The daemon logs `host_adopted` before it restores the turn in flight (`hub/hosts.rs`
/// `recover_work`), so a Ctrl-B right after that record can find no turn and move nothing.
async fn until_turn_restored(daemon: &Daemon, session: &str) {
    let mut rpc = daemon.rpc().await;
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let all = rpc.call("_acpmux/sessions", json!({})).await;
        let entry = all["sessions"]
            .as_array()
            .and_then(|all| all.iter().find(|s| s["sessionId"] == session))
            .cloned()
            .unwrap_or(Value::Null);
        if !entry["turn"].is_null() {
            return;
        }
        assert!(Instant::now() < deadline, "the adopted turn never ran again: {entry}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// The chat's `backgroundsWork` (`session/list`).
async fn backgrounds_work(daemon: &Daemon, session: &str) -> Value {
    let listed = daemon.rpc().await.call("session/list", json!({})).await;
    let entry = listed["sessions"]
        .as_array()
        .and_then(|all| all.iter().find(|s| s["sessionId"] == session))
        .cloned()
        .unwrap_or(Value::Null);
    entry["_meta"]["acpmux"]["backgroundsWork"].clone()
}

/// Waits (test polling) until the chat's `backgroundsWork` is true: a host whose kind answer
/// came after the daemon's budget decides it when that answer comes, not at adoption.
async fn until_backgrounds_work(daemon: &Daemon, session: &str, what: &str) {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let now = backgrounds_work(daemon, session).await;
        if now == true {
            return;
        }
        assert!(Instant::now() < deadline, "{what}: the chat hides Ctrl-B ({now})");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// With the daemon down: the chat as a build that never saved its agent left it (no `agentInfo`),
/// and the `cmux` profile now of `kind`. A `kind` other than Claude Code's, with no saved agent,
/// leaves only the host's own answer to say the chat moves its work.
fn forget_agent_and_set_router_kind(daemon: &Daemon, session: &str, kind: &str) {
    let path = daemon.saved_meta_path(session);
    let mut meta: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    meta.as_object_mut().unwrap().remove("agentInfo");
    std::fs::write(&path, serde_json::to_vec_pretty(&meta).unwrap()).unwrap();
    set_router_kind(daemon, kind);
}

/// Rewrites the `cmux` profile's `kind` in config.json.
fn set_router_kind(daemon: &Daemon, kind: &str) {
    let path = daemon.home.join("config.json");
    let mut config: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    config["harnesses"]["cmux"]["kind"] = json!(kind);
    std::fs::write(&path, config.to_string()).unwrap();
}

#[path = "../durable_agents/core_part1.rs"]
mod core_part1;
#[path = "../durable_agents/core_part2.rs"]
mod core_part2;
#[path = "../durable_agents/core_part3.rs"]
mod core_part3;
#[allow(unused_imports)]
use core_part1::{
    IDLE_1S, agent_env, cli_shutdown, decision_proof, gated_turn, gated_turn_without_host, list_as,
    queue_survives_restart, queued_images_survive_restart, recorded_token, shots,
};
#[allow(unused_imports)]
use core_part2::{
    left_in_bypass, left_incompatible, left_pinned, mdm_off_push, record_mdm_off,
    rewrite_log_record, status_of,
};
#[allow(unused_imports)]
use core_part3::{PROVEN_KEY, log_while_down, prove, proven_daemon};
