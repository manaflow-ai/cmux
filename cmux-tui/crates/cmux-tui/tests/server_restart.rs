//! `server restart` (HQ#7149 R4, the daemon swap): stop the session's owner
//! the way an update hands it off (no `--end-terminals`), wait for it to exit,
//! then start an owner from this binary. Terminal hosts outlive the old owner
//! and the new one adopts them, so a daemon edit reaches the running session
//! without ending a terminal: the same terminal incarnation keeps running,
//! with its scrollback, and answers new input.

#![cfg(any(target_os = "linux", target_os = "macos"))]

use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

struct Fixture {
    dir: PathBuf,
    socket: PathBuf,
    session: String,
}

impl Fixture {
    fn new(session: &str) -> Self {
        // Tests run in parallel threads of one process and can read the same
        // clock value: the counter keeps each fixture's directory its own.
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = PathBuf::from("/tmp").join(format!("cmux-rs-{}-{stamp}-{n}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        fs::create_dir(dir.join("home")).unwrap();
        Self { socket: dir.join("mux.sock"), session: session.into(), dir }
    }

    fn command(&self, action: &str, extra: &[&str]) -> Command {
        self.command_as(action, extra, true)
    }

    /// A `server` command, naming the session only when `named`: without it,
    /// the socket alone says which daemon.
    fn command_as(&self, action: &str, extra: &[&str], named: bool) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
        command.args(["server", action, "--json"]);
        if named {
            command.args(["--session", &self.session]);
        }
        command
            .arg("--socket")
            .arg(&self.socket)
            .args(extra)
            .env("HOME", self.dir.join("home"))
            .env("CFFIXED_USER_HOME", self.dir.join("home"))
            .env("CMUX_TUI_STATE_DIR", self.dir.join("state"))
            .env("CMUX_TUI_CONFIG", self.dir.join("config.json"))
            .env("CMUX_TUI_SHELL_INTEGRATION", "none")
            .env("SHELL", "/bin/sh");
        command
    }

    /// Whether a `server` command succeeded, and its result or JSON error
    /// (the last JSON line on stdout or stderr).
    fn run(&self, action: &str, extra: &[&str]) -> (bool, Value) {
        let output = self.command(action, extra).output().unwrap();
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);
        let stream = if output.status.success() { &stdout } else { &stderr };
        let last = stream.lines().rfind(|line| line.starts_with('{')).unwrap_or_default();
        let value: Value = serde_json::from_str(last).unwrap_or_else(|_| {
            panic!("server {action} printed no JSON: stdout {stdout:?} stderr {stderr:?}")
        });
        (output.status.success(), value)
    }

    fn server(&self, action: &str, extra: &[&str]) -> Value {
        let (success, value) = self.run(action, extra);
        assert!(success, "server {action} {extra:?} failed: {value}");
        value
    }

    fn request(&self, request: Value) -> Value {
        let stream = UnixStream::connect(&self.socket).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let mut stream = BufReader::new(stream);
        let mut request = request;
        request["id"] = json!(1);
        writeln!(stream.get_mut(), "{request}").unwrap();
        loop {
            let mut line = String::new();
            assert_ne!(stream.read_line(&mut line).unwrap(), 0, "closed during {request}");
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == 1 {
                assert_eq!(reply["ok"], true, "{request}: {reply}");
                return reply["data"].clone();
            }
        }
    }

    /// Starts an owner directly with `launch` (as the VM daemon of
    /// 2026-10-25 was started), not through `server ensure`, and reaps it
    /// when it exits so its pid never lingers as this test's zombie.
    fn start_owner(&self, launch: &[&str], env: &[(&str, &str)]) -> i32 {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
        command
            .args(["--headless", "--session", self.session.as_str(), "--socket"])
            .arg(&self.socket)
            .args(launch)
            .env("HOME", self.dir.join("home"))
            .env("CFFIXED_USER_HOME", self.dir.join("home"))
            .env("CMUX_TUI_STATE_DIR", self.dir.join("state"))
            .env("CMUX_TUI_CONFIG", self.dir.join("config.json"))
            .env("CMUX_TUI_SHELL_INTEGRATION", "none")
            .env("SHELL", "/bin/sh")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        for (key, value) in env {
            command.env(key, value);
        }
        let mut child = command.spawn().unwrap();
        let pid = i32::try_from(child.id()).unwrap();
        std::thread::spawn(move || child.wait());
        wait_for("the directly started owner", || UnixStream::connect(&self.socket).is_ok());
        pid
    }

