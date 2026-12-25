//! `cmux vm ls`, `status`, `pause` and `resume` as a person runs them: the real binary against a
//! test server on the app's socket, which the other `vm` commands' tests share. Each run prints what the person sees, so a pull request can show it
//! (`cargo test -p cmux-tui --test it -- vm_ls_app:: --nocapture`).
#![cfg(unix)]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{Value, json};

/// A list row as the app's `cloudListMachines` answers it; `team` only for a shared team's VM.
pub(crate) fn row(id: &str, title: &str, status: &str, team: Option<&str>) -> Value {
    let mut row = json!({
        "machine_id": id, "target": format!("machine:{id}"), "title": title, "status": status,
        "owner": if team.is_some() { "team" } else { "personal" }, "created_by": "user_test",
        "created_at": "2026-12-20T10:00:00Z", "last_active_at": null, "error": null,
    });
    if let Some(team) = team {
        row["team"] = json!(team);
        row["team_id"] = json!("team_test");
    }
    row
}

/// The app's answer to one request over `machines`. `says` has an action's own answer (`{"cloud exec": {..}}`), which
/// may be an `error`; `runs` gets each action that names a machine, as `ACTION ID`.
fn answer(request: &Value, machines: &[Value], says: &Value, runs: &Mutex<Runs>) -> Value {
    let result = match request["method"].as_str() {
        Some("action.run") => {
            let params = &request["params"];
            let action = params["action"].as_str().unwrap_or_default().to_owned();
            let fields = if action.contains("list-machines") {
                json!({"loaded": true, "count": machines.len(), "machines": machines, "creating": [],
                       "account": {"signed_in": true, "user": "user_test"}, "last_error": null})
            } else {
                let asked = params.to_string();
                let machine = machines.iter().find(|row| {
                    asked.contains(&format!("\"machine:{}\"", row["machine_id"].as_str().unwrap()))
                });
                let Some(machine) = machine else {
                    return json!({"id": request["id"], "ok": false, "error": {
                        "code": "not_found", "message": "No such machine.", "data": {}}});
                };
                let id = machine["machine_id"].as_str().unwrap();
                // As the app does: a request sent again under its key (a dropped connection) is the same run.
                let key = params["idempotency_key"].as_str().unwrap_or_default().to_owned();
                let mut runs = runs.lock().unwrap();
                if !key.is_empty() && runs.iter().any(|(_, seen)| *seen == key) {
                    println!("[{action} {id} was sent again under its key]");
                } else {
                    runs.push((format!("{action} {id}"), key));
                }
                drop(runs);
                let said = &says[&action];
                if !said["error"].is_null() {
                    return json!({"id": request["id"], "ok": false, "error": said["error"]});
                }
                let mut fields = json!({"machine_id": id, "target": machine["target"],
                       "title": machine["title"], "status": machine["status"],
                       "state": machine["status"]});
                for (key, value) in said.as_object().into_iter().flatten() {
                    fields[key] = value.clone();
                }
                fields
            };
            json!({"action": action, "ran": true, "waited": true, "result": fields})
        }
        Some("cloud.machines") => json!({"machines": [], "loaded": false, "creations": []}),
        _ => json!({"pong": true}),
    };
    json!({"id": request["id"], "ok": true, "result": result})
}

/// Each run and the key it came under.
type Runs = Vec<(String, String)>;

/// The test server, until it is dropped.
pub(crate) struct App {
    pub(crate) dir: PathBuf,
    done: Arc<AtomicBool>,
    runs: Arc<Mutex<Runs>>,
}

impl App {
    fn start(machines: Vec<Value>) -> Self {
        Self::saying(machines, json!({}))
    }

    /// An app that has `machines` and answers the actions in `says` as given there.
    pub(crate) fn saying(machines: Vec<Value>, says: Value) -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let serial = NEXT.fetch_add(1, Ordering::Relaxed);
        let dir = Path::new("/tmp").join(format!("cmux-vmls-{}-{serial}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        let listener = UnixListener::bind(dir.join("app.sock")).unwrap();
        listener.set_nonblocking(true).unwrap();
        let done = Arc::new(AtomicBool::new(false));
        let ended = done.clone();
        let runs = Arc::new(Mutex::new(Vec::new()));
        let seen = runs.clone();
        std::thread::spawn(move || {
            while !ended.load(Ordering::Relaxed) {
                let Ok((stream, _)) = listener.accept() else {
                    std::thread::sleep(Duration::from_millis(5));
                    continue;
                };
                stream.set_nonblocking(false).unwrap();
                let (machines, says, seen) = (machines.clone(), says.clone(), seen.clone());
                std::thread::spawn(move || {
                    let mut reader = BufReader::new(stream.try_clone().unwrap());
                    let mut writer = stream;
                    let mut line = String::new();
                    while reader.read_line(&mut line).unwrap_or(0) > 0 {
                        let request: Value = serde_json::from_str(&line).unwrap();
                        line.clear();
                        if writeln!(writer, "{}", answer(&request, &machines, &says, &seen))
                            .is_err()
                        {
                            break;
                        }
                    }
                });
            }
        });
        Self { dir, done, runs }
    }

    /// The actions that named a machine since the last call, in order.
    pub(crate) fn ran(&self) -> Vec<String> {
        self.runs.lock().unwrap().drain(..).map(|(run, _)| run).collect()
    }

    /// `cmux vm WORDS`, with no terminal.
    pub(crate) fn command(&self, words: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
        command
            .arg("--app-socket")
            .arg(self.dir.join("app.sock"))
            .arg("vm")
            .args(words)
            .env("HOME", &self.dir)
            .env_remove("CMUX_TUI_TERMINAL_ID")
            .env_remove("CMUX_AGENT_SESSION")
            .env_remove("CMUX_TUI_SOCKET")
            .env_remove("CMUX_MUX_SOCKET")
            .stdin(Stdio::null());
        command
    }

    /// `cmux vm WORDS` to its end; what it printed is printed here too.
    pub(crate) fn output(&self, words: &[&str]) -> Output {
        let output = self.command(words).output().unwrap();
        println!(
            "$ cmux vm {}\n{}{}[exit {}]\n",
            words.join(" "),
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr),
            output.status.code().unwrap_or(-1)
        );
        output
    }

