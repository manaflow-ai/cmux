//! An approval nobody answers (the timeout, or an interrupt) is withdrawn as Codex withdraws one,
//! with `serverRequest/resolved`, before its turn completes: without it the bridge kept the
//! approval open and the chat sat "waiting" after its turn had ended (a stress run's every slot
//! filled with such chats, 2026-12-04).

use std::io::{Read, Write};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use cmux_mock_codex::config::Config;
use cmux_mock_codex::server::Server;
use serde_json::{Value, json};

/// The client's lines, then a pause longer than the approval timeout, then the end of input.
struct SlowEnd {
    lines: std::io::Cursor<Vec<u8>>,
    paused: bool,
}

impl Read for SlowEnd {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.lines.read(buf)?;
        if n == 0 && !self.paused {
            self.paused = true;
            std::thread::sleep(Duration::from_millis(2500));
        }
        Ok(n)
    }
}

#[derive(Clone, Default)]
struct Shared(Arc<Mutex<Vec<u8>>>);

impl Write for Shared {
    fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner).extend_from_slice(b);
        Ok(b.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[test]
fn an_unanswered_approval_is_withdrawn_before_its_turn_completes() {
    let out = Shared::default();
    let cfg = Config {
        speed: 50.0,
        approval_timeout: Some(Duration::from_millis(500)),
        ..Config::default()
    };
    let server = Server::new(out.clone(), cfg);
    let lines = [
        json!({"id": 1, "method": "initialize", "params": {}}),
        json!({"id": 2, "method": "thread/start", "params": {"cwd": "/nowhere"}}),
        json!({"id": 3, "method": "turn/start", "params": {"threadId": "t", "input": [{"type": "text", "text": "go (mock:approval)"}]}}),
    ];
    let input: String = lines.iter().map(|l| format!("{l}\n")).collect();
    server.serve(std::io::BufReader::new(SlowEnd {
        lines: std::io::Cursor::new(input.into_bytes()),
        paused: false,
    }));
    let text =
        String::from_utf8(out.0.lock().map(|b| b.clone()).unwrap_or_default()).expect("utf8");
    let sent: Vec<Value> = text.lines().filter_map(|l| serde_json::from_str(l).ok()).collect();
    let asked = sent
        .iter()
        .position(|m| m["method"].as_str().is_some_and(|x| x.ends_with("requestApproval")))
        .expect("the turn asks for an approval");
    let ask_id = sent[asked]["id"].clone();
    let resolved = sent
        .iter()
        .position(|m| m["method"] == "serverRequest/resolved" && m["params"]["requestId"] == ask_id)
        .unwrap_or_else(|| panic!("the approval was never withdrawn:\n{text}"));
    let completed = sent
        .iter()
        .position(|m| m["method"] == "turn/completed")
        .unwrap_or_else(|| panic!("the turn never completed:\n{text}"));
    assert!(asked < resolved && resolved < completed, "{text}");
    assert_eq!(sent[completed]["params"]["turn"]["status"], "interrupted");
}
