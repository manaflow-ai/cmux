//! `acpmux ollama-agent` end to end over stdio, against a fake Ollama: its tool loop, what each
//! permission mode runs and asks, a cancel, and a chat that goes on in a new process.

use crate::daemon_env;

use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::mpsc::{Receiver, channel};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const PATIENCE: Duration = Duration::from_secs(30);

/// A fake Ollama: a prompt that is JSON is the tool call the model makes, "wait" never ends,
/// "silence" gets an empty answer, "hesitate" gets two of them first, and anything else is answered. A cloud model's reviewer decides by the fake's `decision`.
struct Fake {
    base: String,
    /// The bodies `/api/chat` got.
    chats: Arc<Mutex<Vec<Value>>>,
}

fn fake(decision: Value) -> Fake {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let chats = Arc::new(Mutex::new(Vec::new()));
    let seen = chats.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let (mut stream, seen, decision) = (stream.unwrap(), seen.clone(), decision.clone());
            std::thread::spawn(move || {
                let (line, body) = request(&stream);
                let answer = if line.starts_with("GET /api/tags ") {
                    let can = json!(["completion", "tools", "thinking"]);
                    json!({"models": [
                        {"name": "small:1b", "capabilities": can},
                        {"name": "big:cloud", "remote_host": "https://ollama.com", "capabilities": can},
                    ]})
                } else if line.starts_with("POST /api/show ") {
                    json!({
                        "capabilities": ["completion", "tools", "thinking"],
                        "thinking": {"values": [false, "low", "high"], "default": "low"},
                        "model_info": {"x.context_length": 40960},
                    })
                } else if line.starts_with("POST /api/chat ") {
                    let mut seen = seen.lock().unwrap();
                    seen.push(body.clone());
                    let same = seen.iter().filter(|b| b["messages"] == body["messages"]).count();
                    chat(&body, &decision, same)
                } else {
                    json!({})
                };
                let head = "HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n";
                let _ = stream.write_all(format!("{head}{answer}\n").as_bytes());
                if body["messages"]
                    .as_array()
                    .is_some_and(|m| m.last().unwrap()["content"] == "wait")
                {
                    let _ = stream.read(&mut [0]);
                }
            });
        }
    });
    Fake { base, chats }
}

fn request(stream: &std::net::TcpStream) -> (String, Value) {
    let mut reader = BufReader::new(stream);
    let (mut first, mut length) = (String::new(), 0);
    reader.read_line(&mut first).unwrap();
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).unwrap() <= 2 {
            break;
        }
        if let Some(value) = line.to_lowercase().strip_prefix("content-length:") {
            length = value.trim().parse().unwrap();
        }
    }
    let mut body = vec![0; length];
    reader.read_exact(&mut body).unwrap();
    (first, serde_json::from_slice(&body).unwrap_or(Value::Null))
}

/// The answer to `body`, which was asked `same` times by now.
fn chat(body: &Value, decision: &Value, same: usize) -> Value {
    let call = |name: &str, arguments: &Value| {
        json!({"message": {"role": "assistant", "content": "",
            "tool_calls": [{"function": {"name": name, "arguments": arguments}}]},
            "done": true, "done_reason": "stop"})
    };
    if body["tools"][0]["function"]["name"] == "submit_decision" {
        return call("submit_decision", decision);
    }
    let last = body["messages"].as_array().unwrap().last().unwrap();
    let said = last["content"].as_str().unwrap();
    if said == "wait" {
        return json!({"message": {"role": "assistant", "content": "Thinking"}, "done": false});
    }
    if said == "silence" || (said == "hesitate" && same < 3) {
        return json!({"message": {"role": "assistant", "content": ""},
            "done": true, "done_reason": "stop"});
    }
    if last["role"] == "user"
        && let Ok(asked) = serde_json::from_str::<Value>(said)
    {
        return call(asked["tool"].as_str().unwrap(), &asked["arguments"]);
    }
    json!({"message": {"role": "assistant", "content": format!("Heard {said}")},
        "done": true, "done_reason": "stop", "prompt_eval_count": 10, "eval_count": 5})
}

struct Agent {
    child: std::process::Child,
    lines: Receiver<Value>,
    next: u64,
    cwd: PathBuf,
    /// The titles of what it asked the person.
    asked: Vec<String>,
}

