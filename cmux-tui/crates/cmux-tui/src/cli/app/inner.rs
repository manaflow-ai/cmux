//! `cmux app inner` (alias `cmux app cmuxception`): an agent runs its own cmux
//! NEXT DEV app inside its lane and drives it, instead of waiting on a display
//! worker. Leo (2026-12-15): "can you also help see about improving your own dev
//! loops? say... if we had cmuxception or something... or guaranteed warm
//! slots... or something... idk... how could you speed up making code and
//! reading code itself! and codifying it!"
//!
//! Nothing here is a new mechanism; it is the one command that puts the
//! existing ones together for one agent's instance:
//! - launch: `open -n -g` with the isolated HOME, socket and no-activation
//!   environment `scripts/measure/launch-ready.swift` uses for its guest mode
//!   (`CMUX_NEXT_NO_ACTIVATE=1`: the app never takes focus, windows open behind);
//! - web: the checkout's Vite server (`scripts/cmux-next/dev-live-web.sh`), loaded
//!   through `CMUX_NEXT_PAGES_DEV_URL` / `CMUX_NEXT_AGENT_PANE_DEV_URL` (React Fast
//!   Refresh, about 1 s a save);
//! - Swift: the tagged Debug build is a live code build; `inner swift FILE...`
//!   is `scripts/live-code/live-mode.py patch` against this instance;
//! - control: `cmux computer-use` (`call`, `screenshot`) on the instance's window,
//!   under its own Computer Use session `cmuxception-<tag>`, so the engine's
//!   per-window leases (cmux-computer-use `leases.rs`) hold it: no second lock;
//! - perf: `cmux app perf` / `app hangs` on the instance's own socket.
//!
//! Previews inside chat are cmuxterm-hq RFD 0307 ("CMuxception"); this is the
//! agent dev loop, not that.

use std::path::{Path, PathBuf};
use std::process::{Command as Process, Stdio};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::super::GlobalArgs;
use super::UsageError;

const USAGE: &str = "usage: cmux app inner <start|status|stop|env|shot|ax|click|type|key|wait|swift|perf|hangs> [--tag T] ...
  start --app APP [--tag T] [--tree DIR] [--no-web]   launch APP offscreen with its own HOME and socket; prints JSON
  status | env | stop                                  the instance's state, its env for `cmux --app-socket`, quit it
  shot --out FILE.png                                  a PNG of the instance's window (cmux computer-use screenshot)
  ax                                                   the window's accessibility tree (the app's debug.ax_tree, else computer-use get_ui_tree)
  click (--element ID | --x X --y Y)                   click in the window, in the background
  type TEXT | key COMBO                                type text / press a key in the window
  wait --text S [--timeout SECONDS]                    poll the AX tree until S shows; prints the ms it took
  wait --changed [--timeout SECONDS]                   poll the window's pixels until they change (no AX needed)
  swift FILE... [--log XCODEBUILD_LOG]                 patch edited Swift into the running app (live code)
  perf | hangs                                         the app's perf counters (debug.perf) / `app hangs`, on its socket
The tag defaults to $CMUX_TAG, else `cmuxception`. State: $CMUXCEPTION_ROOT or ~/Library/Caches/cmuxception/<tag>.";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Verb {
    Start { app: PathBuf, tree: PathBuf, web: bool },
    Status,
    Env,
    Stop,
    Shot { out: PathBuf },
    Ax,
    ClickElement(String),
    ClickAt(i64, i64),
    Type(String),
    Key(String),
    Wait { text: String, timeout: Duration },
    WaitChanged { timeout: Duration },
    Swift { files: Vec<String>, log: Option<PathBuf> },
    Perf,
    Hangs,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Command {
    pub(super) tag: String,
    pub(super) verb: Verb,
}

/// The folder, socket and window name of one tag's instance.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Instance {
    pub(super) tag: String,
    pub(super) root: PathBuf,
}

