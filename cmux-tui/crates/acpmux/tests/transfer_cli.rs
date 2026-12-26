//! `acpmux --json transfer` as an app runs it: a refusal the app shows in its own words comes
//! with a stable `detail` and its data, not only acpmux's text.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
// `move_shapes.rs` reads its run count and folder size from these (a bench run's, not a secret).
const HERMETIC: daemon_env::Process =
    daemon_env::Process::stand_in().keep(&["MOVE_SHAPES_RUNS", "MOVE_SHAPES_MB"]);

use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

struct Rpc {
    lines: tokio::io::Lines<tokio::io::BufReader<tokio::net::unix::OwnedReadHalf>>,
    wr: tokio::net::unix::OwnedWriteHalf,
    next: i64,
}

impl Rpc {
    async fn connect(path: &Path) -> Self {
        let s = tokio::net::UnixStream::connect(path).await.expect("connect to daemon socket");
        let (rd, wr) = s.into_split();
        let mut rpc = Self { lines: tokio::io::BufReader::new(rd).lines(), wr, next: 0 };
        let hello = json!({"protocolVersion": 1, "clientInfo": {"name": "transfer-cli-test"}});
        rpc.call("initialize", hello).await;
        rpc
    }

    /// `connect`, then prove the person with `key` (the one the daemon got on
    /// `--person-key-fd`, [`Daemon::with_person`]), as the app's agent pane does: a mode that
    /// does not ask is the person's to pick (`hub/person.rs`).
    async fn connect_person(path: &Path, key: &str) -> Self {
        let s = tokio::net::UnixStream::connect(path).await.expect("connect to daemon socket");
        let (rd, wr) = s.into_split();
        let mut rpc = Self { lines: tokio::io::BufReader::new(rd).lines(), wr, next: 0 };
        let hello = json!({"protocolVersion": 1, "clientInfo": {"name": "transfer-cli-test"}});
        let init = rpc.call("initialize", hello).await;
        let challenge = &init["_meta"]["acpmux"]["personChallenge"];
        let proof = acpmux::hub::person::person_proof(
            key,
            acpmux::hub::person::TRANSPORT_UNIX,
            challenge["nonce"].as_str().expect("a person challenge"),
            challenge["connection"].as_str().expect("its connection"),
        )
        .expect("a proof");
        rpc.call("_acpmux/person_prove", json!({"proof": proof})).await;
        rpc
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        self.next += 1;
        let id = self.next;
        let line = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        self.wr.write_all(format!("{line}\n").as_bytes()).await.expect("send");
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.lines.next_line())
                .await
                .expect("daemon answered in time")
                .expect("read")
                .expect("daemon closed the socket");
            let v: Value = serde_json::from_str(&line).expect("json line");
            if v.get("id") == Some(&json!(id)) {
                assert!(v.get("error").is_none(), "{method} failed: {v}");
                return v["result"].clone();
            }
        }
    }
}

/// A daemon in its own home, with the test agent as harness `fake`; killed on drop.
struct Daemon {
    home: PathBuf,
    socket: PathBuf,
    child: std::process::Child,
}

impl Daemon {
    async fn start(tag: &str) -> Self {
        Self::with_peer(tag, None).await
    }

    async fn with_peer(tag: &str, target: Option<&Daemon>) -> Self {
        Self::with_env(tag, target, json!({}), &[], "approve-all").await
    }

    /// The same, with the test agent under the harness name `harness`.
    async fn with_harness(tag: &str, target: Option<&Daemon>, harness: &str) -> Self {
        let peer = target.map(|target| (target.home.clone(), target.socket.clone()));
        Self::spawn_as(tag, peer, json!({}), harness).await
    }

    /// [`Self::with_peer`], the test agent also under each name in `also`, in config.json from
    /// the start: a test that edits config.json after the daemon starts races the daemon's own
    /// first save of it (its WebSocket token, made once the socket already answers).
    async fn with_peer_also(tag: &str, target: Option<&Daemon>, also: &[&str]) -> Self {
        let peer = target.map(|target| (target.home.clone(), target.socket.clone()));
        let none = &[][..];
        Self::spawn_keyed(
            tag,
            peer,
            json!({}),
            "fake",
            false,
            None,
            none,
            "approve-all",
            None,
            also,
        )
        .await
    }

    /// `with_peer`, with `harness_env` in the fake harness's env, `vars` in the daemon's, and
    /// `policy` its permission policy.
    async fn with_env(
        tag: &str,
        target: Option<&Daemon>,
        harness_env: Value,
        vars: &[(&str, &str)],
        policy: &str,
    ) -> Self {
        let peer = target.map(|target| (target.home.clone(), target.socket.clone()));
        Self::spawn_full(tag, peer, harness_env, "fake", false, None, vars, policy).await
    }

