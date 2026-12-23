//! The Computer Use worker's control channel (Linux and Windows: the
//! `cmux-tui __computer-use-worker` mode, started and supervised by the
//! cmux-tui daemon). JSON lines on stdin (host to worker) and stdout
//! (worker to host):
//!
//! ```text
//! -> {"type":"configure","config":<PolicyConfig>,"socket":PATH,"secret":HEX,"state_dir":PATH,"machine":NAME}
//! <- {"type":"ready","pid":N,"socket":PATH,"controls":[...]}   or {"type":"unavailable","reason":R}
//! -> {"type":"config","config":<PolicyConfig>}
//! -> {"type":"approvals","action":"forget|always|never","app_id":ID}
//! -> {"type":"approvals","action":"revoke_sessions"}
//! -> {"type":"approvals","action":"list","id":N}
//! <- {"type":"approvals","id":N,"saved":{"always":[...],"never":[...]}}
//! <- {"type":"ask","id":N,"question":{"session","agent","app":{"id","name"},"remember","from_machine"}}
//! -> {"type":"answer","id":N,"answer":"allow_once|allow_session|always|deny|never|unavailable"}
//! -> {"type":"session","action":"stop|resume","session":S,"label":L,"id"?:N}
//! <- {"type":"session","id":N,"result":{"session","stopped","changed"}}  (or "error":{code,message})
//! -> {"type":"cursor/spotlight","session":S,"id":N}
//! <- {"type":"session","id":N,"result":{"shown":B}}
//! -> {"type":"window/raise","session":S,"id":N}
//! <- {"type":"session","id":N,"result":{"raised":true,"pid":P}}   (or "error":{"code":"no_window",...})
//! <- {"type":"activity","session":S,"label":L,"app":{id,name,pid},"at_ms":T,"stopped"?:true}
//! <- {"type":"activity","session":S,"ended":true}
//! -> {"type":"iphone-mirroring","id":N,"request":{"op":...}}   (crate::iphone_mirroring)
//! <- {"type":"iphone-mirroring","id":N,"result":{...}}          (or "error":{code,message})
//! -> {"type":"iphone-bluetooth","id":N,"request":{"op":...}}   (crate::iphone_bluetooth)
//! <- {"type":"iphone-bluetooth","id":N,"result":{...}}          (or "error":{code,message})
//!    (its `capture`, `capture_watch`, `camera_status` and `camera_request` ops: crate::iphone_capture,
//!    on their own threads)
//! <- {"type":"replaced"}
//! ```
//!
//! The worker serves the agent socket ([`crate::server`]) until stdin
//! closes, then stops serving and exits. It also exits when its own
//! executable was replaced on disk (an updated helper or cmux-tui,
//! [`crate::replaced`]): new calls are refused, the running ones finish, then
//! it says `replaced` and exits, and the daemon starts the new executable at
//! once. The bridge retries the refused calls there, so agents never notice. A question nobody answers in
//! [`ASK_TIMEOUT`] is `unavailable` (the call is refused, nothing is saved).
//! Grants and saved approvals live in `state_dir`, so a restarted worker
//! keeps them.
//!
//! `ready` lists the request lines this worker answers ([`CONTROLS`]). The
//! daemon may run a helper from another build (a DEV build without its own
//! helper runs the installed cmux NIGHTLY's), and a line the worker does not
//! know is dropped: the daemon reads the list and refuses such a request at
//! once instead of waiting for an answer that never comes.

use std::collections::HashMap;
use std::io::{BufRead, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Sender, SyncSender, channel, sync_channel};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use serde_json::{Value, json};

use crate::cursor::{CursorSink, NoCursor};
use crate::desktop::Desktop;
use crate::engine::{Answer, Approver, Engine, EngineParts, NoTakeover, PersonActivity, Question};
use crate::policy::PolicyConfig;
use crate::wire;

/// How long a question waits for the person.
pub const ASK_TIMEOUT: Duration = Duration::from_secs(120);

