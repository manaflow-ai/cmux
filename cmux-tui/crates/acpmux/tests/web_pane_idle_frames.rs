//! An idle app pane gets no WebSocket frame (plans/cmux-next/idle-wakeups.md). The cmux app keeps
//! its agent pane's WebSocket to this Mac's daemon open all day; on the cmux20 idle bench the app's
//! receive thread still woke ~0.4 times a second with no chat running. Each frame wakes the app,
//! its URLSession thread and the page, so a daemon that sends anything to an idle pane (a ping, a
//! keepalive, a status or list push on a timer) costs every Mac all day.
//!
//! A real daemon, the app's pane connection (loopback, the pane origin, this launch's LocalApp
//! token), the page's startup (`_acpmux/watch` follow of the chat list, a warm agent as the new tab
//! page asks for), a settle, then a quiet window: every frame in it is counted by method and the
//! test fails naming them.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Child, Stdio};
use std::time::Duration;
use tokio_tungstenite::tungstenite::{Message, client::IntoClientRequest};

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
/// Claude Code's own model list (`hub/live_models.rs`): the live-list half of a probe batch.
const FAKE_LIVE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_live_claude.py");
/// A model only the fake's live list has, so a test sees the live probe answered.
const LIVE_ONLY_MODEL: &str = "claude-fable-5-2";
const PANE: &str = "cmux-agent://pane";
/// After the startup's replies and pushes: what follows a start is not idle traffic.
const SETTLE: Duration = Duration::from_secs(5);
/// The quiet window. A timer with a period up to 30 s fires in it at least once.
const QUIET: Duration = Duration::from_secs(35);

struct Daemon {
    child: Option<Child>,
    home: PathBuf,
    ws: String,
    listener_token: String,
}

impl Daemon {
    fn start(tag: &str) -> Self {
        let _ = HERMETIC;
        let home = std::env::temp_dir().join(format!("wpi-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).unwrap();
        std::fs::write(
            home.join("config.json"),
            json!({"harnesses": {"fake": {"argv": ["python3", FAKE]},
                    "liveclaude": {"argv": ["python3", FAKE_LIVE_CLAUDE], "kind": "claude-stdio",
                        // A real CLI takes seconds to list: the list lands after the page
                        // connected, so its announce is one the page hears (2 answers x 4 s,
                        // inside the live probe's 15 s bound).
                        "env": {"CLAUDE_CONFIG_DIR": home.join("claude-home"), "FAKE_DELAY": "4"}}},
                "defaultHarness": "fake",
                "permissionPolicy": "approve-all", "pool": {"debounceMs": 0}})
            .to_string(),
        )
        .unwrap();
        let mut child = daemon_env::command(&home, daemon_env::Agents::StandIn, &[])
            .args(["daemon", "run", "--listen", "127.0.0.1:0", "--ready-fd", "1", "--log", "error"])
            .env("ACPMUX_HOME", &home)
            .env("ACPMUX_SOCKET", home.join("s.sock"))
            .env("ACPMUX_LOGIN_ENV", "0")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let mut ready = String::new();
            let _ = BufReader::new(stdout).read_line(&mut ready);
            let _ = tx.send(ready);
        });
        let ready: Value =
            serde_json::from_str(&rx.recv_timeout(Duration::from_secs(20)).unwrap()).unwrap();
        let url = ready["webUrl"].as_str().unwrap();
        let (base, token) = url.split_once("/#token=").unwrap();
        Self {
            child: Some(child),
            ws: format!("{}/", base.replace("http://", "ws://")),
            listener_token: token.to_owned(),
            home,
        }
    }