impl Instance {
    pub(super) fn new(tag: &str, root_base: &Path) -> Self {
        Self { tag: tag.to_owned(), root: root_base.join(tag) }
    }
    pub(super) fn home(&self) -> PathBuf {
        self.root.join("home")
    }
    /// Short on purpose: a unix socket path is at most 104 bytes on macOS.
    pub(super) fn socket(&self) -> PathBuf {
        self.root.join("app.sock")
    }
    pub(super) fn state_file(&self) -> PathBuf {
        self.root.join("state.json")
    }
    /// The live code folder the instance watches (CMUX_LIVE_CODE_DIR): `inner swift` writes patches here.
    pub(super) fn live_code(&self) -> PathBuf {
        self.root.join("live-code")
    }
    /// Where the instance may listen, in order: the asked-for socket, then each socket under
    /// its HOME's state folder (an app that strips CMUX_NEXT_SOCKET_PATH, see
    /// [`OTHER_CMUX_MARKERS`], takes `cmux-debug-<tag>.sock` there; the HOME is the instance's
    /// own, so any socket there is its).
    pub(super) fn socket_candidates(&self) -> Vec<PathBuf> {
        let mut found: Vec<PathBuf> = std::fs::read_dir(self.home().join(".local/state/cmux-next"))
            .map(|dir| {
                dir.filter_map(Result::ok)
                    .map(|e| e.path())
                    .filter(|p| p.extension().is_some_and(|x| x == "sock"))
                    .collect()
            })
            .unwrap_or_default();
        found.sort();
        let mut all = vec![self.socket()];
        all.extend(found);
        all
    }
    /// The Computer Use session: one lease holder per instance.
    pub(super) fn cu_session(&self) -> String {
        format!("cmuxception-{}", self.tag)
    }
    /// What Computer Use matches the window by (app name; reload.sh names a
    /// tagged app `cmux DEV <tag>`), unless state.json recorded the app's own.
    pub(super) fn default_window(&self) -> String {
        format!("cmux DEV {}", self.tag)
    }

    /// The launch environment: isolated HOME (launch-ready.swift guest mode),
    /// the instance's socket, no activation, and the web dev server when there is one.
    pub(super) fn launch_env(&self, web_url: Option<&str>) -> Vec<(String, String)> {
        let home = self.home().display().to_string();
        let tmp = self.root.join("tmp").display().to_string() + "/";
        let mut env = vec![
            ("HOME".to_owned(), home.clone()),
            ("CFFIXED_USER_HOME".to_owned(), home),
            ("TMPDIR".to_owned(), tmp),
            ("CMUX_NEXT_SOCKET_PATH".to_owned(), self.socket().display().to_string()),
            ("CMUX_NEXT_SOCKET_MODE".to_owned(), "allowAll".to_owned()),
            ("CMUX_NEXT_NO_ACTIVATE".to_owned(), "1".to_owned()),
            ("CMUX_LIVE_CODE_DIR".to_owned(), self.live_code().display().to_string()),
        ];
        if let Some(url) = web_url {
            env.push(("CMUX_NEXT_PAGES_DEV_URL".to_owned(), url.to_owned()));
            env.push(("CMUX_NEXT_AGENT_PANE_DEV_URL".to_owned(), url.to_owned()));
        }
        env.retain(|(key, _)| !OTHER_CMUX_MARKERS.contains(&key.as_str()));
        env
    }

    /// `open -n -g`: a new instance, never brought to the front.
    pub(super) fn open_args(&self, app: &Path, web_url: Option<&str>) -> Vec<String> {
        let mut args = vec!["-n".to_owned(), "-g".to_owned()];
        for (key, value) in self.launch_env(web_url) {
            args.push("--env".to_owned());
            args.push(format!("{key}={value}"));
        }
        args.push("-a".to_owned());
        args.push(app.display().to_string());
        args
    }
}

/// The build's own tag from its bundle name (`cmux DEV warm-a.app` -> `warm-a`): reload.sh
/// keys its xcodebuild log by it.
pub(super) fn app_tag(app: &Path) -> Option<String> {
    let stem = app.file_stem()?.to_string_lossy().into_owned();
    stem.strip_prefix("cmux DEV ").map(str::to_owned).filter(|t| !t.is_empty())
}

fn default_root() -> PathBuf {
    if let Some(root) = std::env::var_os("CMUXCEPTION_ROOT") {
        return PathBuf::from(root);
    }
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/tmp"));
    home.join("Library/Caches/cmuxception")
}

fn take_value(words: &[String], index: &mut usize, flag: &str) -> Result<String, UsageError> {
    *index += 1;
    words
        .get(*index)
        .cloned()
        .ok_or_else(|| UsageError::new(format!("{flag} needs a value\n{USAGE}")))
}

