//! Supervisor tests against a scripted app host: the test executable itself,
//! re-run with `--ignored --exact …scripted_app_host`, speaks the fd 3
//! protocol (the real host and its VM are tested in `cmux-app-host`).

use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use cmux_app_host::{FatalReason, FromHost, ToHost};
use serde_json::{Value, json};

use super::catalog::Sources;
use super::egress::{EgressError, FetchRequest, FetchResponse, Fetcher};
use super::mirror::{Origin, SetOp};
use super::supervisor::{Config, OpRouter, Supervisor};

// MARK: scripted host

/// Callback ids at and above this belong to a run's own call.
const RUN_CALL: u64 = 1 << 20;
/// The callback and sub of the stream a mount with `ctx.open_stream` opens (`streams.rs`).
const STREAM_CB: u64 = 1 << 21;
const STREAM_SUB: u64 = 900;

#[test]
#[ignore = "the scripted app host that supervisor tests spawn; does nothing without fd 3"]
fn scripted_app_host() {
    use std::os::fd::FromRawFd;
    use std::os::unix::net::UnixStream;
    // SAFETY: fstat only inspects descriptor 3.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(3, &mut stat) } != 0 || (stat.st_mode & libc::S_IFMT) != libc::S_IFSOCK
    {
        return;
    }
    // SAFETY: fd 3 is the supervisor's socket, owned by this process.
    let stream = unsafe { UnixStream::from_raw_fd(3) };
    let mut out = stream.try_clone().expect("clone");
    let mut send = |m: FromHost| {
        let mut line = serde_json::to_vec(&m).expect("json");
        line.push(b'\n');
        let _ = out.write_all(&line);
    };
    let mut next_cb = 1;
    let mut cb_mount: Vec<(u64, String)> = Vec::new();
    // `renderHang`: the host stops answering anything (a render that never
    // returns, in a host that does not honor its deadline) until shut down.
    let mut hung = false;
    // `SCENE_TEXT <word>` in the script: every view draws that word instead
    // of its export's name, so a test can save a new script and see the open
    // view draw it (a sidebar rows or pane save, as a person makes one).
    let mut scene_text: Option<String> = None;
    // `ctx.open_stream {params, consume?, close_after?}`: the mount opens `terminal.attach` with
    // `params`; each item is answered `consumed` (`consume`), or the stream is closed after
    // `close_after` items.
    let (mut stream_consume, mut stream_close_after, mut stream_items) = (false, None, 0u64);
    for line in BufReader::new(stream).lines() {
        let Ok(line) = line else { break };
        let message = serde_json::from_str::<ToHost>(&line).expect("protocol");
        if hung && !matches!(message, ToHost::Shutdown) {
            continue;
        }
        match message {
            // A script that names THROW_AT_INIT fails to load, as a syntax error does.
            ToHost::Init { main, .. } if main.contains("THROW_AT_INIT") => {
                send(FromHost::InitFailed {
                    error: "SyntaxError: expecting ';' at main.js:2:12".into(),
                });
            }
            ToHost::Init { main, settings, state, .. } => {
                scene_text = main
                    .split("SCENE_TEXT ")
                    .nth(1)
                    .and_then(|rest| rest.split_whitespace().next())
                    .map(String::from);
                send(FromHost::Ready { runtime: "scripted".into() });
                // An app with settings reports the values it loaded with.
                if settings.as_object().is_some_and(|s| !s.is_empty()) {
                    send(FromHost::Log {
                        level: "info".into(),
                        message: format!("init-settings {settings}"),
                    });
                }
                // The kept scene state (`cmux.state`) the supervisor handed this start.
                if let Some(state) = state.filter(|s| s.as_object().is_some_and(|s| !s.is_empty()))
                {
                    send(FromHost::Log {
                        level: "info".into(),
                        message: format!("init-state {state}"),
                    });
                }
                // Top-level code that subscribes, as `cmux.events.on(...)` does.
                if let Some(stream) = main
                    .split("SUBSCRIBE_AT_INIT ")
                    .nth(1)
                    .and_then(|rest| rest.split_whitespace().next())
                {
                    send(FromHost::Subscribe { sub: 1, stream: stream.into(), filter: json!({}) });
                    send(FromHost::Log { level: "info".into(), message: "subscribed".into() });
                }
                if main.contains("EXIT_AFTER_READY") {
                    std::process::exit(70);
                }
            }
            ToHost::Mount { mount, export, ctx } => {
                // `timeout`: the render runs past its entry deadline, every time.
                if ctx["timeout"] == true {
                    send(FromHost::Fatal { reason: FatalReason::Interrupt, entry: "mount".into() });
                    std::process::exit(70);
                }
                if export == "renderFail" {
                    send(FromHost::Mounted { mount, error: Some("render failed".into()) });
                    continue;
                }
                if export == "renderHang" {
                    hung = true;
                    continue;
                }
                if export == "renderHuge" {
                    // A scene of 20,000 nodes with a 100-byte text each (~3 MB).
                    let text = "x".repeat(100);
                    let mut ops: Vec<Value> = (0..20_000)
                        .map(|n| json!({ "op": "create", "id": format!("h{n}"), "type": "Text", "props": { "text": text } }))
                        .collect();
                    ops.push(json!({ "op": "root", "id": "h0" }));
                    send(FromHost::Scene { mount: mount.clone(), ops: Value::Array(ops) });
                    send(FromHost::Mounted { mount, error: None });
                    continue;
                }
                // `keep`: the view keeps these values, as `cmux.state` writes do.
                if !ctx["keep"].is_null() {
                    send(FromHost::State { values: ctx["keep"].clone() });
                }
                if let Some(stream) = ctx.get("open_stream") {
                    stream_consume = stream["consume"] == true;
                    stream_close_after = stream["close_after"].as_u64();
                    send(FromHost::Open {
                        cb: STREAM_CB,
                        sub: STREAM_SUB,
                        name: stream["op"].as_str().unwrap_or("terminal.attach").into(),
                        params: stream["params"].clone(),
                        options: json!({}),
                    });
                }
                if export == "renderLive" {
                    send(FromHost::Subscribe {
                        sub: 1,
                        stream: ctx["stream"].as_str().unwrap_or("workspace.changed").into(),
                        filter: json!({}),
                    });
                }
                let text = scene_text.clone().unwrap_or(export);
                send(FromHost::Scene {
                    mount: mount.clone(),
                    ops: json!([{ "op": "create", "id": "n1", "type": "Text", "props": { "text": text } }, { "op": "root", "id": "n1" }]),
                });
                send(FromHost::Mounted { mount, error: None });
            }
            ToHost::Dispatch { mount, payload, .. } => {
                let cb = next_cb;
                next_cb += 1;
                cb_mount.push((cb, mount));
                let mut options = json!({});
                if let Some(g) = payload.get("gesture") {
                    options["gesture"] = g.clone();
                }
                let name: String = payload["op"].as_str().unwrap_or_default().into();
                send(FromHost::Call {
                    cb,
                    name: name.clone(),
                    params: payload["params"].clone(),
                    options: options.clone(),
                });
                // `twice`: present the same token in a second call.
                if payload["twice"] == true {
                    let again = next_cb;
                    next_cb += 1;
                    let mount = cb_mount.last().expect("mount").1.clone();
                    cb_mount.push((again, mount));
                    send(FromHost::Call {
                        cb: again,
                        name,
                        params: payload["params"].clone(),
                        options,
                    });
                }
            }
            ToHost::Resolve { cb, ok, body } if cb == STREAM_CB => {
                send(FromHost::Log {
                    level: "info".into(),
                    message: format!("stream-open {ok} {body}"),
                });
            }
            ToHost::Resolve { cb, ok, body } if cb >= RUN_CALL => {
                // The answer to a run's own call finishes the run.
                send(FromHost::Done { cb: cb - RUN_CALL, ok, body });
            }
            ToHost::Resolve { cb, ok, body } => {
                let mount = cb_mount
                    .iter()
                    .find(|(c, _)| *c == cb)
                    .map(|(_, m)| m.clone())
                    .unwrap_or_default();
                // One node per call: two answers in one frame stay two ops
                // when the supervisor coalesces them (budget.rs).
                send(FromHost::Scene {
                    mount,
                    ops: json!([{ "op": "update", "id": format!("r{cb}"), "props": { "result": { "ok": ok, "body": body } } }]),
                });
            }
            ToHost::Run { cb, export, gesture, args } => {
                if export == "crash" {
                    std::process::exit(70);
                }
                // `spin`: the op runs past its entry deadline, as `while (true) {}` does.
                if export == "spin" {
                    send(FromHost::Fatal { reason: FatalReason::Interrupt, entry: "run".into() });
                    std::process::exit(70);
                }
                if export == "openLink" {
                    // An opener (`cmux.opener/1`): the link it was asked to open.
                    send(FromHost::Log {
                        level: "info".into(),
                        message: format!("open {}", args["url"]),
                    });
                }
                if args.get("action").is_some() {
                    // A message action (`cmux.chat.action/1`): what it was asked to run on.
                    send(FromHost::Log {
                        level: "info".into(),
                        message: format!("chat-action {args}"),
                    });
                }
                if let Some(gesture) = &gesture {
                    send(FromHost::Log {
                        level: "info".into(),
                        message: format!("gesture {gesture}"),
                    });
                }
                send(FromHost::Log { level: "info".into(), message: format!("run {export}") });
                if export == "focusTab" {
                    // A palette command that focuses a tab with its token.
                    let options = gesture.map_or_else(|| json!({}), |g| json!({ "gesture": g }));
                    send(FromHost::Call {
                        cb: RUN_CALL + cb,
                        name: "tab.focus".into(),
                        params: json!({ "tab": "tab_1" }),
                        options,
                    });
                    continue;
                }
                send(FromHost::Done { cb, ok: true, body: json!({ "value": export }) });
            }
            ToHost::Event { sub, body } => {
                send(FromHost::Log { level: "info".into(), message: format!("event {sub}") });
                send(FromHost::Log {
                    level: "info".into(),
                    message: format!("event-body {sub} {body}"),
                });
                if sub == STREAM_SUB && body.get("item").is_some() {
                    stream_items += 1;
                    if stream_close_after == Some(stream_items) {
                        send(FromHost::Unsubscribe { sub });
                    } else if stream_consume {
                        send(FromHost::Consumed { sub });
                    }
                }
            }
            ToHost::Settings { values } => {
                if let Some(barrier) = values["test_event_barrier"].as_str() {
                    send(FromHost::Log { level: "info".into(), message: barrier.into() });
                } else {
                    send(FromHost::Log {
                        level: "info".into(),
                        message: format!("settings {values}"),
                    });
                }
            }
            ToHost::Unmount { .. } => {}
            // The scripted host never watches a signal.
            ToHost::Watch { .. } => {}
            // A widget tick: the scripted render draws the clock it got.
            ToHost::Tick { mount, now_ms } => {
                send(FromHost::Scene {
                    mount,
                    ops: json!([{ "op": "update", "id": "n1", "props": { "tick": now_ms } }]),
                });
            }
            ToHost::Shutdown => break,
        }
    }
    std::process::exit(0);
}