/// Exit codes.
pub const EXIT_OK: i32 = 0;
pub const EXIT_BAD_CONFIGURE: i32 = 2;
pub const EXIT_UNAVAILABLE: i32 = 3;

type Out = Arc<Mutex<Box<dyn Write + Send>>>;

fn emit(out: &Out, value: &Value) {
    let mut out = out.lock().unwrap_or_else(PoisonError::into_inner);
    let _ = writeln!(out, "{value}");
    let _ = out.flush();
}

/// Sends questions upstream and waits for their answers.
struct StdioApprover {
    out: Out,
    activity: Arc<crate::activity::ActivityReporter>,
    pending: Mutex<HashMap<u64, SyncSender<Answer>>>,
    next: AtomicU64,
    timeout: Duration,
}

impl StdioApprover {
    fn answer(&self, id: u64, answer: Answer) {
        if let Some(waiting) =
            self.pending.lock().unwrap_or_else(PoisonError::into_inner).remove(&id)
        {
            let _ = waiting.send(answer);
        }
    }
    /// stdin closed: every open question is unavailable.
    fn close(&self) {
        for (_, waiting) in self.pending.lock().unwrap_or_else(PoisonError::into_inner).drain() {
            let _ = waiting.send(Answer::Unavailable);
        }
    }
}

impl Approver for StdioApprover {
    fn ask(&self, q: &Question) -> Answer {
        self.activity.note_question(&q.session, &q.agent, &q.app.id, &q.app.name);
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = sync_channel(1);
        self.pending.lock().unwrap_or_else(PoisonError::into_inner).insert(id, tx);
        emit(
            &self.out,
            &json!({"type": "ask", "id": id, "question": {
                "session": q.session, "agent": q.agent,
                "app": {"id": q.app.id, "name": q.app.name},
                "remember": q.remember, "from_machine": q.from_machine,
            }}),
        );
        let answer = rx.recv_timeout(self.timeout).unwrap_or(Answer::Unavailable);
        self.pending.lock().unwrap_or_else(PoisonError::into_inner).remove(&id);
        answer
    }
}

pub fn parse_answer(text: &str) -> Answer {
    match text {
        "allow_once" => Answer::AllowOnce,
        "allow_session" => Answer::AllowSession,
        "always" => Answer::AlwaysAllow,
        "deny" => Answer::Deny,
        "never" => Answer::Never,
        _ => Answer::Unavailable,
    }
}

pub fn answer_name(answer: Answer) -> &'static str {
    match answer {
        Answer::AllowOnce => "allow_once",
        Answer::AllowSession => "allow_session",
        Answer::AlwaysAllow => "always",
        Answer::Deny => "deny",
        Answer::Never => "never",
        Answer::Unavailable => "unavailable",
    }
}

/// The platform pieces the worker builds its engine from.
pub struct Platform {
    pub desktop: Arc<dyn Desktop>,
    pub cursor: Arc<dyn CursorSink>,
    pub takeover: Arc<dyn PersonActivity>,
    /// iPhone Use's iPhone Mirroring (a Mac's); None where there is none.
    pub iphone_mirroring: Option<Arc<dyn crate::iphone_mirroring::Backend>>,
    /// iPhone Use's Bluetooth keyboard and pointer (a Mac's); None where there is none.
    pub iphone_bluetooth: Option<Arc<dyn crate::iphone_bluetooth::Backend>>,
    /// iPhone Use's live screen of a wired iPhone (a Mac's); None where there is none.
    pub iphone_capture: Option<Arc<dyn crate::iphone_capture::Backend>>,
}

