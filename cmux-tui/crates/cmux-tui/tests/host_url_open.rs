//! Remote Spaces scenario S10 at the daemon's boundary: a real headless daemon started as
//! `remote-link` starts one on a host, a real shell in one of its terminals running
//! `"$BROWSER" URL`, and a frontend connection that subscribes to that terminal and sees, claims
//! and answers each request. Refused cases: a non-web address, an answer of false, and the
//! per-terminal limit. And a sign-in's callback end to end (S9): a stand-in login program on the
//! host listens on a loopback port and opens its callback through `$BROWSER`; the frontend loads
//! that address through the daemon's loopback forward, and the program exits signed in.
#![cfg(unix)]

use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use cmux_tui_core::platform::transport;
use serde_json::{Value, json};

const MARKER: &str = "CMUX_TUI_HOST_BROWSER";

fn test_timeout(timeout: Duration) -> Duration {
    let scale = std::env::var("CMUX_TEST_TIMEOUT_SCALE")
        .ok()
        .and_then(|value| value.parse::<u32>().ok())
        .unwrap_or(1)
        .clamp(1, 16);
    timeout.saturating_mul(scale)
}

struct Daemon {
    child: Child,
    socket: PathBuf,
    dir: PathBuf,
}

impl Daemon {
    fn start(name: &str, env: &[(&str, &str)]) -> Self {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir =
            PathBuf::from("/tmp").join(format!("cmux-huo-{name}-{}-{stamp}", std::process::id()));
        fs::create_dir_all(dir.join("home")).unwrap();
        let socket = dir.join("mux.sock");
        let stderr = fs::File::create(dir.join("stderr.log")).unwrap();
        let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
        command
            .args(["--headless", "--socket"])
            .arg(&socket)
            .arg("--state")
            .arg(dir.join("state"))
            .env("CMUX_TUI_CONFIG", dir.join("config.json"))
            .env("HOME", dir.join("home"));
        for key in [
            MARKER,
            "BROWSER",
            "CMUX_BUNDLED_CLI_PATH",
            "XDG_DATA_HOME",
            "CMUX_TUI_SOCKET",
            "CMUX_TUI_TERMINAL_ID",
        ] {
            command.env_remove(key);
        }
        for (key, value) in env {
            command.env(key, value);
        }
        let child = command.stdout(Stdio::null()).stderr(stderr).spawn().unwrap();
        let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
        while transport::connect(&socket).is_err() {
            assert!(Instant::now() < deadline, "daemon did not create {}", socket.display());
            std::thread::sleep(Duration::from_millis(25));
        }
        Self { child, socket, dir }
    }

    /// Runs `script` in a new terminal of the daemon.
    fn run(&self, script: &str) {
        let created = request(
            &self.socket,
            &json!({
                "cmd": "run",
                "argv": ["/bin/sh", "-c", script],
                "new_workspace": true,
                "name": "host-open",
            }),
        )
        .expect("the daemon answers run");
        assert_eq!(created["ok"], true, "{created}");
    }

