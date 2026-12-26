//! A helper app's `cmux` end to end: the cmux app sets the helper's level
//! (`credential.mint {helper, access}`), the helper's process runs the CLI
//! with `CMUX_TUI_SOCKET` and `CMUX_LAUNCH_CREDENTIAL`, and the daemon lets
//! it do what its level allows, on `cmux.protocol/2` requests and on legacy
//! commands, and records what it changes as the helper's.

use serde_json::{Value, json};

use super::super::*;

const KEY_HEX: &str = "5a0d1c2b3a4958677665544332211000ffeeddccbbaa99887766554433221102";
const INSTALL_ID: &str = "inst_helper_access";
const HELPER: &str = "hk-0a1b2c3d";

/// A session whose daemon knows the app's install key.
struct Daemon {
    dir: PathBuf,
    socket: PathBuf,
    session: String,
}

impl Daemon {
    fn start(name: &str) -> Self {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir =
            PathBuf::from("/tmp").join(format!("cmux-hlp-{name}-{}-{stamp}", std::process::id()));
        for sub in ["home", "acpmux", "state"] {
            fs::create_dir_all(dir.join(sub)).unwrap();
        }
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(dir.join("config.json"), "{}").unwrap();
        let daemon =
            Self { socket: dir.join("mux.sock"), session: format!("hlp-{name}-{stamp}"), dir };
        let mut child = daemon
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
        assert!(
            output.status.success(),
            "ensure failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        daemon
    }

    fn environment(&self, command: &mut Command) {
        command
            .env("HOME", self.dir.join("home"))
            .env("ACPMUX_HOME", self.dir.join("acpmux"))
            .env("CMUX_TUI_STATE_DIR", self.dir.join("state"))
            .env("CMUX_TUI_CONFIG", self.dir.join("config.json"))
            .env_remove("ACPMUX_SOCKET")
            .env_remove("CMUX_TUI_TERMINAL_ID")
            .env_remove("CMUX_LAUNCH_CREDENTIAL");
    }

    fn server(&self, action: &str) -> Command {
        let mut command = Command::new(bin());
        command
            .args(["server", action, "--json", "--session", &self.session, "--socket"])
            .arg(&self.socket)
            .stdin(Stdio::null());
        self.environment(&mut command);
        command
    }

    /// The verified cmux app's connection (install-key hello).
    fn app(&self) -> App {
        use cmux_tui_core::server::frontend_proof::{NONCE_LEN, hello_proof, unhex};
        let stream = UnixStream::connect(&self.socket).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(60))).unwrap();
        let mut app = App { reader: BufReader::new(stream), next: 0 };
        let challenge = app.send(json!({"cmd": "client-hello", "role": "main",
                                        "install_id": INSTALL_ID}));
        let nonce = unhex::<NONCE_LEN>(challenge["data"]["nonce"].as_str().unwrap()).unwrap();
        let proof = hello_proof(&unhex::<32>(KEY_HEX).unwrap(), INSTALL_ID, &nonce);
        let proved =
            app.send(json!({"cmd": "client-hello", "install_id": INSTALL_ID, "proof": proof}));
        assert_eq!(proved["data"]["verified"], true, "{proved}");
        app
    }

    /// The CLI as the helper app's process runs it: the session's socket and
    /// the helper's credential in its environment, nothing else.
    fn helper_cli(&self, credential: &str, args: &[&str]) -> Output {
        let mut command = Command::new(bin());
        command.args(args);
        self.environment(&mut command);
        command
            .env("CMUX_TUI_SOCKET", &self.socket)
            .env("CMUX_LAUNCH_CREDENTIAL", credential)
            .output()
            .unwrap()
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.server("stop").arg("--end-terminals").output();
        end_processes_of_home(&self.dir);
        let _ = fs::remove_dir_all(&self.dir);
    }
}

struct App {
    reader: BufReader<UnixStream>,
    next: u64,
}

impl App {
    fn send(&mut self, mut request: Value) -> Value {
        self.next += 1;
        let id = format!("app-{}", self.next);
        request["id"] = json!(id);
        writeln!(self.reader.get_mut(), "{request}").unwrap();
        loop {
            let mut line = String::new();
            assert_ne!(self.reader.read_line(&mut line).unwrap(), 0, "the daemon closed");
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == id.as_str() {
                return reply;
            }
        }
    }