/// This machine's desktop, or why there is none. Debug and test builds
/// honor `CMUX_CU_FAKE_DESKTOP=1` (the in-memory desktop, for end-to-end
/// tests of the worker); release builds never do.
pub fn platform() -> Result<Platform, String> {
    #[cfg(debug_assertions)]
    if std::env::var_os("CMUX_CU_FAKE_DESKTOP").is_some_and(|v| v == "1") {
        return Ok(Platform {
            desktop: Arc::new(crate::desktop::fake::FakeDesktop::standard()),
            cursor: Arc::new(NoCursor),
            takeover: Arc::new(NoTakeover),
            iphone_mirroring: None,
            iphone_bluetooth: None,
            iphone_capture: None,
        });
    }
    #[cfg(feature = "desktop")]
    {
        let desktop = crate::platform::open()?;
        Ok(Platform {
            iphone_mirroring: crate::platform::iphone_mirroring(&desktop),
            iphone_bluetooth: crate::platform::iphone_bluetooth(),
            iphone_capture: crate::platform::iphone_capture(),
            desktop,
            cursor: crate::platform::cursor_overlay(),
            takeover: crate::platform::person_activity(),
        })
    }
    #[cfg(not(feature = "desktop"))]
    {
        Err("this build of cmux has no Computer Use desktop".into())
    }
}

struct Configure {
    config: PolicyConfig,
    socket: String,
    secret: Vec<u8>,
    state_dir: Option<PathBuf>,
    machine: String,
}

fn parse_configure(v: &Value) -> Result<Configure, String> {
    if v.get("type").and_then(Value::as_str) != Some("configure") {
        return Err("the first line must be configure".into());
    }
    let config = match v.get("config") {
        Some(c) if !c.is_null() => {
            serde_json::from_value(c.clone()).map_err(|e| format!("bad config: {e}"))?
        }
        _ => PolicyConfig::default(),
    };
    let socket = v
        .get("socket")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or("socket is required")?;
    let secret = v
        .get("secret")
        .and_then(Value::as_str)
        .and_then(wire::unhex)
        .filter(|s| s.len() >= 16)
        .ok_or("secret must be at least 16 bytes of hex")?;
    let state_dir =
        v.get("state_dir").and_then(Value::as_str).filter(|s| !s.is_empty()).map(PathBuf::from);
    let machine = v.get("machine").and_then(Value::as_str).unwrap_or_default().to_string();
    Ok(Configure { config, socket: socket.to_string(), secret, state_dir, machine })
}

fn prepare_state_dir(dir: &std::path::Path) -> Result<(), String> {
    #[cfg(unix)]
    {
        crate::server::private_dir(dir).map_err(|e| format!("{}: {e}", dir.display()))
    }
    #[cfg(not(unix))]
    {
        std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))
    }
}

/// Runs the worker on the given control channel with this machine's desktop.
pub fn run_stdio(input: impl BufRead + Send + 'static, output: impl Write + Send + 'static) -> i32 {
    run(input, output, platform, ASK_TIMEOUT)
}

/// [`run_stdio`] with the platform and the question timeout given. It hands
/// over to a replaced executable: this process's own, as it is now.
pub fn run(
    input: impl BufRead + Send + 'static,
    output: impl Write + Send + 'static,
    platform: impl FnOnce() -> Result<Platform, String>,
    ask_timeout: Duration,
) -> i32 {
    run_watching(input, output, platform, ask_timeout, std::env::current_exe().ok())
}

/// One line of the control loop's input.
enum Event {
    Line(String),
    /// stdin closed.
    Closed,
    /// The executable was replaced and the last admitted call ended.
    Replaced,
}