    /// Where the daemon tagged `tag` lives, known before it starts (two daemons that are each
    /// other's peer name each other's socket first).
    fn place(tag: &str) -> (PathBuf, PathBuf) {
        // Short, under /tmp: the socket path must stay under the macOS limit.
        let home = PathBuf::from("/tmp").join(format!("amx-{tag}-{}", std::process::id()));
        let socket = home.join("s.sock");
        (home, socket)
    }

    /// A daemon whose peer `target` is the daemon at `peer` (home, socket), its agent started
    /// with `agent_env`.
    async fn spawn(tag: &str, peer: Option<(PathBuf, PathBuf)>, agent_env: Value) -> Self {
        Self::spawn_inner(tag, peer, agent_env, "fake", false, None).await
    }

    /// [`Self::spawn`], with the test agent under the harness name `harness`.
    async fn spawn_as(
        tag: &str,
        peer: Option<(PathBuf, PathBuf)>,
        agent_env: Value,
        harness: &str,
    ) -> Self {
        Self::spawn_inner(tag, peer, agent_env, harness, false, None).await
    }

    /// [`Self::spawn`]; `linked`: it serves its WebSocket port too, so the daemon whose peer
    /// it is holds a live link to it (`session_move::fake_ssh` carries the link).
    async fn spawn_with(
        tag: &str,
        peer: Option<(PathBuf, PathBuf)>,
        agent_env: Value,
        linked: bool,
    ) -> Self {
        Self::spawn_inner(tag, peer, agent_env, "fake", linked, None).await
    }

    async fn spawn_inner(
        tag: &str,
        peer: Option<(PathBuf, PathBuf)>,
        agent_env: Value,
        harness: &str,
        linked: bool,
        link: Option<(u16, u16, u64)>,
    ) -> Self {
        Self::spawn_full(tag, peer, agent_env, harness, linked, link, &[], "approve-all").await
    }

    /// `with_env`, the daemon holding the person key `key` from spawn (`--person-key-fd 3`, as
    /// the app's launcher passes it): a client that proves it ([`Rpc::connect_person`]) is the
    /// person, who may pick a mode that does not ask.
    async fn with_person(
        tag: &str,
        target: Option<&Daemon>,
        harness_env: Value,
        vars: &[(&str, &str)],
        policy: &str,
        key: &str,
    ) -> Self {
        let peer = target.map(|target| (target.home.clone(), target.socket.clone()));
        Self::spawn_keyed(tag, peer, harness_env, "fake", false, None, vars, policy, Some(key), &[])
            .await
    }

    /// [`Self::spawn_inner`], with `vars` in the daemon's env and `policy` its permission policy.
    #[allow(clippy::too_many_arguments)]
    async fn spawn_full(
        tag: &str,
        peer: Option<(PathBuf, PathBuf)>,
        agent_env: Value,
        harness: &str,
        linked: bool,
        link: Option<(u16, u16, u64)>,
        vars: &[(&str, &str)],
        policy: &str,
    ) -> Self {
        Self::spawn_keyed(tag, peer, agent_env, harness, linked, link, vars, policy, None, &[])
            .await
    }