// MARK: fixtures

fn run_request(
    app: &str,
    op: &str,
    idempotency_key: Option<String>,
    origin: Origin,
    gesture: Option<&str>,
) -> super::runs::RunRequest {
    super::runs::RunRequest {
        app: app.into(),
        op: op.into(),
        args: json!({}),
        idempotency_key,
        origin,
        gesture: gesture.map(str::to_string),
        caller: None,
    }
}

/// (app, op, params, idempotency key, origin)
type RoutedCall = (String, String, Value, Option<String>, Origin);
type Publish = super::supervisor::StreamPublish;

#[derive(Default)]
struct FakeRouter {
    calls: Mutex<Vec<RoutedCall>>,
    publish: Mutex<Option<Publish>>,
    /// The cmux settings a setting-backed App Store entry reads and writes, by dotted key.
    settings: Mutex<std::collections::HashMap<String, Value>>,
    refuse_setting_write: Mutex<bool>,
    /// Every stream an app opened (`open_stream`), oldest first.
    streams: Mutex<Vec<super::streams::AppStreamSink>>,
}

impl OpRouter for Arc<FakeRouter> {
    fn route(
        &self,
        app: &str,
        op: &str,
        params: Value,
        key: Option<String>,
        origin: Origin,
    ) -> Result<Value, Value> {
        self.calls.lock().unwrap().push((app.into(), op.into(), params, key, origin));
        Ok(json!({ "value": { "routed": op } }))
    }

    fn start_events(&self, publish: Publish) {
        *self.publish.lock().unwrap() = Some(publish);
    }

    /// `github.changed` is pushed from the Cloud; the fake says its channel is live.
    fn stream_live(&self, stream: &str) -> Option<bool> {
        (stream == "github.changed").then_some(true)
    }

    fn owns(&self, op: &str) -> bool {
        !super::provider::FAMILIES.contains(&super::provider::family_of(op))
    }

    fn setting_get(&self, key: &str) -> Option<Value> {
        self.settings.lock().unwrap().get(key).cloned()
    }

    /// `params.items` items `{n}` as the app has room, then `{reason: completed}` when `params.end`;
    /// `params.refuse` refuses the open.
    fn open_stream(
        &self,
        _app: &str,
        _op: &str,
        params: Value,
        sink: super::streams::AppStreamSink,
    ) -> Result<Value, Value> {
        if params["refuse"] == true {
            return Err(
                json!({ "code": "selector.not_found", "message": "no such terminal", "retryable": false }),
            );
        }
        self.streams.lock().unwrap().push(sink.clone());
        let (items, end) = (params["items"].as_u64().unwrap_or(0), params["end"] == true);
        std::thread::spawn(move || {
            for n in 0..items {
                if !sink.wait_for_room() || !sink.item(json!({ "n": n })) {
                    return;
                }
            }
            if end {
                sink.end(json!({ "reason": "completed" }));
            }
        });
        Ok(json!({ "value": { "stream_id": "stream_test" } }))
    }

    fn setting_set(&self, key: &str, value: Value) -> Result<(), super::supervisor::ApiError> {
        if *self.refuse_setting_write.lock().unwrap() {
            return Err(super::supervisor::ApiError::new("apps.setting", "setting is managed"));
        }
        self.settings.lock().unwrap().insert(key.to_string(), value);
        Ok(())
    }
}

#[derive(Default)]
struct FakeFetcher {
    requests: Mutex<Vec<FetchRequest>>,
}

impl Fetcher for Arc<FakeFetcher> {
    fn fetch(&self, request: FetchRequest) -> Result<FetchResponse, EgressError> {
        self.requests.lock().unwrap().push(request);
        Ok(FetchResponse { status: 200, headers: vec![], body: "hi".into() })
    }
}

fn write_app(root: &Path, dir: &str, id: &str, scopes: Value) {
    let app = root.join(dir);
    std::fs::create_dir_all(app.join("dist")).unwrap();
    std::fs::write(app.join("dist/main.js"), "var __cmuxAppExports = {};").unwrap();
    let op = |name: &str, export: &str| {
        json!({
            "name": name, "owner": format!("app:{id}"), "class": "mutation", "risk": "mutate-own",
            "idempotency": "required", "input": { "type": "object" }, "docs": "d", "since": "demo/1",
            "export": export
        })
    };
    // A third-party catalog family is the app's namespace (local.spy); a
    // bare family such as `demo` is first-party only.
    let family = if id.starts_with("cmux/") {
        "demo".to_string()
    } else {
        cmux_app_manifest::app_namespace(id)
    };
    let name = |verb: &str| format!("{family}.{verb}");
    let mut go = op(&name("go"), "go");
    go["palette"] = json!({ "title": "Go", "when": "paneFocused:editor" });
    go["keyboard"] = json!([{ "key": "g", "when": "browserFocused" }, { "key": "cmd+g" }]);
    let ops = [go, op(&name("crash"), "crash"), op(&name("focus"), "focusTab")];
    let catalog = json!({ "family": family, "operations": ops });
    std::fs::write(app.join("catalog.json"), catalog.to_string()).unwrap();
    let mut manifest = json!({
        "manifestVersion": 2, "id": id, "name": "Demo", "version": "1.0.0", "description": "d",
        "engines": { "cmux": "^2.0" }, "runtime": { "main": "dist/main.js" }, "catalog": "catalog.json",
        "implements": { "cmux.section/1": { "export": "render", "title": "Demo" }, "cmux.session.info.section/1": { "export": "renderSession", "title": "Session", "symbol": "info.circle", "options": { "maxRows": 8 } }, "cmux.status/1": { "export": "renderFail" }, "cmux.palette.scope/1": { "export": "renderLive" } },
        "scopes": scopes, "files": ["dist/", "catalog.json"]
    });
    if !id.starts_with("local/") {
        manifest["repository"] = json!("https://github.com/manaflow-ai/cmux");
    }
    std::fs::write(app.join("cmux-app.json"), manifest.to_string()).unwrap();
}

