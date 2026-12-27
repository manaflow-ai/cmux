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
        let output = end.recv_timeout(Duration::from_secs(20)).unwrap_or_else(|_| {
            let state = process_state(pid);
            // SAFETY: a child of this process that nobody waited for yet.
            unsafe { libc::kill(pid as i32, libc::SIGKILL) };
            let asked = self.asked.lock().unwrap().clone();
            panic!("cmux {args:?} did not end; asked: {asked:?}\n{state}")
        });
        (output, self.asked.lock().unwrap().clone())
    }
}

/// What each thread of the process `pid` does, for the report of a command that did not end.
fn process_state(pid: u32) -> String {
    let read = |path: PathBuf| {
        std::fs::read_to_string(path).unwrap_or_else(|error| error.to_string()).trim().to_owned()
    };
    let proc = PathBuf::from(format!("/proc/{pid}"));
    if !proc.exists() {
        let ps = Command::new("/bin/ps").args(["-M", "-p", &pid.to_string()]).output();
        return ps.map(|ps| String::from_utf8_lossy(&ps.stdout).into_owned()).unwrap_or_default();
    }
    let mut lines =
        vec![format!("load {}", read("/proc/loadavg".into())), read(proc.join("status"))];
    for task in std::fs::read_dir(proc.join("task")).into_iter().flatten().flatten() {
        let part = |name: &str| read(task.path().join(name));
        lines.push(format!(
            "{}: wchan {} syscall {} stat {}",
            part("comm"),
            part("wchan"),
            part("syscall"),
            part("stat")
        ));
    }
    for fd in std::fs::read_dir(proc.join("fd")).into_iter().flatten().flatten() {
        lines.push(format!("{:?} -> {:?}", fd.file_name(), std::fs::read_link(fd.path())));
    }
    lines.join("\n")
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
    names.extend(WITH_ARGUMENTS.iter().map(|line| (*line).to_owned()));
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
        .filter(|(_, request)| !["studio", KEY].iter().any(|id| request.to_string().contains(id)))
        .map(|(socket, request)| format!("{socket}: {request}"))
        .collect()
}

/// Reads here by a command that takes the machine itself: `acp ls --machine NAME` asks this
/// machine's acpmux for the sessions it knows of there, and `agent move CHAT --machine NAME`
/// looks for the chat it moves from here.
fn its_own_read(args: &[&str], line: &str) -> bool {
    let reads: &[&str] = match args.iter().position(|word| *word == "move") {
        Some(1..) if args.contains(&"agent") => {
            &["snapshot.get", "agent.acpmux", "_acpmux/peers", "_acpmux/sessions"]
        }
        _ if args[0].starts_with('-') => &[],
        _ => &["_acpmux/status", "_acpmux/sessions"],
    };
    reads.iter().any(|read| line.contains(&format!("\"method\":\"{read}\"")))
}

/// The commands that only print, for no machine at all.
fn prints_only(command: &[String]) -> bool {
    matches!(command.first().map(String::as_str), Some("help" | "version" | "completion"))
}

/// Commands that do something else once they have their arguments.
const WITH_ARGUMENTS: &[&str] = &[
    "acp rm alpha",
    "acp send alpha hi",
    "action run workspace.new",
    "agent hook emit --agent claude --event stop --deadline-ms 500",
    "agent new -n q -d",
    "agent open alpha",
    "agent rm alpha",
    "agent send alpha hi",
    "agent start hi",
    "agent stop alpha",
    "apps run x",
    "attention list",
    "chat send alpha hi",
    "chat start hi",
    "chief new x",
    "completion zsh",
    "connect x",
    "daemon start",
    "daemon stop",
    "device add --yes",
    "device invite",
    "device remove peer:x --yes",
    "device x show",
    "forward x 1:127.0.0.1:1",
    "github gh pr",
    "host enable",
    "host serve",
    "hub status",
    "install-self",
    "known-daemons",
    "link ensure",
    "link init",
    "link show",
    "link start-chat pin",
    "login --device",
    "machine-agent",
    "raw operation workspace.create --mutation --params-json {}",
    "relay",
    "remote connect x",
    "remote exec x -- ls",
    "remote ssh x",
    "remote ssh x --tui",
    "repo hold",
    "run ls",
    "send alpha hi",
    "server start",
    "server stop",
    "session reset-state --yes",
    "settings set a b",
    "share start",
    "share stop",
    "ssh --tui x",
    "ssh x",
    "ssh x --headless",
    "ssh x --name y --no-focus",
    "ssh x --session s",
    "usage-patterns clear",
    "vm exec dev -- ls",
    "vm logout",
    "vm logout --provider claude",
    "wg status",
    "workflow run x",
];

/// `command` with `machine` in each place and spelling a person may type it, bare and with words
/// after it.
fn typed(command: &[String], machine: &str) -> Vec<Vec<String>> {
    let words: Vec<&str> = command.iter().map(String::as_str).collect();
    let end = words.iter().position(|word| *word == "--").unwrap_or(words.len());
    let (own, payload) = words.split_at(end);
    let (scope, verb) = own.split_at(1);
    let inline = format!("--machine={machine}");
    let flag = ["--machine", machine];
    [
        [&["--json"], &flag[..], own, payload].concat(),
        [own, &flag, payload].concat(),
        [&[inline.as_str()], own, &["x"], payload].concat(),
        [own, &["x", inline.as_str()], payload].concat(),
        [scope, &flag, verb, payload].concat(),
        [&["--quiet"], own, &["--name", "x"], &flag, payload].concat(),
        [&["-q"], own, &["--yes"], &flag, payload].concat(),
    ]
    .into_iter()
    .map(|line| line.into_iter().map(str::to_owned).collect())
    .collect()
}