    fn screen_has(&self, surface: &Value, text: &str) -> bool {
        let screen = self.request(json!({"cmd": "read-screen", "surface": surface}));
        screen["text"].as_str().is_some_and(|screen| screen.contains(text))
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.command("stop", &["--end-terminals"]).output();
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn wait_for(what: &str, mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(30);
    while !ready() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// Whether `pid` exists and is not a zombie its new parent has yet to reap.
fn running(pid: i32) -> bool {
    // SAFETY: signal 0 only checks that the pid exists.
    if unsafe { libc::kill(pid, 0) } != 0 {
        return false;
    }
    #[cfg(target_os = "linux")]
    if let Ok(stat) = fs::read_to_string(format!("/proc/{pid}/stat"))
        && let Some((_, rest)) = stat.rsplit_once(')')
    {
        return rest.split_whitespace().next() != Some("Z");
    }
    true
}

fn pid_of(value: &Value) -> i32 {
    i32::try_from(value["pid"].as_u64().unwrap_or_else(|| panic!("no pid in {value}"))).unwrap()
}

#[test]
fn restart_swaps_the_owner_and_keeps_its_terminals() {
    let fixture = Fixture::new("restart-keeps");
    let old = pid_of(&fixture.server("ensure", &[]));
    let created =
        fixture.request(json!({"cmd": "run", "argv": ["/bin/sh"], "new_workspace": true}));
    let (terminal, incarnation) =
        (created["terminal_id"].clone(), created["terminal_incarnation"].clone());
    fixture.request(
        json!({"cmd": "send", "surface": created["surface"], "text": "echo before-$((20+1))\n"}),
    );
    wait_for("the shell before the restart", || {
        fixture.screen_has(&created["surface"], "before-21")
    });

    let restarted = fixture.server("restart", &[]);
    let new = pid_of(&restarted);
    assert_ne!(new, old, "restart kept the old owner: {restarted}");
    assert!(!running(old), "the old owner {old} still runs after restart");
    assert_eq!(pid_of(&fixture.server("status", &[])), new);

    // Adopted, not respawned: the same incarnation, its scrollback, and input.
    let resolved = fixture.request(json!({"cmd": "resolve-terminal", "terminal_id": terminal}));
    assert_eq!(resolved["lifecycle"], "running", "{resolved}");
    assert_eq!(resolved["terminal_incarnation"], incarnation, "{resolved}");
    let surface = resolved["surface"].clone();
    assert!(fixture.screen_has(&surface, "before-21"), "scrollback lost across restart");
    fixture.request(json!({"cmd": "send", "surface": surface, "text": "echo after-$((40+2))\n"}));
    wait_for("the shell after the restart", || fixture.screen_has(&surface, "after-42"));
}

#[test]
fn a_restart_by_socket_alone_keeps_the_named_session() {
    let fixture = Fixture::new("restart-socket");
    let old = pid_of(&fixture.server("ensure", &[]));
    let created =
        fixture.request(json!({"cmd": "run", "argv": ["/bin/sh"], "new_workspace": true}));
    let (terminal, incarnation) =
        (created["terminal_id"].clone(), created["terminal_incarnation"].clone());

    let output = fixture.command_as("restart", &[], false).output().unwrap();
    assert!(output.status.success(), "restart by socket failed: {output:?}");
    let identity = fixture.request(json!({"cmd": "identify"}));
    assert_eq!(identity["session"], "restart-socket", "{identity}");
    assert_ne!(pid_of(&identity), old, "restart kept the old owner: {identity}");

    let resolved = fixture.request(json!({"cmd": "resolve-terminal", "terminal_id": terminal}));
    assert_eq!(resolved["lifecycle"], "running", "{resolved}");
    assert_eq!(resolved["terminal_incarnation"], incarnation, "{resolved}");
}

#[test]
fn restart_starts_an_owner_when_none_runs() {
    let fixture = Fixture::new("restart-absent");
    let started = fixture.server("restart", &[]);
    assert_eq!(pid_of(&fixture.server("status", &[])), pid_of(&started));
}

#[test]
fn restart_refuses_end_terminals() {
    let fixture = Fixture::new("restart-end");
    let (success, value) = fixture.run("restart", &["--end-terminals"]);
    assert!(!success, "restart --end-terminals succeeded: {value}");
}

/// The argv `pid` runs with, program first.
fn argv_of(pid: i32) -> Vec<String> {
    let output = Command::new("ps").args(["-ww", "-o", "args=", "-p", &pid.to_string()]).output();
    let line = String::from_utf8_lossy(&output.unwrap().stdout).trim().to_owned();
    line.split_whitespace().map(str::to_owned).collect()
}

/// The value after `flag` in `argv`.
fn flag_value<'a>(argv: &'a [String], flag: &str) -> Option<&'a str> {
    argv.iter().position(|arg| arg == flag).and_then(|at| argv.get(at + 1)).map(String::as_str)
}

/// cmux-ad i3: a restart of the VM daemon (started with `--term xterm-ghostty
/// --owner-host-fg #fdfff1 --owner-host-bg #272822`) started the new owner
/// without them, so new terminals got another TERM and default colors. The
/// new owner must start with the old one's launch flags and the launch
/// environment the spawn contract passes (here the app's apps directories).
#[test]
fn daemon_upgrade_restart_keeps_the_old_owners_launch_flags_and_environment() {
    let fixture = Fixture::new("restart-launch");
    let apps = fixture.dir.join("apps");
    let apps = apps.to_str().unwrap();
    let old = fixture.start_owner(
        &["--term", "xterm-ghostty", "--owner-host-fg", "#fdfff1", "--owner-host-bg", "#272822"],
        &[("CMUX_APPS_DIRS", apps)],
    );
    let created =
        fixture.request(json!({"cmd": "run", "argv": ["/bin/sh"], "new_workspace": true}));
    // A live lead terminal: its shell runs and answered before the restart.
    fixture.request(
        json!({"cmd": "send", "surface": created["surface"], "text": "echo before-$((20+1))\n"}),
    );
    wait_for("the shell before the restart", || {
        fixture.screen_has(&created["surface"], "before-21")
    });

    let restarted = fixture.server("restart", &[]);
    let new = pid_of(&restarted);
    assert_ne!(new, old, "restart kept the old owner: {restarted}");
    let argv = argv_of(new);
    assert_eq!(flag_value(&argv, "--term"), Some("xterm-ghostty"), "new owner argv {argv:?}");
    assert_eq!(flag_value(&argv, "--owner-host-fg"), Some("#fdfff1"), "new owner argv {argv:?}");
    assert_eq!(flag_value(&argv, "--owner-host-bg"), Some("#272822"), "new owner argv {argv:?}");
    #[cfg(target_os = "linux")]
    {
        let environ = fs::read(format!("/proc/{new}/environ")).unwrap();
        let wanted = format!("CMUX_APPS_DIRS={apps}");
        assert!(
            environ.split(|byte| *byte == 0).any(|entry| entry == wanted.as_bytes()),
            "new owner lost CMUX_APPS_DIRS"
        );
    }
    // The terminal is adopted as before: restart returns once it runs.
    let resolved =
        fixture.request(json!({"cmd": "resolve-terminal", "terminal_id": created["terminal_id"]}));
    assert_eq!(resolved["lifecycle"], "running", "{resolved}");
    assert_eq!(resolved["terminal_incarnation"], created["terminal_incarnation"], "{resolved}");
}

/// cmux-ad i3: `server restart` said "every terminal was kept" while the new
/// owner still adopted their hosts: right after it returned, a terminal read
/// lifecycle `adopting` (Linux fleet, steps c73722be and 1c1addbb). A
/// seamless upgrade returns only when every kept terminal runs again, and
/// its report counts them.
#[test]
fn daemon_upgrade_restart_returns_when_every_kept_terminal_runs() {
    let fixture = Fixture::new("restart-adopted");
    pid_of(&fixture.server("ensure", &[]));
    let mut kept = Vec::new();
    for at in 0..6 {
        let created =
            fixture.request(json!({"cmd": "run", "argv": ["/bin/sh"], "new_workspace": true}));
        let text = format!("echo kept-$((100+{at}))\n");
        fixture.request(json!({"cmd": "send", "surface": created["surface"], "text": text}));
        let shown = format!("kept-{}", 100 + at);
        wait_for("the shell before the restart", || {
            fixture.screen_has(&created["surface"], &shown)
        });
        kept.push(created["terminal_id"].clone());
    }

    let restarted = fixture.server("restart", &[]);
    let listed = fixture.request(json!({"cmd": "list-terminals"}));
    for terminal in &kept {
        let row = listed["terminals"]
            .as_array()
            .and_then(|rows| rows.iter().find(|row| row["terminal_id"] == *terminal))
            .unwrap_or_else(|| panic!("terminal {terminal} gone after restart: {listed}"));
        assert_eq!(row["lifecycle"], "running", "restart returned before adoption: {row}");
    }
    assert_eq!(restarted["terminals"]["running"], 6, "{restarted}");
}

/// Leo, 2026-11-24: "i thought this already happened [relaunch keeps agents
/// running in terminal tabs alive]". A relaunch keeps a terminal's agent: the
/// same process, its scrollback, and no tool call's bound in its environment.
/// A relaunch run by a bounded command (a timer, an agent's tool call) put
/// its `CMUX_DEADLINE` in the app's and the daemon's environment, the app
/// forwards its `CMUX_*` keys into every terminal it opens, and the fleet's
/// orphan reaper ends a process past its deadline (exit 143): the agents in
/// the terminal tabs were gone minutes after the relaunch.
#[test]
fn a_relaunch_keeps_a_terminal_agent_with_no_tool_call_bound() {
    let fixture = Fixture::new("restart-agent");
    let past = (SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() - 3600).to_string();
    let bounded = |action: &str| {
        let output = fixture
            .command(action, &[])
            .env("CMUX_DEADLINE", &past)
            .env("CMUX_DEADLINE_OWNER", "timer_run")
            .output()
            .unwrap();
        assert!(output.status.success(), "a bounded server {action} failed: {output:?}");
    };
    // The daemon is started by a bounded command, and the terminal is opened
    // the way the app opens one, its own CMUX_* keys in the launch env.
    bounded("ensure");
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0x200);
    let serial = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let terminal_id = format!("{:08x}00004000800{:013x}", std::process::id(), serial);
    let created = fixture.request(json!({
        "cmd": "new-tab", "terminal_id": terminal_id, "cols": 100, "rows": 24,
        "env": {"SHELL": "/bin/sh", "CMUX_DEADLINE": past, "CMUX_DEADLINE_OWNER": "glaeda-gh"},
        "shell_args": ["-c", "echo agent-pid=$$ bound=[${CMUX_DEADLINE-}${CMUX_DEADLINE_OWNER-}]; exec sleep 600"],
    }));
    let surface = created["surface"].clone();
    wait_for("the agent's first line", || fixture.screen_has(&surface, "agent-pid="));
    let screen = fixture.request(json!({"cmd": "read-screen", "surface": surface}));
    let text = screen["text"].as_str().unwrap_or_default().to_string();
    let line = text.lines().find(|line| line.contains("agent-pid=")).unwrap().to_string();
    assert!(line.contains("bound=[]"), "the agent inherited a tool call's bound: {line}");
    let agent: i32 = line
        .split("agent-pid=")
        .nth(1)
        .and_then(|rest| rest.split_whitespace().next())
        .and_then(|pid| pid.parse().ok())
        .unwrap_or_else(|| panic!("no pid in {line}"));
    // The reaper reads a process's initial environment.
    #[cfg(target_os = "linux")]
    {
        let environ = fs::read(format!("/proc/{agent}/environ")).unwrap();
        let environ = String::from_utf8_lossy(&environ);
        assert!(!environ.contains("CMUX_DEADLINE"), "the agent's environment holds a bound");
    }