struct Fixture {
    supervisor: Arc<Supervisor>,
    router: Arc<FakeRouter>,
    fetcher: Arc<FakeFetcher>,
    events: Receiver<Value>,
    state: PathBuf,
    /// The customize folder, when the fixture has one (`fixture_customize`).
    customize: Option<PathBuf>,
    _root: TempDir,
}

struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn temp_dir() -> TempDir {
    let mut bytes = [0u8; 8];
    getrandom::fill(&mut bytes).unwrap();
    let dir = std::env::temp_dir().join(format!(
        "cmux-apps-test-{}",
        bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    TempDir(dir)
}

const CLIENT: u64 = 7;

fn fixture_with(defaults: &[&str], idle: Duration, root: TempDir) -> Fixture {
    fixture_safe(defaults, idle, root, false)
}

/// `fixture_with`, with `CMUX_SAFE_MODE` as `safe_mode_env` says; the safe
/// mode flag file is `<root>/safe-mode.json`.
fn fixture_safe(defaults: &[&str], idle: Duration, root: TempDir, safe_mode_env: bool) -> Fixture {
    fixture_sources(defaults, idle, root, safe_mode_env, false)
}

/// `fixture()` with a customize folder (`Fixture::customize`, `<root>/customize`)
/// that the supervisor reads and watches as the person's own (`local/customize`).
fn fixture_customize() -> Fixture {
    fixture_sources(&[], Duration::from_secs(60), temp_dir(), false, true)
}

fn fixture_sources(
    defaults: &[&str],
    idle: Duration,
    root: TempDir,
    safe_mode_env: bool,
    with_customize: bool,
) -> Fixture {
    let customize = with_customize.then(|| root.0.join("customize"));
    if let Some(dir) = &customize {
        std::fs::create_dir_all(dir).unwrap();
    }
    let bundled = root.0.join("bundled");
    let state = root.0.join("state");
    std::fs::create_dir_all(state.join("apps/local")).unwrap();
    if !bundled.join("demo").exists() {
        write_app(
            &bundled,
            "demo",
            "cmux/demo",
            json!({ "workspace:read": "r", "workspace:write": "w", "storage:local": "s", "net:api.example.com": "n", "actions:run": "a", "terminal:write": "t", "integration:github:read": "g", "settings:read": "s" }),
        );
        write_app(
            &state.join("apps/local"),
            "spy",
            "local/spy",
            json!({ "workspace:read": "r", "workspace:write": "w", "net:api.example.com": "n" }),
        );
    }
    let router = Arc::new(FakeRouter::default());
    let fetcher = Arc::new(FakeFetcher::default());
    let supervisor = Supervisor::new(
        Config {
            state_dir: Some(state.clone()),
            host_binary: Some(std::env::current_exe().unwrap()),
            host_args: [
                "--ignored",
                "--exact",
                "apps::supervisor_tests::scripted_app_host",
                "--test-threads=1",
                "-q",
            ]
            .map(String::from)
            .to_vec(),
            server_dir: Some(root.0.join("servers")),
            sources: Sources {
                first_party: None,
                bundled: vec![bundled],
                // `CMUX_APPS_DIRS`; empty until a test writes an app there.
                extra: vec![root.0.join("extra")],
                local: Some(state.join("apps/local")),
                customize: customize.clone(),
                setups: None,
                saved_prompts: Some(root.0.join("saved-prompts")),
                defaults: Some(defaults.iter().map(|s| s.to_string()).collect()),
            },
            idle_stop: idle,
            provider_deadline: Duration::from_millis(400),
            provider_user_deadline: Duration::from_millis(400),
            safe_mode_file: Some(root.0.join("safe-mode.json")),
            safe_mode_env,
        },
        Box::new(router.clone()),
        Box::new(fetcher.clone()),
    );
    let (tx, rx): (Sender<Value>, Receiver<Value>) = channel();
    let tx = Mutex::new(tx);
    supervisor.register_client(
        CLIENT,
        Arc::new(move |v: &Value| tx.lock().unwrap().send(v.clone()).is_ok()),
    );
    Fixture { supervisor, router, fetcher, events: rx, state, customize, _root: root }
}

fn fixture() -> Fixture {
    fixture_with(&[], Duration::from_secs(60), temp_dir())
}

impl Fixture {
    fn set(
        &self,
        key: &str,
        app: &str,
        origin: Origin,
        f: impl FnOnce(&mut SetOp),
    ) -> Result<Value, super::supervisor::ApiError> {
        let mut op = SetOp { key: key.into(), app: app.into(), origin, ..SetOp::default() };
        f(&mut op);
        self.supervisor.set(CLIENT, op)
    }

    /// An install with no consent card (`cmux apps set`, a script): the tier defaults.
    fn install(&self, app: &str) {
        self.set(&format!("install-{app}"), app, Origin::User, |o| o.installed = Some(true))
            .unwrap();
    }

    /// The person's Install on the app's consent card: the install carries the card's
    /// `scopes_digest` (`apps.catalog.get`), so it grants what the card listed.
    fn install_from_card(&self, app: &str) {
        let card = self
            .supervisor
            .store_call(CLIENT, "apps.catalog.get", json!({ "app": app }), Origin::Cli)
            .unwrap();
        let digest = card["scopes_digest"].as_str().map(str::to_owned);
        assert!(digest.is_some(), "the card names its scopes: {card}");
        self.set(&format!("install-{app}"), app, Origin::User, |o| {
            o.installed = Some(true);
            o.scopes_digest = digest;
        })
        .unwrap();
    }

    /// Blocks until an event matches (or fails after 10 s).
    fn wait(&self, what: &str, pred: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            match self.events.recv_timeout(left) {
                Ok(event) if pred(&event) => return event,
                Ok(_) => {}
                Err(_) => panic!("timed out waiting for {what}"),
            }
        }
    }

    fn wait_event(&self, name: &str) -> Value {
        self.wait(name, |e| e["event"] == name)
    }

    fn mount(&self, mount_id: &str, app: &str, interface: &str, context: Value) {
        self.supervisor.mount(CLIENT, mount_id, app, interface, context).unwrap();
        let scene =
            self.wait("first scene", |e| e["event"] == "apps-scene" && e["mount_id"] == mount_id);
        assert_eq!(scene["ops"][0]["op"], "create");
    }

    /// Dispatches a scripted call and returns `{ok, body}` from the scene update.
    fn call(&self, mount_id: &str, op: &str, params: Value, user: bool) -> Value {
        self.supervisor
            .dispatch(CLIENT, mount_id, "n1", "tap", json!({ "op": op, "params": params }), user)
            .unwrap();
        let update = self.wait("call result", |e| {
            e["event"] == "apps-scene" && e["mount_id"] == mount_id && e["ops"][0]["op"] == "update"
        });
        update["ops"][0]["props"]["result"].clone()
    }
}

fn app_entry(list: &Value, id: &str) -> Value {
    list["apps"].as_array().unwrap().iter().find(|a| a["id"] == id).cloned().unwrap_or(Value::Null)
}

/// A third-party app `acme/<dir>` from the store (the bundled folder) with the manifest
/// `server` block `server` and two read ops, `acme.<dir>.go` (export `go`)
/// and `acme.<dir>.spin` (export `spin`: the scripted host runs it past its
/// deadline). `approve`: the manifest asks for `server:execute`, which the
/// consent card grants at install.
fn write_server_app_3p(root: &Path, dir: &str, server: Value, approve: bool) {
    let app = root.join("bundled").join(dir);
    std::fs::create_dir_all(app.join("dist")).unwrap();
    std::fs::write(app.join("dist/main.js"), "var __cmuxAppExports = {};").unwrap();
    let id = format!("acme/{dir}");
    let family = cmux_app_manifest::app_namespace(&id);
    let op = |verb: &str| {
        json!({
            "name": format!("{family}.{verb}"), "owner": format!("app:{id}"), "class": "read",
            "risk": "read", "idempotency": "forbidden", "input": { "type": "object" }, "docs": "d",
            "since": format!("{dir}/1"), "export": verb
        })
    };
    let catalog = json!({ "family": family, "operations": [op("go"), op("spin")] });
    std::fs::write(app.join("catalog.json"), catalog.to_string()).unwrap();
    let mut scopes = json!({ format!("{family}:read"): "Read." });
    if approve {
        scopes["server:execute"] = json!("Run its server.");
    }
    let manifest = json!({
        "manifestVersion": 2, "id": id, "name": "Server", "version": "1.0.0", "description": "d",
        "engines": { "cmux": "^2.0" }, "repository": "https://github.com/acme/server", "runtime": { "main": "dist/main.js" },
        "catalog": "catalog.json", "server": server, "scopes": scopes,
        "files": ["dist/", "catalog.json"]
    });
    std::fs::write(app.join("cmux-app.v2.json"), manifest.to_string()).unwrap();
}

/// Runs `op` of `app` with `origin` and waits for its answer.
fn run_op(
    f: &Fixture,
    app: &str,
    op: &str,
    origin: Origin,
) -> Result<Value, super::supervisor::ApiError> {
    let (tx, rx) = channel();
    f.supervisor
        .run(run_request(app, op, None, origin, None), Box::new(move |r| tx.send(r).unwrap()));
    rx.recv_timeout(Duration::from_secs(10)).unwrap()
}

// MARK: install mirror over the wire shape

#[test]
fn list_shows_available_apps_and_installs_need_a_user() {
    let f = fixture();
    let list = f.supervisor.list();
    let demo = app_entry(&list, "cmux/demo");
    assert_eq!(
        (demo["installed"].clone(), demo["tier"].clone(), demo["source"].clone()),
        (json!(false), json!("first-party"), json!("bundled"))
    );
    assert_eq!(app_entry(&list, "local/spy")["tier"], "unverified");
    let refused = f.set("k1", "cmux/demo", Origin::Mcp, |o| o.installed = Some(true)).unwrap_err();
    assert_eq!(refused.code, "apps.origin");
    let record = f.set("k2", "cmux/demo", Origin::User, |o| o.installed = Some(true)).unwrap();
    assert_eq!(record["installed"], true);
    assert_eq!(record["source"], "user");
    assert_eq!(record["revision"], f.supervisor.list()["revision"]);
    assert!(record["bundle_dir"].as_str().is_some_and(|d| d.ends_with("bundled/demo")));
    let changed = f.wait_event("apps-changed");
    let settled = f.wait_event("request-settled");
    assert_eq!(changed["transaction"], settled["transaction"]);
    // Durable: a new supervisor over the same state dir sees the install.
    let saved: Value =
        serde_json::from_slice(&std::fs::read(f.state.join("apps.json")).unwrap()).unwrap();
    assert_eq!(saved["mirror"]["apps"]["cmux/demo"]["installed"], true);
    // Replaying the same key is a no-op with the same answer.
    assert_eq!(
        f.set("k2", "cmux/demo", Origin::User, |o| o.installed = Some(true)).unwrap(),
        record
    );
}

#[test]
fn session_info_panels_lists_only_visible_installed_apps() {
    let f = fixture();
    let empty =
        f.supervisor.store_call(CLIENT, "apps.panels.list", json!({}), Origin::Script).unwrap();
    assert_eq!(empty["panels"], json!([]));

    f.install("cmux/demo");
    let listed =
        f.supervisor.store_call(CLIENT, "apps.panels.list", json!({}), Origin::Script).unwrap();
    assert_eq!(
        listed["panels"][0],
        json!({
            "app": "cmux/demo", "section": "cmux.session.info.section/1", "title": "Session",
            "symbol": "info.circle", "maxRows": 8
        })
    );

    f.set("hide", "cmux/demo", Origin::User, |op| op.hidden = Some(true)).unwrap();
    assert_eq!(
        f.supervisor.store_call(CLIENT, "apps.panels.list", json!({}), Origin::Script).unwrap()["panels"],
        json!([])
    );
}

#[test]
fn unverified_apps_start_sandboxed_with_read_scopes() {
    let f = fixture();
    f.install("local/spy");
    let spy = app_entry(&f.supervisor.list(), "local/spy");
    assert_eq!(spy["sandboxed"], true);
    assert_eq!(spy["grants"], json!(["workspace:read"]));
    assert_eq!(spy["source"], "local");
}

/// An App Store package (`CMUX_APPS_DIRS`, tier unverified) installed with
/// one click from its list card: the card sends the `scopes_digest` of the
/// scopes it shows (`apps.catalog.list` rows carry it), so the confirmed
/// install grants its `net:` scope and the app reaches that host at once.
/// An install with no digest gets the tier defaults: read scopes, sandboxed
/// (base red: list rows carried no digest, and a digestless store install
/// got every scope).
#[test]
fn a_store_list_card_install_grants_the_scopes_its_card_listed() {
    let f = fixture();
    let extra = f.state.parent().unwrap().join("extra");
    write_app(
        &extra,
        "weather",
        "acme/weather",
        json!({ "workspace:read": "r", "net:api.example.com": "forecasts" }),
    );
    let path = extra.join("weather/cmux-app.json");
    let mut manifest: Value =
        serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    manifest["repository"] = json!("https://github.com/acme/weather");
    std::fs::write(&path, manifest.to_string()).unwrap();
    f.supervisor.reload_local_apps(&Default::default());
    assert_eq!(app_entry(&f.supervisor.list(), "acme/weather")["tier"], "unverified");
    let list =
        f.supervisor.store_call(CLIENT, "apps.catalog.list", json!({}), Origin::Cli).unwrap();
    let row = list["listings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["app"] == "acme/weather")
        .cloned()
        .unwrap();
    let get = json!({ "app": "acme/weather" });
    let detail = f.supervisor.store_call(CLIENT, "apps.catalog.get", get, Origin::Cli).unwrap();
    assert!(row["scopes_digest"].is_string(), "the list card names the scopes it shows: {row}");
    assert_eq!(
        row["scopes_digest"], detail["scopes_digest"],
        "the list card shows the card's scopes"
    );
    let args = json!({
        "app": "acme/weather", "idempotency_key": "one-click", "scopes_digest": row["scopes_digest"],
    });
    f.supervisor.store_call(CLIENT, "apps.install", args, Origin::User).unwrap();
    let weather = app_entry(&f.supervisor.list(), "acme/weather");
    assert_eq!(weather["grants"], json!(["net:api.example.com", "workspace:read"]), "{weather}");
    assert_eq!(weather["sandboxed"], false, "{weather}");
    f.mount("m1", "acme/weather", "cmux.section/1", json!({}));
    let fetched = f.call("m1", "net.fetch", json!({ "url": "https://api.example.com/x" }), false);
    assert_eq!(fetched["body"]["value"]["body"], "hi", "{fetched}");
}

/// A store app installed with no card digest (an older client, a script) gets the tier
/// defaults: read scopes, sandboxed. No card showed its scopes, so none is granted (base red: a
/// non-local app got every scope it asks for without a card).
#[test]
fn a_store_install_without_a_card_digest_gets_read_scopes_only() {
    let f = fixture();
    let extra = f.state.parent().unwrap().join("extra");
    let scopes = json!({ "workspace:read": "r", "net:api.example.com": "forecasts" });
    write_app(&extra, "weather", "acme/weather", scopes);
    let path = extra.join("weather/cmux-app.json");
    let mut manifest: Value =
        serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    manifest["repository"] = json!("https://github.com/acme/weather");
    std::fs::write(&path, manifest.to_string()).unwrap();
    f.supervisor.reload_local_apps(&Default::default());
    assert_eq!(app_entry(&f.supervisor.list(), "acme/weather")["tier"], "unverified");
    let args = json!({ "app": "acme/weather", "idempotency_key": "no-card" });
    f.supervisor.store_call(CLIENT, "apps.install", args, Origin::User).unwrap();
    let weather = app_entry(&f.supervisor.list(), "acme/weather");
    assert_eq!(weather["source"], "user", "{weather}");
    assert_eq!(weather["grants"], json!(["workspace:read"]), "{weather}");
    assert_eq!(weather["sandboxed"], true, "{weather}");
}

#[test]
fn default_apps_are_installed_with_required_scopes() {
    let f = fixture_with(&["cmux/demo"], Duration::from_secs(60), temp_dir());
    let demo = app_entry(&f.supervisor.list(), "cmux/demo");
    assert_eq!(
        (demo["installed"].clone(), demo["source"].clone()),
        (json!(true), json!("default"))
    );
    assert_eq!(
        demo["grants"],
        json!([
            "actions:run",
            "integration:github:read",
            "net:api.example.com",
            "settings:read",
            "storage:local",
            "terminal:write",
            "workspace:read",
            "workspace:write"
        ])
    );
}

// MARK: hosts, mounts and calls

#[test]
fn focus_ops_need_the_gesture_the_supervisor_minted() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let automated = f.call("m1", "tab.focus", json!({ "tab": "tab_1" }), false);
    assert_eq!(
        (automated["ok"].clone(), automated["body"]["code"].clone()),
        (json!(false), json!("gesture.required"))
    );
    let user = f.call("m1", "tab.focus", json!({ "tab": "tab_1" }), true);
    assert_eq!(user["ok"], true, "{user}");
    let calls = f.router.calls.lock().unwrap().clone();
    assert_eq!(calls.len(), 1);
    let (app, op, _, key, origin) = &calls[0];
    assert_eq!((app.as_str(), op.as_str(), origin), ("cmux/demo", "tab.focus", &Origin::User));
    assert!(
        key.as_deref().is_some_and(|k| k.starts_with("app:cmux/demo:")),
        "mutations get an idempotency key"
    );
}

/// A run of an app the catalog lacks names what the catalog holds, so a
/// missing `cmux/cloud` says whether its folder was refused or never found.
#[test]
fn a_run_of_an_unknown_app_names_the_catalog_and_its_refusals() {
    let root = temp_dir();
    let broken = root.0.join("bundled/broken");
    std::fs::create_dir_all(&broken).unwrap();
    std::fs::write(broken.join("cmux-app.json"), "{").unwrap();
    let f = fixture_with(&[], Duration::from_secs(60), root);
    let error = run_op(&f, "cmux/cloud", "cloud.machine.list", Origin::Cli).unwrap_err();
    assert_eq!(error.code, "apps.unknown");
    assert_eq!(error.message, "no such app");
    let details = error.details.expect("details");
    assert_eq!(details["app"], "cmux/cloud");
    assert!(details["first_party"].is_null(), "{details}");
    let packages = details["packages"].as_array().unwrap();
    assert!(packages.contains(&json!("cmux/demo")), "{details}");
    let rejected = details["rejected"].as_array().unwrap();
    let refused = rejected
        .iter()
        .find(|r| r["dir"].as_str().is_some_and(|d| d.ends_with("broken")))
        .unwrap_or_else(|| panic!("{details}"));
    assert!(!refused["issue"].as_str().unwrap().is_empty(), "{details}");
}

#[test]
fn unknown_ops_ungranted_ops_storage_and_egress() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    assert_eq!(f.call("m1", "made.up", json!({}), false)["body"]["code"], "operation.unsupported");
    assert_eq!(f.call("m1", "agent.list", json!({}), false)["body"]["code"], "scope.missing");
    assert_eq!(
        f.call("m1", "app.storage.set", json!({ "key": "k", "value": 5 }), false)["ok"],
        true
    );
    assert_eq!(f.call("m1", "app.storage.get", json!({ "key": "k" }), false)["body"]["value"], 5);
    let fetched = f.call(
        "m1",
        "net.fetch",
        json!({ "url": "https://api.example.com/x", "headers": { "Cookie": "c", "Accept": "a" } }),
        false,
    );
    assert_eq!(fetched["body"]["value"]["body"], "hi");
    assert_eq!(
        f.fetcher.requests.lock().unwrap()[0].headers,
        vec![("Accept".to_string(), "a".to_string())]
    );
    assert_eq!(
        f.call("m1", "net.fetch", json!({ "url": "https://other.example.org/" }), false)["body"]["code"],
        "scope.missing"
    );
}