    /// [`Self::spawn_full`]; `key`: the person key it gets on `--person-key-fd 3`; `also`: more
    /// harness names for the same test agent.
    #[allow(clippy::too_many_arguments)]
    async fn spawn_keyed(
        tag: &str,
        peer: Option<(PathBuf, PathBuf)>,
        agent_env: Value,
        harness: &str,
        linked: bool,
        link: Option<(u16, u16, u64)>,
        vars: &[(&str, &str)],
        policy: &str,
        key: Option<&str>,
        also: &[&str],
    ) -> Self {
        let (home, socket) = Self::place(tag);
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).expect("home");
        let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
        // `FAMILY` in `agent_env` is not the agent's environment: it is the profile's `family`
        // (`claude`, `codex`), which names the native store the chat's files travel from.
        let mut agent_env = agent_env;
        let family = agent_env.as_object_mut().and_then(|env| env.remove("FAMILY"));
        let controlled =
            vars.iter().find(|(key, _)| *key == "CMUX_BIN").is_some_and(|(_, path)| {
                std::fs::read_to_string(path).is_ok_and(|script| script.contains("--duress-owned"))
            });
        if controlled {
            place_process_control::install(&home);
        }
        let mut profile = json!({"argv": ["python3", fake], "env": agent_env});
        if controlled {
            place_process_control::profile(&home, &mut profile, fake);
        }
        if let Some(family) = family {
            profile["family"] = family;
        }
        let mut config = json!({"harnesses": {harness: profile}, "defaultHarness": harness, "permissionPolicy": policy});
        for name in also {
            config["harnesses"][*name] = config["harnesses"][harness].clone();
        }
        if linked {
            let free = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
            let listen = free.local_addr().expect("its address").to_string();
            config["websocket"] = json!({"listen": listen, "token": format!("token-{tag}")});
        }
        let path = peer.map(|(peer_home, peer_socket)| {
            config["peers"] = json!({"target": {"url": "ssh://target"}});
            let link = link.map(|(_, port, delay)| (port, delay));
            session_move::fake_ssh(&home, &peer_home, &peer_socket, link)
        });
        if let Some((port, ..)) = link {
            config["websocket"] =
                json!({"listen": format!("127.0.0.1:{port}"), "token": "5a".repeat(32)});
        }
        std::fs::write(home.join("config.json"), config.to_string()).expect("config");
        let mut command = if controlled {
            place_process_control::command(&home)
        } else {
            daemon_env::command(&home, daemon_env::Agents::StandIn, &[])
        };
        if let Some(path) = path {
            command.env("PATH", path);
        }
        command.args(["daemon", "run", "--log", "warn"]);
        // The key comes from a file, not a pipe: the daemon reads fd 3 to its end, and a pipe's
        // write end, made without close-on-exec, was inherited by whatever another test thread
        // spawned meanwhile, so the daemon waited (before it listens) until that process
        // exited: "daemon mx-claude-t never listened". `File` opens close-on-exec; only the
        // daemon's fd 3 (a dup2, which clears it) stays open across its exec.
        let key_file = key.map(|key| {
            let path = home.with_extension("key");
            std::fs::write(&path, format!("{key}\n")).expect("person key file");
            let file = std::fs::File::open(&path).expect("person key file");
            let _ = std::fs::remove_file(&path);
            file
        });
        if let Some(file) = &key_file {
            use std::os::fd::AsRawFd;
            use std::os::unix::process::CommandExt;
            command.args(["--person-key-fd", "3"]);
            let read_end = file.as_raw_fd();
            // SAFETY: only dup2 between fork and exec (async-signal-safe).
            unsafe {
                command.pre_exec(move || {
                    // dup2 onto itself keeps close-on-exec: clear it then.
                    let kept = if read_end == 3 {
                        libc::fcntl(3, libc::F_SETFD, 0)
                    } else {
                        libc::dup2(read_end, 3)
                    };
                    if kept < 0 {
                        return Err(std::io::Error::last_os_error());
                    }
                    Ok(())
                });
            }
        }
        // Beside the home, not in it: what the daemon said when it never listens.
        let stderr = home.with_extension("stderr");
        let mut child = command
            .env("ACPMUX_HOME", &home)
            .env("ACPMUX_SOCKET", &socket)
            // No agent hosts: a host outlives its daemon, and this test kills only the daemon.
            .env("ACPMUX_AGENT_HOSTS", "0")
            .env("ACPMUX_LOGIN_ENV", "0")
            // Two runtime workers, not one per core: a daemon sizes its runtime to the host
            // (`cli/entry.rs` runtime_with), and this suite runs dozens of daemons at once on
            // 8 test threads. On a many-core runner that was thousands of threads: the pool's
            // daemons failed to fork ("journal writer thread: Resource temporarily unavailable")
            // and the base runner's bound but "never answered" within 20 s.
            .env("TOKIO_WORKER_THREADS", "2")
            .envs(vars.iter().copied())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::fs::File::create(&stderr).expect("daemon stderr"))
            .spawn()
            .expect("spawn daemon");
        // The child has its own copy on fd 3; this one is ours.
        drop(key_file);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        while tokio::net::UnixStream::connect(&socket).await.is_err() {
            let exited = child.try_wait().expect("the daemon's state");
            if exited.is_some() || tokio::time::Instant::now() >= deadline {
                let said = std::fs::read_to_string(&stderr).unwrap_or_default();
                panic!("daemon {tag} never listened (exit: {exited:?}); its stderr:\n{said}");
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        // A connect proves only the bind (`daemon.rs`): the daemon may still save its generated
        // web config to config.json after it, over a test's own edit of that file (a harness
        // `session_move_as` adds then found unknown). It answers only once serving, after its saves.
        // A daemon that binds and never serves says where its start stopped: the last step it
        // wrote to its beat file (`daemon/hung_holder.rs`) and its stderr, kept until it answers.
        // "daemon pds-bd never answered" alone (base runs on loaded runners, 2026-12-13) named
        // neither, so no run showed which start step took the 20 s.
        if tokio::time::timeout_at(deadline, Rpc::connect(&socket)).await.is_err() {
            let exited = child.try_wait().ok().flatten();
            let beat = std::fs::read_to_string(home.join("daemon.beat")).unwrap_or_default();
            let said = std::fs::read_to_string(&stderr).unwrap_or_default();
            panic!(
                "daemon {tag} never answered (exit: {exited:?}); its last start step: {beat}; its stderr:\n{said}"
            );
        }
        let _ = std::fs::remove_file(&stderr);
        Self { home, socket, child }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if place_process_control::enabled(&self.home) {
            // Resume/kill owned paused children even during a fixture assertion unwind.
            if std::thread::panicking() {
                let _ =
                    std::panic::catch_unwind(|| place_process_control::signal(&self.home, "KILL"));
            } else {
                place_process_control::signal(&self.home, "KILL");
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.home);
    }
}

#[tokio::test]
async fn a_chat_whose_folder_is_missing_on_the_target_is_refused_with_a_reason_the_app_can_name() {
    let (a, b) = (Daemon::start("xfa").await, Daemon::start("xfb").await);
    let folder = PathBuf::from("/tmp").join(format!("amx-xff-{}", std::process::id()));
    std::fs::create_dir_all(&folder).expect("folder");
    let mut src = Rpc::connect(&a.socket).await;
    let made = src.call("session/new", json!({"cwd": folder, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().expect("session id").to_owned();
    // The chat's folder is not on the target (here: gone from this machine).
    std::fs::remove_dir_all(&folder).expect("remove folder");

    let out = daemon_env::tokio_command(&a.home, daemon_env::Agents::Deny)
        .args(["--json", "transfer", &id, "--to"])
        .arg(&b.socket)
        .env("ACPMUX_HOME", &a.home)
        .env("ACPMUX_SOCKET", &a.socket)
        .output()
        .await
        .expect("run acpmux transfer");
    assert!(!out.status.success(), "the move must be refused");
    let stderr = String::from_utf8_lossy(&out.stderr);
    let last = stderr.lines().last().unwrap_or_default();
    let envelope: Value = serde_json::from_str(last).unwrap_or_else(|_| panic!("{stderr}"));
    assert_eq!(envelope["error"]["detail"], "cwd_missing", "{envelope}");
    assert_eq!(envelope["error"]["data"]["cwd"], folder.to_string_lossy().as_ref(), "{envelope}");

    // The chat stays on the source, not frozen.
    let info = src.call("_acpmux/info", json!({"sessionId": id})).await;
    assert_ne!(info["status"], "closed", "{info}");
    assert_eq!(info["moving"], false, "{info}");
}

#[path = "transfer_cli/composer_attachments.rs"]
mod composer_attachments;
#[path = "transfer_cli/first_turn_fence.rs"]
mod first_turn_fence;
#[path = "transfer_cli/fork_manifest_e2e.rs"]
mod fork_manifest_e2e;
#[path = "transfer_cli/host_drain.rs"]
mod host_drain;
#[path = "transfer_cli/move_matrix.rs"]
mod move_matrix;
#[path = "transfer_cli/move_shapes.rs"]
mod move_shapes;
#[path = "transfer_cli/place_cancel_matrix.rs"]
mod place_cancel_matrix;
#[path = "transfer_cli/place_duress.rs"]
mod place_duress;
#[path = "transfer_cli/place_set.rs"]
mod place_set;
#[path = "transfer_cli/session_move.rs"]
mod session_move;
#[path = "transfer_cli/session_move_as.rs"]
mod session_move_as;

#[path = "transfer_cli/session_move_ask.rs"]
mod session_move_ask;
#[path = "transfer_cli/session_move_follow.rs"]
mod session_move_follow;
#[path = "transfer_cli/session_move_from_peer.rs"]
mod session_move_from_peer;
#[path = "transfer_cli/session_move_history.rs"]
mod session_move_history;
#[path = "transfer_cli/session_move_live.rs"]
mod session_move_live;
#[path = "transfer_cli/session_move_manifest_e2e.rs"]
mod session_move_manifest_e2e;
#[path = "transfer_cli/session_move_own_login.rs"]
mod session_move_own_login;
#[path = "transfer_cli/session_move_reachable.rs"]
mod session_move_reachable;
#[path = "transfer_cli/session_move_return_send.rs"]
mod session_move_return_send;
#[path = "transfer_cli/session_move_target_ask.rs"]
mod session_move_target_ask;
#[path = "transfer_cli/synced_pins_drafts.rs"]
mod synced_pins_drafts;
#[path = "transfer_cli/view_latency.rs"]
mod view_latency;

#[path = "transfer_cli/place_process_control.rs"]
mod place_process_control;