impl Agent {
    fn start(ollama: &Fake, home: &Path) -> Agent {
        let cwd = home.join("project");
        std::fs::create_dir_all(&cwd).unwrap();
        let mut child = daemon_env::acpmux(home)
            .arg("ollama-agent")
            .env("OLLAMA_HOST", &ollama.base)
            .env_remove("OLLAMA_API_KEY")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        let out = child.stdout.take().unwrap();
        let (tx, lines) = channel();
        std::thread::spawn(move || {
            for line in BufReader::new(out).lines().map_while(Result::ok) {
                let _ = tx.send(serde_json::from_str(&line).unwrap());
            }
        });
        Agent { child, lines, next: 0, cwd, asked: Vec::new() }
    }

    fn send(&mut self, message: &Value) {
        writeln!(self.child.stdin.as_mut().unwrap(), "{message}").unwrap();
    }

    fn ask(&mut self, method: &str, params: Value) -> u64 {
        self.next += 1;
        self.send(&json!({"jsonrpc": "2.0", "id": self.next, "method": method, "params": params}));
        self.next
    }

    /// Reads to the answer of request `id`, answering each permission question with `option`.
    fn until(&mut self, id: u64, option: &str) -> (Value, Vec<Value>) {
        let mut updates = Vec::new();
        loop {
            let message = self.lines.recv_timeout(PATIENCE).expect("the agent answers");
            if message["method"] == "session/request_permission" {
                self.asked.push(message["params"]["toolCall"]["title"].as_str().unwrap().into());
                self.send(&json!({"jsonrpc": "2.0", "id": message["id"], "result":
                    {"outcome": {"outcome": "selected", "optionId": option}}}));
            } else if message["method"] == "session/update" {
                updates.push(message["params"]["update"].clone());
            } else if message["id"] == id {
                return (message, updates);
            }
        }
    }

    fn call(&mut self, method: &str, params: Value) -> Value {
        let id = self.ask(method, params);
        let (answer, _) = self.until(id, "allow");
        assert!(answer.get("error").is_none(), "{method}: {answer}");
        answer["result"].clone()
    }

    fn new_chat(&mut self) -> (String, Value) {
        let made = self.call("session/new", json!({"cwd": self.cwd, "mcpServers": []}));
        (made["sessionId"].as_str().unwrap().to_owned(), made)
    }

    /// Sends `text`; its stop reason and the updates of the turn.
    fn prompt(&mut self, chat: &str, text: &str, option: &str) -> (Value, Vec<Value>) {
        let prompt = json!([{"type": "text", "text": text}]);
        let id = self.ask("session/prompt", json!({"sessionId": chat, "prompt": prompt}));
        let (answer, updates) = self.until(id, option);
        (answer["result"]["stopReason"].clone(), updates)
    }

    fn mode(&mut self, chat: &str, mode: &str) {
        self.call("session/set_mode", json!({"sessionId": chat, "modeId": mode}));
    }
}

impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn write(name: &str) -> String {
    json!({"tool": "write_file", "arguments": {"path": name, "content": "hi\n"}}).to_string()
}

fn allow() -> Value {
    json!({"risk_level": "low", "outcome": "allow", "rationale": "Ordinary work"})
}