/// `net.fetch {cache: "shared"}` (the http.json signal source): mounts that
/// read one URL share one request, and the egress gate still runs first, so
/// an app that may not fetch the URL never reads another app's cached body.
#[test]
fn shared_fetches_are_one_request_per_url_and_still_need_the_grant() {
    let f = fixture();
    f.install("cmux/demo");
    f.install("local/spy");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    f.mount("m2", "cmux/demo", "cmux.section/1", json!({}));
    f.mount("s1", "local/spy", "cmux.section/1", json!({}));
    let shared = json!({ "url": "https://api.example.com/weather", "cache": "shared" });
    let first = f.call("m1", "net.fetch", shared.clone(), false);
    assert_eq!(first["body"]["value"]["body"], "hi");
    assert_eq!(first["body"]["value"]["cache"]["hit"], false);
    let second = f.call("m2", "net.fetch", shared.clone(), false);
    assert_eq!(second["body"]["value"]["cache"]["hit"], true);
    assert_eq!(second["body"]["value"]["cache"]["maxAgeSeconds"], 60);
    assert_eq!(f.fetcher.requests.lock().unwrap().len(), 1, "one request for both mounts");
    // The spy is sandboxed: no network, so it is refused before the cache, cached or not.
    assert_eq!(f.call("s1", "net.fetch", shared, false)["body"]["code"], "scope.missing");
    // A body another reader cached for a host this app holds no grant for stays out of reach.
    let theirs = FetchRequest {
        url: "https://other.example.org/x".into(),
        method: "GET".into(),
        headers: vec![],
        body: None,
    };
    let priming = Arc::new(FakeFetcher::default());
    f.supervisor.http_cache.get(&priming, theirs, Instant::now()).unwrap();
    let other = json!({ "url": "https://other.example.org/x", "cache": "shared" });
    assert_eq!(f.call("m1", "net.fetch", other, false)["body"]["code"], "scope.missing");
    let post =
        json!({ "url": "https://api.example.com/weather", "method": "POST", "cache": "shared" });
    assert_eq!(f.call("m1", "net.fetch", post, false)["body"]["code"], "validation.invalid");
    let unknown = json!({ "url": "https://api.example.com/weather", "cache": "forever" });
    assert_eq!(f.call("m1", "net.fetch", unknown, false)["body"]["code"], "validation.invalid");
    assert_eq!(f.fetcher.requests.lock().unwrap().len(), 1);
}

