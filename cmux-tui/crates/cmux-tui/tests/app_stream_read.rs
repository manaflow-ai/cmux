//! An extension reads a stream it opened, end to end (FEEDBACK 5): a real daemon, the real app
//! host (QuickJS, this binary by its `cmux-app-host` name) and a real shell. The extension
//! `acme/reader` starts with the daemon (`onStartup`), finds the terminal and opens
//! `cmux.terminal.attach({terminal}, onItem)`; it logs each item's kind and cursor. Text typed
//! into the terminal moves the cursor, and the extension hears it as a patch.
#![cfg(unix)]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_tui_core::server::frontend_proof::{NONCE_LEN, hello_proof, unhex};
use serde_json::{Value, json};

const KEY_HEX: &str = "8f0e1d2c3b4a59687766554433221100ffeeddccbbaa99887766554433221100";
const INSTALL_ID: &str = "inst_app_stream_read";

/// The extension: plain JS on the runtime's `cmux` global, as a bundle of the SDK would be.
const READER: &str = r#"var __cmuxAppExports = {};
const show = (v) => JSON.stringify(v);
(async () => {
  try {
    const listed = await cmux.terminal.list({});
    const rows = Array.isArray(listed) ? listed : [];
    const id = rows[0] && rows[0].id;
    if (!id) { console.log("reader-no-terminal " + show(listed)); return; }
    const opened = await cmux.terminal.attach({ terminal: id }, (item) => {
      const cursor = item.render && item.render.cursor;
      console.log("reader-item " + show({ kind: item.kind, x: cursor && cursor.x, y: cursor && cursor.y }));
    });
    console.log("reader-opened " + show({ stream_id: opened.value && opened.value.stream_id, lease: opened.value && opened.value.attachment_lease }));
  } catch (error) {
    console.log("reader-error " + show({ code: error && error.code, message: error && error.message }));
  }
})();
"#;

struct Daemon {
    dir: PathBuf,
    socket: PathBuf,
    session: String,
}

impl Daemon {
    fn new(name: &str) -> Self {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir =
            PathBuf::from("/tmp").join(format!("cmux-sr-{name}-{}-{stamp}", std::process::id()));
        for sub in ["state", "first-party", "bundled", "servers"] {
            std::fs::create_dir_all(dir.join(sub)).unwrap();
        }
        // The real app host: this binary, which runs as the host under that name.
        std::os::unix::fs::symlink(env!("CARGO_BIN_EXE_cmux-tui"), dir.join("cmux-app-host"))
            .unwrap();
        Self { socket: dir.join("mux.sock"), session: format!("sr-{name}"), dir }
    }

