use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::thread;

use serde_json::{Value, json};

use super::{
    NativeSshRequest, SshPlan, control_socket_path, name_caller, plan_ssh, rpc_params,
    split_ssh_destination, try_dispatch,
};

#[test]
fn split_ssh_destination_matches_swift_canonical_form() {
    assert_eq!(
        split_ssh_destination("austinwang@macbook-pro-171"),
        ("austinwang@macbook-pro-171".into(), None, "austinwang@macbook-pro-171".into())
    );
    assert_eq!(
        split_ssh_destination("ssh://Dev@Box.Example:2222/"),
        ("Dev@Box.Example".into(), Some(2222), "dev@box.example:2222".into())
    );
    let p1 = control_socket_path("austinwang@macbook-pro-171");
    let p2 = control_socket_path("ssh://austinwang@MacBook-Pro-171/");
    assert_eq!(p1, p2);
    assert!(p1.to_string_lossy().len() < 100);
}

#[test]
fn top_level_ssh_inside_cmux_next_opens_native_workspace() {
    let args = vec!["austinwang@macbook-pro-171".to_owned()];
    assert_eq!(
        plan_ssh(&args, true),
        SshPlan::OpenNative(NativeSshRequest {
            destination: "austinwang@macbook-pro-171".to_owned(),
            session: None,
            binary: None,
            state_dir: None,
            name: None,
            focus: true,
        })
    );
}

#[test]
fn top_level_ssh_outside_cmux_next_falls_through_to_tui() {
    let args = vec!["austinwang@macbook-pro-171".to_owned()];
    assert_eq!(plan_ssh(&args, false), SshPlan::PassThrough);
}

#[test]
fn explicit_tui_flag_strips_flag_and_runs_tui_even_inside_cmux_next() {
    let args = vec!["--tui".to_owned(), "austinwang@macbook-pro-171".to_owned()];
    assert_eq!(
        plan_ssh(&args, true),
        SshPlan::RunTui(vec!["austinwang@macbook-pro-171".to_owned()])
    );

    let trailing = vec!["austinwang@macbook-pro-171".to_owned(), "--tui".to_owned()];
    assert_eq!(
        plan_ssh(&trailing, true),
        SshPlan::RunTui(vec!["austinwang@macbook-pro-171".to_owned()])
    );
}

#[test]
fn tui_only_flags_stay_on_remote_cli_path() {
    for args in [
        vec!["host".to_owned(), "--headless".to_owned()],
        vec!["host".to_owned(), "--bench".to_owned()],
        vec!["host".to_owned(), "--upgrade".to_owned()],
        vec!["host".to_owned(), "--carrier".to_owned()],
        vec!["host".to_owned(), "--ssh".to_owned()],
        vec!["host".to_owned(), "--ssh-arg".to_owned(), "-v".to_owned()],
        vec!["host".to_owned(), "--repo".to_owned(), ".".to_owned()],
        vec!["--help".to_owned()],
        vec!["-h".to_owned()],
    ] {
        assert_eq!(plan_ssh(&args, true), SshPlan::PassThrough, "args={args:?}");
    }
}

#[test]
fn native_ssh_forwards_session_binary_state_dir_name_and_no_focus() {
    let args = vec![
        "dev@box".to_owned(),
        "--session".to_owned(),
        "work".to_owned(),
        "--remote-binary".to_owned(),
        "/usr/local/bin/cmux".to_owned(),
        "--remote-state-dir".to_owned(),
        "/tmp/state".to_owned(),
        "--name".to_owned(),
        "Dev Box".to_owned(),
        "--no-focus".to_owned(),
    ];
    let plan = plan_ssh(&args, true);
    let SshPlan::OpenNative(req) = plan else {
        panic!("expected OpenNative, got {plan:?}");
    };
    assert_eq!(
        rpc_params(&req),
        json!({
            "destination": "dev@box",
            "session": "work",
            "binary": "/usr/local/bin/cmux",
            "state_dir": "/tmp/state",
            "name": "Dev Box",
            "focus": false,
            "new_workspace": true,
        })
    );
}

/// A cmux terminal has no `CMUX_WORKSPACE_ID`: it names itself, and the app finds its workspace.
#[test]
fn the_calling_terminal_is_named_only_when_known() {
    let mut params = json!({"destination": "dev@box"});
    name_caller(&mut params, |_| None);
    assert_eq!(params, json!({"destination": "dev@box"}));
    name_caller(&mut params, |key| (key == "CMUX_TUI_TERMINAL_ID").then(|| "term_1".to_owned()));
    assert_eq!(params, json!({"destination": "dev@box", "caller": {"terminal_id": "term_1"}}));
}

#[test]
fn remote_ssh_never_intercepts_as_native() {
    let mut args = vec!["remote".to_owned(), "ssh".to_owned(), "dev@box".to_owned()];
    assert_eq!(try_dispatch(&mut args), None);
    assert_eq!(args, vec!["remote", "ssh", "dev@box"]);
}

#[test]
fn try_dispatch_strips_tui_flag_in_place() {
    let mut args = vec!["ssh".to_owned(), "--tui".to_owned(), "dev@box".to_owned()];
    assert_eq!(try_dispatch(&mut args), None);
    assert_eq!(args, vec!["ssh", "dev@box"]);
}

#[test]
fn try_dispatch_with_app_socket_calls_remote_ssh_rpc() {
    let dir = tempfile::tempdir().unwrap();
    let sock_path = dir.path().join("app.sock");
    let listener = UnixListener::bind(&sock_path).unwrap();

    let server = thread::spawn(move || {
        // The reachability probe connects first and sends nothing.
        let (stream, line) = loop {
            let (stream, _) = listener.accept().unwrap();
            let mut line = String::new();
            BufReader::new(stream.try_clone().unwrap()).read_line(&mut line).unwrap();
            if !line.is_empty() {
                break (stream, line);
            }
        };
        let req: Value = serde_json::from_str(&line).unwrap();
        let reply = json!({
            "id": req["id"],
            "ok": true,
            "result": {
                "machine_id": "ssh:dev@box",
                "name": "box",
                "destination": "dev@box",
                "status": "connecting",
            }
        });
        let mut writer = stream;
        writeln!(writer, "{reply}").unwrap();
        req
    });

    let mut args = vec![
        "--app-socket".to_owned(),
        sock_path.to_string_lossy().into_owned(),
        "--quiet".to_owned(),
        "ssh".to_owned(),
        "dev@box".to_owned(),
    ];
    let result = try_dispatch(&mut args);
    assert_eq!(result, Some(0));

    let received = server.join().unwrap();
    assert_eq!(received["method"], "remote.ssh");
    assert_eq!(received["params"]["destination"], "dev@box");
    assert_eq!(received["params"]["new_workspace"], true);
    assert_eq!(received["params"]["focus"], true);
}