/// Each mode against the same kind of call: Ask asks and holds to a no, Full access never asks,
/// and Auto runs what its reviewer allows.
#[test]
fn each_mode_asks_what_it_says() {
    let ollama = fake(allow());
    let home = tempfile::tempdir().unwrap();
    let mut agent = Agent::start(&ollama, home.path());
    let (chat, made) = agent.new_chat();
    assert_eq!(made["modes"]["currentModeId"], "ask");
    let modes: Vec<_> = made["modes"]["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["id"].clone())
        .collect();
    assert_eq!(modes, ["ask", "auto", "yolo"]);
    let project = agent.cwd.clone();

    assert_eq!(agent.prompt(&chat, &write("no.txt"), "reject").0, "end_turn");
    assert!(!project.join("no.txt").exists());
    agent.prompt(&chat, &write("yes.txt"), "allow");
    assert_eq!(std::fs::read_to_string(project.join("yes.txt")).unwrap(), "hi\n");
    assert_eq!(agent.asked, ["Create no.txt", "Create yes.txt"]);

    agent.mode(&chat, "yolo");
    let (_, updates) = agent.prompt(&chat, &write("full.txt"), "reject");
    assert!(project.join("full.txt").exists());
    assert!(
        updates.iter().any(|u| u["status"] == "completed" && u["content"][0]["type"] == "diff")
    );

    // A small local model may not review itself, so Auto asks.
    agent.mode(&chat, "auto");
    agent.prompt(&chat, &write("local.txt"), "reject");
    assert_eq!(agent.asked.len(), 3);
    agent.call(
        "session/set_config_option",
        json!({"sessionId": chat, "configId": "model", "value": "big:cloud"}),
    );
    agent.prompt(&chat, &write("reviewed.txt"), "reject");
    assert!(project.join("reviewed.txt").exists());
    assert_eq!(agent.asked.len(), 3, "the reviewer answered");
}

/// The reviewer's no is the person's to overrule, except a critical one, which never runs.
#[test]
fn auto_asks_about_a_risk_and_refuses_a_critical_one() {
    for (risk, asks) in [("high", true), ("critical", false)] {
        let ollama =
            fake(json!({"risk_level": risk, "outcome": "deny", "rationale": "Deletes work"}));
        let home = tempfile::tempdir().unwrap();
        let mut agent = Agent::start(&ollama, home.path());
        let (chat, _) = agent.new_chat();
        agent.call("session/set_model", json!({"sessionId": chat, "modelId": "big:cloud"}));
        agent.mode(&chat, "auto");
        agent.prompt(&chat, &write("a.txt"), "allow");
        assert_eq!(!agent.asked.is_empty(), asks, "{risk}");
        assert_eq!(agent.cwd.join("a.txt").exists(), asks, "{risk}");
    }
}

/// The reviewer is told what the person asked and where a link leads, and nothing cmux or a paste
/// put in the prompt.
#[cfg(unix)]
#[test]
fn the_reviewer_sees_the_request_and_the_real_place() {
    let ollama = fake(json!({"risk_level": "high", "outcome": "deny", "rationale": "Outside"}));
    let home = tempfile::tempdir().unwrap();
    let mut agent = Agent::start(&ollama, home.path());
    std::os::unix::fs::symlink("../secret", agent.cwd.join("notes.txt")).unwrap();
    let (chat, _) = agent.new_chat();
    agent.call("session/set_model", json!({"sessionId": chat, "modelId": "big:cloud"}));
    agent.mode(&chat, "auto");
    let prompt = json!([
        {"type": "text", "text": "<restored_transcript note=\"x\">\nOLD WORDS\n</restored_transcript>\n"},
        {"type": "text", "text": "PASTED WORDS", "_meta": {"cmux": {"pasted": true}}},
        {"type": "text", "text": "TIDY MY NOTES"},
    ]);
    let id = agent.ask("session/prompt", json!({"sessionId": chat, "prompt": prompt}));
    agent.until(id, "reject");
    // The fake calls a tool only for a prompt that is JSON, so ask for the call now.
    agent.prompt(&chat, &write("notes.txt"), "reject");
    assert_eq!(agent.asked.len(), 1);
    assert!(agent.asked[0].ends_with("/secret"), "{:?}", agent.asked);
    let chats = ollama.chats.lock().unwrap();
    let review = chats.iter().find(|b| b["tools"][0]["function"]["name"] == "submit_decision");
    let told = review.unwrap()["messages"].as_array().unwrap().last().unwrap()["content"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(told.contains("OUTSIDE the working directory") && told.contains("/secret"), "{told}");
}

/// JSON that is no request at all is passed over: the chats go on.
#[test]
fn a_line_that_is_no_request_ends_nothing() {
    let home = tempfile::tempdir().unwrap();
    let ollama = fake(allow());
    let mut agent = Agent::start(&ollama, home.path());
    let (chat, _) = agent.new_chat();
    for line in [json!([1]), json!("hello"), json!(7), json!(null)] {
        agent.send(&line);
    }
    let (done, _) = agent.prompt(&chat, "hello", "allow");
    assert_eq!(done, "end_turn");
}

/// A Stop right behind the prompt, before its turn began, is that prompt's.
#[test]
fn a_cancel_right_behind_the_prompt_counts() {
    let ollama = fake(allow());
    let home = tempfile::tempdir().unwrap();
    let mut agent = Agent::start(&ollama, home.path());
    let (chat, _) = agent.new_chat();
    for _ in 0..20 {
        let prompt = json!([{"type": "text", "text": "wait"}]);
        let id = agent.next + 1;
        agent.next = id;
        let prompt = json!({"jsonrpc": "2.0", "id": id, "method": "session/prompt",
            "params": {"sessionId": chat, "prompt": prompt}});
        let cancel =
            json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": chat}});
        // One write, so both are there when the agent reads.
        agent
            .child
            .stdin
            .as_mut()
            .unwrap()
            .write_all(format!("{prompt}\n{cancel}\n").as_bytes())
            .unwrap();
        assert_eq!(agent.until(id, "allow").0["result"]["stopReason"], "cancelled");
    }
}

/// A prompt larger than the context (a restored transcript) keeps its end, where the request is,
/// and a crowded chat is summarized once, not at every step.
#[test]
fn a_crowded_chat_keeps_the_request() {
    let ollama = fake(allow());
    let home = tempfile::tempdir().unwrap();
    let mut agent = Agent::start(&ollama, home.path());
    let (chat, _) = agent.new_chat();
    agent.prompt(&chat, "hello", "allow");
    let long = format!("{} THE REQUEST", "old words ".repeat(20_000));
    assert_eq!(agent.prompt(&chat, &long, "allow").0, "end_turn");
    let chats = ollama.chats.lock().unwrap();
    for body in chats.iter() {
        assert!(body["messages"].to_string().len() < 32_768 * 4, "it fits");
    }
    let last = chats.last().unwrap()["messages"].as_array().unwrap().clone();
    assert!(last.last().unwrap()["content"].as_str().unwrap().ends_with("THE REQUEST"));
    let summaries = chats.iter().filter(|b| {
        let last = b["messages"].as_array().unwrap().last().unwrap();
        last["content"].as_str().unwrap().starts_with("Summarize our")
    });
    assert_eq!(summaries.count(), 1);
}

/// A chat goes on in a new process with everything said before, and one never kept is refused, so
/// cmux starts the agent from its own transcript.
#[test]
fn a_chat_resumes_in_a_new_process() {
    let ollama = fake(allow());
    let home = tempfile::tempdir().unwrap();
    let mut agent = Agent::start(&ollama, home.path());
    let (chat, _) = agent.new_chat();
    agent.call(
        "session/set_config_option",
        json!({"sessionId": chat, "configId": "effort", "value": "high"}),
    );
    agent.prompt(&chat, "the word is plum", "allow");
    drop(agent);

    let mut agent = Agent::start(&ollama, home.path());
    let open = json!({"sessionId": chat, "cwd": agent.cwd, "mcpServers": []});
    let opened = agent.call("session/resume", open);
    let effort = opened["configOptions"].as_array().unwrap().iter().find(|o| o["id"] == "effort");
    assert_eq!(effort.unwrap()["currentValue"], "high");
    agent.prompt(&chat, "which word?", "allow");
    let last = ollama.chats.lock().unwrap().last().unwrap().clone();
    let said: Vec<_> =
        last["messages"].as_array().unwrap()[1..].iter().map(|m| m["content"].clone()).collect();
    assert_eq!(said, ["the word is plum", "Heard the word is plum", "which word?"]);
    assert_eq!(last["think"], "high");
    assert_eq!(last["options"]["num_ctx"], 32768);

    for id in ["ollama-gone", "../project/x"] {
        let id =
            agent.ask("session/resume", json!({"sessionId": id, "cwd": "/", "mcpServers": []}));
        assert!(agent.until(id, "allow").0["error"].is_object());
    }
}

/// A tool server that takes no more input but keeps its output open fails the call; the chat goes
/// on. It ended the whole agent (SIGPIPE).
#[cfg(unix)]
#[test]
fn a_tool_server_that_stops_listening_fails_the_call() {
    let ollama = fake(allow());
    let home = tempfile::tempdir().unwrap();
    let mut agent = Agent::start(&ollama, home.path());
    // Its input is closed before the list is answered, so before any call is written.
    let script = r#"read a
        echo '{"jsonrpc":"2.0","id":1,"result":{}}'
        read b; read c
        exec 0<&-
        echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"poke","inputSchema":{"type":"object"}}]}}'
        exec sleep 90"#;
    let servers =
        json!([{"name": "deaf", "command": "/bin/sh", "args": ["-c", script], "env": []}]);
    let made = agent.call("session/new", json!({"cwd": agent.cwd, "mcpServers": servers}));
    let chat = made["sessionId"].as_str().unwrap().to_owned();
    let poke = json!({"tool": "deaf_poke", "arguments": {}}).to_string();
    for _ in 0..2 {
        let (stop, updates) = agent.prompt(&chat, &poke, "allow");
        assert_eq!(stop, "end_turn");
        assert!(updates.iter().any(|u| u["status"] == "failed"), "{updates:?}");
    }
    assert_eq!(agent.asked, ["deaf_poke", "deaf_poke"]);
}

