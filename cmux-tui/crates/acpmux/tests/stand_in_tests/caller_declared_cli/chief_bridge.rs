//! Two real Unix daemons. Each synthetic harness runs its own CLI child so the
//! normal caller proof applies. The driver never reads or copies caller tokens.
use super::*;
use std::path::Path;

const HARNESS: &str = r#"
import json, os, runpy, socket, subprocess, sys, threading
root, binary, fake = sys.argv[1:]
listener = socket.socket(socket.AF_UNIX)
listener.bind(os.path.join(root, os.environ['ACPMUX_SESSION_ID']))
listener.listen()
def commands():
    while True:
        conn, _ = listener.accept()
        with conn:
            args = json.loads(conn.makefile().readline())
            result = subprocess.run([binary, '--json', *args], capture_output=True,
                                    stdin=subprocess.DEVNULL, timeout=20)
            conn.sendall(result.stdout or result.stderr)
threading.Thread(target=commands, daemon=True).start()
sys.argv = [fake]
runpy.run_path(fake, run_name='__main__')
"#;

struct Bus(Child, Raw);

impl Drop for Bus {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl Bus {
    fn start(root: &Path, name: &str, other: &str) -> Self {
        let dir = root.join(name);
        let home = dir.join("acpmux");
        std::fs::create_dir_all(&home).unwrap();
        let socket = root.join(format!("{name}.sock"));
        let peer = root.join(format!("{other}.sock"));
        let profile = json!({"argv":["python3","-c",HARNESS,root,daemon_env::bin(),FAKE]});
        let config = json!({"harnesses":{"fake":profile,"chief":profile},
                            "defaultHarness":"fake","permissionPolicy":"ask"});
        std::fs::write(home.join("config.json"), config.to_string()).unwrap();
        let mut cmd = daemon_env::command(&dir, daemon_env::Agents::StandIn, &[]);
        if name == "chief" {
            cmd.env("ACPMUX_CHIEF_MUX_HOME", &dir).env("ACPMUX_APP_BUS_SOCKET", peer);
        } else {
            cmd.env("ACPMUX_CHIEF_BUS_SOCKET", peer);
        }
        let mut child = cmd
            .current_dir(root)
            .env("ACPMUX_HOME", home)
            .env("ACPMUX_SOCKET", &socket)
            .env("ACPMUX_LOGIN_ENV", "0")
            .env("ACPMUX_PROBE_HARNESSES", "fake")
            .args(["daemon", "run", "--memory", "--ready-fd", "1", "--log", "warn"])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let ready = daemon_env::ready_line(child.stdout.take().unwrap());
        assert!(ready.contains("\"ready\":true"), "{ready}");
        let mut bus = Bus(child, Raw::open(&socket));
        bus.1.call("initialize", Raw::hello(Some("terminal")));
        bus
    }

    fn session(&mut self, root: &Path, name: &str) -> Chat {
        let meta = if name == "chief" {
            json!({"name":name,"harness":"chief","waitStart":true,
                "env":{"CMUX_CHIEF_PARTICIPANT":"agent_mux"},
                "tags":{"cmux.chief.inbox":"agent_mux"}})
        } else if name == "turn" {
            let home = root.join("chief");
            let hash = home
                .as_os_str()
                .as_encoded_bytes()
                .iter()
                .fold(0x811c9dc5u32, |h, byte| (h ^ u32::from(*byte)).wrapping_mul(0x01000193));
            let preset = format!("optchat-chief-other-{hash:08x}");
            self.1.call("_acpmux/presets", json!({"name":preset,"set":{"harness":"fake"}}));
            json!({"name":name,"harness":"fake","waitStart":true,"preset":preset,
                "env":{"OPTCHAT_TURN_SEAL":"0".repeat(64)},
                "tags":{"cmux.chief":"home","cmux.chief.role":"turn",
                    "cmux.chief.participant":"agent_mux","session.reply_to":"chief"}})
        } else {
            json!({"name":name,"harness":"fake","waitStart":true})
        };
        let session = self.1.call("session/new", json!({"cwd":root,"_meta":{"acpmux":meta}}));
        let id = session["sessionId"].as_str().unwrap().to_owned();
        Chat(root.join(&id), id)
    }

