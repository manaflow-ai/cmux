//! `cmux chat send` to a chat that moved to Cloud: the chat's own daemon refuses the prompt here,
//! and the bridge beside this `cmux` sends it on. The daemon is real; the app and the bridge stand
//! in.

use std::ffi::{OsStr, OsString};
use std::sync::{Arc, Mutex};

use super::*;

/// The bridge: notes the words of each run and answers as a turn that ended.
const BRIDGE: &str = r#"#!/usr/bin/env python3
import json, os, sys
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "runs"), "a") as runs:
    runs.write(json.dumps(sys.argv[1:]) + "\n")
print(json.dumps({"thread_id": "th_1", "session_id": "cv2_1", "sent": True, "state": "ended",
                  "reply": "from Cloud", "timed_out": False, "exit": 0}))
"#;

/// A bridge that knows no such chat.
const NO_SUCH_CHAT: &str = r#"#!/usr/bin/env python3
import json, os, sys
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "runs"), "a") as runs:
    runs.write(json.dumps(sys.argv[1:]) + "\n")
print(json.dumps({"error": "no chat", "code": "chat.not_found", "sent": False}))
sys.exit(5)
"#;

/// The app that owns `daemon`, signed in: names its sockets, who the bridge signs in as, and one VM.
/// Each action it is asked to run goes to `ran`.
fn signed_in_app(socket: &std::path::Path, daemon: &Daemon, ran: &Arc<Mutex<Vec<String>>>) {
    let ran = Arc::clone(ran);
    let listener = UnixListener::bind(socket).unwrap();
    let own = json!({"socket_path": daemon.dir.join("acpmux/acpmux.sock"),
                     "daemon_socket_path": daemon.socket});
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let (own, ran) = (own.clone(), Arc::clone(&ran));
            std::thread::spawn(move || {
                let mut writer = stream.try_clone().unwrap();
                for line in BufReader::new(stream).lines().map_while(Result::ok) {
                    let request: Value = serde_json::from_str(&line).unwrap_or(Value::Null);
                    let result = match request["method"].as_str() {
                        Some("agent.acpmux") => own.clone(),
                        Some("auth.token") => json!({"team": "owner", "access_token": "owner",
                            "api_origin": "https://owner.invalid", "expires_in": 3600}),
                        Some("action.run") => {
                            ran.lock().unwrap().push(request["params"].to_string());
                            json!({"action": request["params"]["action"], "ran": true, "waited": true,
                                   "result": {"account": {"signed_in": true},
                                              "machines": [{"machine_id": "vm-1", "title": "dev"}]}})
                        }
                        _ => Value::Null,
                    };
                    let response = json!({"id": request["id"], "ok": true, "result": result});
                    if writeln!(writer, "{response}").is_err() {
                        break;
                    }
                }
            });
        }
    });
}

/// A daemon with one chat that ran a turn, and a `cmux` with a bridge beside it.
struct Beside {
    daemon: Daemon,
    chat: String,
    root: tempfile::TempDir,
    /// What the app was asked to run.
    ran: Arc<Mutex<Vec<String>>>,
}

impl Beside {
    fn new(name: &str) -> Self {
        let daemon = machine(name);
        let chat = chat(&daemon, Some(&workspace(&daemon)));
        let hello = json!({"sessionId": chat, "prompt": [{"type": "text", "text": "hello"}]});
        let ran = Acp::connect(&daemon).call("session/prompt", hello);
        assert!(ran["error"].is_null(), "{ran}");
        let root = tempfile::tempdir().unwrap();
        let ran = Arc::default();
        signed_in_app(&root.path().join("app.sock"), &daemon, &ran);
        fs::copy(bin(), root.path().join("cmux")).unwrap();
        let bridge = root.path().join("cmux-cloud-v2-bridge");
        fs::write(&bridge, BRIDGE).unwrap();
        let runs = <fs::Permissions as PermissionsExt>::from_mode(0o755);
        fs::set_permissions(&bridge, runs).unwrap();
        Self { daemon, chat, root, ran }
    }

    /// `_acpmux/pause` with what the bridge says of the chat, on a connection of its own.
    fn pause(&self, in_cloud: Value) -> Acp {
        let mut acp = Acp::connect(&self.daemon);
        let paused =
            acp.call("_acpmux/pause", json!({"sessionId": self.chat, "inCloud": in_cloud}));
        assert!(paused["result"]["inCloud"].is_object(), "{paused}");
        acp
    }

    /// `cmux --json chat send CHAT <args>`, run beside the bridge: its exit, JSON and stderr.
    fn send(&self, args: &[&str]) -> (Option<i32>, Value, String) {
        let person = cmux(&self.daemon, None);
        let mut words: Vec<OsString> = person.get_args().map(OsStr::to_owned).collect();
        words.extend(["--app-socket".into(), self.root.path().join("app.sock").into()]);
        words.extend(["--json", "chat", "send", self.chat.as_str()].map(Into::into));
        let mut command = Command::new(self.root.path().join("cmux"));
        for (key, value) in person.get_envs() {
            match value {
                Some(value) => command.env(key, value),
                None => command.env_remove(key),
            };
        }
        let output = command.args(words).args(args).output().unwrap();
        let answer = serde_json::from_slice(&output.stdout)
            .unwrap_or_else(|_| json!({"unparsed": String::from_utf8_lossy(&output.stdout)}));
        (output.status.code(), answer, String::from_utf8_lossy(&output.stderr).into_owned())
    }

