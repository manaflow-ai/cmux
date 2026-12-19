//! `acpmux send --no-wait` given no `--timeout` gives up on a daemon that never answers.
//!
//! Before, the hand-off had no deadline: on 2026-11-26 a `send --no-wait` to a hung daemon held
//! its caller until the caller killed it at 120 s (exit 124), with no word of where it stopped.
//! Now the hand-off has 60 s and the send exits with an error naming the deadline.
//!
//! The daemon here is a stand-in that says hello and then answers nothing: the connection is up,
//! the hand-off never returns.
#![cfg(unix)]

use crate::daemon_env;
// This process starts no agent.

use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::path::PathBuf;
use std::time::{Duration, Instant};

fn scratch(tag: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join(format!("snwh-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(daemon_env::home(&dir)).unwrap();
    dir
}

/// Accepts connections and answers each one's `initialize`; every other request is read and left
/// unanswered, as by a daemon whose request handling is stuck.
fn hung_daemon(listener: UnixListener) {
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            std::thread::spawn(move || {
                let Ok(mut out) = stream.try_clone() else { return };
                for line in BufReader::new(stream).lines() {
                    let Ok(line) = line else { return };
                    let Ok(msg) = serde_json::from_str::<Value>(&line) else { continue };
                    if msg.get("method").and_then(Value::as_str) != Some("initialize") {
                        continue;
                    }
                    let Some(id) = msg.get("id").cloned() else { continue };
                    let reply =
                        json!({"jsonrpc": "2.0", "id": id, "result": {"protocolVersion": 1}});
                    let _ = out.write_all(format!("{reply}\n").as_bytes());
                }
            });
        }
    });
}

#[test]
fn send_no_wait_without_a_timeout_gives_up_on_a_hung_daemon() {
    let dir = scratch("hung");
    let socket = std::env::temp_dir().join(format!("snwh-{}.sock", std::process::id()));
    let _ = std::fs::remove_file(&socket);
    hung_daemon(UnixListener::bind(&socket).unwrap());

    let started = Instant::now();
    let mut child = daemon_env::acpmux(&dir)
        .env("ACPMUX_SOCKET", &socket)
        .args(["send", "--no-wait", "s-hung", "hello to a daemon that never answers"])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    // Past the 60 s hand-off bound with room for a loaded runner, well short of a test timeout.
    let deadline = started + Duration::from_secs(90);
    let status = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break status;
        }
        if Instant::now() > deadline {
            let _ = child.kill();
            let _ = child.wait();
            let _ = std::fs::remove_file(&socket);
            panic!("send --no-wait with no --timeout still waited on a hung daemon after 90 s");
        }
        std::thread::sleep(Duration::from_millis(100));
    };
    let out = child.wait_with_output().unwrap();
    let _ = std::fs::remove_file(&socket);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(!status.success(), "a send no daemon took reported success: {stderr:?}");
    assert!(stderr.contains("deadline"), "the error does not name the deadline: {stderr:?}");
}