/// `rest` is the words after `inner` (or `cmuxception`).
pub(super) fn parse(rest: &[String], env_tag: Option<&str>) -> Result<Command, UsageError> {
    let usage = || UsageError::new(USAGE.to_owned());
    let (verb, words) = rest.split_first().ok_or_else(usage)?;
    let mut tag = env_tag.filter(|t| !t.is_empty()).unwrap_or("cmuxception").to_owned();
    let (mut app, mut tree, mut out, mut element, mut text) = (None, None, None, None, None);
    let (mut x, mut y, mut timeout, mut web) = (None, None, Duration::from_secs(10), true);
    let (mut changed, mut log) = (false, None);
    let mut positional = Vec::new();
    let mut i = 0;
    while i < words.len() {
        let word = words[i].as_str();
        match word {
            "--tag" => tag = take_value(words, &mut i, word)?,
            "--app" => app = Some(PathBuf::from(take_value(words, &mut i, word)?)),
            "--tree" => tree = Some(PathBuf::from(take_value(words, &mut i, word)?)),
            "--out" => out = Some(PathBuf::from(take_value(words, &mut i, word)?)),
            "--element" => element = Some(take_value(words, &mut i, word)?),
            "--text" => text = Some(take_value(words, &mut i, word)?),
            "--x" | "--y" => {
                let value = take_value(words, &mut i, word)?;
                let n = value.parse::<i64>().map_err(|_| {
                    UsageError::new(format!("{word} takes a whole number, not {value:?}"))
                })?;
                if word == "--x" { x = Some(n) } else { y = Some(n) }
            }
            "--timeout" => {
                let value = take_value(words, &mut i, word)?;
                let s = value.parse::<f64>().ok().filter(|s| *s > 0.0 && *s <= 600.0).ok_or_else(
                    || UsageError::new(format!("--timeout takes seconds (0-600], not {value:?}")),
                )?;
                timeout = Duration::from_secs_f64(s);
            }
            "--no-web" => web = false,
            "--changed" => changed = true,
            "--log" => log = Some(PathBuf::from(take_value(words, &mut i, word)?)),
            "-h" | "--help" => return Err(usage()),
            _ if word.starts_with("--") => {
                return Err(UsageError::new(format!("unknown flag {word}\n{USAGE}")));
            }
            _ => positional.push(word.to_owned()),
        }
        i += 1;
    }
    if tag.is_empty() || !tag.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_') {
        return Err(UsageError::new(format!("--tag takes letters, digits, - and _, not {tag:?}")));
    }
    let one = |what: &str| -> Result<String, UsageError> {
        match positional.as_slice() {
            [only] => Ok(only.clone()),
            _ => Err(UsageError::new(format!("{verb} takes one {what}\n{USAGE}"))),
        }
    };
    let none = |verb: Verb| -> Result<Verb, UsageError> {
        if positional.is_empty() { Ok(verb) } else { Err(usage()) }
    };
    let verb = match verb.as_str() {
        "start" => {
            let app =
                app.ok_or_else(|| UsageError::new(format!("start needs --app APP\n{USAGE}")))?;
            let tree = tree.unwrap_or_else(|| PathBuf::from("."));
            none(Verb::Start { app, tree, web })?
        }
        "status" => none(Verb::Status)?,
        "env" => none(Verb::Env)?,
        "stop" => none(Verb::Stop)?,
        "shot" | "screenshot" => none(Verb::Shot {
            out: out.ok_or_else(|| UsageError::new("shot needs --out FILE.png"))?,
        })?,
        "ax" => none(Verb::Ax)?,
        "click" => match (element, x, y) {
            (Some(id), None, None) => none(Verb::ClickElement(id))?,
            (None, Some(x), Some(y)) => none(Verb::ClickAt(x, y))?,
            _ => {
                return Err(UsageError::new(format!(
                    "click takes --element ID or --x X --y Y\n{USAGE}"
                )));
            }
        },
        "type" => Verb::Type(one("TEXT")?),
        "key" => Verb::Key(one("COMBO")?),
        "wait" if changed && text.is_none() => none(Verb::WaitChanged { timeout })?,
        "wait" => none(Verb::Wait {
            text: text.ok_or_else(|| UsageError::new("wait needs --text S or --changed"))?,
            timeout,
        })?,
        "swift" if !positional.is_empty() => Verb::Swift { files: positional.clone(), log },
        "perf" => none(Verb::Perf)?,
        "hangs" => none(Verb::Hangs)?,
        _ => return Err(usage()),
    };
    Ok(Command { tag, verb })
}

/// How long an acting call waits for a window another driver holds (cmux#84445 `wait_ms`),
/// instead of failing with `window_leased` and retrying.
pub(super) const LEASE_WAIT_MS: u64 = 30_000;

/// The Computer Use call for a control verb: (tool, args). The first acting call on the
/// window claims its lease for this instance's session.
pub(super) fn cu_call(window: &str, verb: &Verb) -> Option<(&'static str, Value)> {
    let (tool, mut args) = cu_call_bare(window, verb)?;
    if tool != "get_ui_tree" {
        args["wait_ms"] = json!(LEASE_WAIT_MS);
    }
    Some((tool, args))
}