#[test]
fn sandboxed_apps_get_no_network_and_previews_get_nothing() {
    let f = fixture();
    f.install("local/spy");
    f.mount("m1", "local/spy", "cmux.section/1", json!({}));
    assert_eq!(
        f.call("m1", "net.fetch", json!({ "url": "https://api.example.com/" }), false)["body"]["code"],
        "scope.missing"
    );
    assert_eq!(f.call("m1", "workspace.list", json!({}), false)["ok"], true);
    assert!(f.fetcher.requests.lock().unwrap().is_empty());
    // A preview of an app that is not installed: no grants at all, and the host stops with it.
    f.mount("p1", "cmux/demo", "cmux.section/1", json!({ "preview": true }));
    assert_eq!(f.call("p1", "workspace.list", json!({}), true)["body"]["code"], "scope.missing");
    f.supervisor.unmount(CLIENT, "p1").unwrap();
    f.wait("preview host stopped", |e| {
        e["event"] == "apps-host" && e["app"] == "cmux/demo" && e["state"] == "stopped"
    });
    assert_eq!(app_entry(&f.supervisor.list(), "cmux/demo")["installed"], false);
}

#[test]
fn a_failed_render_reports_mount_failed() {
    let f = fixture();
    f.install("cmux/demo");
    f.supervisor.mount(CLIENT, "s1", "cmux/demo", "cmux.status/1", json!({})).unwrap();
    let failed = f.wait_event("apps-mount-failed");
    assert_eq!(
        (failed["mount_id"].clone(), failed["reason"].clone()),
        (json!("s1"), json!("render failed"))
    );
    let missing =
        f.supervisor.mount(CLIENT, "x", "cmux/demo", "cmux.editor/1", json!({})).unwrap_err();
    assert_eq!(missing.code, "apps.interface");
    let not_installed =
        f.supervisor.mount(CLIENT, "y", "local/spy", "cmux.section/1", json!({})).unwrap_err();
    assert_eq!(not_installed.code, "apps.notInstalled");
}

#[test]
fn daemon_events_reach_subscribed_apps() {
    let f = fixture();
    f.install("cmux/demo");
    f.supervisor.mount(CLIENT, "l1", "cmux/demo", "cmux.palette.scope/1", json!({})).unwrap();
    f.wait("scene", |e| e["event"] == "apps-scene" && e["mount_id"] == "l1");
    f.supervisor.logs(CLIENT, "cmux/demo", true);
    // The scripted host subscribes before its first scene, and the reader
    // thread handles lines in order, so the bridge is up by now.
    let publish = f.router.publish.lock().unwrap().take().expect("event bridge started");
    publish("workspace.changed", json!({}));
    let log = f.wait_event("apps-log");
    assert_eq!(log["message"], "event 1");
    let lines = f.supervisor.logs(CLIENT, "cmux/demo", false);
    assert!(lines["lines"].as_array().unwrap().iter().any(|l| l["message"] == "event 1"));
}