    /// Sets the helper's level; the reply's result.
    fn grant(&mut self, access: &str) -> Value {
        let reply = self.send(json!({
            "protocol": "cmux.protocol/2",
            "type": "request",
            "operation": "credential.mint",
            "params": {"machine": "current", "session": "current",
                       "helper": HELPER, "access": access, "name": "Test helper"},
        }));
        assert_eq!(reply["ok"], true, "{reply}");
        assert_eq!(reply["result"]["helper"], HELPER, "{reply}");
        assert_eq!(reply["result"]["access"], access, "{reply}");
        reply["result"].clone()
    }
}

fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

/// The CLI printed the helper refusal `word` and exited non-zero, in JSON
/// (`code` `origin.forbidden`, `details.reason` the word).
#[track_caller]
fn assert_refused_json(output: &Output, word: &str) {
    assert!(!output.status.success(), "a helper request ran: {:?}", output.stdout);
    let error = json_error(output);
    let error = error.get("error").unwrap_or(&error);
    assert_eq!(error["code"], "origin.forbidden", "{error}");
    assert_eq!(error["details"]["reason"], word, "{error}");
    assert!(error["message"].as_str().unwrap().starts_with(&format!("{word}: ")), "{error}");
}

#[test]
fn a_helper_apps_cli_does_what_its_level_allows() {
    let daemon = Daemon::start("levels");
    let mut app = daemon.app();
    let credential = app.grant("see")["credential"].as_str().unwrap().to_string();
    let create = |key: &str| {
        let args =
            ["--json", "workspace", "create", "--name", key, "--empty", "--idempotency-key", key];
        daemon.helper_cli(&credential, &args)
    };
    let raw = |cmd: &str| {
        let request = json!({"cmd": cmd}).to_string();
        daemon.helper_cli(&credential, &["--json", "raw", "command", "--request-json", &request])
    };

    // See: the layout reads, on both protocols.
    assert_success(&daemon.helper_cli(&credential, &["--json", "workspace", "list"]));
    assert_success(&raw("list-workspaces"));
    // See: no change and no terminal text; the CLI exits non-zero and prints
    // the word, also for a legacy command, which carries no credential of
    // its own.
    assert_refused_json(&create("helper-see"), "helper_access");
    for cmd in ["new-workspace", "read-screen", "send"] {
        let refused = raw(cmd);
        let printed = format!("{}{}", String::from_utf8_lossy(&refused.stdout), stderr(&refused));
        assert!(!refused.status.success(), "{cmd} ran for a see helper: {printed}");
        assert!(
            printed.contains(&format!("helper_access: {cmd} needs control; this helper has see")),
            "{cmd}: {printed}"
        );
    }
    // The words a person reads, without --json.
    let human = daemon.helper_cli(
        &credential,
        &["workspace", "create", "--name", "x", "--empty", "--idempotency-key", "helper-human"],
    );
    assert!(!human.status.success());
    assert!(
        stderr(&human)
            .contains("helper_access: workspace.create needs control; this helper has see"),
        "{}",
        stderr(&human)
    );

    // Control, set while the helper holds its credential: the next command.
    app.grant("control");
    let created = create("helper-control");
    assert_success(&created);
    let state = daemon.dir.join("state");
    assert_eq!(super::recorded_actor(&state, "helper-control", None), format!("helper:{HELPER}"));
    // What only a person may do, at control too.
    let shutdown = raw("shutdown-daemon");
    let printed = format!("{}{}", String::from_utf8_lossy(&shutdown.stdout), stderr(&shutdown));
    assert!(!shutdown.status.success(), "{printed}");
    assert!(printed.contains("person_only: shutdown-daemon"), "{printed}");
    assert_success(&daemon.helper_cli(&credential, &["--json", "workspace", "list"]));

    // Removed: nothing, from the next command on.
    assert_eq!(app.grant("none")["credential"], Value::Null);
    let listed = daemon.helper_cli(&credential, &["--json", "workspace", "list"]);
    assert_refused_json(&listed, "helper_access");
    assert!(!raw("list-workspaces").status.success());

    // A helper's cmux reaches only the session that started it: with another
    // socket it does not fall back to the plain local user.
    let mut elsewhere = Command::new(bin());
    elsewhere.args(["--json", "--socket"]).arg(&daemon.socket).args(["workspace", "list"]);
    daemon.environment(&mut elsewhere);
    let elsewhere = elsewhere
        .env("CMUX_TUI_SOCKET", daemon.dir.join("other.sock"))
        .env("CMUX_LAUNCH_CREDENTIAL", &credential)
        .output()
        .unwrap();
    assert!(!elsewhere.status.success(), "a helper reached another session");
    // The credential itself is never printed.
    for output in [&listed, &elsewhere, &shutdown, &human] {
        assert!(!stderr(output).contains(&credential));
    }
}