    /// The content of `name` in the test folder once the terminal wrote it.
    fn wait_file(&self, name: &str) -> String {
        let path = self.dir.join(name);
        let deadline = Instant::now() + test_timeout(Duration::from_secs(20));
        loop {
            if let Ok(text) = fs::read_to_string(&path) {
                return text;
            }
            assert!(
                Instant::now() < deadline,
                "the terminal never wrote {name}; daemon stderr:\n{}",
                fs::read_to_string(self.dir.join("stderr.log")).unwrap_or_default()
            );
            std::thread::sleep(Duration::from_millis(25));
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let tree = request(&self.socket, &json!({"cmd": "list-workspaces"}));
        for workspace in
            tree.iter().flat_map(|tree| tree["data"]["workspaces"].as_array()).flatten()
        {
            let _ = request(
                &self.socket,
                &json!({"cmd": "close-workspace", "key": workspace["key"], "end_terminals": true}),
            );
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn request(path: &Path, value: &Value) -> Option<Value> {
    let stream = transport::connect(path).ok()?;
    let mut writer = stream.try_clone_box().ok()?;
    let mut reader = BufReader::new(stream);
    writeln!(writer, "{value}").ok()?;
    let mut line = String::new();
    reader.read_line(&mut line).ok()?;
    serde_json::from_str(&line).ok()
}

/// A shell that writes its terminal id and `BROWSER`, then for each step N waits for `go.N`,
/// runs `"$BROWSER" "$(cat url.N)"` and writes its stderr to `err.N` and its exit code to
/// `code.N`.
fn stepper(dir: &Path, steps: u32) -> String {
    let d = dir.display();
    format!(
        "printf '%s' \"$CMUX_TUI_TERMINAL_ID\" > {d}/id.tmp; mv {d}/id.tmp {d}/id; \
         printf '%s' \"${{BROWSER-}}\" > {d}/browser.tmp; mv {d}/browser.tmp {d}/browser; \
         n=1; while [ $n -le {steps} ]; do \
           while [ ! -e {d}/go.$n ]; do sleep 0.05; done; \
           \"$BROWSER\" \"$(cat {d}/url.$n)\" 2> {d}/err.$n; \
           echo $? > {d}/code.$n.tmp; mv {d}/code.$n.tmp {d}/code.$n; \
           n=$((n+1)); \
         done; sleep 30"
    )
}

struct Frontend {
    events: BufReader<UnixStream>,
}

impl Frontend {
    fn subscribe(daemon: &Daemon, terminal: &str) -> Self {
        let stream = UnixStream::connect(&daemon.socket).unwrap();
        stream.set_read_timeout(Some(test_timeout(Duration::from_secs(12)))).unwrap();
        let subscribe = json!({"id": 1, "cmd": "url-open-subscribe", "terminal_ids": [terminal]});
        writeln!(&stream, "{subscribe}").unwrap();
        let mut events = BufReader::new(stream);
        let mut line = String::new();
        events.read_line(&mut line).unwrap();
        let ready: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(ready["data"]["url_open_ready"], true, "{ready}");
        Self { events }
    }

    fn event(&mut self) -> Value {
        let mut line = String::new();
        assert_ne!(self.events.read_line(&mut line).unwrap(), 0, "the daemon closed the feed");
        serde_json::from_str(&line).unwrap()
    }
}

/// Starts step `n` with `url`; when `answer` is some, the frontend sees the request, claims it
/// and answers. Returns the step's exit code and stderr.
fn step(
    daemon: &Daemon,
    frontend: &mut Frontend,
    terminal: &str,
    n: u32,
    url: &str,
    answer: Option<bool>,
) -> (String, String) {
    fs::write(daemon.dir.join(format!("url.{n}")), url).unwrap();
    fs::write(daemon.dir.join(format!("go.{n}")), "").unwrap();
    if let Some(opened) = answer {
        let event = frontend.event();
        assert_eq!(event["event"], "url-open", "{event}");
        assert_eq!(event["terminal_id"], terminal, "{event}");
        assert_eq!(event["url"], url, "{event}");
        let id = &event["request_id"];
        let claimed =
            request(&daemon.socket, &json!({"id": 1, "cmd": "url-open-claim", "request_id": id}))
                .unwrap();
        assert_eq!(claimed["data"]["claimed"], true, "{claimed}");
        let result = request(
            &daemon.socket,
            &json!({"id": 1, "cmd": "url-open-result", "request_id": id, "opened": opened}),
        )
        .unwrap();
        assert_eq!(result["data"]["accepted"], true, "{result}");
    }
    let code = daemon.wait_file(&format!("code.{n}"));
    let err = fs::read_to_string(daemon.dir.join(format!("err.{n}"))).unwrap_or_default();
    (code.trim().to_owned(), err)
}

#[test]
fn host_terminal_browser_reaches_the_frontend_and_refuses_the_rest() {
    let daemon = Daemon::start("flow", &[(MARKER, "1")]);
    daemon.run(&stepper(&daemon.dir, 8));
    let terminal = daemon.wait_file("id");
    let browser = daemon.wait_file("browser");
    let home = daemon.dir.join("home/.local/share/cmux-tui/builds");
    assert!(
        browser.starts_with(home.to_str().unwrap()) && browser.ends_with("/bin/cmux-open-url"),
        "BROWSER is not this build's launcher: {browser:?}"
    );
    let mut frontend = Frontend::subscribe(&daemon, &terminal);

    // A non-web address: refused before the daemon, nothing reaches the frontend.
    let (code, err) = step(&daemon, &mut frontend, &terminal, 1, "file:///etc/hosts", None);
    assert_eq!(code, "2", "{err}");
    assert!(err.contains("not an http or https address"), "{err}");

    // A local server's callback: the frontend gets the exact address and opens it.
    let callback = "http://localhost:5173/callback?code=AbC%2f&state=x";
    let (code, err) = step(&daemon, &mut frontend, &terminal, 2, callback, Some(true));
    assert_eq!(code, "0", "{err}");
    assert!(err.is_empty(), "an opened page printed: {err}");

    // The frontend refuses or holds: the address goes to stderr, the program goes on.
    let device = "https://example.com/login/device";
    let (code, err) = step(&daemon, &mut frontend, &terminal, 3, device, Some(false));
    assert_eq!(code, "0", "{err}");
    assert!(err.contains(&format!("Open this address in a browser: {device}")), "{err}");

    // Up to six requests per terminal in a minute reach the frontend; the seventh does not.
    for n in 4..=7 {
        let url = format!("https://example.com/page/{n}");
        let (code, err) = step(&daemon, &mut frontend, &terminal, n, &url, Some(true));
        assert_eq!(code, "0", "step {n}: {err}");
    }
    let over = "https://example.com/page/8";
    let (code, err) = step(&daemon, &mut frontend, &terminal, 8, over, None);
    assert_eq!(code, "0", "{err}");
    assert!(err.contains(&format!("Open this address in a browser: {over}")), "{err}");
    frontend.events.get_ref().set_read_timeout(Some(Duration::from_millis(500))).unwrap();
    let mut line = String::new();
    let quiet = frontend.events.read_line(&mut line);
    assert!(
        quiet.is_err() || line.is_empty(),
        "a request past the limit reached the frontend: {line}"
    );
}

#[test]
fn host_browser_only_for_a_host_daemon_and_never_over_the_persons_own() {
    let plain = Daemon::start("plain", &[]);
    plain.run(&stepper(&plain.dir, 0));
    assert_eq!(plain.wait_file("browser"), "", "a daemon on this Mac set BROWSER");

    let own = Daemon::start("own", &[(MARKER, "1"), ("BROWSER", "/usr/bin/true")]);
    own.run(&stepper(&own.dir, 0));
    assert_eq!(own.wait_file("browser"), "/usr/bin/true", "the person's BROWSER was replaced");
}

/// A stand-in for an agent's own login (`claude auth login`) run in a host terminal: it listens
/// on a free loopback port, opens its callback page through `$BROWSER`, and exits 0 with the path
/// in `done` only when that page's request arrives. It never reads a credential.
const STAND_IN_LOGIN: &str = r#"
import http.server, os, subprocess, sys, time
done = sys.argv[1]
class Callback(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ok = self.path.startswith("/callback?code=")
        body = b"signed in" if ok else b"no"
        self.send_response(200 if ok else 404)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        if ok:
            open(done + ".tmp", "w").write(self.path)
            os.rename(done + ".tmp", done)
    def log_message(self, *args):
        pass
server = http.server.HTTPServer(("127.0.0.1", 0), Callback)
server.timeout = 1
url = "http://localhost:%d/callback?code=AbC&state=s1" % server.server_address[1]
opener = subprocess.Popen([os.environ["BROWSER"], url])
deadline = time.time() + 30
while not os.path.exists(done) and time.time() < deadline:
    server.handle_request()
opener.wait()
sys.exit(0 if os.path.exists(done) else 1)
"#;

/// One control connection that uses the daemon's loopback forward (`loopback-forward-v1`), as
/// the app's browser tab of that computer does.
struct Forward {
    stream: BufReader<UnixStream>,
    next: u64,
}

impl Forward {
    fn open(daemon: &Daemon) -> Self {
        let stream = UnixStream::connect(&daemon.socket).unwrap();
        stream.set_read_timeout(Some(test_timeout(Duration::from_secs(12)))).unwrap();
        let mut forward = Self { stream: BufReader::new(stream), next: 1 };
        let info = forward.call(json!({
            "cmd": "set-client-info", "name": "host-open-test", "capabilities": ["loopback-forward-v1"],
        }));
        assert_eq!(info["ok"], true, "{info}");
        forward
    }

    fn line(&mut self) -> Value {
        let mut line = String::new();
        assert_ne!(self.stream.read_line(&mut line).unwrap(), 0, "the daemon closed the forward");
        serde_json::from_str(&line).unwrap()
    }

    /// One request; events read before its answer are dropped (none come before a stream opens).
    fn call(&mut self, mut value: Value) -> Value {
        let id = self.next;
        self.next += 1;
        value["id"] = json!(id);
        writeln!(self.stream.get_ref(), "{value}").unwrap();
        loop {
            let line = self.line();
            if line["id"] == json!(id) {
                return line;
            }
        }
    }

    /// `GET` of `url`'s path at its loopback port through the forward; the response's bytes.
    fn get(&mut self, url: &str) -> String {
        let rest = url.strip_prefix("http://localhost:").expect("a localhost callback");
        let (port, path) = rest.split_at(rest.find('/').expect("a path"));
        let opened = self.call(json!({
            "cmd": "loopback-open", "stream": 1, "host": "localhost",
            "port": port.parse::<u16>().unwrap(),
        }));
        assert_eq!(opened["ok"], true, "{opened}");
        let request =
            format!("GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        let data = base64::engine::general_purpose::STANDARD.encode(request);
        writeln!(
            self.stream.get_ref(),
            "{}",
            json!({"cmd": "loopback-data", "stream": 1, "data": data})
        )
        .unwrap();
        writeln!(self.stream.get_ref(), "{}", json!({"cmd": "loopback-shutdown", "stream": 1}))
            .unwrap();
        let mut response = Vec::new();
        loop {
            let event = self.line();
            match event["event"].as_str() {
                Some("loopback-data") => {
                    let bytes = event["data"].as_str().unwrap_or_default();
                    response
                        .extend(base64::engine::general_purpose::STANDARD.decode(bytes).unwrap());
                }
                Some("loopback-closed") => {
                    assert!(event.get("error").is_none(), "{event}");
                    return String::from_utf8_lossy(&response).into_owned();
                }
                _ => {}
            }
        }
    }
}

#[test]
fn host_login_callback_opens_through_browser_and_returns_through_the_forward() {
    let daemon = Daemon::start("login", &[(MARKER, "1")]);
    let d = daemon.dir.display();
    fs::write(daemon.dir.join("login.py"), STAND_IN_LOGIN).unwrap();
    daemon.run(&format!(
        "printf '%s' \"$CMUX_TUI_TERMINAL_ID\" > {d}/id.tmp; mv {d}/id.tmp {d}/id; \
         while [ ! -e {d}/go ]; do sleep 0.05; done; \
         python3 {d}/login.py {d}/done 2> {d}/login.err; \
         echo $? > {d}/login.code.tmp; mv {d}/login.code.tmp {d}/login.code; sleep 30"
    ));
    let terminal = daemon.wait_file("id");
    let mut frontend = Frontend::subscribe(&daemon, &terminal);
    fs::write(daemon.dir.join("go"), "").unwrap();

    // The login's BROWSER reaches the app with the host's own callback address, unchanged.
    let event = frontend.event();
    assert_eq!(event["event"], "url-open", "{event}");
    assert_eq!(event["terminal_id"], terminal, "{event}");
    let url = event["url"].as_str().expect("a url").to_owned();
    assert!(url.starts_with("http://localhost:") && url.contains("/callback?code=AbC"), "{url}");
    let id = &event["request_id"];
    let claimed =
        request(&daemon.socket, &json!({"id": 1, "cmd": "url-open-claim", "request_id": id}))
            .unwrap();
    assert_eq!(claimed["data"]["claimed"], true, "{claimed}");

    // The app's tab of that computer loads the page through the forward: the bytes reach the
    // listener on the host, never a port of the frontend's machine.
    let mut forward = Forward::open(&daemon);
    let response = forward.get(&url);
    let result = request(
        &daemon.socket,
        &json!({"id": 1, "cmd": "url-open-result", "request_id": id, "opened": true}),
    )
    .unwrap();
    assert_eq!(result["data"]["accepted"], true, "{result}");
    assert!(response.starts_with("HTTP/1.") && response.contains(" 200 "), "{response}");
    assert!(response.ends_with("signed in"), "{response}");

    // The login program saw its callback and exited signed in.
    let code = daemon.wait_file("login.code");
    let err = fs::read_to_string(daemon.dir.join("login.err")).unwrap_or_default();
    assert_eq!(code.trim(), "0", "{err}");
    assert!(daemon.wait_file("done").starts_with("/callback?code=AbC"));
}