/// [`run`] watching `executable` (None: never hands over; tests give a scratch file).
pub fn run_watching(
    mut input: impl BufRead + Send + 'static,
    output: impl Write + Send + 'static,
    platform: impl FnOnce() -> Result<Platform, String>,
    ask_timeout: Duration,
    executable: Option<PathBuf>,
) -> i32 {
    // The file as it is at start, before anything else can swap it.
    let (events, inbox) = channel::<Event>();
    let swap = executable.map(|path| {
        let events = Mutex::new(events.clone());
        crate::replaced::Swap::new(path, move || {
            let _ = lock(&events).send(Event::Replaced);
        })
    });
    let out: Out = Arc::new(Mutex::new(Box::new(output)));
    let mut line = String::new();
    let configure = match input.read_line(&mut line) {
        Ok(n) if n > 0 => serde_json::from_str::<Value>(&line)
            .map_err(|e| format!("configure is not JSON: {e}"))
            .and_then(|v| parse_configure(&v)),
        _ => return EXIT_OK,
    };
    let configure = match configure {
        Ok(c) => c,
        Err(reason) => {
            emit(&out, &json!({"type": "error", "reason": reason}));
            return EXIT_BAD_CONFIGURE;
        }
    };
    // The Linux portal keeps its restore token next to the grants, so the
    // person approves screen access once; set before the desktop opens.
    #[cfg(all(target_os = "linux", feature = "desktop"))]
    if let Some(dir) = &configure.state_dir {
        crate::platform::linux::set_state_dir(dir.clone());
    }
    let platform = match platform() {
        Ok(p) => p,
        Err(reason) => {
            emit(&out, &json!({"type": "unavailable", "reason": reason}));
            return EXIT_UNAVAILABLE;
        }
    };
    if let Some(dir) = &configure.state_dir
        && let Err(reason) = prepare_state_dir(dir)
    {
        emit(&out, &json!({"type": "unavailable", "reason": reason}));
        return EXIT_UNAVAILABLE;
    }
    // Which agent sessions act, for the host's menu bar (activity.rs).
    let activity = {
        let out = Arc::clone(&out);
        Arc::new(crate::activity::ActivityReporter::new(Arc::new(move |line: &Value| {
            emit(&out, line);
        })))
    };
    let approver = Arc::new(StdioApprover {
        activity: Arc::clone(&activity),
        out: Arc::clone(&out),
        pending: Mutex::new(HashMap::new()),
        next: AtomicU64::new(1),
        timeout: ask_timeout,
    });
    // `computerUse.showCursor`: the overlay draws only while it is on (config lines change it).
    let show_cursor = Arc::new(crate::cursor_draw::ShowCursor::new(
        platform.cursor,
        configure.config.show_cursor,
    ));
    let previews = Arc::new(crate::preview_poll::PollingPreview::new());
    let mut parts = EngineParts::new(platform.desktop);
    parts.config = configure.config;
    parts.state_dir = configure.state_dir;
    parts.cursor = Arc::new(crate::activity::ActivityCursor {
        reporter: Arc::clone(&activity),
        inner: show_cursor.clone(),
    });
    parts.takeover = platform.takeover;
    parts.approver = approver.clone();
    parts.machine_name = configure.machine;
    parts.preview = previews.clone();
    parts.targets = Some({
        let activity = Arc::clone(&activity);
        Arc::new(
            move |ctx: &crate::engine::CallContext,
                  window: &crate::desktop::Window,
                  app: &crate::policy::TargetApp| {
                activity.note_target(
                    &ctx.session,
                    &ctx.label,
                    &window.id,
                    crate::activity::App {
                        id: app.id.clone(),
                        name: app.name.clone(),
                        pid: Some(window.pid),
                    },
                );
            },
        )
    });
    let engine = Arc::new(Engine::new(parts));
    {
        let frames: Arc<dyn crate::preview_poll::FrameSource> = engine.clone();
        previews.attach(engine.preview(), Arc::downgrade(&frames));
    }
    let mirroring = Mirroring::start(platform.iphone_mirroring, Arc::clone(&out));
    let bluetooth = bluetooth_queue(platform.iphone_bluetooth, Arc::clone(&out));
    let capture = platform.iphone_capture.map(crate::iphone_capture::Hub::new);
    let controls = Controls {
        activity,
        show_cursor: Arc::clone(&show_cursor),
        mirroring,
        bluetooth,
        capture: capture.clone(),
        out: Arc::clone(&out),
    };
    let served = match &swap {
        Some(swap) => crate::server::serve_replaceable(
            Arc::clone(&engine),
            &configure.socket,
            &configure.secret,
            Arc::clone(swap),
        ),
        None => crate::server::serve(Arc::clone(&engine), &configure.socket, &configure.secret),
    };
    let server = match served {
        Ok(server) => server,
        Err(error) => {
            emit(
                &out,
                &json!({"type": "unavailable", "reason": format!("cannot serve {}: {error}", configure.socket)}),
            );
            return EXIT_UNAVAILABLE;
        }
    };
    // stdin on its own thread, so a replaced executable can end the loop too.
    if let Err(error) = read_control(input, events) {
        emit(
            &out,
            &json!({"type": "unavailable", "reason": format!("cannot read stdin: {error}")}),
        );
        server.stop();
        return EXIT_UNAVAILABLE;
    }
    emit(
        &out,
        &json!({"type": "ready", "pid": std::process::id(), "socket": configure.socket, "controls": CONTROLS}),
    );
    let replaced = loop {
        match inbox.recv() {
            Ok(Event::Line(line)) => {
                let Ok(message) = serde_json::from_str::<Value>(&line) else { continue };
                control(&engine, &approver, &controls, &out, &message);
            }
            Ok(Event::Replaced) => break true,
            Ok(Event::Closed) | Err(_) => break false,
        }
    };
    approver.close();
    server.stop();
    if let Some(capture) = &capture {
        capture.close();
    }
    if replaced {
        emit(&out, &json!({"type": "replaced"}));
    }
    EXIT_OK
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Forwards the control lines after `configure` to the loop, then [`Event::Closed`].
fn read_control(
    mut input: impl BufRead + Send + 'static,
    events: Sender<Event>,
) -> std::io::Result<()> {
    std::thread::Builder::new().name("cmux-cu-control".into()).spawn(move || {
        loop {
            let mut line = String::new();
            match input.read_line(&mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
            if events.send(Event::Line(line)).is_err() {
                return;
            }
        }
        let _ = events.send(Event::Closed);
    })?;
    Ok(())
}

/// What the control lines reach besides the engine.
struct Controls {
    activity: Arc<crate::activity::ActivityReporter>,
    show_cursor: Arc<crate::cursor_draw::ShowCursor>,
    mirroring: Mirroring,
    bluetooth: crate::iphone_bluetooth::Queue,
    /// The live screens of wired iPhones (`capture` ops of `iphone-bluetooth`); None off a Mac.
    capture: Option<crate::iphone_capture::Hub>,
    out: Out,
}

/// A `capture` or `capture_watch` request: answered by the capture hub on its own thread, so a
/// still waiting for a first frame never holds the Bluetooth queue or this loop.
fn submit_capture(controls: &Controls, id: Option<u64>, request: Value) {
    let out = Arc::clone(&controls.out);
    let answer = move |answer: Result<Value, crate::iphone_capture::Failure>| {
        let Some(id) = id else { return };
        let kind = crate::iphone_bluetooth::CONTROL_TYPE;
        let line = match answer {
            Ok(result) => json!({"type": kind, "id": id, "result": result}),
            Err(failure) => json!({"type": kind, "id": id, "error": failure.to_json()}),
        };
        emit(&out, &line);
    };
    match &controls.capture {
        Some(hub) => hub.submit(request, answer),
        None => answer(Err(crate::iphone_capture::Failure::Unavailable)),
    }
}

/// iPhone Use's Bluetooth requests (crate::iphone_bluetooth), answered on `out`.
fn bluetooth_queue(
    backend: Option<Arc<dyn crate::iphone_bluetooth::Backend>>,
    out: Out,
) -> crate::iphone_bluetooth::Queue {
    crate::iphone_bluetooth::Queue::start(
        backend,
        Arc::new(move |id, answer| {
            if let Some(line) = crate::iphone_bluetooth::reply_line(id, answer) {
                emit(&out, &line);
            }
        }),
    )
}

/// iPhone Use's iPhone Mirroring requests, one at a time on their own thread, so a long press
/// or a capture never holds the control loop (a person's Stop must get through).
struct Mirroring {
    queue: Option<Sender<(Option<u64>, Value)>>,
    out: Out,
}

impl Mirroring {
    fn start(backend: Option<Arc<dyn crate::iphone_mirroring::Backend>>, out: Out) -> Mirroring {
        let queue = backend.and_then(|backend| {
            let (queue, requests) = channel::<(Option<u64>, Value)>();
            let answers = Arc::clone(&out);
            std::thread::Builder::new()
                .name("cmux-cu-iphone-mirroring".into())
                .spawn(move || {
                    for (id, request) in requests {
                        let answer = crate::iphone_mirroring::handle(backend.as_ref(), &request);
                        mirroring_reply(&answers, id, answer);
                    }
                })
                .ok()
                .map(|_| queue)
        });
        Mirroring { queue, out }
    }

    fn submit(&self, id: Option<u64>, request: Value) {
        let refused = match &self.queue {
            Some(queue) => {
                queue.send((id, request)).err().map(|_| "the iPhone Mirroring queue stopped")
            }
            None => Some("iPhone Mirroring is not on this machine"),
        };
        if let Some(why) = refused {
            mirroring_reply(
                &self.out,
                id,
                Err(crate::iphone_mirroring::Failure::Failed(why.into())),
            );
        }
    }
}

/// The answer to an `iphone-mirroring` control line that carries an `id`.
fn mirroring_reply(
    out: &Out,
    id: Option<u64>,
    answer: Result<Value, crate::iphone_mirroring::Failure>,
) {
    let Some(id) = id else { return };
    let kind = crate::iphone_mirroring::CONTROL_TYPE;
    let line = match answer {
        Ok(result) => json!({"type": kind, "id": id, "result": result}),
        Err(failure) => json!({"type": kind, "id": id, "error": failure.to_json()}),
    };
    emit(out, &line);
}

/// The request lines (`type`) this worker answers, sent on its `ready` line so the daemon
/// never waits on a line an older worker would drop (an older worker's `ready` has no list).
pub const CONTROLS: [&str; 6] = [
    "approvals",
    "session",
    "cursor/spotlight",
    "window/raise",
    crate::iphone_mirroring::CONTROL_TYPE,
    crate::iphone_bluetooth::CONTROL_TYPE,
];

/// How long Show Cursor keeps the cursor up where the agent's was.
pub const SPOTLIGHT: Duration = Duration::from_secs(4);

/// The answer to a control line that carries an `id`.
fn reply(out: &Out, id: Option<u64>, answer: Result<Value, (&str, String)>) {
    let Some(id) = id else { return };
    let line = match answer {
        Ok(result) => json!({"type": "session", "id": id, "result": result}),
        Err((code, message)) => {
            json!({"type": "session", "id": id, "error": {"code": code, "message": message}})
        }
    };
    emit(out, &line);
}

/// Show Cursor: the agent's cursor shows where it was last, for
/// [`SPOTLIGHT`], under its own key so the session's own cursor (and its
/// preview) is untouched. Nothing while `computerUse.showCursor` is off.
fn spotlight(controls: &Controls, session: &str) -> bool {
    let Some((at, label)) = controls.activity.point_of(session) else { return false };
    if !controls.show_cursor.on() {
        return false;
    }
    let key = format!("spotlight:{session}");
    controls.show_cursor.set_target_window(&key, None);
    controls.show_cursor.show(crate::cursor::CursorEvent::Move { session: key.clone(), label, at });
    let show_cursor = Arc::clone(&controls.show_cursor);
    let _ = std::thread::Builder::new().name("cmux-cu-spotlight".into()).spawn(move || {
        std::thread::sleep(SPOTLIGHT);
        show_cursor.show(crate::cursor::CursorEvent::Hide { session: key });
    });
    true
}

fn control(
    engine: &Engine,
    approver: &StdioApprover,
    controls: &Controls,
    out: &Out,
    message: &Value,
) {
    let id = message.get("id").and_then(Value::as_u64);
    match message.get("type").and_then(Value::as_str).unwrap_or_default() {
        "config" => {
            if let Some(Ok(config)) =
                message.get("config").map(|c| serde_json::from_value::<PolicyConfig>(c.clone()))
            {
                controls.show_cursor.set(config.show_cursor);
                engine.set_config(config);
            }
        }
        "approvals" => {
            let app = message.get("app_id").and_then(Value::as_str).unwrap_or_default();
            let sessions = engine.sessions();
            match message.get("action").and_then(Value::as_str).unwrap_or_default() {
                "forget" if !app.is_empty() => sessions.update_saved(|s| s.forget(app)),
                "always" if !app.is_empty() => sessions.update_saved(|s| s.set_always(app)),
                "never" if !app.is_empty() => sessions.update_saved(|s| s.set_never(app)),
                "revoke_sessions" => {
                    engine.revoke_sessions();
                    controls.activity.clear();
                }
                "list" => emit(
                    out,
                    &json!({"type": "approvals", "id": message.get("id"), "saved": sessions.saved()}),
                ),
                _ => {}
            }
        }
        // The person's Stop or Resume of one agent session (the cmux menu bar).
        "session" => {
            let session = message.get("session").and_then(Value::as_str).unwrap_or_default();
            let label = message.get("label").and_then(Value::as_str).unwrap_or_default();
            if session.is_empty() {
                return reply(out, id, Err(("bad_request", "no session".into())));
            }
            match message.get("action").and_then(Value::as_str).unwrap_or_default() {
                "stop" => {
                    // Before the stop, so its Stopped cursor event is no action.
                    controls.activity.note_stopped(session, true);
                    let changed = engine.stop_session(session, label);
                    reply(
                        out,
                        id,
                        Ok(json!({"session": session, "stopped": true, "changed": changed})),
                    );
                }
                "resume" => {
                    let changed = engine.resume_session(session);
                    controls.activity.note_stopped(session, false);
                    reply(
                        out,
                        id,
                        Ok(json!({"session": session, "stopped": false, "changed": changed})),
                    );
                }
                other => reply(
                    out,
                    id,
                    Err(("bad_request", format!("unknown session action {other:?}"))),
                ),
            }
        }
        // The person's Show Cursor (the cmux menu bar).
        "cursor/spotlight" => {
            let session = message.get("session").and_then(Value::as_str).unwrap_or_default();
            reply(out, id, Ok(json!({"shown": spotlight(controls, session)})));
        }
        // The person's Show Window: the window the agent worked in last,
        // raised within its app; the cmux app brings the app forward.
        "window/raise" => {
            let session = message.get("session").and_then(Value::as_str).unwrap_or_default();
            let Some((window, _)) = controls.activity.window_of(session) else {
                return reply(
                    out,
                    id,
                    Err(("no_window", "this agent has not worked in a window yet".into())),
                );
            };
            match engine.raise_window(&window) {
                Ok(pid) => {
                    reply(out, id, Ok(json!({"raised": true, "pid": pid, "window": window})));
                }
                Err(error) => reply(
                    out,
                    id,
                    Err(("no_window", format!("the agent's window could not be raised: {error}"))),
                ),
            }
        }
        // iPhone Use's mirroring driver (crate::iphone_mirroring), off this loop.
        // iPhone Use's Bluetooth keyboard and pointer (crate::iphone_bluetooth), off this loop.
        "iphone-bluetooth" => {
            let request = message.get("request").cloned().unwrap_or(Value::Null);
            if crate::iphone_capture::is_capture_op(&request) {
                return submit_capture(controls, id, request);
            }
            controls.bluetooth.submit(id, request);
        }
        "iphone-mirroring" => {
            let request = message.get("request").cloned().unwrap_or(Value::Null);
            controls.mirroring.submit(id, request);
        }
        "answer" => {
            if let Some(id) = message.get("id").and_then(Value::as_u64) {
                let answer = message
                    .get("answer")
                    .and_then(Value::as_str)
                    .map_or(Answer::Unavailable, parse_answer);
                approver.answer(id, answer);
            }
        }
        _ => {}
    }
}

#[cfg(all(test, unix))]
#[path = "worker_tests.rs"]
mod tests;