    // The relaunch (an update's daemon swap), again by a bounded command.
    let resolved_before =
        fixture.request(json!({"cmd": "resolve-terminal", "terminal_id": terminal_id}));
    bounded("restart");
    assert!(running(agent), "the agent {agent} did not survive the relaunch");
    let resolved = fixture.request(json!({"cmd": "resolve-terminal", "terminal_id": terminal_id}));
    assert_eq!(resolved["lifecycle"], "running", "{resolved}");
    assert_eq!(
        resolved["terminal_incarnation"], resolved_before["terminal_incarnation"],
        "{resolved}"
    );
    assert!(
        fixture.screen_has(&resolved["surface"], &format!("agent-pid={agent}")),
        "scrollback lost"
    );
}

/// One connection that declares what a phone that keeps its list does, and asks several commands.
struct PhoneLine {
    stream: BufReader<UnixStream>,
    next: u64,
}

impl PhoneLine {
    fn open(fixture: &Fixture) -> Self {
        let stream = UnixStream::connect(&fixture.socket).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        let mut line = Self { stream: BufReader::new(stream), next: 1 };
        line.call(json!({"cmd": "set-client-info", "name": "restart-test", "kind": "ios",
            "device_kind": "iphone", "device_name": "restart-test", "device_id": "restart-test",
            "capabilities": ["conversation-tabs-v1", "agent-session-tabs-v1", "page-tabs-v1",
                "list-workspaces-omit-empty-v1", "list-workspaces-slim-v1",
                "list-workspaces-snapshot-v1", "list-workspaces-digest-v1"]}));
        line
    }

