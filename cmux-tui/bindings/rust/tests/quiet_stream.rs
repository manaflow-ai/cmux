//! A subscription that hears nothing for a while is still a subscription: `recv` waits for its next event (or its
//! closer, or the daemon closing it), not for the client's request timeout. With that timeout, every quiet stream
//! woke its reader each 10 s for a `Timeout` the reader then ignored: optchat-chief's `daemon-link` thread ran every
//! 10.0 s in an idle app (cmux20-bench 2026-12-02, System Trace).
#![cfg(unix)]

use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::time::{Duration, Instant};

/// A daemon that answers `subscribe`, then sends one event `quiet` later on that stream.
fn daemon(path: &std::path::Path, quiet: Duration) {
    let listener = UnixListener::bind(path).unwrap();
    std::thread::spawn(move || {
        for connection in listener.incoming() {
            let Ok(mut stream) = connection else { return };
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap_or(0) > 0 {
                    let request: Value = serde_json::from_str(&line).unwrap();
                    line.clear();
                    writeln!(stream, "{}", json!({"id": request["id"], "ok": true, "data": {}}))
                        .unwrap();
                    if request["cmd"] == "subscribe" {
                        std::thread::sleep(quiet);
                        writeln!(stream, "{}", json!({"event": "quiet-test-event"})).unwrap();
                    }
                }
            });
        }
    });
}

#[test]
fn a_quiet_subscription_waits_past_the_request_timeout() {
    let path = std::env::temp_dir().join(format!("cmux-sdk-quiet-{}.sock", std::process::id()));
    let _ = std::fs::remove_file(&path);
    let timeout = Duration::from_millis(200);
    daemon(&path, timeout * 4);
    let config = cmux::raw::ClientConfig::from_socket_path(&path).with_timeout(timeout);
    let mut client = cmux::raw::Client::connect(config).unwrap();
    let mut stream = client
        .subscribe(cmux::raw::SubscribeRequest {
            surface: cmux::raw::Optional::Missing,
            tree_events: cmux::raw::Optional::Missing,
        })
        .unwrap();
    let start = Instant::now();
    let event = stream.recv();
    let _ = std::fs::remove_file(&path);
    assert!(event.is_ok(), "a quiet stream ended its recv after {:?}: {event:?}", start.elapsed());
    assert!(start.elapsed() >= timeout * 3, "the event came early: {:?}", start.elapsed());
}
