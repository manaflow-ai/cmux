//! The server owns its turn threads: when its input ends (the bridge went away), it stops every
//! turn still playing and joins its thread before `serve` returns.

use std::io::Cursor;
use std::time::{Duration, Instant};

use cmux_mock_codex::config::Config;
use cmux_mock_codex::server::Server;
use serde_json::json;

#[test]
fn input_ending_stops_and_joins_running_turns() {
    // Real speed and a long turn with an approval: it would play for many seconds on its own.
    let cfg = Config { speed: 1.0, approval_timeout: None, ..Config::default() };
    let server = Server::new(std::io::sink(), cfg);
    let lines = [
        json!({"id": 1, "method": "initialize", "params": {}}),
        json!({"id": 2, "method": "thread/start", "params": {"cwd": "/nowhere"}}),
        json!({"id": 3, "method": "turn/start", "params": {"threadId": "t", "input": [{"type": "text", "text": "go (mock:long mock:approval)"}]}}),
        json!({"id": 4, "method": "turn/start", "params": {"threadId": "u", "input": [{"type": "text", "text": "go (mock:all)"}]}}),
    ];
    let input: String = lines.iter().map(|l| format!("{l}\n")).collect();
    let began = Instant::now();
    server.serve(Cursor::new(input));
    assert!(began.elapsed() < Duration::from_secs(3), "serve took {:?}", began.elapsed());
}