/// `github.changed` (the Cloud's GitHub webhooks, events.json `readsParams`) reaches only an app
/// granted `integration:github:read`: a new subscriber first hears whether the push channel is
/// live (`{"live": true}` from `OpRouter::stream_live`), then each change.
#[test]
fn github_changed_tells_a_new_subscriber_the_push_is_live_and_reaches_only_github_readers() {
    let stream = "github.changed";
    let f = fixture();
    f.install("cmux/demo");
    f.install("local/spy");
    f.supervisor.logs(CLIENT, "cmux/demo", true);
    f.mount("d", "cmux/demo", "cmux.palette.scope/1", json!({ "stream": stream }));
    // Before the next mount: its wait for a first scene drops every other event, and the
    // liveness log lands while the spy's host is still starting.
    f.wait("liveness", |e| {
        e["event"] == "apps-log" && e["message"] == r#"event-body 1 {"live":true}"#
    });
    f.mount("s", "local/spy", "cmux.palette.scope/1", json!({ "stream": stream }));
    f.supervisor.publish(stream, json!({}));
    f.wait("change", |e| e["event"] == "apps-log" && e["message"] == "event-body 1 {}");
    let heard = |app: &str| {
        f.supervisor.logs(CLIENT, app, false)["lines"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|line| line["message"].as_str().is_some_and(|m| m.starts_with("event-body")))
            .count()
    };
    assert_eq!(heard("cmux/demo"), 2, "liveness, then the change");
    assert_eq!(heard("local/spy"), 0, "an app without integration:github:read hears nothing");
}

/// `settings.changed` and `theme.changed` reach an app granted `settings:read` (their declared
/// `reads` op is `settings.get`, not a `settings.list`/`theme.list` family op), and only that app.
#[test]
fn settings_and_theme_events_reach_apps_that_read_settings() {
    for stream in ["settings.changed", "theme.changed"] {
        let f = fixture();
        f.install("cmux/demo");
        f.install("local/spy");
        f.mount("d", "cmux/demo", "cmux.palette.scope/1", json!({ "stream": stream }));
        f.mount("s", "local/spy", "cmux.palette.scope/1", json!({ "stream": stream }));
        f.supervisor.logs(CLIENT, "cmux/demo", true);
        f.supervisor.publish(stream, json!({}));
        f.wait(stream, |e| e["event"] == "apps-log" && e["message"] == "event 1");
        let heard = |app: &str| {
            f.supervisor.logs(CLIENT, app, false)["lines"]
                .as_array()
                .unwrap()
                .iter()
                .any(|line| line["message"] == "event 1")
        };
        assert!(heard("cmux/demo"), "{stream}: the app granted settings:read");
        assert!(!heard("local/spy"), "{stream}: an app without settings:read");
    }
}

#[test]
fn rejects_and_noops_still_settle() {
    let f = fixture();
    assert!(f.set("r1", "cmux/demo", Origin::Cli, |o| o.installed = Some(true)).is_err());
    f.wait_event("request-settled");
    f.install("cmux/demo");
    f.wait_event("request-settled");
    f.set("noop", "cmux/demo", Origin::User, |o| o.hidden = Some(false)).unwrap();
    f.wait_event("request-settled");
    // The no-op recorded its key: reusing it for another change conflicts.
    let conflict = f.set("noop", "cmux/demo", Origin::User, |o| o.hidden = Some(true)).unwrap_err();
    assert_eq!(conflict.code, "idempotency.conflict");
}

#[test]
fn apps_never_move_focus_through_params_without_a_gesture() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    assert_eq!(f.call("m1", "pane.create", json!({ "focus": true }), false)["ok"], true);
    assert_eq!(f.call("m1", "pane.create", json!({ "focus": true }), true)["ok"], true);
    let calls = f.router.calls.lock().unwrap().clone();
    assert_eq!(calls[0].2.get("focus"), None, "stripped for an automated call");
    assert_eq!((calls[0].4, calls[1].4), (Origin::Script, Origin::User));
    assert_eq!(calls[1].2["focus"], true, "kept when the user's gesture was spent");
}

#[test]
fn a_disabled_app_cannot_preview_or_mount() {
    let f = fixture();
    f.install("cmux/demo");
    f.set("off", "cmux/demo", Origin::User, |o| o.enabled = Some(false)).unwrap();
    let preview = f
        .supervisor
        .mount(CLIENT, "p", "cmux/demo", "cmux.section/1", json!({ "preview": true }))
        .unwrap_err();
    assert_eq!(preview.code, "apps.disabled");
}

#[test]
fn palette_runs_get_one_supervisor_gesture_per_client_token() {
    let f = fixture();
    f.install("cmux/demo");
    let (tx, rx) = channel();
    for (origin, token) in [
        (Origin::User, "palette-0001"),
        (Origin::User, "palette-0001"),
        (Origin::Cli, "palette-0002"),
        (Origin::User, "x"),
    ] {
        let tx = tx.clone();
        f.supervisor.run(
            run_request("cmux/demo", "demo.go", None, origin, Some(token)),
            Box::new(move |r| tx.send(r).unwrap()),
        );
        rx.recv_timeout(Duration::from_secs(10)).unwrap().unwrap();
    }
    let gestures: Vec<String> = f.supervisor.logs(CLIENT, "cmux/demo", false)["lines"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|l| {
            l["message"].as_str().and_then(|m| m.strip_prefix("gesture ")).map(str::to_string)
        })
        .collect();
    assert_eq!(gestures.len(), 1, "only the first user invocation of a token: {gestures:?}");
    assert!(gestures[0].starts_with("g_"), "the host sees a supervisor token, never the client's");
}

// MARK: host-side ABI enforcement (raw calls; the runtime is not involved)

#[test]
fn view_state_ops_need_a_live_token_for_this_app_spent_once() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    for op in ["tab.focus", "terminal.viewport.scroll", "workspace.focus", "pane.zoom"] {
        let refused = f.call("m1", op, json!({}), false);
        assert_eq!(refused["body"]["code"], "gesture.required", "{op}: {refused}");
    }
    // One user event: the first view-state call spends its token, the second is refused.
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({ "op": "tab.focus", "params": { "tab": "tab_1" }, "twice": true }),
            true,
        )
        .unwrap();
    let mut results = Vec::new();
    while results.len() < 2 {
        // Both answers may come in one coalesced batch.
        let update =
            f.wait("call result", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");
        for op in update["ops"].as_array().into_iter().flatten() {
            results.push(op["props"]["result"].clone());
        }
    }
    // Answers arrive in any order: a refusal is immediate, an accepted call
    // answers from its worker thread.
    let accepted = results.iter().filter(|r| r["ok"] == true).count();
    let refused = results.iter().filter(|r| r["body"]["code"] == "gesture.required").count();
    assert_eq!((accepted, refused), (1, 1), "a token is spent once: {results:?}");
}

#[test]
fn a_client_cannot_mint_a_token_and_another_apps_token_does_not_count() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    // A token the client wrote into the payload is stripped (automation event).
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({ "op": "tab.focus", "params": {}, "gesture": "g_forged" }),
            false,
        )
        .unwrap();
    let update =
        f.wait("call result", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");
    assert_eq!(update["ops"][0]["props"]["result"]["body"]["code"], "gesture.required");
}

#[test]
fn action_run_honors_the_action_catalog_and_needs_a_gesture() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    for (id, reason) in [
        ("palette.auth.signIn", "credentials"),
        ("quit", "endsApp"),
        ("keepMacAwake", "systemChange"),
        ("taskManager.killProcess", "liveInput"),
    ] {
        let refused = f.call("m1", "action.run", json!({ "id": id }), true);
        assert_eq!(
            (refused["body"]["code"].clone(), refused["body"]["details"]["reason"].clone()),
            (json!("scope.missing"), json!(reason)),
            "{id}"
        );
    }
    assert_eq!(
        f.call("m1", "action.run", json!({ "id": "made.up" }), true)["body"]["code"],
        "operation.unsupported"
    );
    assert_eq!(
        f.call("m1", "action.run", json!({ "id": "newWindow" }), false)["body"]["code"],
        "gesture.required"
    );
    // Allowed with a gesture; with no Mac app connected it fails at once (APP-R1).
    let unavailable = f.call("m1", "action.run", json!({ "id": "newWindow" }), true);
    assert_eq!(
        (unavailable["body"]["code"].clone(), unavailable["body"]["retryable"].clone()),
        (json!("provider.unavailable"), json!(true))
    );
    assert_eq!(unavailable["body"]["details"]["family"], "action");
}

#[test]
fn action_run_needs_the_actions_scope() {
    let f = fixture();
    f.install("local/spy");
    f.mount("m1", "local/spy", "cmux.section/1", json!({}));
    assert_eq!(
        f.call("m1", "action.run", json!({ "id": "newWindow" }), true)["body"]["code"],
        "scope.missing"
    );
}