fn cu_call_bare(window: &str, verb: &Verb) -> Option<(&'static str, Value)> {
    Some(match verb {
        Verb::Ax => ("get_ui_tree", json!({ "window_id": window })),
        Verb::ClickElement(id) => {
            ("click", json!({ "window_id": window, "element_id": id, "observe": false }))
        }
        Verb::ClickAt(x, y) => {
            ("click", json!({ "window_id": window, "x": x, "y": y, "observe": false }))
        }
        Verb::Type(text) => {
            ("type_text", json!({ "window_id": window, "text": text, "observe": false }))
        }
        Verb::Key(combo) => {
            ("press_key", json!({ "window_id": window, "keys": combo, "observe": false }))
        }
        _ => return None,
    })
}

/// Whether an AX tree (the `get_ui_tree` JSON) shows `text` anywhere.
pub(super) fn tree_shows(tree: &Value, text: &str) -> bool {
    match tree {
        Value::String(s) => s.contains(text),
        Value::Array(items) => items.iter().any(|v| tree_shows(v, text)),
        Value::Object(map) => map.values().any(|v| tree_shows(v, text)),
        _ => false,
    }
}

/// The variables the app reads as "another cmux started me" when they differ from its own bundle
/// (`LaunchIdentity.otherCmuxMarkers`). One of them in the launch makes the app unset every other
/// `CMUX*` it was given, CMUX_LIVE_CODE_DIR and CMUX_NEXT_SOCKET_PATH included: an instance launched
/// with `CMUX_TAG=<instance tag>` watched no live code folder and listened on its bundle tag's socket.
/// The instance's tag is this CLI's bookkeeping, never the app's.
pub(super) const OTHER_CMUX_MARKERS: [&str; 4] =
    ["CMUX_SOCKET_PATH", "CMUX_BUNDLE_ID", "CMUX_TAG", "MUX_AGENT_TOKEN_FILE"];

fn self_exe() -> PathBuf {
    std::env::current_exe().unwrap_or_else(|_| PathBuf::from("cmux"))
}

fn read_state(instance: &Instance) -> Option<Value> {
    serde_json::from_slice(&std::fs::read(instance.state_file()).ok()?).ok()
}

fn window_of(instance: &Instance) -> String {
    read_state(instance)
        .and_then(|s| s.get("window").and_then(Value::as_str).map(str::to_owned))
        .unwrap_or_else(|| instance.default_window())
}

/// This binary's `computer-use` under the instance's own session.
fn cu(instance: &Instance, args: &[&str]) -> std::io::Result<std::process::Output> {
    Process::new(self_exe())
        .arg("computer-use")
        .args(args)
        // One key per driver (instance), baked in so agents never set it by hand: two drivers
        // sharing a key would be one agent to the lease table and not exclude each other.
        .env("CMUX_COMPUTER_USE_SESSION", instance.cu_session())
        .env("ACPMUX_COMPUTER_USE_SESSION", instance.cu_session())
        .stdin(Stdio::null())
        .output()
}

/// The socket the instance answered on at start (state.json), else the asked-for one.
fn live_socket(instance: &Instance) -> PathBuf {
    read_state(instance)
        .and_then(|s| s.get("socket").and_then(Value::as_str).map(PathBuf::from))
        .unwrap_or_else(|| instance.socket())
}

/// One call to the instance's own control socket, JSON out. No Computer Use and no privacy
/// grant: the app draws its own window into the PNG and posts input to its own event queue,
/// so these work offscreen on any fleet Mac.
fn app_call(instance: &Instance, method: &str, params: &Value) -> Option<Value> {
    let out = Process::new(self_exe())
        .arg("--app-socket")
        .arg(live_socket(instance))
        .args(["--json", "app", "call", method, &params.to_string()])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|o| o.status.success())?;
    serde_json::from_slice(&out.stdout).ok()
}

/// The main window as the app composites it (webviews included): its PNG path.
fn window_png(instance: &Instance) -> Option<PathBuf> {
    let reply = app_call(instance, "debug.window_snapshot", &json!({ "kind": "main" }))?;
    reply.get("path").and_then(Value::as_str).map(PathBuf::from)
}

fn digest(path: &Path) -> Option<u64> {
    use std::hash::{Hash as _, Hasher as _};
    let bytes = std::fs::read(path).ok()?;
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    bytes.hash(&mut hasher);
    Some(hasher.finish())
}