    /// `cmux vm WORDS`: its exit code and everything it printed.
    pub(crate) fn vm(&self, words: &[&str]) -> (i32, String) {
        let output = self.output(words);
        let text = String::from_utf8_lossy(&output.stdout).into_owned()
            + &String::from_utf8_lossy(&output.stderr);
        (output.status.code().unwrap_or(-1), text)
    }
}

impl Drop for App {
    fn drop(&mut self) {
        self.done.store(true, Ordering::Relaxed);
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn heads(text: &str) -> Vec<&str> {
    text.lines().next().unwrap_or_default().split_whitespace().collect()
}

#[test]
fn one_team_two_teams_and_none() {
    let mine = row("vm-a1", "dev", "running", None);
    let ours = row("vm-b2", "api", "paused", Some("Acme"));

    let (code, text) = App::start(vec![mine.clone()]).vm(&["ls"]);
    assert_eq!(code, 0, "{text}");
    assert_eq!(heads(&text), ["NAME", "ID", "STATUS", "CREATED", "DISK"]);

    let (code, text) = App::start(vec![ours, mine]).vm(&["ls"]);
    assert_eq!(code, 0, "{text}");
    assert_eq!(heads(&text), ["NAME", "ID", "TEAM", "STATUS", "CREATED", "DISK"]);
    let lines: Vec<&str> = text.lines().collect();
    assert!(lines[1].starts_with("api") && lines[1].contains("Acme"), "{text}");
    assert!(lines[2].starts_with("dev") && lines[2].contains("personal"), "{text}");

    let (code, text) = App::start(Vec::new()).vm(&["ls"]);
    assert_eq!(code, 0, "{text}");
    assert!(text.starts_with("No Cloud VMs."), "{text}");
}

#[test]
fn status_by_name_in_either_team_and_an_unknown_name() {
    let app = App::start(vec![
        row("vm-b2", "api", "paused", Some("Acme")),
        row("vm-a1", "dev", "running", None),
        row("vm-c3", "twin", "running", Some("Acme")),
        row("vm-d4", "twin", "running", None),
    ]);
    for (name, status) in [("api", "paused"), ("dev", "running")] {
        let (code, text) = app.vm(&["status", name]);
        assert_eq!(code, 0, "{text}");
        assert!(text.contains(&format!("State  {status}\n")), "{text}");
        assert_eq!(text.contains("Team   Acme\n"), name == "api", "{text}");
        assert!(!text.contains("result."), "{text}");
    }
    let (code, text) = app.vm(&["status", "nope"]);
    assert_ne!(code, 0, "{text}");
    assert!(text.contains("no Cloud VM of yours has the id or name nope"), "{text}");
    let (code, text) = app.vm(&["status", "twin"]);
    assert_ne!(code, 0, "{text}");
    assert!(text.contains("2 Cloud VMs are named twin"), "{text}");
}

#[test]
fn pause_and_resume_change_the_named_vm_and_all_leaves_a_teammates_running() {
    let mut theirs = row("vm-b2", "api", "running", Some("Acme"));
    theirs["created_by"] = json!("user_other");
    let app = App::start(vec![
        theirs,
        row("vm-a1", "dev", "running", None),
        row("vm-c3", "old", "paused", None),
    ]);
    for (words, ran) in [
        (["pause", "dev"], "cloud pause-machine vm-a1"),
        (["resume", "old"], "cloud resume-machine vm-c3"),
        (["pause", "api"], "cloud pause-machine vm-b2"),
        (["pause", "--all"], "cloud pause-machine vm-a1"),
    ] {
        let (code, text) = app.vm(&words);
        assert_eq!(code, 0, "{text}");
        assert_eq!(app.ran(), [ran], "{text}");
    }
    let (code, text) = app.vm(&["pause", "nope"]);
    assert_ne!(code, 0, "{text}");
    assert!(app.ran().is_empty(), "{text}");
}