    fn server(&self, action: &str) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
        command
            .args(["server", action, "--json", "--session", &self.session, "--socket"])
            .arg(&self.socket)
            .env("CMUX_TUI_STATE_DIR", self.dir.join("state"))
            .env("CMUX_TUI_CONFIG", self.dir.join("config.json"))
            .env("CMUX_NEXT_CONFIG_FILE", self.dir.join("next-config.json"))
            .env("CMUX_APP_HOST_BIN", self.dir.join("cmux-app-host"))
            .env("CMUX_APP_SERVER_DIR", self.dir.join("servers"))
            .env("CMUX_APPS_FIRST_PARTY_DIR", self.dir.join("first-party"))
            .env("CMUX_APPS_DIRS", self.dir.join("bundled"))
            .env("CMUX_CUSTOMIZE_DIR", self.dir.join("customize"))
            .env_remove("XDG_RUNTIME_DIR");
        command
    }

    fn start(&self) {
        let mut child = self
            .server("ensure")
            .arg("--install-key-stdin")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let key = format!("cmuxik1 {INSTALL_ID} {KEY_HEX}\n");
        child.stdin.take().unwrap().write_all(key.as_bytes()).unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success(), "ensure failed: {output:?}");
    }

    fn connect(&self) -> Client {
        let stream = UnixStream::connect(&self.socket).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(12))).unwrap();
        Client { reader: BufReader::new(stream), next: 0 }
    }

    /// Installs `app` as the person does: the verified app, origin user (its scopes granted).
    fn install(&self, app: &str) {
        let mut client = self.connect();
        let challenge =
            client.rpc(json!({ "cmd": "client-hello", "role": "main", "install_id": INSTALL_ID }));
        let nonce = unhex::<NONCE_LEN>(challenge["data"]["nonce"].as_str().unwrap()).unwrap();
        let proof = hello_proof(&unhex::<32>(KEY_HEX).unwrap(), INSTALL_ID, &nonce);
        let proved =
            client.rpc(json!({ "cmd": "client-hello", "install_id": INSTALL_ID, "proof": proof }));
        assert_eq!(proved["data"]["verified"], true, "{proved}");
        let reply = client.rpc(json!({ "cmd": "apps-store", "op": "cmux.apps.install",
            "origin": "user", "args": { "app": app, "idempotency_key": format!("install-{app}") } }));
        assert_eq!(reply["data"]["app"]["state"]["installed"], true, "{reply}");
    }

    /// The app's log lines, as text.
    fn logs(&self, app: &str) -> Vec<String> {
        let reply = self.connect().rpc(json!({ "cmd": "apps-logs", "app": app }));
        reply["data"]["lines"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|line| line["message"].as_str().map_or_else(|| line.to_string(), str::to_string))
            .collect()
    }

    /// Waits until the app's log holds a line `found` accepts; returns it.
    fn wait_log(&self, app: &str, what: &str, found: impl Fn(&str) -> bool) -> String {
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let lines = self.logs(app);
            if let Some(line) = lines.iter().find(|line| found(line)) {
                return line.clone();
            }
            let failed = lines.iter().any(|line| line.contains("reader-error"));
            assert!(!failed && Instant::now() < deadline, "{what}: {app} logs {lines:#?}");
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.server("stop").arg("--end-terminals").output();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

struct Client {
    reader: BufReader<UnixStream>,
    next: u64,
}

impl Client {
    fn rpc(&mut self, mut request: Value) -> Value {
        self.next += 1;
        request["id"] = json!(self.next);
        writeln!(self.reader.get_mut(), "{request}").unwrap();
        loop {
            let mut line = String::new();
            assert_ne!(self.reader.read_line(&mut line).unwrap(), 0, "the daemon closed");
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == json!(self.next) {
                return reply;
            }
        }
    }
}

fn write_reader(root: &Path) {
    let app = root.join("reader");
    std::fs::create_dir_all(app.join("dist")).unwrap();
    std::fs::write(app.join("dist/main.js"), READER).unwrap();
    let manifest = json!({
        "manifestVersion": 2, "id": "acme/reader", "name": "Reader", "version": "1.0.0",
        "description": "d", "engines": { "cmux": "^2.0" },
        "repository": "https://github.com/acme/reader",
        "runtime": { "main": "dist/main.js" }, "files": ["dist/"],
        "activation": ["onStartup"],
        "scopes": {
            "terminal:read": "Find the terminal.",
            "terminal:execute": "Follow the terminal's screen and cursor.",
        },
    });
    std::fs::write(app.join("cmux-app.v2.json"), manifest.to_string()).unwrap();
}

/// The cursor of a `reader-item` line.
fn item(line: &str) -> Value {
    let at = line.find("reader-item ").expect("an item line") + "reader-item ".len();
    serde_json::from_str(&line[at..]).unwrap_or_else(|_| panic!("{line}"))
}

#[test]
fn an_extension_opens_terminal_attach_and_reads_cursor_moves() {
    let daemon = Daemon::new("attach");
    write_reader(&daemon.dir.join("bundled"));
    daemon.start();
    let created =
        daemon.connect().rpc(json!({ "cmd": "run", "argv": ["/bin/sh"], "new_workspace": true }));
    let surface = created["data"]["surface"].clone();
    assert!(!surface.is_null(), "{created}");
    daemon.install("acme/reader");

    let opened =
        daemon.wait_log("acme/reader", "the open's answer", |line| line.contains("reader-opened"));
    assert!(opened.contains("stream_"), "a stream id: {opened}");
    assert!(!opened.contains("\"lease\""), "a read-only attach holds no lease: {opened}");
    let snapshot = daemon
        .wait_log("acme/reader", "the snapshot", |line| line.contains("\"kind\":\"snapshot\""));
    let before = item(&snapshot);
    assert!(before["y"].is_u64(), "the snapshot has the cursor: {snapshot}");

    // Three lines of output move the cursor down; the extension hears it as a patch.
    let typed = daemon.connect().rpc(json!({ "cmd": "send", "surface": surface,
        "text": "printf 'one\\ntwo\\nthree\\n'\n" }));
    assert_eq!(typed["ok"], true, "{typed}");
    let y = before["y"].as_u64().unwrap();
    let moved = daemon.wait_log("acme/reader", "a patch with the cursor moved down", |line| {
        line.contains("\"kind\":\"patch\"")
            && item(line)["y"].as_u64().is_some_and(|now| now >= y + 3)
    });
    assert!(item(&moved)["x"].is_u64(), "{moved}");
}