    /// The words of each run of the bridge.
    fn bridge_runs(&self) -> Vec<Vec<String>> {
        let runs = fs::read_to_string(self.root.path().join("runs")).unwrap_or_default();
        runs.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
    }
}

#[test]
fn a_prompt_to_a_chat_in_cloud_goes_there_and_says_so() {
    let at = Beside::new("send-in-cloud");
    at.pause(json!({"chatId": "mv_1", "threadId": "th_1"}));
    let (code, answer, said) = at.send(&["go on"]);
    assert_eq!(code, Some(0), "{answer} {said}");
    let answer = answer.get("data").unwrap_or(&answer);
    assert_eq!(answer["thread_id"], "th_1", "{answer}");
    assert_eq!(answer["session_id"], at.chat.as_str(), "{answer}");
    assert_eq!(said.lines().count(), 1, "{said}");
    assert!(said.contains("runs in Cloud now"), "{said}");
    let (code, answer, said) = at.send(&["-w", "and then"]);
    assert_eq!(code, Some(0), "{answer} {said}");
    let runs = at.bridge_runs();
    assert_eq!(runs.len(), 2, "{runs:?}");
    let plain = ["cloud", "send", "--no-model-login", "--json", "--", &at.chat, "go on"];
    assert_eq!(runs[0], plain);
    assert!(runs[1].contains(&"--wait".to_owned()), "{runs:?}");
    assert_eq!(runs[1].last().unwrap(), "and then");
    // The copy here heard nothing and ran nothing.
    let (_, read) = agents_chat(&at.daemon, None, &["read", &at.chat]);
    let read = read.to_string();
    assert!(read.contains("hello"), "{read}");
    assert!(!read.contains("go on") && !read.contains("and then"), "{read}");
}

/// `--on vm:NAME` for a chat Cloud v2 does not know: the VM's own route, as before the bridge.
#[test]
fn a_prompt_to_a_chat_on_a_vm_cloud_v2_does_not_know_goes_the_old_way() {
    let at = Beside::new("send-old-vm");
    let send = || at.send(&["--on", "vm:dev", "go on"]);
    let asked = || {
        let mut ran = at.ran.lock().unwrap();
        std::mem::take(&mut *ran).into_iter().filter(|run| run.contains("vm-1")).count()
    };
    // Cloud v2 has the chat: nothing is run on the VM itself.
    let (code, answer, said) = send();
    assert_eq!(code, Some(0), "{answer} {said}");
    assert_eq!((at.bridge_runs().len(), asked()), (1, 0));
    fs::write(at.root.path().join("cmux-cloud-v2-bridge"), NO_SUCH_CHAT).unwrap();
    let (_, answer, said) = send();
    assert!(!format!("{answer}{said}").contains("chat.not_found"), "{answer} {said}");
    assert_eq!(at.bridge_runs().len(), 2);
    assert!(asked() > 0, "the VM was not asked: {answer} {said}");
}

#[test]
fn a_prompt_to_a_chat_on_its_way_to_cloud_is_refused_and_goes_nowhere() {
    let at = Beside::new("send-moving");
    let _mover = at.pause(json!({"list": at.root.path().join("moves.json")}));
    let (code, answer, said) = at.send(&["go on"]);
    assert_ne!(code, Some(0), "{answer} {said}");
    assert!(format!("{answer}{said}").contains("moving to Cloud"), "{answer} {said}");
    assert!(at.bridge_runs().is_empty());
}

#[test]
fn a_prompt_to_a_chat_here_runs_no_bridge() {
    let at = Beside::new("send-here");
    let (code, answer, said) = at.send(&["-w", "go on"]);
    assert_eq!(code, Some(0), "{answer} {said}");
    assert!(!said.contains("Cloud"), "{said}");
    assert!(at.bridge_runs().is_empty());
}

/// What a send to a chat here costs, beside a command that sends nothing (manual, `--ignored`).
#[test]
#[ignore]
fn bench_a_send_to_a_chat_here() {
    let at = Beside::new("send-bench");
    let median = |mut times: Vec<Duration>| {
        times.sort();
        times[times.len() / 2].as_secs_f64() * 1000.0
    };
    let (mut sends, mut starts) = (Vec::new(), Vec::new());
    for run in 0..50 {
        // Each its own words, and under the daemon's 20 messages a minute to one chat.
        std::thread::sleep(Duration::from_millis(3_100));
        let start = Instant::now();
        let sent = at.send(&[&format!("go on {run}")]);
        sends.push(start.elapsed());
        assert_eq!(sent.0, Some(0), "{sent:?}");
        let start = Instant::now();
        assert!(Command::new(bin()).arg("--version").output().unwrap().status.success());
        starts.push(start.elapsed());
    }
    eprintln!("BENCH 50 runs: send {:.1} ms, --version {:.1} ms", median(sends), median(starts));
}