/// This binary against the instance's socket.
fn on_socket(instance: &Instance, args: &[&str]) -> i32 {
    let socket = live_socket(instance).display().to_string();
    Process::new(self_exe())
        .arg("--app-socket")
        .arg(&socket)
        .args(args)
        .status()
        .ok()
        .and_then(|s| s.code())
        .unwrap_or(1)
}

fn emit(value: &Value) {
    println!("{value}");
}

fn fail(message: &str) -> i32 {
    eprintln!("cmux app inner: {message}");
    1
}

pub(super) fn run(_global: &GlobalArgs, command: &Command) -> i32 {
    let instance = Instance::new(&command.tag, &default_root());
    match &command.verb {
        Verb::Start { app, tree, web } => start(&instance, app, tree, *web),
        Verb::Status => {
            let alive = Process::new(self_exe())
                .arg("--app-socket")
                .arg(live_socket(&instance))
                .args(["app", "ping"])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success());
            let mut state = read_state(&instance).unwrap_or_else(|| json!({}));
            if let Value::Object(map) = &mut state {
                map.insert("tag".into(), json!(instance.tag));
                map.insert("alive".into(), json!(alive));
            }
            emit(&state);
            if alive { 0 } else { 1 }
        }
        Verb::Env => {
            println!("export CMUX_SOCKET_PATH={}", live_socket(&instance).display());
            println!("export CMUX_COMPUTER_USE_SESSION={}", instance.cu_session());
            println!("export CMUX_TAG={}", instance.tag);
            0
        }
        Verb::Stop => {
            let pid = read_state(&instance).and_then(|s| s.get("pid").and_then(Value::as_i64));
            let Some(pid) = pid else { return fail("no running instance recorded (state.json)") };
            let killed =
                Process::new("/bin/kill").arg(pid.to_string()).status().is_ok_and(|s| s.success());
            let _ = std::fs::remove_file(instance.state_file());
            emit(&json!({ "tag": instance.tag, "stopped": killed, "pid": pid }));
            0
        }
        Verb::Shot { out } => {
            let window = window_of(&instance);
            let out_s = out.display().to_string();
            if let Some(png) = window_png(&instance) {
                if std::fs::copy(&png, out).is_ok() {
                    emit(&json!({ "out": out_s, "via": "debug.window_snapshot" }));
                    return 0;
                }
            }
            match cu(&instance, &["screenshot", "--out", &out_s, "--window", &window]) {
                Ok(o) if o.status.success() => {
                    emit(&json!({ "out": out_s, "window": window }));
                    0
                }
                Ok(o) => fail(&String::from_utf8_lossy(&o.stderr)),
                Err(e) => fail(&e.to_string()),
            }
        }
        Verb::Wait { text, timeout } => wait_for(&instance, text, *timeout),
        Verb::WaitChanged { timeout } => wait_changed(&instance, *timeout),
        Verb::Swift { files, log } => swift(&instance, files, log.as_deref()),
        Verb::Perf => match app_call(&instance, "debug.perf", &json!({})) {
            Some(perf) => {
                emit(&perf);
                0
            }
            None => on_socket(&instance, &["app", "perf", "doctor"]),
        },
        Verb::Hangs => on_socket(&instance, &["app", "hangs"]),
        Verb::Ax
            if app_call(&instance, "debug.ax_tree", &json!({}))
                .map(|tree| emit(&tree))
                .is_some() =>
        {
            0
        }
        Verb::ClickAt(x, y)
            if app_call(
                &instance,
                "debug.mouse",
                &json!({ "x": x, "y": y, "action": "click" }),
            )
            .is_some() =>
        {
            emit(&json!({ "clicked": [x, y], "via": "debug.mouse" }));
            0
        }
        verb => {
            let window = window_of(&instance);
            let Some((tool, args)) = cu_call(&window, verb) else { return fail("unhandled verb") };
            let args = args.to_string();
            match cu(&instance, &["call", tool, "--args", &args]) {
                Ok(o) => {
                    print!("{}", String::from_utf8_lossy(&o.stdout));
                    eprint!("{}", String::from_utf8_lossy(&o.stderr));
                    o.status.code().unwrap_or(1)
                }
                Err(e) => fail(&e.to_string()),
            }
        }
    }
}