    fn local_token(&self) -> String {
        std::fs::read_to_string(self.home.join("run/localapp.token")).unwrap()
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        for dir in [self.home.join("hosts"), self.home.join("hosts/pool")] {
            for r in std::fs::read_dir(dir).into_iter().flatten().flatten() {
                if let Ok(v) =
                    serde_json::from_slice::<Value>(&std::fs::read(r.path()).unwrap_or_default())
                {
                    for pid in
                        [v["harness_pid"].as_i64(), v["host_pid"].as_i64()].into_iter().flatten()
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

type Ws =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn answer(ws: &mut Ws, id: i64) -> Value {
    loop {
        let frame = tokio::time::timeout(Duration::from_secs(30), ws.next())
            .await
            .expect("an answer in time")
            .expect("open")
            .unwrap();
        if let Message::Text(t) = frame {
            let v: Value = serde_json::from_str(&t).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }
}

async fn call(ws: &mut Ws, id: i64, method: &str, params: Value) -> Value {
    let req = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
    ws.send(Message::Text(req.to_string().into())).await.unwrap();
    answer(ws, id).await
}

/// Every frame that comes in `window`, by kind: a notification's method, `reply` for an answer,
/// `request <method>` for a request from the daemon, `ping`, `pong`, `binary`, `close`.
async fn frames_in(ws: &mut Ws, window: Duration) -> BTreeMap<String, u32> {
    let mut seen = BTreeMap::new();
    let end = tokio::time::Instant::now() + window;
    loop {
        let Ok(next) = tokio::time::timeout_at(end, ws.next()).await else { return seen };
        let kind = match next {
            None => {
                *seen.entry("ended".to_owned()).or_default() += 1;
                return seen;
            }
            Some(Err(e)) => format!("error {e}"),
            Some(Ok(Message::Text(t))) => {
                // When and what, so a failure names the sender's payload too.
                let head: String = t.chars().take(300).collect();
                eprintln!(
                    "idle frame at {:?} before the end: {head}",
                    end - tokio::time::Instant::now()
                );
                let v: Value = serde_json::from_str(&t).unwrap_or(Value::Null);
                match (v.get("method").and_then(Value::as_str), v.get("id")) {
                    (Some(m), None) => m.to_owned(),
                    (Some(m), Some(_)) => format!("request {m}"),
                    (None, _) => "reply".to_owned(),
                }
            }
            Some(Ok(Message::Ping(_))) => "ping".to_owned(),
            Some(Ok(Message::Pong(_))) => "pong".to_owned(),
            Some(Ok(Message::Binary(_))) => "binary".to_owned(),
            Some(Ok(Message::Close(_))) => "close".to_owned(),
            Some(Ok(Message::Frame(_))) => "frame".to_owned(),
        };
        *seen.entry(kind).or_default() += 1;
    }
}

/// The startup model probe (`hub/model_probe.rs`) waits `KEPT_LIST_PROBE_DEFER` (60 s), then asks
/// each harness: the first lists of a fresh home are a real change, past it.
const PAST_STARTUP_PROBE: Duration = Duration::from_secs(100);

#[tokio::test(flavor = "multi_thread")]
async fn an_idle_app_pane_gets_no_frame() {
    let (_d, mut ws) = app_pane("idle35").await;
    let _startup = frames_in(&mut ws, SETTLE).await;
    no_frames(&mut ws, QUIET).await;
}

/// Past the startup probe, 3 minutes with no frame: the guard for senders slower than one per
/// [`QUIET`]. `--ignored` runs it. (The hermetic re-exec clears the environment, so the window
/// cannot come from a variable.)
#[tokio::test(flavor = "multi_thread")]
#[ignore = "5 minutes: run with --ignored when looking for slow senders"]
async fn an_idle_app_pane_gets_no_frame_in_three_minutes() {
    let (_d, mut ws) = app_pane("idle180").await;
    let _startup = frames_in(&mut ws, PAST_STARTUP_PROBE).await;
    no_frames(&mut ws, Duration::from_secs(180)).await;
}

/// The startup probe batch tells the page once that its lists changed: before, each harness's
/// probe announced on its own, 3 `harnesses_changed` in 40 ms, 65 s after the start (rbx,
/// 2026-12-06), each one a wake and a model-list read of every watching page; and the live-list
/// probes (Claude Code, Codex) ran in sub-tasks outside the batch and announced apart again.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "100 s: run with --ignored"]
async fn the_startup_probe_batch_announces_once() {
    let (_d, mut ws) = app_pane("probe").await;
    // The start's own announce (the first health check's rows, `run_health`, 0.3 s after the
    // connection) is not the batch's; Claude Code's live list lands about 8 s after the start.
    let first = Duration::from_secs(2);
    let _startup = frames_in(&mut ws, first).await;
    let seen = frames_in(&mut ws, PAST_STARTUP_PROBE - first).await;
    // The batch covered both halves: the ACP probes and Claude Code's live list (its own sub-tasks).
    let models = call(&mut ws, 90, "_acpmux/models", json!({})).await;
    assert!(
        models.to_string().contains(LIVE_ONLY_MODEL),
        "the live list never answered, so its path went untested: {models}"
    );
    let announces = seen.get("_acpmux/harnesses_changed").copied().unwrap_or(0);
    assert!(announces <= 1, "the startup probe batch announced {announces} times: {seen:?}");
}

async fn no_frames(ws: &mut Ws, window: Duration) {
    let idle = frames_in(ws, window).await;
    assert!(
        idle.is_empty(),
        "an idle app pane got frames in {} s (kind: count): {idle:?}",
        window.as_secs()
    );
}

/// A daemon and the app's pane connection to it, started as the idle app's: initialized with the
/// LocalApp token, the chat list followed, an agent warm, a status read.
async fn app_pane(tag: &str) -> (Daemon, Ws) {
    let d = Daemon::start(tag);
    let mut req = d.ws.as_str().into_client_request().unwrap();
    let h = req.headers_mut();
    h.insert("authorization", format!("Bearer {}", d.listener_token).parse().unwrap());
    h.insert("origin", PANE.parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.expect("upgrade");
    let init = call(
        &mut ws,
        1,
        "initialize",
        json!({"protocolVersion": 1, "clientInfo": {"name": "cmux-agent-pane"},
            "_meta": {"acpmux": {"localAppToken": d.local_token()}}}),
    )
    .await;
    assert_eq!(init["result"]["_meta"]["acpmux"]["origin"], "local", "{init}");
    let trust = call(&mut ws, 2, "acp.trust.set", json!({"cwd": d.home, "level": "trusted"})).await;
    assert!(trust.get("error").is_none(), "{trust}");
    // The page's chat list: follow the first page of chats (webviews sessionPages.ts).
    let watch = call(&mut ws, 3, "_acpmux/watch", json!({"enabled": true, "limit": 50})).await;
    assert!(watch.get("error").is_none(), "{watch}");
    // The new tab page's warm agent (AgentPaneSpareWarm.swift), as the idle app has one.
    let warmed = call(
        &mut ws,
        4,
        "_acpmux/prewarm",
        json!({"harness": "fake", "cwd": d.home, "wait": true}),
    )
    .await;
    assert_eq!(warmed["result"]["accepted"], true, "{warmed}");
    let _ = call(&mut ws, 5, "_acpmux/status", json!({})).await;
    (d, ws)
}
