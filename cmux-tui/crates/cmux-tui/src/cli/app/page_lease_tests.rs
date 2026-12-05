//! An agent's `cmux browser <tab> <input>` leases its tab on the browser host
//! before the app runs the input (Lawrence 2026-12-04: the CLI shows the same
//! border, badge and Take over card as `browser_repl_eval`). Driven through the
//! CLI's own run path against a fake app socket and a fake browser host.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::thread::JoinHandle;

use serde_json::{Value, json};

use super::super::{AppCommand, GlobalArgs, OutputMode, parse, run};
use super::TEST_HOST;

/// A fake socket: it answers each connection's one request line with
/// `answer` and records it, until the test's run is over
/// ([`Fake::requests`] sends the stop line). A connection that writes
/// nothing (a client that gave up before its request) is not recorded.
struct Fake {
    socket: PathBuf,
    handle: JoinHandle<Vec<Value>>,
}

/// The line that ends a fake's serving.
const STOP: &str = "{\"stop\":true}";

impl Fake {
    /// The requests it received, after the run.
    fn requests(self) -> Vec<Value> {
        let mut stop = std::os::unix::net::UnixStream::connect(&self.socket).unwrap();
        writeln!(stop, "{STOP}").unwrap();
        self.handle.join().unwrap()
    }
}

fn serve(name: &str, answer: impl Fn(&Value) -> Value + Send + 'static) -> Fake {
    let dir = cmux_unix_socket::short_test_dir(name);
    let socket = dir.path().join("s.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let handle = std::thread::spawn(move || {
        let mut received = Vec::new();
        for stream in listener.incoming() {
            let stream = stream.unwrap();
            let mut line = String::new();
            if BufReader::new(stream.try_clone().unwrap()).read_line(&mut line).unwrap_or(0) == 0 {
                continue;
            }
            if line.trim() == STOP {
                break;
            }
            let request: Value = serde_json::from_str(&line).unwrap();
            let mut reply = answer(&request);
            reply["id"] = request["id"].clone();
            let mut writer = stream;
            let _ = writeln!(writer, "{reply}");
            received.push(request);
        }
        drop(dir);
        received
    });
    Fake { socket, handle }
}

fn fake_app() -> Fake {
    serve("cmux-lease-app", |_| json!({"ok": true, "result": {"tab": "tab_01ab"}}))
}

/// A browser host whose lease step answers `error` (nil: the tab is leased).
fn fake_host(error: Option<&'static str>) -> Fake {
    serve("cmux-lease-host", move |request| match request["method"].as_str() {
        Some("browser.repl.open") => {
            json!({"result": {"session": request["params"]["session"], "created": true}})
        }
        _ => {
            json!({"result": {"error": error, "output": "", "session": request["params"]["session"]}})
        }
    })
}

fn global(socket: &Path) -> GlobalArgs {
    GlobalArgs {
        app_socket: Some(socket.to_path_buf()),
        output: OutputMode::Quiet,
        ..GlobalArgs::default()
    }
}

fn agent_click() -> AppCommand {
    let words = ["browser", "tab_01ab", "click", "#go", "--agent", "a12"];
    parse(&words.map(str::to_owned)).unwrap().unwrap()
}

fn run_with_host(host: Option<&Path>, app: &Path, command: AppCommand) -> i32 {
    TEST_HOST.with(|slot| *slot.borrow_mut() = host.map(Path::to_path_buf));
    let status = run(&global(app), command);
    TEST_HOST.with(|slot| *slot.borrow_mut() = None);
    status
}

#[test]
fn an_agents_click_leases_its_tab_on_the_browser_host_before_the_app_runs_it() {
    let (host, app) = (fake_host(None), fake_app());

    assert_eq!(run_with_host(Some(&host.socket), &app.socket, agent_click()), 0);

    let host = host.requests();
    assert_eq!(host.len(), 2, "the lease step opens the agent's session, then leases: {host:?}");
    assert_eq!(host[0]["method"], "browser.repl.open");
    let session = host[0]["params"]["session"].as_str().unwrap();
    assert!(session.starts_with("cli-a12"), "{session}");
    assert_eq!(host[0]["params"]["engine"], "cef");
    assert_eq!(host[0]["params"]["label"], "a12", "the page's badge names the agent");
    assert_eq!(host[1]["method"], "browser.repl.eval");
    assert_eq!(host[1]["params"]["session"], session);
    let code = host[1]["params"]["code"].as_str().unwrap();
    assert!(code.contains(r#"tabs.use("tab_01ab")"#), "{code}");
    let app = app.requests();
    assert_eq!(app.len(), 1, "{app:?}");
    assert_eq!(app[0]["method"], "browser.page.click");
}

#[test]
fn a_lease_refusal_keeps_the_agents_input_off_the_page() {
    for (error, code) in [
        ("lease.user_driving: frame.evaluate: the person took over this tab", "lease.user_driving"),
        (
            "lease.stale_after_hand_back: frame.evaluate: the person handed it back",
            "lease.stale_after_hand_back",
        ),
        (
            "lease.lease_held: frame.evaluate: another agent session holds this tab",
            "lease.lease_held",
        ),
    ] {
        let (host, app) = (fake_host(Some(error)), fake_app());

        assert_eq!(run_with_host(Some(&host.socket), &app.socket, agent_click()), 1, "{code}");

        assert_eq!(host.requests().len(), 2, "{code}");
        assert!(app.requests().is_empty(), "{code}: the click reached the app");
    }
}

#[test]
fn an_error_that_is_not_the_leases_lets_the_input_run() {
    // No such tab on the host (a tab it does not know), or no host at all.
    let (host, app) = (fake_host(Some("Error: tabs.use: no tab tab_01ab")), fake_app());
    assert_eq!(run_with_host(Some(&host.socket), &app.socket, agent_click()), 0);
    assert_eq!(host.requests().len(), 2);
    assert_eq!(app.requests()[0]["method"], "browser.page.click");

    let app = fake_app();
    assert_eq!(run_with_host(None, &app.socket, agent_click()), 0);
    assert_eq!(app.requests()[0]["method"], "browser.page.click");
}

#[test]
fn a_persons_click_and_an_agents_read_take_no_lease() {
    let person = AppCommand::Call {
        method: "browser.page.click",
        params: json!({"tab": "tab_01ab", "selector": "#go"}),
        timeout: None,
        pick: None,
    };
    let read = parse(&["browser", "tab_01ab", "snapshot", "--agent", "a12"].map(str::to_owned))
        .unwrap()
        .unwrap();
    for command in [person, read] {
        let (host, app) = (serve("cmux-lease-host", |_| json!({"result": null})), fake_app());
        assert_eq!(run_with_host(Some(&host.socket), &app.socket, command), 0);
        assert!(host.requests().is_empty(), "the host was asked for a lease");
        assert_eq!(app.requests().len(), 1);
    }
}
