//! Reserved home-chat pool entries (`_acpmux/prewarm {reserveHome: true}`) carry the explicit
//! Claude auth choice (`claudeTeamRoute` / `claudeMachineLogin`) on Claude-family entries and
//! across refills, without polluting non-Claude harnesses' `PoolKey.auth`. A create that asks for
//! a fresh start (`freshStart`) leaves the pooled agent alone.
#![cfg(unix)]

use crate::daemon_env;

use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
const PERSON_KEY: &str = "7a0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6";

struct Daemon {
    child: Option<Child>,
    home: PathBuf,
    user_home: PathBuf,
    socket: PathBuf,
}

impl Daemon {
    fn start(tag: &str, default_harness: &str) -> Self {
        let home = std::env::temp_dir().join(format!("asp-wh-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        let user_home = home.join("u");
        std::fs::create_dir_all(&user_home).unwrap();
        let socket = home.join("s.sock");
        let fake = json!({"argv": ["python3", FAKE]});
        let claude =
            json!({"kind": "claude-stdio", "family": "claude", "argv": ["python3", FAKE_CLAUDE]});
        let launcher = home.join("claude");
        let own = home.join("signed-in-account");
        std::fs::create_dir(&own).unwrap();
        std::fs::write(
            own.join(".credentials.json"),
            r#"{"claudeAiOauth":{"accessToken":"fixture"}}"#,
        )
        .unwrap();
        std::fs::write(
            &launcher,
            format!(
                "#!/bin/sh\ncase \"$1 $2\" in\n  \"auth status\") \
                 echo '{{\"loggedIn\":true,\"authMethod\":\"claude.ai\"}}'; exit 0 ;;\nesac\n\
                 exec python3 \"{FAKE_CLAUDE}\" \"$@\"\n"
            ),
        )
        .unwrap();
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let own_claude = json!({
            "kind": "claude-stdio",
            "family": "claude",
            "argv": [launcher],
            "env": {"CLAUDE_CONFIG_DIR": own},
        });
        std::fs::write(
            home.join("config.json"),
            json!({
                "harnesses": {"fake": fake, "fakeb": claude, "claude": own_claude},
                "defaultHarness": default_harness,
                "permissionPolicy": "approve-all",
                "pool": {"debounceMs": 0},
            })
            .to_string(),
        )
        .unwrap();
        let mut command = daemon_env::command(&home, daemon_env::Agents::StandIn, &[]);
        command.args([
            "daemon",
            "run",
            "--listen",
            "127.0.0.1:0",
            "--ready-fd",
            "1",
            "--log",
            "warn",
        ]);
        let key_fd = person_key_fd(&mut command);
        let mut child = command
            .env("HOME", &user_home)
            .env("ACPMUX_HOME", &home)
            .env("ACPMUX_SOCKET", &socket)
            .env("CMUX_NEXT_CONFIG_FILE", home.join("cmux-next.json"))
            .env("ACPMUX_CATALOG_FETCH", "0")
            .env("ACPMUX_LOGIN_ENV", "0")
            .env("ACPMUX_SPARE_HARNESS", "0")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .expect("start daemon");
        // SAFETY: the child has its own copy on fd 3.
        unsafe { libc::close(key_fd) };
        let _ = daemon_env::ready_line(child.stdout.take().unwrap());
        Self { child: Some(child), home, user_home, socket }
    }

    async fn rpc(&self) -> Rpc {
        Rpc::connect(&self.socket).await
    }

    fn records(&self, dir: &Path) -> Vec<Value> {
        std::fs::read_dir(dir)
            .map(|d| {
                d.filter_map(|e| e.ok().map(|e| e.path()))
                    .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("json"))
                    .filter_map(|p| serde_json::from_slice(&std::fs::read(p).ok()?).ok())
                    .collect()
            })
            .unwrap_or_default()
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        let hosts = self.records(&self.home.join("hosts"));
        let pool = self.records(&self.home.join("hosts").join("pool"));
        for r in hosts.into_iter().chain(pool) {
            for pid in [r["harness_pid"].as_i64(), r["host_pid"].as_i64()].into_iter().flatten() {
                // SAFETY: process groups this test's daemon created.
                unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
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

    async fn raw(&mut self, method: &str, params: Value) -> Value {
        self.next += 1;
        let id = self.next;
        let line = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        self.wr.write_all(format!("{line}\n").as_bytes()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(60), self.lines.next_line())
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

    async fn call(&mut self, method: &str, params: Value) -> Value {
        let v = self.raw(method, params).await;
        assert!(v.get("error").is_none(), "{method} failed: {v}");
        v["result"].clone()
    }

    async fn prove(&mut self) {
        let init = self.call("initialize", json!({"protocolVersion": 1})).await;
        let challenge = &init["_meta"]["acpmux"]["personChallenge"];
        let proof = acpmux::hub::person::person_proof(
            PERSON_KEY,
            acpmux::hub::person::TRANSPORT_UNIX,
            challenge["nonce"].as_str().unwrap_or_else(|| panic!("{init}")),
            challenge["connection"].as_str().unwrap(),
        )
        .unwrap();
        let proven = self.call("_acpmux/person_prove", json!({"proof": proof})).await;
        assert_eq!(proven["person"], true, "{proven}");
    }
}

fn person_key_fd(command: &mut std::process::Command) -> i32 {
    use std::os::unix::process::CommandExt as _;
    command.args(["--person-key-fd", "3"]);
    let mut fds = [-1i32; 2];
    // SAFETY: a fresh pipe; both ends are owned here.
    assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
    let line = format!("{PERSON_KEY}\n");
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
    read_end
}

async fn wait_reserved_ready(rpc: &mut Rpc, harness: &str, exclude_cwd: &Path) -> PathBuf {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let status = rpc.call("_acpmux/status", json!({})).await;
        let found = status["pool"]["entries"].as_array().unwrap().iter().find(|e| {
            e["harness"] == harness
                && e["state"] == "ready"
                && e["roles"].as_array().is_some_and(|r| r.iter().any(|r| r == "reserved"))
                && e["cwd"].as_str().is_some_and(|c| Path::new(c) != exclude_cwd)
        });
        if let Some(entry) = found {
            return PathBuf::from(entry["cwd"].as_str().unwrap());
        }
        assert!(Instant::now() < deadline, "no refilled reserved {harness}: {status}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn reserve_home_with_claude_team_route_matches_session_new_and_refills() {
    let daemon = Daemon::start("team", "fakeb");
    let mut rpc = daemon.rpc().await;
    rpc.prove().await;

    let bad = rpc
        .raw(
            "_acpmux/prewarm",
            json!({"reserveHome": true, "claudeTeamRoute": true, "claudeMachineLogin": true}),
        )
        .await;
    assert!(bad.get("error").is_some(), "conflicting auth choices must fail: {bad}");

    let req = json!({"reserveHome": true, "wait": true, "claudeTeamRoute": true});
    let warmed = rpc.call("_acpmux/prewarm", req).await;
    assert_eq!(warmed["accepted"], true, "{warmed}");
    assert_eq!(warmed["state"], "ready", "{warmed}");
    let first_cwd = PathBuf::from(warmed["cwd"].as_str().expect("reserved cwd"));
    let chats = daemon.user_home.join("chats");
    std::fs::rename(chats.join(".reserved"), chats.join(".claimed-1")).unwrap();

    let meta = json!({"acpmux": {"claudeTeamRoute": true}});
    let first =
        rpc.call("session/new", json!({"cwd": first_cwd, "mcpServers": [], "_meta": meta})).await;
    assert_eq!(first["_meta"]["acpmux"]["startPool"], "warm", "{first}");

    // Refill must keep `claudeTeamRoute: true` so the next home chat hits too.
    let second_cwd = wait_reserved_ready(&mut rpc, "fakeb", &first_cwd).await;
    std::fs::rename(chats.join(".reserved"), chats.join(".claimed-2")).unwrap();
    let second =
        rpc.call("session/new", json!({"cwd": second_cwd, "mcpServers": [], "_meta": meta})).await;
    assert_eq!(second["_meta"]["acpmux"]["startPool"], "warm", "{second}");
}

#[tokio::test(flavor = "multi_thread")]
async fn reserve_home_claude_auth_does_not_pollute_non_claude_default() {
    let daemon = Daemon::start("nonclaude", "fake");
    let mut rpc = daemon.rpc().await;
    rpc.prove().await;

    let req = json!({"reserveHome": true, "wait": true, "claudeTeamRoute": true});
    let warmed = rpc.call("_acpmux/prewarm", req).await;
    assert_eq!(warmed["accepted"], true, "{warmed}");
    assert_eq!(warmed["state"], "ready", "{warmed}");
    let cwd = PathBuf::from(warmed["cwd"].as_str().expect("reserved cwd"));

    let created = rpc
        .call("session/new", json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": {}}}))
        .await;
    assert_eq!(created["_meta"]["acpmux"]["startPool"], "warm", "{created}");
}

#[tokio::test(flavor = "multi_thread")]
async fn reserve_home_with_claude_machine_login_matches_session_new_and_refills() {
    let daemon = Daemon::start("own", "claude");
    let mut rpc = daemon.rpc().await;
    rpc.prove().await;

    let req = json!({"reserveHome": true, "wait": true, "claudeMachineLogin": true});
    let warmed = rpc.call("_acpmux/prewarm", req).await;
    assert_eq!(warmed["accepted"], true, "{warmed}");
    assert_eq!(warmed["state"], "ready", "{warmed}");
    let first_cwd = PathBuf::from(warmed["cwd"].as_str().expect("reserved cwd"));
    let chats = daemon.user_home.join("chats");
    std::fs::rename(chats.join(".reserved"), chats.join(".claimed-1")).unwrap();

    let meta = json!({"acpmux": {"claudeMachineLogin": true}});
    let first =
        rpc.call("session/new", json!({"cwd": first_cwd, "mcpServers": [], "_meta": meta})).await;
    assert_eq!(first["_meta"]["acpmux"]["startPool"], "warm", "{first}");

    let second_cwd = wait_reserved_ready(&mut rpc, "claude", &first_cwd).await;
    std::fs::rename(chats.join(".reserved"), chats.join(".claimed-2")).unwrap();
    let second =
        rpc.call("session/new", json!({"cwd": second_cwd, "mcpServers": [], "_meta": meta})).await;
    assert_eq!(second["_meta"]["acpmux"]["startPool"], "warm", "{second}");
}

/// A create with `_meta.acpmux.freshStart` never takes a pooled agent: its harness gets a
/// `session/new` of its own, in which the Cloud bridge hands a moved chat over. The pooled agent
/// stays for the next create.
#[tokio::test(flavor = "multi_thread")]
async fn a_fresh_start_create_leaves_the_pooled_agent_alone() {
    let daemon = Daemon::start("fresh", "fake");
    let mut rpc = daemon.rpc().await;
    let cwd = daemon.home.join("work");
    std::fs::create_dir(&cwd).unwrap();
    let create = |mux: Value| json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": mux}});
    let warm = json!({"harness": "fake", "cwd": cwd, "wait": true});
    let warmed = rpc.call("_acpmux/prewarm", warm).await;
    assert_eq!(warmed["accepted"], true, "{warmed}");

    let asked = create(json!({"harness": "fake", "freshStart": true}));
    let fresh = rpc.call("session/new", asked).await;
    assert_eq!(fresh["_meta"]["acpmux"]["startPool"], "unshaped", "{fresh}");
    assert_eq!(fresh["_meta"]["acpmux"]["startPoolWhy"], "fresh_start", "{fresh}");

    let next = rpc.call("session/new", create(json!({"harness": "fake"}))).await;
    assert_eq!(next["_meta"]["acpmux"]["startPool"], "warm", "{next}");
}