/// The files below `dir`, but logs and the one that says which machine a name was.
fn files(dir: &std::path::Path) -> BTreeSet<PathBuf> {
    let mut found = BTreeSet::new();
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        if entry.path().is_dir() {
            found.extend(files(&entry.path()));
        } else {
            let name = entry.file_name().to_string_lossy().into_owned();
            let log = [".log", ".log.lock", "log.jsonl"].iter().any(|end| name.ends_with(end));
            if !log && name != "machine-names.json" {
                found.insert(entry.path());
            }
        }
    }
    found
}

#[test]
fn a_command_another_machine_refused_never_runs_on_this_one() {
    walk(false, |mac, command| {
        let mut lines = typed(command, KEY);
        lines.extend(typed(command, "studio").into_iter().take(2));
        let mut wrong = Vec::new();
        for args in lines {
            let args: Vec<&str> = args.iter().map(String::as_str).collect();
            let before = files(mac.dir.path());
            let ran = std::panic::AssertUnwindSafe(|| mac.cmux(&args));
            let (output, asked) = match std::panic::catch_unwind(ran) {
                Ok(ended) => ended,
                Err(why) => {
                    let why = why.downcast_ref::<String>().cloned().unwrap_or_default();
                    wrong.push(why);
                    continue;
                }
            };
            let mut here = asked_here(&asked);
            here.retain(|line| !its_own_read(&args, line));
            let made: Vec<_> = files(mac.dir.path()).difference(&before).cloned().collect();
            let ran = output.status.success() && !prints_only(command);
            if !here.is_empty() || ran || !made.is_empty() {
                let out = String::from_utf8_lossy(&output.stdout);
                let out: String = out.chars().take(120).collect();
                wrong.push(format!("{args:?}: {} {here:?} {made:?} {out:?}", output.status));
            }
        }
        (!wrong.is_empty()).then(|| wrong.join("\n"))
    });
}

#[test]
fn a_command_another_machine_took_asks_nothing_of_this_one() {
    walk(true, |mac, command| {
        let args = typed(command, KEY).swap_remove(0);
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        let (_, asked) = mac.cmux(&args);
        let here = asked_here(&asked);
        (!here.is_empty()).then(|| format!("{args:?}: {here:?}"))
    });
}

/// This machine's app answers no list of the account's machines or of its Cloud VMs, so `studio`
/// may mean one nobody sees here: a command that changes something needs the id, and one that
/// reads says so each time. The name is not kept.
#[test]
fn a_name_that_cannot_be_checked_changes_nothing_there() {
    let mac = ThisMac::new(true);
    let there =
        |asked: &[(&'static str, Value)]| asked.iter().any(|(socket, _)| *socket == "there");
    let raw = r#"{"id":1,"cmd":"identify"}"#;
    for command in [
        "workspace create --name x".split(' ').collect::<Vec<_>>(),
        "tab group g1 unsave".split(' ').collect(),
        "terminal alpha send --text ls".split(' ').collect(),
        "raw operation workspace.list".split(' ').collect(),
        "raw operation no.such.read".split(' ').collect(),
        vec!["raw", "command", "--request-json", raw],
        "terminal term_00000000000000000000000000000001 attach".split(' ').collect(),
    ] {
        let reads = command == ["raw", "operation", "workspace.list"];
        for _ in 0..2 {
            let (output, asked) = mac.cmux(&[&["--machine", "studio"], &command[..]].concat());
            let said = String::from_utf8_lossy(&output.stderr);
            assert_eq!(there(&asked), reads, "{command:?}: {asked:?}");
            assert_eq!(said.contains("--machine") && said.contains(KEY), !reads, "{said}");
        }
        let (_, asked) = mac.cmux(&[&["--machine", KEY], &command[..]].concat());
        assert!(there(&asked) || command.contains(&"attach"), "{command:?} by id: {asked:?}");
    }
    for _ in 0..2 {
        let (output, asked) = mac.cmux(&["--machine", "studio", "workspace", "list"]);
        let said = String::from_utf8_lossy(&output.stderr);
        assert!(there(&asked), "{asked:?}");
        assert!(said.contains("can't check"), "said each time: {said}");
    }
    let kept = mac.dir.path().join("home/state/machine-names.json");
    assert!(!kept.exists(), "a name is known only after a full check");
}

/// `vm logout --machine ID` signs that machine out: the alias `vm` to `cloud` keeps the id.
#[test]
fn an_alias_keeps_the_machine_of_a_command_that_takes_one() {
    let mac = ThisMac::new(true);
    for line in
        ["vm logout --machine vm_1", "--machine vm_1 vm logout", "machine logout --machine=vm_1"]
    {
        let (output, _) = mac.cmux(&line.split(' ').collect::<Vec<_>>());
        let said = String::from_utf8_lossy(&output.stderr);
        assert!(said.contains("AutoCloud"), "vm logout answers: {line}: {said}");
    }
}

/// The walk sees what it looks for: without `--machine` the commands do ask this machine.
#[test]
fn the_sockets_of_this_machine_are_the_ones_a_command_uses() {
    let mac = ThisMac::new(true);
    let (_, asked) = mac.cmux(&["workspace", "create", "--name", "x"]);
    assert!(!asked_here(&asked).is_empty(), "{asked:?}");
    let (_, asked) = mac.cmux(&["--machine", KEY, "workspace", "create", "--name", "x"]);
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