fn start(instance: &Instance, app: &Path, tree: &Path, web: bool) -> i32 {
    let started = Instant::now();
    for dir in [instance.home(), instance.root.join("tmp"), instance.live_code()] {
        if let Err(e) = std::fs::create_dir_all(&dir) {
            return fail(&format!("{}: {e}", dir.display()));
        }
    }
    let _ = std::fs::remove_file(instance.socket());
    let web_url = if web {
        let script = tree.join("scripts/cmux-next/dev-live-web.sh");
        Process::new("bash")
            .arg(&script)
            .args(["start", "--tree"])
            .arg(tree)
            .stderr(Stdio::inherit())
            .output()
            .ok()
            .filter(|o| o.status.success())
            .and_then(|o| String::from_utf8(o.stdout).ok())
            .and_then(|s| s.lines().rev().find(|l| l.starts_with("http")).map(str::to_owned))
    } else {
        None
    };
    let opened =
        Process::new("/usr/bin/open").args(instance.open_args(app, web_url.as_deref())).status();
    if !opened.is_ok_and(|s| s.success()) {
        return fail(&format!("open {} failed", app.display()));
    }
    // Ready = the instance answers on its own socket.
    let deadline = Instant::now() + Duration::from_secs(60);
    let mut identify = Value::Null;
    let mut socket = instance.socket();
    'ready: while Instant::now() < deadline {
        for candidate in instance.socket_candidates() {
            let out = Process::new(self_exe())
                .arg("--app-socket")
                .arg(&candidate)
                .args(["--json", "app", "identify"])
                .stderr(Stdio::null())
                .output();
            if let Some(o) = out.ok().filter(|o| o.status.success()) {
                identify = serde_json::from_slice(&o.stdout)
                    .unwrap_or_else(|_| json!({ "answered": true }));
                socket = candidate;
                break 'ready;
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if identify.is_null() {
        return fail(&format!(
            "{} did not answer on {} in 60 s",
            app.display(),
            instance.socket().display()
        ));
    }
    let pid = identify.get("pid").and_then(Value::as_i64).or_else(|| pid_on_socket(&socket));
    let app_name = app.file_stem().map(|s| s.to_string_lossy().into_owned());
    let state = json!({
        "tag": instance.tag,
        "app": app.display().to_string(),
        "pid": pid,
        "home": instance.home().display().to_string(),
        "socket": socket.display().to_string(),
        "tree": tree.canonicalize().unwrap_or_else(|_| tree.to_path_buf()).display().to_string(),
        "app_tag": app_tag(app),
        "live_code": instance.live_code().display().to_string(),
        "window": app_name.unwrap_or_else(|| instance.default_window()),
        "cu_session": instance.cu_session(),
        "web_url": web_url,
        "ready_ms": started.elapsed().as_millis() as u64,
    });
    let _ = std::fs::write(instance.state_file(), state.to_string());
    emit(&state);
    0
}

/// The pid listening on the instance's socket (lsof), for `stop`.
fn pid_on_socket(socket: &Path) -> Option<i64> {
    let out = Process::new("/usr/sbin/lsof").args(["-t"]).arg(socket).output().ok()?;
    String::from_utf8(out.stdout).ok()?.lines().next()?.trim().parse().ok()
}

/// Polls the composited window until its pixels differ from the first look: the time from an
/// edit (or a click) to the change on screen, where no accessibility worker runs.
/// How long `wait --changed` watches the window before the edit counts: a caret blinks every 0.5 s.
const SETTLE: Duration = Duration::from_millis(1200);

fn wait_changed(instance: &Instance, timeout: Duration) -> i32 {
    let started = Instant::now();
    let Some(first) = window_png(instance).and_then(|p| digest(&p)) else {
        return fail("no window snapshot (debug.window_snapshot needs a Debug or bench build)");
    };
    // Every frame the window shows on its own (a caret's blink, a spinner) while it settles is the
    // baseline: arm the wait, then make the edit.
    let mut seen = std::collections::HashSet::from([first]);
    while started.elapsed() < SETTLE {
        if let Some(d) = window_png(instance).and_then(|p| digest(&p)) {
            seen.insert(d);
        }
    }
    while started.elapsed() < timeout {
        if let Some(png) = window_png(instance) {
            if digest(&png).is_some_and(|d| !seen.contains(&d)) {
                emit(
                    &json!({ "changed": true, "ms": started.elapsed().as_millis() as u64, "png": png }),
                );
                return 0;
            }
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    emit(&json!({ "changed": false, "ms": started.elapsed().as_millis() as u64 }));
    1
}

/// `scripts/live-code/patch.py` into the folder the instance watches, with the build's
/// xcodebuild log (`--log`, else reload.sh's log of the app's tag).
fn swift(instance: &Instance, files: &[String], log: Option<&Path>) -> i32 {
    let state = read_state(instance).unwrap_or_else(|| json!({}));
    let tree = state
        .get("tree")
        .and_then(Value::as_str)
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    let app = state.get("app").and_then(Value::as_str).map(PathBuf::from);
    let tag = state.get("app_tag").and_then(Value::as_str);
    let log = match log.map(Path::to_path_buf).or_else(|| commands_log(app.as_deref(), tag)) {
        Some(log) => log,
        None => {
            let Some(tag) = tag else {
                return fail("swift needs --log XCODEBUILD_LOG (no app tag recorded)");
            };
            let out = Process::new("bash")
                .arg(tree.join("scripts/lib/reload-log-path.sh"))
                .arg(tag)
                .output();
            match out.ok().filter(|o| o.status.success()) {
                Some(o) => PathBuf::from(String::from_utf8_lossy(&o.stdout).trim()),
                None => {
                    return fail(
                        "swift needs --log XCODEBUILD_LOG (reload-log-path.sh did not answer)",
                    );
                }
            }
        }
    };
    let started = Instant::now();
    let code = Process::new("python3")
        .arg(tree.join("scripts/live-code/patch.py"))
        .arg("--log")
        .arg(&log)
        .arg("--live")
        .arg(instance.live_code())
        .args(files)
        .current_dir(&tree)
        .status()
        .ok()
        .and_then(|s| s.code())
        .unwrap_or(1);
    eprintln!("cmux app inner: swift patch exit {code} in {} ms", started.elapsed().as_millis());
    code
}

/// The build's compile commands for every CmuxNext module, which `patch.py --log` needs: an incremental
/// reload's own log has only the modules it recompiled ("no frontend compile of CmuxNextHome"). A live code
/// build keeps them merged: `scripts/live-code/build.sh OUT` in `OUT/cmuxnext-commands.log` (a warm slot's
/// OUT is `live-build` beside its DerivedData), `live-mode.py merge-log` in the tag's `dev/build/xcodebuild.log`.
pub(super) fn commands_log(app: Option<&Path>, tag: Option<&str>) -> Option<PathBuf> {
    let beside_build = app
        .into_iter()
        .flat_map(Path::ancestors)
        .skip(1)
        .take(6)
        .map(|dir| dir.join("live-build/cmuxnext-commands.log"));
    let live_mode = tag.zip(std::env::var_os("HOME")).map(|(tag, home)| {
        PathBuf::from(home)
            .join(format!("Library/Caches/cmux-next/live-mode/{tag}/dev/build/xcodebuild.log"))
    });
    beside_build.chain(live_mode).find(|log| log.is_file())
}

fn wait_for(instance: &Instance, text: &str, timeout: Duration) -> i32 {
    let window = window_of(instance);
    let started = Instant::now();
    let args = json!({ "window_id": window }).to_string();
    while started.elapsed() < timeout {
        if let Some(tree) = app_call(instance, "debug.ax_tree", &json!({ "text": text })) {
            let shown = tree.get("nodes").and_then(Value::as_array).is_some_and(|n| !n.is_empty());
            if shown {
                emit(
                    &json!({ "text": text, "shown": true, "ms": started.elapsed().as_millis() as u64, "via": "debug.ax_tree" }),
                );
                return 0;
            }
        } else if let Ok(o) = cu(instance, &["call", "get_ui_tree", "--args", &args]) {
            let shown = serde_json::from_slice::<Value>(&o.stdout)
                .map(|tree| tree_shows(&tree, text))
                .unwrap_or_else(|_| String::from_utf8_lossy(&o.stdout).contains(text));
            if shown {
                emit(
                    &json!({ "text": text, "shown": true, "ms": started.elapsed().as_millis() as u64 }),
                );
                return 0;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    emit(&json!({ "text": text, "shown": false, "ms": started.elapsed().as_millis() as u64 }));
    1
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(s: &str) -> Vec<String> {
        s.split_whitespace().map(str::to_owned).collect()
    }

    #[test]
    fn start_needs_an_app_and_defaults_the_tag() {
        assert!(parse(&words("start"), None).is_err());
        let c = parse(&words("start --app /A.app"), None).unwrap();
        assert_eq!(c.tag, "cmuxception");
        assert_eq!(c.verb, Verb::Start { app: "/A.app".into(), tree: ".".into(), web: true });
        assert_eq!(parse(&words("status"), Some("mine")).unwrap().tag, "mine");
        assert_eq!(parse(&words("status --tag x"), Some("mine")).unwrap().tag, "x");
    }

    #[test]
    fn rejects_bad_tags_and_flags() {
        assert!(parse(&words("status --tag a/b"), None).is_err());
        assert!(parse(&words("status --bogus"), None).is_err());
        assert!(parse(&words("click"), None).is_err());
        assert!(parse(&words("click --x 1"), None).is_err());
        assert!(parse(&words("wait --text a --timeout 0"), None).is_err());
        assert!(parse(&words("swift"), None).is_err());
        assert!(parse(&words("wait"), None).is_err());
    }

    #[test]
    fn control_verbs_go_to_computer_use_without_settle_shots() {
        let c = parse(&words("click --x 10 --y 20"), None).unwrap();
        let (tool, args) = cu_call("cmux DEV t", &c.verb).unwrap();
        assert_eq!(tool, "click");
        assert_eq!(
            args,
            json!({ "window_id": "cmux DEV t", "x": 10, "y": 20, "observe": false, "wait_ms": LEASE_WAIT_MS })
        );
        assert!(cu_call("w", &Verb::Ax).unwrap().1.get("wait_ms").is_none());
        assert_eq!(cu_call("w", &Verb::Ax).unwrap().0, "get_ui_tree");
        assert!(cu_call("w", &Verb::Perf).is_none());
    }

    #[test]
    fn launch_is_isolated_offscreen_and_never_activates() {
        let i = Instance::new("t", Path::new("/r"));
        let args = i.open_args(Path::new("/A.app"), Some("http://127.0.0.1:4190/"));
        assert_eq!(&args[..2], ["-n", "-g"]);
        assert!(args.contains(&"HOME=/r/t/home".to_owned()));
        assert!(args.contains(&"CFFIXED_USER_HOME=/r/t/home".to_owned()));
        assert!(args.contains(&"CMUX_NEXT_NO_ACTIVATE=1".to_owned()));
        assert!(args.contains(&"CMUX_NEXT_SOCKET_PATH=/r/t/app.sock".to_owned()));
        assert!(args.contains(&"CMUX_NEXT_PAGES_DEV_URL=http://127.0.0.1:4190/".to_owned()));
        assert_eq!(args.last().unwrap(), "/A.app");
        assert_eq!(i.cu_session(), "cmuxception-t");
        assert!(!i.open_args(Path::new("/A.app"), None).iter().any(|a| a.contains("DEV_URL")));
        assert!(args.contains(&"CMUX_LIVE_CODE_DIR=/r/t/live-code".to_owned()));
        for marker in OTHER_CMUX_MARKERS {
            let named = |a: &String| a.starts_with(&format!("{marker}="));
            assert!(
                !args.iter().any(named),
                "{marker} in the launch strips the app's CMUX_* (live code, socket)"
            );
        }
        assert_eq!(i.socket_candidates()[0], PathBuf::from("/r/t/app.sock"));
    }

    #[test]
    fn wait_changed_swift_log_and_app_tag_parse() {
        let c = parse(&words("wait --changed --timeout 5"), None).unwrap();
        assert_eq!(c.verb, Verb::WaitChanged { timeout: Duration::from_secs(5) });
        let c = parse(&words("swift A.swift --log /l"), None).unwrap();
        assert_eq!(c.verb, Verb::Swift { files: vec!["A.swift".into()], log: Some("/l".into()) });
        assert_eq!(app_tag(Path::new("/x/cmux DEV warm-a.app")).as_deref(), Some("warm-a"));
        assert_eq!(app_tag(Path::new("/x/cmux NIGHTLY.app")), None);
    }

    #[test]
    fn swift_finds_the_every_module_command_log_beside_a_slot_build() {
        let root = std::env::temp_dir().join(format!("inner-log-{}", std::process::id()));
        let app = root.join("dd-live/Build/Products/Debug/cmux DEV warm-a.app");
        std::fs::create_dir_all(&app).unwrap();
        assert_eq!(commands_log(Some(&app), None), None);
        std::fs::create_dir_all(root.join("live-build")).unwrap();
        std::fs::write(root.join("live-build/cmuxnext-commands.log"), "").unwrap();
        assert_eq!(
            commands_log(Some(&app), None),
            Some(root.join("live-build/cmuxnext-commands.log"))
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn finds_text_anywhere_in_a_tree() {
        let tree = json!({ "elements": [{ "role": "button", "title": "Save draft" }, { "children": [{ "value": "hi" }] }] });
        assert!(tree_shows(&tree, "Save"));
        assert!(tree_shows(&tree, "hi"));
        assert!(!tree_shows(&tree, "nope"));
    }
}