#[test]
fn a_palette_command_runs_its_user_only_op_with_the_palette_gesture() {
    let f = fixture();
    f.install("cmux/demo");
    let (tx, rx) = channel();
    let tx2 = tx.clone();
    f.supervisor.run(
        run_request("cmux/demo", "demo.focus", None, Origin::User, Some("palette-run-1")),
        Box::new(move |r| tx.send(r).unwrap()),
    );
    assert!(
        rx.recv_timeout(Duration::from_secs(10)).unwrap().is_ok(),
        "focus from the palette is accepted"
    );
    let calls = f.router.calls.lock().unwrap().clone();
    assert_eq!((calls[0].1.as_str(), calls[0].4), ("tab.focus", Origin::User));
    // The same command from the CLI carries no gesture and is refused.
    f.supervisor.run(
        run_request("cmux/demo", "demo.focus", None, Origin::Cli, Some("palette-run-2")),
        Box::new(move |r| tx2.send(r).unwrap()),
    );
    assert_eq!(
        rx.recv_timeout(Duration::from_secs(10)).unwrap().unwrap_err().code,
        "gesture.required"
    );
}

#[test]
fn apps_list_lists_palette_commands_and_apps_run_runs_them() {
    let f = fixture();
    f.install("cmux/demo");
    let demo = app_entry(&f.supervisor.list(), "cmux/demo");
    assert_eq!(
        demo["commands"],
        json!([{ "op": "demo.go", "title": "Go", "when": "paneFocused:editor",
                 "keys": [{ "key": "cmd+g" }], "page_keys": ["g"],
                 "page_key_when": { "g": "browserFocused" } }])
    );
    let (tx, rx) = channel();
    f.supervisor.run(
        run_request("cmux/demo", "demo.go", None, Origin::User, None),
        Box::new(move |r| tx.send(r).unwrap()),
    );
    assert_eq!(
        rx.recv_timeout(Duration::from_secs(10)).unwrap().unwrap(),
        json!({ "value": "go" })
    );
}

#[test]
fn page_keys_follow_the_persons_bindings_in_storage() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let keys = |f: &Fixture| {
        app_entry(&f.supervisor.list(), "cmux/demo")["commands"][0]["page_keys"].clone()
    };
    let set = json!({ "key": "cmux.keys", "value": { "demo.go": ["shift+g", "/"] } });
    assert_eq!(f.call("m1", "app.storage.set", set, false)["ok"], true);
    assert_eq!(keys(&f), json!(["shift+g", "/"]));
    let chord = json!({ "key": "cmux.keys", "value": { "demo.go": ["cmd+g"] } });
    assert_eq!(f.call("m1", "app.storage.set", chord, false)["ok"], true);
    assert_eq!(keys(&f), json!(["g"]));
    let off = json!({ "key": "cmux.keys", "value": { "demo.go": [] } });
    assert_eq!(f.call("m1", "app.storage.set", off, false)["ok"], true);
    assert_eq!(keys(&f), Value::Null);
    assert_eq!(
        f.call("m1", "app.storage.delete", json!({ "key": "cmux.keys" }), false)["ok"],
        true
    );
    assert_eq!(keys(&f), json!(["g"]));
}

#[test]
fn the_shipped_first_party_directory_is_the_default_set() {
    let root = temp_dir();
    let first_party = root.0.join("first-party");
    write_app(&first_party, "notes", "cmux/notes", json!({ "workspace:read": "r" }));
    write_app(&first_party, "impostor", "octo/impostor", json!({}));
    let catalog = super::catalog::load(&Sources {
        first_party: Some(first_party),
        bundled: vec![],
        extra: vec![],
        local: None,
        customize: None,
        setups: None,
        saved_prompts: None,
        defaults: None,
    });
    assert_eq!(catalog.defaults, vec!["cmux/notes".to_string()]);
    assert_eq!(catalog.packages["cmux/notes"].source, super::mirror::Source::Default);
    assert!(
        !catalog.packages.contains_key("octo/impostor"),
        "only first-party apps load from there"
    );
    // CMUX_APPS_DEFAULT replaces the shipped set.
    let overridden = super::catalog::load(&Sources {
        first_party: Some(root.0.join("first-party")),
        bundled: vec![],
        extra: vec![],
        local: None,
        customize: None,
        setups: None,
        saved_prompts: None,
        defaults: Some(vec![]),
    });
    assert!(overridden.defaults.is_empty());
    assert_eq!(overridden.packages["cmux/notes"].source, super::mirror::Source::Bundled);
}

/// Gate for the switch to the daemon supervisor: every bundled first-party
/// app (`first-party-apps/<name>/BUNDLED`) loads through the supervisor's
/// loader and the manifest v2 validator, preferring `cmux-app.v2.json`, and
/// is installed by default. No first-party app may vanish at the switch.
#[test]
fn every_bundled_first_party_app_loads_and_is_installed_by_default() {
    let tree = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../first-party-apps");
    let mut bundled: Vec<(String, PathBuf)> = std::fs::read_dir(&tree)
        .expect("first-party-apps")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|dir| dir.join("BUNDLED").is_file())
        .map(|dir| {
            let file = super::catalog::manifest_file(&dir, true);
            let manifest: Value =
                serde_json::from_str(&std::fs::read_to_string(dir.join(file)).expect("manifest"))
                    .expect("json");
            (manifest["id"].as_str().unwrap_or_default().to_string(), dir)
        })
        .collect();
    bundled.sort();
    assert!(!bundled.is_empty(), "no bundled first-party app found in {}", tree.display());
    let root = temp_dir();
    let supervisor = Supervisor::new(
        Config {
            state_dir: Some(root.0.join("state")),
            host_binary: None,
            host_args: Vec::new(),
            server_dir: None,
            sources: Sources {
                first_party: Some(tree.clone()),
                bundled: vec![],
                extra: vec![],
                local: None,
                customize: None,
                setups: None,
                saved_prompts: None,
                defaults: None,
            },
            idle_stop: Duration::from_secs(60),
            provider_deadline: Duration::from_secs(30),
            provider_user_deadline: Duration::from_secs(600),
            safe_mode_file: None,
            safe_mode_env: false,
        },
        Box::new(Arc::new(FakeRouter::default())),
        Box::new(Arc::new(FakeFetcher::default())),
    );
    let catalog = super::catalog::load(&Sources {
        first_party: Some(tree),
        bundled: vec![],
        extra: vec![],
        local: None,
        customize: None,
        setups: None,
        saved_prompts: None,
        defaults: None,
    });
    let list = supervisor.list();
    for (id, dir) in bundled {
        let why = catalog.rejected.iter().find(|(d, _)| *d == dir).map(|(_, issue)| issue.clone());
        assert!(
            catalog.packages.contains_key(&id),
            "{id} ({}) does not load: {why:?}",
            dir.display()
        );
        let entry = app_entry(&list, &id);
        assert_eq!(
            (entry["installed"].clone(), entry["source"].clone()),
            (json!(true), json!("default")),
            "{id}"
        );
    }
}

#[test]
fn native_pane_apps_install_and_list_but_never_spawn_a_host() {
    // A v2-only package (no cmux-app.json) whose only implementation is a
    // native pane and that has no runtime.main, like first-party Home.
    let root = temp_dir();
    let app = root.0.join("bundled/native");
    std::fs::create_dir_all(&app).unwrap();
    let manifest = json!({
        "manifestVersion": 2, "id": "cmux/native", "name": "Native", "version": "1.0.0",
        "description": "d", "engines": { "cmux": "^2.0" },
        "repository": "https://github.com/manaflow-ai/cmux",
        "implements": { "cmux.pane/1": { "native": "home", "title": "Native" } }
    });
    std::fs::write(app.join("cmux-app.v2.json"), manifest.to_string()).unwrap();
    let f = fixture_with(&["cmux/native"], Duration::from_secs(60), root);
    let entry = app_entry(&f.supervisor.list(), "cmux/native");
    assert_eq!(
        (entry["installed"].clone(), entry["source"].clone()),
        (json!(true), json!("default"))
    );
    let refused =
        f.supervisor.mount(CLIENT, "n1", "cmux/native", "cmux.pane/1", json!({})).unwrap_err();
    assert_eq!(refused.code, "apps.interface");
    let (tx, rx) = channel();
    f.supervisor.run(
        run_request("cmux/native", "native.open", None, Origin::User, None),
        Box::new(move |r| tx.send(r).unwrap()),
    );
    assert_eq!(
        rx.recv_timeout(Duration::from_secs(10)).unwrap().unwrap_err().code,
        "apps.op.unknown"
    );
    assert!(
        f.events.try_iter().all(|e| e["event"] != "apps-host"),
        "a native-pane app never starts a host"
    );
}

