//! The actual CLI against a private stand-in app socket. A failed diagnosis is still a report.
#![cfg(unix)]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::process::{Command, Stdio};

use serde_json::{Value, json};

#[test]
fn reports_survive_success_and_failure_in_both_modes() {
    for ok in [false, true] {
        for machine in [false, true] {
            let path = format!("/tmp/doctor-{}-{ok}-{machine}.sock", std::process::id());
            let listener = UnixListener::bind(&path).unwrap();
            let report = json!({
                "path": "/Pilot.app", "ok": ok,
                "checks": [{"name": "ping", "passed": ok, "detail": "test", "hint": "Answer ping"}]
            });
            let mut cli = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
            cli.args(["--app-socket", &path, "helper", "doctor", "Pilot"]);
            if machine {
                cli.arg("--json");
            }
            let child = cli
                .env_remove("CMUX_TUI_TERMINAL_ID")
                .env_remove("CMUX_AGENT_SESSION")
                .env("LC_ALL", "C")
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap();
            let answer = report.clone();
            let server = std::thread::spawn(move || {
                let (mut stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                let request: Value = serde_json::from_str(&line).unwrap();
                let reply = json!({"id": request["id"], "ok": true, "result": answer});
                writeln!(stream, "{reply}").unwrap();
                request
            });
            let output = child.wait_with_output().unwrap();
            std::fs::remove_file(&path).unwrap();
            assert_eq!(output.status.code(), Some(if ok { 0 } else { 1 }), "{output:?}");
            assert!(!output.stdout.is_empty(), "{output:?}");
            let request = server.join().unwrap();
            assert_eq!(request["method"], "remoteLayer.helpers.doctor");
            assert_eq!(request["params"]["helper"], "Pilot");
            if machine {
                assert_eq!(serde_json::from_slice::<Value>(&output.stdout).unwrap(), report);
            } else {
                let text = String::from_utf8(output.stdout).unwrap();
                assert!(text.contains(if ok { "PASS ping" } else { "FAIL ping" }), "{text}");
                assert_eq!(text.contains("Fix: Answer ping"), !ok, "{text}");
            }
        }
    }
}