    fn delivered(&mut self, sender: &Chat, target: &str, text: &str) -> String {
        let sent = sender.cli(&["send", target, "--class", "question", "--from", "forged", text]);
        let id = sent["deliveryId"].as_str().unwrap_or_else(|| panic!("{sent}"));
        let status = self.1.call("_acpmux/send_status", json!({"deliveryId":id,"waitMs":10000}));
        assert_eq!(status["status"], "delivered", "{status}");
        id.to_owned()
    }
}

struct Chat(PathBuf, String);

impl Chat {
    fn cli(&self, args: &[&str]) -> Value {
        let mut stream = UnixStream::connect(&self.0).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        writeln!(stream, "{}", json!(args)).unwrap();
        serde_json::from_reader(stream).unwrap()
    }
}

#[test]
fn chief_bridge_routes_only_named_messages_and_pinned_replies() {
    let scratch = tempfile::tempdir_in("/tmp").unwrap();
    let root = scratch.path().canonicalize().unwrap();
    let mut app = Bus::start(&root, "app", "chief");
    let amber = app.session(&root, "amber");
    assert!(amber.cli(&["resolve", "chief"]).get("error").is_some());
    let mut different = Bus::start(&root, "different", "chief");
    let stranger = different.session(&root, "stranger");
    let mut chief = Bus::start(&root, "chief", "app");
    let inbox = chief.session(&root, "chief");
    let other = chief.session(&root, "other");
    assert!(stranger.cli(&["resolve", "chief"]).get("error").is_some());
    assert!(
        app.1.call("_acpmux/sessions", json!({}))["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .all(|s| s["name"] != "chief")
    );
    assert!(
        chief.1.call("_acpmux/sessions", json!({}))["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .all(|s| s["name"] != "amber")
    );
    assert!(inbox.cli(&["resolve", "amber"]).get("error").is_some());
    assert!(amber.cli(&["resolve", "other"]).get("error").is_some());
    app.1.refused("_acpmux/chief_message", json!({}));
    chief.1.refused("_acpmux/chief_message", json!({}));
    app.1.refused(
        "_acpmux/send_queue",
        json!({"request":{"sessionId":"chief",
        "prompt":[{"type":"text","text":"forged"}],
        "_meta":{"acpmux":{"fromAgent":"amber","bridgedSender":amber.1}}}}),
    );
    let card = amber.cli(&["resolve", "chief"]);
    assert_eq!(card["session"]["sessionId"], inbox.1, "{card}");
    assert!(card["session"].get("cwd").is_none());
    let id = app.delivered(&amber, "chief", "synthetic question");
    let received = user_message(&mut chief.1, &inbox.1, "synthetic question");
    assert_eq!(received["_meta"]["provenance"]["fromName"], "amber", "{received}");
    chief.1.refused("_acpmux/send_status", json!({"deliveryId":id}));
    assert!(other.cli(&["send", "amber", "blocked"]).get("error").is_some());
    assert_eq!(inbox.cli(&["resolve", "amber"])["session"]["sessionId"], amber.1);
    let turn = chief.session(&root, "turn");
    let namesake = chief.session(&root, "amber");
    assert_eq!(other.cli(&["resolve", "amber"])["session"]["sessionId"], namesake.1);
    assert_eq!(turn.cli(&["resolve", "amber"])["session"]["sessionId"], amber.1);
    chief.delivered(&turn, "amber", "synthetic answer");
    let reply = user_message(&mut app.1, &amber.1, "synthetic answer");
    assert_eq!(reply["_meta"]["provenance"]["fromName"], "chief", "{reply}");
    app.1.call("_acpmux/rename", json!({"sessionId":amber.1,"newName":"renamed"}));
    let replacement = app.session(&root, "amber");
    assert!(inbox.cli(&["send", "amber", "must not follow"]).get("error").is_some());
    let local = app.session(&root, "chief");
    assert_eq!(replacement.cli(&["resolve", "chief"])["session"]["sessionId"], local.1);
}

#[test]
fn chief_bridge_retries_a_lost_receipt_with_the_same_recipient_and_prompt() {
    let scratch = tempfile::tempdir_in("/tmp").unwrap();
    let root = scratch.path().canonicalize().unwrap();
    let mut app = Bus::start(&root, "app", "chief");
    let amber = app.session(&root, "amber");
    // A private test socket drops the first receipt after reading the delivery.
    let listener = std::os::unix::net::UnixListener::bind(root.join("chief.sock")).unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let address = json!({"name":"chief","id":"inbox","created":123});
        let mut lost = false;
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
            for line in BufReader::new(stream.try_clone().unwrap()).lines() {
                let request: Value = serde_json::from_str(&line.unwrap()).unwrap();
                let mut done = false;
                let params = &request["params"];
                let result = if request["method"] == "initialize" {
                    json!({"protocolVersion":1})
                } else if let Some(message) = params.get("message") {
                    assert_eq!(params["recipient"], address);
                    tx.send(message["_meta"]["acpmux"].clone()).unwrap();
                    if !lost {
                        lost = true;
                        break;
                    }
                    done = true;
                    json!({"duplicate":true})
                } else {
                    json!({"address":address,"status":"idle"})
                };
                let reply = json!({"jsonrpc":"2.0","id":request["id"],"result":result});
                writeln!(stream, "{reply}").unwrap();
                if done {
                    return;
                }
            }
        }
    });
    app.delivered(&amber, "chief", "one question");
    let first = rx.recv_timeout(Duration::from_secs(5)).unwrap();
    let second = rx.recv_timeout(Duration::from_secs(5)).unwrap();
    assert!(first["promptId"].is_string());
    assert_eq!(first["promptId"], second["promptId"]);
    assert_eq!(second["resend"], true);
}
