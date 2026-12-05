//! `cmux feedback`, through the real binary against a loopback stand-in for
//! cmux.com (`CMUX_FEEDBACK_URL`): with no terminal and no `--yes` nothing is
//! sent; with `--yes` exactly the previewed report is posted, the home folder
//! written as `~`; a report the server finds a secret in exits 2.
#![cfg(unix)]

use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::os::unix::fs::symlink;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};
use std::sync::mpsc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::Value;

struct Env {
    dir: PathBuf,
}

impl Env {
    fn new(label: &str) -> Self {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir()
            .join(format!("cmux-feedback-{label}-{}-{stamp}", std::process::id()));
        fs::create_dir_all(dir.join("bin")).unwrap();
        symlink(env!("CARGO_BIN_EXE_cmux-tui"), dir.join("bin/cmux")).unwrap();
        Self { dir }
    }

    fn run(&self, url: &str, agent: bool, args: &[&str]) -> Output {
        let mut c = Command::new(self.dir.join("bin/cmux"));
        c.args(args)
            .current_dir(&self.dir)
            .env("LC_ALL", "C")
            .env("LANG", "C")
            .env("HOME", &self.dir)
            .env("CMUX_FEEDBACK_URL", url)
            .env_remove("CMUX_TUI_SOCKET")
            .env_remove("CMUX_SOCKET_PATH")
            .env_remove("CMUX_BUNDLE_ID")
            .env_remove("CMUX_TAG");
        let agents =
            ["CLAUDECODE", "CODEX_SANDBOX", "CODEX_THREAD_ID", "CURSOR_TRACE_ID", "GEMINI_CLI"];
        // A proxy would carry the loopback request elsewhere.
        let proxies = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy"];
        for name in agents.iter().chain(&proxies).chain(&["all_proxy"]) {
            c.env_remove(name);
        }
        if agent {
            c.env("CLAUDECODE", "1");
        }
        c.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        c.output().unwrap()
    }
}

impl Drop for Env {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

/// A one-request HTTP server: answers `status` with `answer`, and hands the
/// request body it got to the returned channel.
fn stand_in(status: u16, answer: &'static str) -> (String, mpsc::Receiver<Value>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/api/feedback", listener.local_addr().unwrap());
    let (sent, received) = mpsc::channel();
    std::thread::spawn(move || {
        let Ok((mut stream, _)) = listener.accept() else { return };
        stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut length = 0usize;
        let mut line = String::new();
        loop {
            line.clear();
            if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                break;
            }
            if let Some((name, value)) = line.split_once(':')
                && name.eq_ignore_ascii_case("content-length")
            {
                length = value.trim().parse().unwrap();
            }
        }
        let mut body = vec![0; length];
        reader.read_exact(&mut body).unwrap();
        let _ = sent.send(serde_json::from_slice(&body).unwrap_or(Value::Null));
        let reply = format!(
            "HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{answer}",
            answer.len()
        );
        stream.write_all(reply.as_bytes()).unwrap();
    });
    (url, received)
}

#[test]
fn without_a_terminal_or_yes_nothing_is_sent() {
    let env = Env::new("unconfirmed");
    let (url, received) = stand_in(201, r#"{"ok":true,"id":"r0","similarCount":0}"#);
    let out = env.run(
        &url,
        true,
        &["--json", "feedback", "The sidebar loses its width", "--type", "bug"],
    );
    assert_eq!(out.status.code(), Some(1), "{}", String::from_utf8_lossy(&out.stderr));
    let error: Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!(error["code"], "feedback.not_confirmed", "{error}");
    // The would-be report is in the answer, so an agent can show the person.
    let report = &error["details"]["report"];
    assert_eq!(report["title"], "The sidebar loses its width", "{error}");
    assert_eq!(report["type"], "bug");
    assert!(
        received.recv_timeout(Duration::from_millis(500)).is_err(),
        "a request reached the server"
    );

    // Plain text output says so too, with the preview.
    let out = env.run(&url, false, &["feedback", "The sidebar loses its width"]);
    assert_eq!(out.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("The sidebar loses its width") && stderr.contains("--yes"), "{stderr}");
    assert!(received.recv_timeout(Duration::from_millis(200)).is_err());
}

#[test]
fn yes_sends_exactly_the_report_with_home_as_tilde() {
    let env = Env::new("send");
    let (url, received) = stand_in(201, r#"{"ok":true,"id":"r1","similarCount":2}"#);
    let home = env.dir.to_str().unwrap().to_owned();
    let body = format!("cmux open {home}/work/app.txt fails");
    let out = env.run(
        &url,
        true,
        &[
            "--json",
            "feedback",
            "Open fails on a text file",
            "--body",
            &body,
            "--type",
            "feature",
            "--yes",
        ],
    );
    assert_eq!(out.status.code(), Some(0), "{}", String::from_utf8_lossy(&out.stderr));
    let answer: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(answer["sent"], true, "{answer}");
    assert_eq!(answer["id"], "r1");
    assert_eq!(answer["similarCount"], 2);

    let posted = received.recv_timeout(Duration::from_secs(5)).unwrap();
    assert_eq!(posted["title"], "Open fails on a text file", "{posted}");
    assert_eq!(posted["type"], "feature_request");
    assert_eq!(posted["body"], "cmux open ~/work/app.txt fails", "{posted}");
    assert!(!posted.to_string().contains(&home), "the home folder left the machine: {posted}");
    assert!(posted.get("email").is_none(), "{posted}");
    assert_eq!(posted["meta"]["agent"], "claude-code");
    assert_eq!(posted["meta"]["os"], std::env::consts::OS);
    assert!(posted["meta"]["cliVersion"].as_str().is_some_and(|v| !v.is_empty()), "{posted}");
    let mut keys: Vec<_> = posted.as_object().unwrap().keys().cloned().collect();
    keys.sort();
    assert_eq!(keys, ["body", "meta", "title", "type"], "{posted}");
}

#[test]
fn a_report_with_a_secret_exits_two() {
    let env = Env::new("secret");
    let (url, received) =
        stand_in(400, r#"{"error":"possible_secret","message":"looks like a key"}"#);
    let out = env.run(&url, false, &["--json", "feedback", "Key leaks in the log", "--yes"]);
    assert_eq!(out.status.code(), Some(2), "{}", String::from_utf8_lossy(&out.stderr));
    let error: Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!(error["code"], "feedback.possible_secret", "{error}");
    assert!(received.recv_timeout(Duration::from_secs(5)).is_ok());

    // A title outside 8-200 characters never reaches the server.
    let (url, received) = stand_in(201, "{}");
    let out = env.run(&url, false, &["feedback", "short", "--yes"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(received.recv_timeout(Duration::from_millis(200)).is_err());
}
