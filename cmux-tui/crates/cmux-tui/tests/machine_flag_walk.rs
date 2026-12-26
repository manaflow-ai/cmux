//! `cmux --machine NAME COMMAND` for every command there is, run with the shipped binary: it goes
//! to that machine or is refused, and this machine's session daemon and app never get it.
//!
//! The commands come from the tables the CLI itself is built from (the action catalog, the
//! reserved words), so a new command is walked without anybody adding it here. This machine's
//! daemon, app and acpmux are sockets that write down what they are asked.
#![cfg(unix)]

use std::collections::BTreeSet;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{Value, json};

const KEY: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";

/// What the listeners were asked, each request with its socket's name.
type Asked = Arc<Mutex<Vec<(&'static str, Value)>>>;

struct ThisMac {
    dir: tempfile::TempDir,
    asked: Asked,
}

impl ThisMac {
    /// `studio` is a Mac its hub reaches; `admits`: whether that Mac takes the command.
    fn new(admits: bool) -> Self {
        let dir = tempfile::Builder::new().prefix("cmux-walk-").tempdir_in("/tmp").unwrap();
        let asked = Asked::default();
        let there = dir.path().join("there.sock");
        for (name, there) in
            [("daemon", None), ("app", None), ("acpmux", Some((there, admits))), ("there", None)]
        {
            let listener = UnixListener::bind(dir.path().join(format!("{name}.sock"))).unwrap();
            let asked = asked.clone();
            std::thread::spawn(move || {
                for stream in listener.incoming().flatten() {
                    let (asked, there) = (asked.clone(), there.clone());
                    std::thread::spawn(move || serve(name, stream, &asked, there.as_ref()));
                }
            });
        }
        Self { dir, asked }
    }

    fn socket(&self, name: &str) -> PathBuf {
        self.dir.path().join(format!("{name}.sock"))
    }

    /// The command's end, and what each socket was asked meanwhile.
    fn cmux(&self, args: &[&str]) -> (Output, Vec<(&'static str, Value)>) {
        let home = self.dir.path().join("home");
        std::fs::create_dir_all(&home).unwrap();
        self.asked.lock().unwrap().clear();
        let child = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
            .args(args)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", &home)
            .env("XDG_STATE_HOME", home.join("state"))
            .env("CMUX_TUI_STATE_DIR", home.join("state"))
            .env("CMUX_TUI_SOCKET", self.socket("daemon"))
            .env("CMUX_SOCKET_PATH", self.socket("app"))
            .env("ACPMUX_HOME", self.dir.path())
            .env("ACPMUX_SOCKET", self.socket("acpmux"))
            .env("CMUX_CLI_NO_RETRY", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let pid = child.id();
        let (ended, end) = std::sync::mpsc::channel();
        std::thread::spawn(move || ended.send(child.wait_with_output().unwrap()));
        let output = end.recv_timeout(Duration::from_secs(60)).unwrap_or_else(|_| {
            // SAFETY: a child of this process that nobody waited for yet.
            unsafe { libc::kill(pid as i32, libc::SIGKILL) };
            let asked = self.asked.lock().unwrap().clone();
            panic!("cmux {args:?} did not end; asked: {asked:?}")
        });
        (output, self.asked.lock().unwrap().clone())
    }
}

fn serve(name: &'static str, stream: UnixStream, asked: &Asked, there: Option<&(PathBuf, bool)>) {
    let mut writer = stream.try_clone().unwrap();
    for line in BufReader::new(stream).lines() {
        let Ok(line) = line else { return };
        let Ok(request) = serde_json::from_str::<Value>(&line) else { return };
        asked.lock().unwrap().push((name, request.clone()));
        let id = request["id"].clone();
        let method = request["method"].as_str().unwrap_or_default();
        let answer = match there {
            Some((there, admits)) => match method {
                "initialize" => {
                    json!({"jsonrpc": "2.0", "id": id, "result": {"protocolVersion": 1}})
                }
                "_acpmux/machine_routes" => json!({"jsonrpc": "2.0", "id": id, "result": {
                    "carrier": true, "machines": [{"daemonId": KEY, "host": "studio",
                        "where": "device", "route": "unix", "socket": there, "state": "ready"}]}}),
                "_acpmux/machine_route_probe" if *admits => {
                    json!({"jsonrpc": "2.0", "id": id, "result": {"ok": true}})
                }
                _ => json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32000,
                    "message": "no", "data": {"reason": "consent_declined", "error": "no"}}}),
            },
            // The app and the daemons: they refuse, so a command that asks ends at once.
            None => {
                json!({"id": id, "ok": false, "protocol": "cmux.protocol/2", "type": "response",
                "error": {"code": "refused", "message": "a test's socket", "details": {},
                          "retryable": false}})
            }
        };
        if writeln!(writer, "{answer}").is_err() {
            return;
        }
    }
}

/// What this machine may be asked for a command that goes elsewhere: the way there, and the
/// app's lists of machines, which say whose the name is.
fn is_routing(socket: &str, request: &Value) -> bool {
    let method = request["method"].as_str().unwrap_or_default();
    match socket {
        "acpmux" => matches!(
            method,
            "initialize" | "_acpmux/machine_routes" | "_acpmux/machine_route_probe"
        ),
        // The sign-in reads the account's machines; `cloud move` finds a machine by its name.
        "app" => {
            matches!(method, "cloud.machines" | "machine.list")
                || method.split_once('.') == Some(("auth", "token"))
                || request["params"]["action"] == "cloud list-machines"
        }
        _ => false,
    }
}