    /// The reply's `data` and the bytes of its line.
    fn call(&mut self, mut request: Value) -> (Value, usize) {
        self.next += 1;
        request["id"] = json!(self.next);
        writeln!(self.stream.get_mut(), "{request}").unwrap();
        loop {
            let mut line = String::new();
            assert_ne!(self.stream.read_line(&mut line).unwrap(), 0, "closed during {request}");
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == self.next {
                assert_eq!(reply["ok"], true, "{request}: {reply}");
                return (reply["data"].clone(), line.len());
            }
        }
    }

    /// The whole list as one page: its rows by id, each row's digest, the cursor, the bytes.
    fn list(&mut self) -> (Vec<Value>, Vec<String>, Value, usize) {
        let (page, bytes) =
            self.call(json!({"cmd": "list-workspaces", "limit": 100_000, "snapshot": true}));
        assert!(page.get("next").is_none(), "one page holds the test's list");
        let rows = page["workspaces"].as_array().unwrap().clone();
        let digests = digests_of(&page);
        assert_eq!(digests.len(), rows.len(), "a digest for each row: {page}");
        (rows, digests, json!({"epoch": page["epoch"], "seq": page["seq"]}), bytes)
    }
}

/// The 6-byte digests of a reply, as 8 base64 characters each.
fn digests_of(reply: &Value) -> Vec<String> {
    let text = reply["digests"].as_str().unwrap_or_default();
    text.as_bytes().chunks(8).map(|chunk| String::from_utf8_lossy(chunk).into_owned()).collect()
}