/// The App Store's Auto cleanup (`first-party-apps/worktree-cleanup`, the shipped manifest): a
/// first-party entry whose enabled switch is the cmux setting `worktrees.autoCleanup`, which
/// acpmux reads before each automatic pass. It lists on by default (acpmux's default), the
/// person's switch writes the setting, an agent's is refused, and an edit of the setting made
/// elsewhere shows in the store; a switch that leaves the install record as it was still tells
/// every page to read the entry again.
#[test]
fn the_auto_cleanup_entry_switches_its_cmux_setting() {
    const ID: &str = "cmux/worktree-cleanup";
    const KEY: &str = "worktrees.autoCleanup";
    let root = temp_dir();
    let app = root.0.join("bundled/worktree-cleanup");
    std::fs::create_dir_all(&app).unwrap();
    let shipped = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../first-party-apps/worktree-cleanup/cmux-app.v2.json");
    std::fs::copy(shipped, app.join("cmux-app.v2.json")).unwrap();
    let f = fixture_with(&[ID], Duration::from_secs(60), root);
    let row = |f: &Fixture| {
        let list =
            f.supervisor.store_call(CLIENT, "apps.catalog.list", json!({}), Origin::User).unwrap();
        list["listings"].as_array().unwrap().iter().find(|l| l["app"] == ID).cloned().unwrap()
    };
    let installed = |f: &Fixture| {
        let list = f
            .supervisor
            .store_call(CLIENT, "apps.installed.list", json!({}), Origin::User)
            .unwrap();
        list["apps"].as_array().unwrap().iter().find(|a| a["app"] == ID).cloned().unwrap()
    };
    let set = |f: &Fixture, key: &str, on: bool, origin: Origin| {
        f.supervisor.store_call(
            CLIENT,
            "apps.set",
            json!({ "app": ID, "enabled": on, "idempotency_key": key }),
            origin,
        )
    };
    let first = row(&f);
    assert_eq!(first["name"], "Auto cleanup");
    assert_eq!(first["hide_only"], json!(true));
    assert_eq!(first["install"]["enabled"], json!(true), "on by default, as acpmux reads it");

    let refused = set(&f, "k0", false, Origin::Script).unwrap_err();
    assert_eq!(refused.code, "apps.origin", "an agent never turns cleanup off");
    assert!(f.router.settings.lock().unwrap().get(KEY).is_none());

    let answer = set(&f, "k1", false, Origin::User).unwrap();
    assert_eq!(answer["app"]["state"]["enabled"], json!(false));
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(false)));
    assert_eq!(row(&f)["install"]["enabled"], json!(false));
    assert_eq!(installed(&f)["state"]["enabled"], json!(false));

    // `cmux-next.json` edited by hand (or the Settings page): the store follows the setting.
    f.router.settings.lock().unwrap().insert(KEY.into(), json!(true));
    assert_eq!(row(&f)["install"]["enabled"], json!(true));
    assert_eq!(installed(&f)["state"]["enabled"], json!(true));

    // Off again: the install record already says off, so only the entry's own event refreshes
    // the page.
    while f.events.try_recv().is_ok() {}
    set(&f, "k2", false, Origin::User).unwrap();
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(false)));
    f.wait("the entry's apps-changed", |e| {
        e["event"] == "apps-changed" && e["app"] == ID && e["transaction"] == "k2"
    });

    // A delayed retry of an older switch must not undo the person's newer choice.
    set(&f, "k3", true, Origin::User).unwrap();
    set(&f, "k4", false, Origin::User).unwrap();
    let replay = set(&f, "k3", true, Origin::User).unwrap();
    assert_eq!(replay["app"]["state"]["enabled"], json!(false));
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(false)));
    assert_eq!(row(&f)["install"]["enabled"], json!(false));

    // Settings edits outside the App Store also survive retries of committed switches.
    f.router.settings.lock().unwrap().insert(KEY.into(), json!(true));
    let replay = set(&f, "k4", false, Origin::User).unwrap();
    assert_eq!(replay["app"]["state"]["enabled"], json!(true));
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(true)));

    // A settings refusal must not consume the key: after it clears the same request can act.
    *f.router.refuse_setting_write.lock().unwrap() = true;
    let refused = set(&f, "k5", false, Origin::User).unwrap_err();
    assert_eq!(refused.code, "apps.setting");
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(true)));
    *f.router.refuse_setting_write.lock().unwrap() = false;
    let retried = set(&f, "k5", false, Origin::User).unwrap();
    assert_eq!(retried["app"]["state"]["enabled"], json!(false));
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(false)));
}

#[test]
fn apps_list_shows_scope_classes_and_elevated_grants_need_the_user() {
    let root = temp_dir();
    let bundled = root.0.join("bundled");
    write_app(&bundled, "term", "cmux/term", json!({ "workspace:read": "r" }));
    let path = bundled.join("term/cmux-app.json");
    let mut manifest: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    manifest["optionalScopes"] = json!({ "terminal:backend": "Run terminals for you." });
    std::fs::write(&path, manifest.to_string()).unwrap();
    let f = fixture_with(&[], Duration::from_secs(60), root);
    let entry = app_entry(&f.supervisor.list(), "cmux/term");
    assert_eq!(
        entry["scope_classes"],
        json!({ "workspace:read": "standard", "terminal:backend": "elevated" })
    );
    f.install("cmux/term");
    let installed = app_entry(&f.supervisor.list(), "cmux/term");
    assert_eq!(installed["grants"], json!(["workspace:read"]), "never granted at install");
    let refused = f
        .set("cli", "cmux/term", Origin::Cli, |o| o.grant = Some(("terminal:backend".into(), true)))
        .unwrap_err();
    assert_eq!(refused.code, "apps.scope_elevated");
    f.set("user", "cmux/term", Origin::User, |o| o.grant = Some(("terminal:backend".into(), true)))
        .unwrap();
    let granted = app_entry(&f.supervisor.list(), "cmux/term");
    assert_eq!(granted["grants"], json!(["terminal:backend", "workspace:read"]));
}

#[path = "supervisor_chat_action_tests.rs"]
mod chat_actions;
#[path = "supervisor_chat_widget_tests.rs"]
mod chat_widgets;
#[path = "supervisor_community_tests.rs"]
mod community;
#[path = "supervisor_composer_tests.rs"]
mod composer;
#[path = "supervisor_settings_tests.rs"]
mod extension_settings;
#[path = "supervisor_github_tests.rs"]
mod github_gateway;
#[path = "supervisor_inventory_demand_tests.rs"]
mod inventory_demand;
#[path = "supervisor_local_reload_tests.rs"]
mod local_reload;
#[path = "supervisor_opener_tests.rs"]
mod openers;
#[path = "supervisor_overlay_tests.rs"]
mod overlay;
#[path = "supervisor_pane_flow_tests.rs"]
mod pane_flow;
#[path = "supervisor_provider_changed_tests.rs"]
mod provider_changed;
#[path = "supervisor_provider_tests.rs"]
mod provider_channel;
#[path = "supervisor_safe_mode_tests.rs"]
mod safe_mode;
#[path = "supervisor_safe_mode_bisect_tests.rs"]
mod safe_mode_bisect;
#[path = "supervisor_server_tests.rs"]
mod servers;
#[path = "supervisor_signal_source_tests.rs"]
mod signal_sources;
#[path = "supervisor_status_item_tests.rs"]
mod status_items;
#[path = "supervisor_subscription_tests.rs"]
mod subscriptions;
#[path = "supervisor_toolbar_tests.rs"]
mod toolbar;
#[path = "supervisor_view_state_tests.rs"]
mod view_state;
#[path = "supervisor_widget_tests.rs"]
mod widget_tiles;

#[path = "supervisor_run_lifecycle_tests.rs"]
mod run_lifecycle;

#[path = "supervisor_rollback_tests.rs"]
mod rollback_tolerance;

#[path = "supervisor_budget_tests.rs"]
mod budget;
#[path = "supervisor_store_sections_tests.rs"]
mod store_sections;

#[path = "supervisor_meters_tests.rs"]
mod meters;

#[path = "supervisor_page_call_tests.rs"]
mod page_calls;

#[path = "supervisor_activation_tests.rs"]
mod activation;

#[path = "supervisor_stream_tests.rs"]
mod streams;
#[path = "supervisor_load_tests.rs"]
mod under_load;

#[path = "supervisor_synced_tests.rs"]
mod synced;

#[path = "supervisor_git_tests.rs"]
mod git_installs;

#[path = "supervisor_git_update_tests.rs"]
mod git_updates;

#[path = "supervisor_scale_tests.rs"]
mod at_scale;