/// Every command the CLI's tables name, as words.
fn commands() -> Vec<Vec<String>> {
    let reserved: Value =
        serde_json::from_str(include_str!("../../cmux-app-host/schema/v2/cli-reserved.json"))
            .unwrap();
    let reserved = reserved["names"].as_array().unwrap().iter().filter_map(Value::as_str);
    let mut names: BTreeSet<String> = reserved.map(str::to_owned).collect();
    names.extend(cmux_action_catalog::actions().map(|action| action.cli_name.to_owned()));
    // Words main.rs runs itself, and commands whose nouns alone say nothing.
    let more = [
        "acp ls",
        "agent message term_1 hi",
        "board list",
        "browser open http://127.0.0.1:1/",
        "care list",
        "carrier serve",
        "chats list",
        "device list",
        "device remove peer:x",
        "harness list",
        "hooks claude stop",
        "host status",
        "link status",
        "machine list",
        "raw command --request-json {\"id\":1,\"cmd\":\"new-workspace\"}",
        "script run x",
        "search x",
        "sessions list",
        "share screens",
        "status set --state working",
        "tab group g1 unsave",
        "terminal alpha send --text ls",
        "usage-patterns",
        "video open x",
        "workspace create --name x",
        "workspace list",
    ];
    names.extend(more.map(str::to_owned));
    names.retain(|name| !name.is_empty());
    names.iter().map(|name| name.split(' ').map(str::to_owned).collect()).collect()
}

/// Runs `check` over `commands` on every core, each worker with a Mac of its own.
fn walk(admits: bool, check: impl Fn(&ThisMac, &[String]) -> Option<String> + Sync) {
    let commands = commands();
    assert!(commands.len() > 800, "the tables are read: {}", commands.len());
    let next = std::sync::atomic::AtomicUsize::new(0);
    let wrong = Mutex::new(Vec::new());
    std::thread::scope(|scope| {
        for _ in 0..std::thread::available_parallelism().map_or(4, usize::from).min(16) {
            scope.spawn(|| {
                let mac = ThisMac::new(admits);
                loop {
                    let at = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    let Some(command) = commands.get(at) else { break };
                    let checked = std::panic::AssertUnwindSafe(|| check(&mac, command));
                    let why = std::panic::catch_unwind(checked)
                        .unwrap_or_else(|_| Some(format!("{command:?} did not end")));
                    if let Some(why) = why {
                        wrong.lock().unwrap().push(why);
                    }
                }
            });
        }
    });
    let wrong = wrong.into_inner().unwrap();
    assert!(wrong.is_empty(), "{} of them:\n{}", wrong.len(), wrong.join("\n"));
}

fn asked_here(asked: &[(&'static str, Value)]) -> Vec<String> {
    asked
        .iter()
        .filter(|(socket, _)| *socket != "there")
        .filter(|(socket, request)| !is_routing(socket, request))
        // The machine goes on in the request: it asks for something on that machine.
        .filter(|(_, request)| !request.to_string().contains("studio"))
        .map(|(socket, request)| format!("{socket}: {request}"))
        .collect()
}

/// `acp ls --machine NAME`: acpmux's own flag, for the sessions it knows of on that machine.
/// Leading, the flag is the CLI's, and the command is refused as any other.
fn acpmux_owns(args: &[&str]) -> bool {
    args.first() == Some(&"acp")
}

/// The commands that only print, for no machine at all.
fn prints_only(command: &[String]) -> bool {
    matches!(command.first().map(String::as_str), Some("help" | "version"))
}

#[test]
fn a_command_another_machine_refused_never_runs_on_this_one() {
    walk(false, |mac, command| {
        let words: Vec<&str> = command.iter().map(String::as_str).collect();
        for args in [
            [&["--json", "--machine", "studio"], words.as_slice()].concat(),
            [words.as_slice(), &["--machine", "studio"]].concat(),
        ] {
            if acpmux_owns(&args) {
                continue;
            }
            let (output, asked) = mac.cmux(&args);
            let here = asked_here(&asked);
            if !here.is_empty() || (output.status.success() && !prints_only(command)) {
                let out = String::from_utf8_lossy(&output.stdout);
                let out: String = out.chars().take(120).collect();
                return Some(format!("{args:?}: {} {here:?} {out:?}", output.status));
            }
        }
        None
    });
}

#[test]
fn a_command_another_machine_took_asks_nothing_of_this_one() {
    walk(true, |mac, command| {
        let words: Vec<&str> = command.iter().map(String::as_str).collect();
        let args = [&["--json", "--machine", "studio"], words.as_slice()].concat();
        let (_, asked) = mac.cmux(&args);
        let here = asked_here(&asked);
        (!here.is_empty()).then(|| format!("{args:?}: {here:?}"))
    });
}

/// The walk sees what it looks for: without `--machine` the commands do ask this machine.
#[test]
fn the_sockets_of_this_machine_are_the_ones_a_command_uses() {
    let mac = ThisMac::new(true);
    let (_, asked) = mac.cmux(&["workspace", "create", "--name", "x"]);
    assert!(!asked_here(&asked).is_empty(), "{asked:?}");
    let (_, asked) = mac.cmux(&["--machine", "studio", "workspace", "create", "--name", "x"]);
    assert!(asked.iter().any(|(socket, _)| *socket == "there"), "{asked:?}");
}

#[test]
fn a_machine_nobody_knows_is_refused() {
    let mac = ThisMac::new(true);
    for command in ["workspace create --name x", "tab list", "machine list"] {
        let mut args = vec!["--json", "--machine", "nowhere"];
        args.extend(command.split(' '));
        let (output, asked) = mac.cmux(&args);
        let said = String::from_utf8_lossy(&output.stderr);
        assert!(!output.status.success() && said.contains("selector.not_found"), "{said}");
        assert!(asked_here(&asked).is_empty(), "{asked:?}");
    }
}
