//! The mock behind the real Codex-to-ACP translator (`cmux-codex-acp`, what acpmux runs in
//! process), with no process and no pipes: the mock's output lines come back on a channel and are
//! fed to the translator, the translator's server lines go to the mock.

// Each test file uses its own part of the rig.
#![allow(dead_code)]

use std::io::Write;
use std::sync::Arc;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::{Duration, Instant};

use cmux_codex_acp::{Options, Out, Translator};
use cmux_mock_codex::config::Config;
use cmux_mock_codex::server::Server;
use serde_json::{Value, json};

/// A `Write` that sends each complete line.
pub struct Lines {
    tx: Sender<String>,
    buf: Vec<u8>,
}

impl Write for Lines {
    fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
        self.buf.extend_from_slice(b);
        while let Some(at) = self.buf.iter().position(|c| *c == b'\n') {
            let line: Vec<u8> = self.buf.drain(..=at).collect();
            let _ = self.tx.send(String::from_utf8_lossy(&line).trim_end().to_owned());
        }
        Ok(b.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

pub struct Rig {
    pub mock: Arc<Server<Lines>>,
    pub rx: Receiver<String>,
    pub tr: Translator,
    /// Every ACP line the translator sent the client.
    pub client: Vec<Value>,
}

impl Rig {
    pub fn new(scratch: &std::path::Path) -> Rig {
        let (tx, rx) = channel();
        // Fast: a turn's waits are a thousandth of their length.
        let cfg = Config { speed: 1000.0, scratch: scratch.to_path_buf(), ..Config::default() };
        let mock = Server::new(Lines { tx, buf: Vec::new() }, cfg);
        let tr = Translator::new(Options { generate_titles: false, ..Options::default() });
        let mut rig = Rig { mock, rx, tr, client: Vec::new() };
        let start = rig.tr.start();
        rig.route(start);
        rig.pump_until(Duration::from_secs(5), |_| false);
        rig
    }

    fn route(&mut self, outs: Vec<Out>) {
        for o in outs {
            match o {
                Out::Server(m) => self.mock.handle(&m),
                Out::Client(m) => self.client.push(m),
            }
        }
    }

    /// Feeds the mock's lines to the translator until `done` holds for a new client line or
    /// `limit` passes with nothing new. True when `done` held.
    pub fn pump_until(&mut self, limit: Duration, done: impl Fn(&Value) -> bool) -> bool {
        let mut last = Instant::now();
        loop {
            match self.rx.recv_timeout(Duration::from_millis(20)) {
                Ok(line) => {
                    last = Instant::now();
                    let Ok(v) = serde_json::from_str::<Value>(&line) else { continue };
                    let outs = self.tr.from_server(&v);
                    let before = self.client.len();
                    self.route(outs);
                    if self.client[before..].iter().any(&done) {
                        return true;
                    }
                }
                Err(_) if last.elapsed() > limit => return false,
                Err(_) => {}
            }
        }
    }

    pub fn send_client(&mut self, msg: Value) {
        let outs = self.tr.from_client(&msg);
        self.route(outs);
    }

    /// `session/new`; its session id.
    pub fn new_session(&mut self, id: i64) -> String {
        self.new_session_in(id, "/tmp/ws")
    }

    /// `session/new` in `cwd`; its session id.
    pub fn new_session_in(&mut self, id: i64, cwd: &str) -> String {
        self.send_client(
            json!({"id": id, "method": "session/new", "params": {"cwd": cwd, "mcpServers": []}}),
        );
        assert!(
            self.pump_until(Duration::from_secs(5), |m| m["id"] == id),
            "no session/new answer: {:#?}",
            self.client
        );
        let answer = self.client.iter().rev().find(|m| m["id"] == id).expect("answer").clone();
        answer["result"]["sessionId"]
            .as_str()
            .unwrap_or_else(|| panic!("no session id: {answer}"))
            .to_owned()
    }

    /// Sends a prompt and answers each permission request with `allow` (true: the first allow
    /// option; false: the first reject one) until the prompt's answer arrives. The answer.
    pub fn prompt(&mut self, id: i64, sid: &str, text: &str, allow: bool) -> Value {
        self.send_client(json!({"id": id, "method": "session/prompt", "params": {"sessionId": sid, "prompt": [{"type": "text", "text": text}]}}));
        let mut answered = 0;
        loop {
            let got = self.pump_until(Duration::from_secs(10), |m| {
                m["id"] == id || m["method"] == "session/request_permission"
            });
            assert!(
                got,
                "prompt {id} never ended: {:#?}",
                self.client.iter().rev().take(5).collect::<Vec<_>>()
            );
            if let Some(answer) =
                self.client.iter().rev().find(|m| m["id"] == id && m.get("method").is_none())
            {
                return answer.clone();
            }
            let asks: Vec<Value> = self
                .client
                .iter()
                .filter(|m| m["method"] == "session/request_permission")
                .cloned()
                .collect();
            for ask in asks.iter().skip(answered) {
                let want = if allow { "allow" } else { "reject" };
                let option = ask["params"]["options"]
                    .as_array()
                    .and_then(|o| {
                        o.iter().find(|o| o["kind"].as_str().is_some_and(|k| k.starts_with(want)))
                    })
                    .and_then(|o| o["optionId"].as_str())
                    .expect("an option")
                    .to_owned();
                self.send_client(json!({"id": ask["id"], "result": {"outcome": {"outcome": "selected", "optionId": option}}}));
            }
            answered = asks.len();
        }
    }

    /// The `sessionUpdate` kinds the client got for `sid`.
    pub fn updates(&self, sid: &str) -> Vec<Value> {
        self.client
            .iter()
            .filter(|m| m["method"] == "session/update" && m["params"]["sessionId"] == sid)
            .map(|m| m["params"]["update"].clone())
            .collect()
    }
}