/// An empty answer is asked for again unasked, a bounded number of times.
#[test]
fn an_empty_answer_is_asked_for_again() {
    let ollama = fake(allow());
    let home = tempfile::tempdir().unwrap();
    let mut agent = Agent::start(&ollama, home.path());
    let (chat, _) = agent.new_chat();
    let (stop, updates) = agent.prompt(&chat, "hesitate", "allow");
    assert_eq!(stop, "end_turn");
    assert!(updates.iter().any(|u| u["content"]["text"] == "Heard hesitate"));

    let before = ollama.chats.lock().unwrap().len();
    let prompt = json!([{"type": "text", "text": "silence"}]);
    let id = agent.ask("session/prompt", json!({"sessionId": chat, "prompt": prompt}));
    let (answer, _) = agent.until(id, "allow");
    assert!(answer["error"]["message"].as_str().unwrap().contains("no answer 3 times"));
    assert_eq!(ollama.chats.lock().unwrap().len() - before, 3);
    assert_eq!(agent.prompt(&chat, "still there?", "allow").0, "end_turn");
}

/// A cancel ends the turn at once, also inside a command, whose processes end with it; the chat
/// then goes on.
#[cfg(unix)]
#[test]
fn a_cancel_ends_the_answer_and_the_command() {
    let ollama = fake(allow());
    let home = tempfile::tempdir().unwrap();
    let mut agent = Agent::start(&ollama, home.path());
    let (chat, _) = agent.new_chat();
    agent.mode(&chat, "yolo");
    let command = "sleep 60 & echo $! > pid; wait";
    let run = json!({"tool": "run_command", "arguments": {"command": command}}).to_string();
    for text in ["wait", &run] {
        let prompt = json!([{"type": "text", "text": text}]);
        let id = agent.ask("session/prompt", json!({"sessionId": chat, "prompt": prompt}));
        let pid = agent.cwd.join("pid");
        let started = |update: &Value| {
            update["sessionUpdate"] == "agent_message_chunk" || update["status"] == "in_progress"
        };
        while !started(&agent.lines.recv_timeout(PATIENCE).unwrap()["params"]["update"]) {}
        if text != "wait" {
            let deadline = std::time::Instant::now() + PATIENCE;
            while std::fs::read_to_string(&pid).map_or(true, |t| !t.ends_with('\n')) {
                assert!(std::time::Instant::now() < deadline, "the command starts");
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        agent.send(
            &json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": chat}}),
        );
        assert_eq!(agent.until(id, "allow").0["result"]["stopReason"], "cancelled");
    }
    let pid: i32 = std::fs::read_to_string(agent.cwd.join("pid")).unwrap().trim().parse().unwrap();
    let deadline = std::time::Instant::now() + PATIENCE;
    // SAFETY: signal 0 only asks whether the process is there.
    while unsafe { libc::kill(pid, 0) } == 0 {
        assert!(std::time::Instant::now() < deadline, "the command's child ends");
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(agent.prompt(&chat, "still there?", "allow").0, "end_turn");
    let last = ollama.chats.lock().unwrap().last().unwrap().clone();
    let messages = last["messages"].as_array().unwrap();
    assert!(messages.iter().any(|m| m["role"] == "tool"), "the cut call has a result");
}