/// A phone kept its list; the daemon restarts (a real one: another process, the session read back
/// from disk); the phone's cursor is from the run before. The daemon says which rows there are
/// with a digest each, and the phone reads only the rows whose digest it does not hold: the list it
/// ends with is the daemon's, and it did not read the list again. Prints how many rows a real
/// restart makes differ (the runtime ids of screens, panes and tabs are given out again).
#[test]
fn a_kept_list_is_reconciled_by_digests_across_a_real_restart() {
    let fixture = Fixture::new("restart-kept-list");
    let old = pid_of(&fixture.server("ensure", &[]));
    let count = 24;
    for index in 0..count {
        let made =
            fixture.request(json!({"cmd": "run", "argv": ["/bin/sh"], "new_workspace": true}));
        if index % 3 == 0 {
            fixture.request(json!({"cmd": "rename-workspace", "workspace": made["workspace"],
                "name": format!("kept list {index}")}));
        }
    }
    let (kept, kept_digests, cursor, whole_bytes) = PhoneLine::open(&fixture).list();
    assert!(kept.len() >= count, "{} rows", kept.len());
    let id = |row: &Value| row["id"].as_u64().unwrap();
    let held = kept.iter().map(id).zip(kept_digests).collect::<std::collections::HashMap<_, _>>();

    let restarted = fixture.server("restart", &[]);
    assert_ne!(pid_of(&restarted), old, "restart kept the old owner: {restarted}");
    wait_for("the old owner to be gone", || !running(old));

    let mut phone = PhoneLine::open(&fixture);
    // While away: one rename after the restart.
    fixture.request(json!({"cmd": "rename-workspace", "workspace": id(&kept[1]), "name": "renamed after the restart"}));
    let (stale, stale_bytes) = phone
        .call(json!({"cmd": "list-workspaces", "limit": 100_000, "after": 0, "since": cursor}));
    assert_eq!(stale["since_stale"], true, "a cursor of the run before: {stale}");
    assert_ne!(stale["epoch"], cursor["epoch"], "another run, another epoch");
    let order =
        stale["order"].as_array().unwrap().iter().filter_map(Value::as_u64).collect::<Vec<_>>();
    let digests = digests_of(&stale);
    assert_eq!(digests.len(), order.len(), "{stale}");
    let differ = order
        .iter()
        .zip(&digests)
        .filter(|(id, digest)| held.get(id) != Some(digest))
        .map(|(id, _)| *id)
        .collect::<Vec<_>>();
    let mut read = std::collections::HashMap::new();
    let mut rows_bytes = 0;
    if !differ.is_empty() {
        let (page, bytes) =
            phone.call(json!({"cmd": "list-workspaces", "limit": 100_000, "rows": differ}));
        assert!(page.get("next").is_none(), "{page}");
        rows_bytes = bytes;
        for row in page["workspaces"].as_array().unwrap() {
            read.insert(id(row), row.clone());
        }
    }
    let by_id =
        kept.iter().map(|row| (id(row), row.clone())).collect::<std::collections::HashMap<_, _>>();
    let rebuilt = order
        .iter()
        .map(|id| read.get(id).or_else(|| by_id.get(id)).cloned().unwrap_or(Value::Null))
        .collect::<Vec<_>>();
    let (now, _, _, _) = PhoneLine::open(&fixture).list();
    // Which fields a restart changes in a row nobody touched.
    if let (Some(before), Some(after)) =
        (kept.get(2), now.iter().find(|row| id(row) == id(&kept[2])))
    {
        let mut paths = Vec::new();
        differing(before, after, String::new(), &mut paths);
        eprintln!("LIST-RESTART-FIELDS | {} |", paths.join(" ; "));
    }
    eprintln!(
        "LIST-RESTART | workspaces {} | rows that differ after a real restart {} (1 renamed) | digest reply {} bytes | rows reply {} bytes | whole list {} bytes |",
        now.len(),
        differ.len(),
        stale_bytes,
        rows_bytes,
        whole_bytes
    );
    assert_eq!(
        rebuilt, now,
        "the kept rows whose digest matched and the rows read are the daemon's list"
    );
    assert!(differ.contains(&id(&kept[1])), "the renamed row is read: {differ:?}");
}

/// The paths at which two JSON values differ, with both values (cut short).
fn differing(before: &Value, after: &Value, path: String, out: &mut Vec<String>) {
    match (before, after) {
        (Value::Object(a), Value::Object(b)) => {
            let keys = a.keys().chain(b.keys()).collect::<std::collections::BTreeSet<_>>();
            for key in keys {
                let (x, y) =
                    (a.get(key).unwrap_or(&Value::Null), b.get(key).unwrap_or(&Value::Null));
                differing(x, y, format!("{path}.{key}"), out);
            }
        }
        (Value::Array(a), Value::Array(b)) if a.len() == b.len() => {
            for (index, (x, y)) in a.iter().zip(b).enumerate() {
                differing(x, y, format!("{path}[{index}]"), out);
            }
        }
        _ if before != after => {
            let cut = |value: &Value| value.to_string().chars().take(40).collect::<String>();
            out.push(format!("{path}: {} -> {}", cut(before), cut(after)));
        }
        _ => {}
    }
}
