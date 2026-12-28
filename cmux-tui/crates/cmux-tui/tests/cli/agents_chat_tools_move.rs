//! Run MCP over the real CLI and verify which app supplies a move.

use super::*;

pub(super) fn mcp_command(
    mut command: Command,
    calls: &[(&str, Value)],
) -> (Vec<Value>, Vec<Value>) {
    let mut child = command
        // The person said yes to cmux's tools for the agents cmux starts (`agents.cmuxMcp` on), as
        // acpmux tells a chat it starts; without it `serve` is the off server (mcp.rs `refusal`).
        .env("CMUX_AGENT_TOOLS_ANSWER", "on")
        .args(["mcp", "serve", "--all-tools"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    let mut lines = vec![
        json!({"jsonrpc": "2.0", "id": "init", "method": "initialize",
               "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                          "clientInfo": {"name": "test", "version": "1"}}}),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
        json!({"jsonrpc": "2.0", "id": "list", "method": "tools/list"}),
    ];
    for (index, (name, arguments)) in calls.iter().enumerate() {
        lines.push(json!({"jsonrpc": "2.0", "id": index, "method": "tools/call",
                          "params": {"name": name, "arguments": arguments}}));
    }
    for line in lines {
        writeln!(stdin, "{line}").unwrap();
    }
    drop(stdin);
    let output = child.wait_with_output().unwrap();
    let replies: Vec<Value> = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| serde_json::from_str(line).ok())
        .collect();
    let tools = replies
        .iter()
        .find(|reply| reply["id"] == "list")
        .and_then(|reply| reply["result"]["tools"].as_array().cloned())
        .unwrap_or_default();
    let results = (0..calls.len())
        .map(|index| {
            replies
                .iter()
                .find(|reply| reply["id"] == index)
                .map(|reply| reply["result"].clone())
                .unwrap_or_else(|| panic!("no answer to call {index}: {replies:?}"))
        })
        .collect();
    (tools, results)
}

/// A command launched from an unrelated bundle must get its initial
/// account, refreshes, endpoint and daemon from the explicit app.
#[test]
fn a_pinned_move_uses_one_app_for_the_daemon_seed_and_refresh() {
    check_move(false, false);
}

#[test]
fn a_pinned_move_in_a_chief_shell_needs_no_explicit_socket() {
    check_move(true, false);
}

#[test]
fn a_pinned_move_uses_its_owners_team_and_build_space() {
    check_move(true, true);
}

fn fake_app(socket: &std::path::Path, target: &'static str) {
    let listener = UnixListener::bind(socket).unwrap();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut writer = stream;
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap_or(0) > 0 {
                    let request: Value = serde_json::from_str(&line).unwrap_or(Value::Null);
                    line.clear();
                    let result = match request["method"].as_str() {
                        Some("system.ping") => {
                            let addr = writer.local_addr().unwrap();
                            let dir = addr.as_pathname().unwrap().parent().unwrap();
                            if target == "owner"
                                && fs::remove_file(dir.join("switch-on-ping")).is_ok()
                            {
                                let link = dir.join("state/app.sock");
                                fs::remove_file(&link).unwrap();
                                std::os::unix::fs::symlink(dir.join("switched.sock"), link)
                                    .unwrap();
                                fs::write(dir.join("switched-on-ping"), b"ok").unwrap();
                            }
                            json!({"pong":true})
                        }
                        Some("agent.acpmux") => {
                            json!({"socket_path":format!("/{target}.sock")})
                        }
                        Some("auth.token") => {
                            let origin = if target == "switched" { "owner" } else { target };
                            // The control transport also supplies a read barrier and may add a caller.
                            let token = if request["params"]["purpose"] == "inference" {
                                format!("{target}-inference")
                            } else {
                                target.to_owned()
                            };
                            json!({"team":target,"api_origin":format!("https://{origin}.invalid"),"access_token":token,"expires_in":3600})
                        }
                        _ => Value::Null,
                    };
                    let response = json!({"id":request["id"],"ok":true,"result":result});
                    if writeln!(writer, "{response}").is_err() {
                        break;
                    }
                }
            });
        }
    });
}

#[test]
fn a_pinned_move_cannot_renew_a_token_for_a_replaced_issuer() {
    let root = tempfile::tempdir().unwrap();
    let socket = root.path().join("app.sock");
    let pin = "--expect-api-origin=https://owner.invalid";
    let mint = |flags: &[&str]| {
        Command::new(bin())
            .env("HOME", root.path())
            .arg("--app-socket")
            .arg(&socket)
            .args(["--json", "auth", "token"])
            .args(flags)
            .output()
            .unwrap()
    };
    assert!(!mint(&[pin]).status.success(), "socket has not been published");
    let requests = [
        (&[pin][..], "owner"),
        (&[pin, "--inference"], "owner-inference"),
        (&["--inference", pin], "owner-inference"),
    ];
    fake_app(&socket, "owner");
    for (flags, token) in requests {
        let first = mint(flags);
        assert!(first.status.success(), "{first:?}");
        let value: Value = serde_json::from_slice(&first.stdout).unwrap();
        assert_eq!(value["access_token"], token);
    }
    fs::remove_file(&socket).unwrap();
    fake_app(&socket, "replacement");
    for (flags, _) in requests {
        let refused = mint(flags);
        assert!(!refused.status.success(), "{refused:?}");
        for bytes in [&refused.stdout, &refused.stderr] {
            assert!(!String::from_utf8_lossy(bytes).contains("replacement"));
        }
    }
}

/// The real CLI must negotiate the privacy route with the app's daemon before it creates
/// either a local harness session or a Cloud bridge session. No provider credentials are used.
#[test]
fn particle_chat_starts_carry_the_mode_or_refuse_an_older_daemon() {
    let root = tempfile::tempdir().unwrap();
    let app = root.path().join("app.sock");
    let agent = root.path().join("agent.sock");
    let listener = UnixListener::bind(&agent).unwrap();
    fake_app_with_acpmux(&app, Some(agent), None);
    let (send, received) = mpsc::channel();
    std::thread::spawn(move || {
        // The old daemon in each language, then three modes on each of two harnesses.
        for (index, stream) in listener.incoming().take(8).enumerate() {
            let mut stream = stream.unwrap();
            let mut requests = Vec::new();
            let features = if index < 2 { vec![] } else { vec!["inferenceMode"] };
            for line in BufReader::new(stream.try_clone().unwrap()).lines() {
                let q: Value = serde_json::from_str(&line.unwrap()).unwrap();
                let result = match q["method"].as_str() {
                    Some("initialize") => json!({"_meta":{"acpmux":{"features":features}}}),
                    Some("session/new") => {
                        requests.push(q["params"]["_meta"]["acpmux"].clone());
                        json!({"sessionId":"fixture"})
                    }
                    other => panic!("unexpected method {other:?}"),
                };
                writeln!(stream, "{}", json!({"jsonrpc":"2.0","id":q["id"],"result":result}))
                    .unwrap();
            }
            if send.send(requests).is_err() {
                break;
            }
        }
    });
    let launch = |harness: &str, model: &str, mode: &str, locale: &str| {
        let result = Command::new(bin())
            .env_clear()
            .env("HOME", root.path())
            .env("LC_ALL", locale)
            .arg("--app-socket")
            .arg(&app)
            .args(["--json", "chat", "--on", "here", "--harness", harness])
            .args(["--model", model, "--inference-mode", mode])
            .output()
            .unwrap();
        let requests = received.recv_timeout(Duration::from_secs(5)).unwrap();
        (result, requests)
    };
    for (locale, prefix, recovery) in [
        ("C", "Could not start the chat.", "Restart cmux and run this command again."),
        (
            "ja_JP.UTF-8",
            "チャットを開始できませんでした。",
            "cmux を再起動して、このコマンドをもう一度実行してください。",
        ),
    ] {
        let (refused, requests) = launch("cmux", "particle-ai/particle-1", "zdr", locale);
        assert!(!refused.status.success(), "{refused:?}");
        assert!(requests.is_empty(), "a daemon that might ignore ZDR got {requests:?}");
        let bytes = if refused.stdout.is_empty() { &refused.stderr } else { &refused.stdout };
        let reply: Value = serde_json::from_slice(bytes).unwrap();
        let error = error_of(&reply);
        assert_eq!(error["code"], "chat.create_failed", "{reply}");
        let message = error["message"].as_str().unwrap();
        assert!(message.starts_with(prefix), "{message}");
        assert!(message.contains("--inference-mode") && message.contains(recovery), "{message}");
    }
    for (harness, model) in
        [("cmux", "particle-ai/particle-1"), ("cloud-v2", "claude/particle-ai/particle-1")]
    {
        for mode in ["free", "free_zdr", "zdr"] {
            let (result, requests) = launch(harness, model, mode, "C");
            assert!(result.status.success(), "{result:?}");
            assert_eq!(requests.len(), 1);
            let meta = &requests[0];
            assert_eq!(meta["harness"], harness);
            assert_eq!(meta["model"], model);
            assert_eq!(meta["inferenceMode"], mode);
        }
    }
}

#[test]
fn a_pinned_move_keeps_the_owner_for_a_machine_destination() {
    check_move_with(true, false, false, &["move", "adopted-123", "--machine", "cloud"]);
}

#[test]
fn a_pinned_move_keeps_the_owner_for_a_leading_machine_destination() {
    check_move_with(true, false, false, &["--machine", "cloud", "move", "adopted-123"]);
}

#[test]
fn a_pinned_move_uses_an_explicit_socket_for_both_mints_and_the_destination() {
    check_move_with(false, true, true, &["move", "adopted-123", "--to", "cloud"]);
}

fn check_move(in_chief: bool, pin: bool) {
    check_move_with(in_chief, pin, false, &["move", "adopted-123", "--to", "cloud"]);
}

#[test]
fn a_pinned_move_in_a_tagged_terminal_keeps_its_own_space_for_an_explicit_socket() {
    check_target(false, true, false, &["move", "adopted-123", "--to", "cloud"], true);
}

fn check_move_with(in_chief: bool, pin: bool, socket: bool, args: &[&str]) {
    check_target(in_chief, pin, socket, args, false);
}

#[test]
fn a_pinned_move_stays_with_the_original_app_after_the_control_link_switches() {
    for chief in [false, true] {
        with_control(chief, !chief, false, &["move", "adopted-123", "--to", "cloud"], false, true);
    }
}

#[test]
fn a_pinned_move_keeps_scope_when_ping_on_an_explicit_socket_switches_the_link() {
    with_control(true, true, true, &["move", "adopted-123", "--to", "cloud"], false, true);
}

fn check_target(in_chief: bool, pin: bool, socket: bool, args: &[&str], same: bool) {
    with_control(in_chief, pin, socket, args, same, false);
}

fn with_control(in_chief: bool, pin: bool, socket: bool, args: &[&str], same: bool, moving: bool) {
    let root = tempfile::tempdir().unwrap();
    let p = root.path();
    fs::create_dir_all(p.join("state")).unwrap();
    fs::create_dir_all(p.join("tui")).unwrap();
    fs::write(p.join("tui/build-space"), "dev:owner").unwrap();
    let owner = p.join("state/app.sock");
    let unrelated = p.join("unrelated.sock");
    if moving {
        if socket {
            fs::write(p.join("switch-on-ping"), b"pending").unwrap();
        }
        fake_app(&p.join("original.sock"), "owner");
        fake_app(&p.join("switched.sock"), "switched");
    } else {
        fake_app(&owner, "owner");
    }
    fake_app(&unrelated, "unrelated");
    let exe = p.join("cmux");
    // Keep write descriptors out of sibling tests' forked children (ETXTBSY).
    assert!(Command::new("cp").arg(bin()).arg(&exe).status().unwrap().success());
    let bridge = p.join("cmux-cloud-v2-bridge");
    write_executable(
        &bridge,
        r#"#!/usr/bin/env python3
import json, os, subprocess
env=os.environ
seed=json.loads(env["CMUX_CLOUD_V2_TOKEN_SEED"])
command=json.loads(env["CMUX_CLOUD_V2_TOKEN_COMMAND"])
assert command[-1]=="--expect-api-origin=https://owner.invalid", "missing issuer guard"
root=os.path.dirname(__file__)
control=os.path.join(root,"state","app.sock")
if os.path.islink(control):
    os.unlink(control)
    os.symlink(os.path.join(root,"switched.sock"),control)
refresh=json.loads(subprocess.check_output(command))
refresh=refresh.get("result",refresh)
assert seed["access_token"]=="owner", "wrong app for initial credential"
assert refresh["access_token"]=="owner", "wrong app for refresh"
assert env["ACPMUX_SOCKET"]=="/owner.sock", "wrong daemon"
assert env["CMUX_CLOUD_V2_URL"]=="https://owner.invalid/v1/cloud/v2", "wrong API"
if env.get("CMUX_CHIEF_HOME"):
    assert not env.get("CMUX_CLOUD_V2_TEAM"), "other team"
    assert env.get("CMUX_BUILD_SPACE")=="dev:owner", "other space"
    assert env.get("CMUX_MOBILE_BUILD_SPACE","dev:owner")=="dev:owner", "other mobile space"
elif env.get("EXPECT_OWN_SPACE"):
    assert env["CMUX_BUILD_SPACE"]=="dev:terminal","lost terminal space"
else:
    assert not env.get("CMUX_BUILD_SPACE"), "unrelated terminal space"
    assert not env.get("CMUX_MOBILE_BUILD_SPACE"), "unrelated mobile space"
print('{"status":"moved","place":"cloud"}')
"#,
    );
    let run = |control: &std::path::Path, require: bool| {
        let mut cmd = Command::new(&exe);
        cmd.env("HOME", p)
            .env("CMUX_SOCKET_PATH", &unrelated)
            .env("CMUX_CLOUD_V2_URL", "https://unrelated.invalid/v1/cloud/v2")
            .env("ACPMUX_SOCKET", "/unrelated.sock")
            .env_remove("CMUX_TUI_SOCKET")
            .env_remove("CMUX_LAUNCH_CREDENTIAL")
            .env_remove("CMUX_AGENT_SESSION")
            .env_remove("CMUX_CHIEF_HOME")
            .env_remove("CMUX_CHIEF_OWNER_SOCKET");
        if in_chief {
            cmd.env("CMUX_CHIEF_HOME", p)
                .env("CMUX_CHIEF_OWNER_SOCKET", p.join("optchat/owner.sock"))
                .env("CMUX_SOCKET_PATH", control)
                .env("CMUX_CLOUD_V2_TEAM", "wrong")
                .env("CMUX_BUILD_SPACE", "dev:other")
                .env("CMUX_MOBILE_BUILD_SPACE", "dev:other");
        }
        if !in_chief {
            cmd.env("CMUX_BUILD_SPACE", "dev:terminal")
                .env("CMUX_MOBILE_BUILD_SPACE", "dev:terminal");
        }
        if same {
            let alias = p.join("owner-alias");
            if !alias.exists() && !alias.is_symlink() {
                std::os::unix::fs::symlink(&owner, &alias).unwrap();
            }
            cmd.env("CMUX_SOCKET_PATH", alias).env("EXPECT_OWN_SPACE", "1");
        }
        if !in_chief || pin {
            cmd.arg(if socket { "--socket" } else { "--app-socket" }).arg(control);
        }
        cmd.args(args).arg("--json");
        if require {
            cmd.arg("--require-app-socket");
        }
        cmd.output().unwrap()
    };
    for require in
        [false, true].into_iter().filter(|require| !*require || (!socket && (!in_chief || pin)))
    {
        if moving {
            if owner.is_symlink() {
                fs::remove_file(&owner).unwrap();
            }
            std::os::unix::fs::symlink(p.join("original.sock"), &owner).unwrap();
        }
        let out = run(&owner, require);
        assert!(out.status.success(), "{out:?}");
        if moving {
            if socket {
                assert!(p.join("switched-on-ping").is_file());
            }
            assert_eq!(fs::read_link(&owner).unwrap(), p.join("switched.sock"));
        }
    }
    if in_chief {
        fs::remove_file(&owner).unwrap();
        assert!(!run(&owner, pin).status.success());
    } else {
        assert!(!run(&p.join("missing.sock"), !socket).status.success());
    }
}

#[test]
fn a_pinned_machine_never_contacts_the_vm_api_when_its_owner_is_gone() {
    let home = tempfile::tempdir().unwrap();
    let app = home.path().join("gone.sock");
    for (required, tail) in [
        (false, &["resume", "vm_lost"][..]),
        (true, &["resume", "vm_lost"]),
        (false, &["rm", "vm_lost", "--confirm", "--wait", "--timeout", "1"]),
        (false, &["new", "--name", "dev", "--wait", "--timeout", "1"]),
    ] {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = format!("http://{}", listener.local_addr().unwrap());
        listener.set_nonblocking(true).unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let contacted = std::thread::spawn(move || {
            loop {
                if let Ok((mut stream, _)) = listener.accept() {
                    let _ = stream.write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    return true;
                }
                if rx.recv_timeout(std::time::Duration::from_millis(5)).is_ok() {
                    return listener.accept().is_ok();
                }
            }
        });
        let mut cmd = Command::new(bin());
        cmd.env("HOME", home.path())
            .env("CMUX_CHIEF_OWNER_SOCKET", home.path().join("owner.sock"))
            .env("CMUX_CHIEF_HOME", home.path())
            .env("CMUX_SOCKET_PATH", &app)
            .env("CMUX_VM_BASE_URL", endpoint)
            .env("CMUX_VM_TEAM_ID", "wrong-launcher")
            .env("CMUX_VM_API_KEY", "fixture")
            .arg("--app-socket")
            .arg(&app)
            .arg("vm");
        if required {
            cmd.arg("--require-app-socket");
        }
        let result = cmd.args(tail).arg("--json").output().unwrap();
        let _ = tx.send(());
        assert!(!contacted.join().unwrap(), "unrelated VM API contacted: {tail:?}");
        let text = String::from_utf8_lossy(&result.stdout).to_string()
            + &String::from_utf8_lossy(&result.stderr);
        assert!(
            !result.status.success()
                && (text.contains("gone.sock") || text.contains("socket") || text.contains("app")),
            "{text}"
        );
    }
}

#[test]
fn a_missing_vm_session_never_uses_the_chief_owner_for_a_mutation() {
    missing_target(&["pause", "dev"]);
}

#[test]
fn a_missing_vm_session_cannot_delete_or_wait_via_the_chief_owner() {
    missing_target(&["rm", "dev", "--confirm", "--wait", "--timeout", "1"]);
}

#[test]
fn a_missing_vm_session_cannot_create_via_the_chief_owner() {
    missing_target(&["new", "--name", "dev", "--wait", "--timeout", "1"]);
}

fn missing_target(tail: &[&str]) {
    let root = tempfile::tempdir().unwrap();
    let home = root.path();
    let socket = home.join("app.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    let (done, wait) = std::sync::mpsc::channel();
    let server = std::thread::spawn(move || {
        let mut requests = Vec::new();
        loop {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap_or(0) > 0 {
                    let req: Value = serde_json::from_str(&line).unwrap_or(Value::Null);
                    line.clear();
                    requests.push(req["method"].clone());
                    let result = json!({"pong":true,"machines":[{"name":"dev","id":"vm_owner","state":"running"}]});
                    if writeln!(stream, "{}", json!({"ok":true,"id":req["id"],"result":result}))
                        .is_err()
                    {
                        break;
                    }
                }
            }
            if wait.recv_timeout(std::time::Duration::from_millis(5)).is_ok() {
                return requests;
            }
        }
    });
    let result = Command::new(bin())
        .env("HOME", home)
        .env("CMUX_CHIEF_OWNER_SOCKET", home.join("optchat/owner.sock"))
        .env("CMUX_CHIEF_HOME", home)
        .env("CMUX_SOCKET_PATH", &socket)
        .args(["--session", "missing", "vm"])
        .args(tail)
        .arg("--json")
        .output()
        .unwrap();
    done.send(()).unwrap();
    let calls = server.join().unwrap();
    assert!(calls.is_empty(), "owner contacted for missing selector: {calls:?}, {result:?}");
    assert!(!result.status.success(), "{result:?}");
}

#[test]
fn a_pinned_machine_reads_only_the_app_selected_for_cleanup() {
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir().unwrap();
    let home = root.path();
    fs::set_permissions(home, fs::Permissions::from_mode(0o700)).unwrap();
    let a = home.join("da.sock");
    let b = home.join("db.sock");
    // On Darwin /tmp expands to /private/tmp, beyond sun_path for
    // this valid short spelling. Exercise a real connect and cleanup.
    #[cfg(target_os = "macos")]
    let short = tempfile::tempdir_in("/tmp").unwrap();
    #[cfg(target_os = "macos")]
    let app = short.path().join("b".repeat(99 - short.path().as_os_str().len()));
    #[cfg(not(target_os = "macos"))]
    let app = home.join("b.sock");
    let other = home.join("other.sock");
    let control_link = home.join("link.sock");
    let deleted = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let peers = [(&a, "owner"), (&b, "selected"), (&app, "app"), (&other, "other")];
    let (seen, calls) = std::sync::mpsc::channel();
    let mut done = Vec::new();
    for (path, label) in peers {
        let listener = UnixListener::bind(path).unwrap();
        listener.set_nonblocking(true).unwrap();
        let (stop, exit) = std::sync::mpsc::channel();
        let daemon = b.clone();
        let new_control = other.clone();
        let link = control_link.clone();
        let deleted = deleted.clone();
        let count = seen.clone();
        let serve = std::thread::spawn(move || {
            loop {
                if let Ok((mut stream, _)) = listener.accept() {
                    let mut reader = BufReader::new(stream.try_clone().unwrap());
                    let mut line = String::new();
                    while reader.read_line(&mut line).unwrap_or(0) > 0 {
                        let q: Value = serde_json::from_str(&line).unwrap();
                        line.clear();
                        let response = if matches!(label, "app" | "other") {
                            let result = match q["method"].as_str() {
                                Some("agent.acpmux") => {
                                    assert_eq!(q["params"]["include_daemon"], true);
                                    if link.is_symlink() {
                                        fs::remove_file(&link).unwrap();
                                        std::os::unix::fs::symlink(&new_control, &link).unwrap();
                                    }
                                    json!({"socket_path":"/not-used", "daemon_socket_path":daemon})
                                }
                                Some("action.run") => {
                                    if q["params"]["action"] == "cloud delete-snapshot" {
                                        deleted.store(true, std::sync::atomic::Ordering::Release);
                                    }
                                    count.send((label, q.clone())).unwrap();
                                    json!({"ok":true})
                                }
                                _ => json!({"pong":true}),
                            };
                            json!({"id":q["id"],"ok":true,"result":result})
                        } else {
                            count.send((label, q["op"].clone())).unwrap();
                            let mut result = json!({"machines":[{"id":label, "name":"dev"}],
                            "snapshots":[{"id":label,"machine":label}]});
                            if deleted.load(std::sync::atomic::Ordering::Acquire) {
                                result["snapshots"] = json!([]);
                            }
                            json!({"id":q["id"],"ok":true,"data":result})
                        };
                        if writeln!(stream, "{response}").is_err() {
                            break;
                        }
                    }
                }
                if exit.recv_timeout(std::time::Duration::from_millis(5)).is_ok() {
                    break;
                }
            }
        });
        done.push((stop, serve));
    }
    let invoke = |args: &[&str], words: &[&str]| {
        Command::new(bin())
            .env_clear()
            .env("HOME", home)
            .env("PATH", "/usr/bin:/bin")
            .env("CMUX_CHIEF_OWNER_SOCKET", &a)
            .env("CMUX_CHIEF_HOME", home)
            .env("CMUX_TUI_SOCKET", &a)
            .env("CMUX_APP_DAEMON_SOCKET", &a)
            .env("CMUX_SOCKET_PATH", home.join("a.sock"))
            .args(args)
            .args(["--json", "vm"])
            .args(words)
            .output()
            .unwrap()
    };
    let run = |args: &[&str]| invoke(args, &["snapshots"]);
    let control = app.to_str().unwrap();
    let missing = home.join("missing.sock");
    let absent = run(&["--app-socket", missing.to_str().unwrap()]);
    let conflict = run(&["--app-socket", control, "--socket", a.to_str().unwrap()]);
    let direct = run(&["--app-socket", control]);
    let selected = run(&["--socket", control]);
    let explicit = run(&["--session", "missing", "--socket", control]);
    #[cfg(target_os = "macos")]
    {
        assert_eq!(app.as_os_str().len(), 100);
        assert!(app.canonicalize().unwrap().as_os_str().len() >= 104);
    }
    // Simulate another app taking over the owner's control link
    // between discovery and the first action. All peers are local fakes.
    std::os::unix::fs::symlink(&app, &control_link).unwrap();
    let remove = invoke(
        &["--app-socket", control_link.to_str().unwrap()],
        &["rm", "dev", "--with-snapshots", "--confirm", "--timeout", "3"],
    );
    for (stop, serve) in done {
        stop.send(()).unwrap();
        serve.join().unwrap();
    }
    let rows: Vec<_> = calls.try_iter().collect();
    assert!(!absent.status.success(), "{absent:?}");
    assert!(!conflict.status.success(), "{conflict:?}");
    for answer in [direct, selected, explicit] {
        assert!(answer.status.success(), "{answer:?}");
        let response: Value = serde_json::from_slice(&answer.stdout).unwrap();
        let result = response.get("result").unwrap_or(&response);
        assert_eq!(result["snapshots"][0]["id"], "selected", "{response}");
    }
    assert_eq!(fs::read_link(&control_link).unwrap(), other);
    assert!(rows.iter().all(|(label, _)| matches!(*label, "selected" | "app")), "{rows:?}");
    assert!(remove.status.success(), "{remove:?} {rows:?}");
    let mutations: Vec<_> = rows
        .iter()
        .filter(|(label, _)| *label == "app")
        .map(|(_, q)| {
            assert_eq!(q["params"]["target"], "machine:selected");
            q["params"]["action"].as_str().unwrap()
        })
        .collect();
    assert_eq!(mutations, ["cloud delete-snapshot", "cloud kill-machine"]);
    let reads: Vec<_> = rows.iter().filter_map(|(_, op)| op.as_str()).collect();
    assert_eq!(reads.iter().filter(|op| **op == "cloud.machine.list").count(), 4, "{reads:?}");
    assert_eq!(reads.iter().filter(|op| **op == "cloud.snapshot.list").count(), 5, "{reads:?}");
}

#[test]
fn a_pinned_move_missing_named_socket_never_touches_ambient_agents() {
    use std::os::unix::net::UnixListener;
    let home = tempfile::tempdir().unwrap();
    let socket = home.path().join("ambient");
    let ambient = UnixListener::bind(&socket).unwrap();
    ambient.set_nonblocking(true).unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let contacted = std::thread::spawn(move || {
        loop {
            if let Ok((mut conn, _)) = ambient.accept() {
                let _ = conn.write_all(b"{}\n");
                return true;
            }
            if rx.recv_timeout(std::time::Duration::from_millis(5)).is_ok() {
                return ambient.accept().is_ok();
            }
        }
    });
    let output = Command::new(bin())
        .env("HOME", home.path())
        .env("ACPMUX_HOME", home.path().join("mux"))
        .env("ACPMUX_SOCKET", &socket)
        .env("CMUX_SOCKET_PATH", home.path().join("app-missing"))
        .args(["--json", "--socket"])
        .arg(home.path().join("missing"))
        .args(["move", "--all-idle", "--to", "auto", "--dry-run"])
        .output()
        .unwrap();
    let _ = tx.send(());
    assert!(!contacted.join().unwrap(), "queried an unrelated daemon: {output:?}");
    assert!(!output.status.success(), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stdout).contains("socket.no_app")
            || String::from_utf8_lossy(&output.stderr).contains("socket.no_app"),
        "{output:?}"
    );
}

#[test]
fn a_pinned_move_keeps_the_app_that_listed_the_cloud_tabs() {
    check_snapshot_move(false);
}

#[test]
fn a_pinned_move_uses_the_selected_apps_placement_for_outbound_cloud() {
    check_snapshot_move(true);
}

fn check_snapshot_move(outbound: bool) {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let first = home.join("one.sock");
    let other = home.join("two.sock");
    let control = home.join("control");
    std::os::unix::fs::symlink(&first, &control).unwrap();
    let mut servers = Vec::new();
    let moved = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(outbound));
    let agent = home.join("owner-acp.sock");
    let other_agent = home.join("ambient-acp.sock");
    let unselected = UnixListener::bind(&other_agent).unwrap();
    unselected.set_nonblocking(true).unwrap();
    let owner = UnixListener::bind(&agent).unwrap();
    owner.set_nonblocking(true).unwrap();
    let (release, done) = std::sync::mpsc::channel();
    let worker = std::thread::spawn(move || {
        loop {
            if let Ok((mut stream, _)) = owner.accept() {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap_or(0) > 0 {
                    let q: Value = serde_json::from_str(&line).unwrap();
                    line.clear();
                    let result = if q["method"] == "_acpmux/place" {
                        assert_eq!(q["params"]["machine"], "dev");
                        json!({"to":"cloud","go":false,"why":"selected machine paused"})
                    } else {
                        json!({"protocolVersion":1})
                    };
                    if let Some(id) = q.get("id") {
                        let reply = json!({"jsonrpc":"2.0","id":id,"result":result});
                        if writeln!(stream, "{reply}").is_err() {
                            break;
                        }
                    }
                }
            }
            if done.recv_timeout(std::time::Duration::from_millis(10)).is_ok() {
                return;
            }
        }
    });
    for endpoint in [&first, &other] {
        let agent = agent.clone();
        let listener = UnixListener::bind(endpoint).unwrap();
        listener.set_nonblocking(true).unwrap();
        let (stop, exit) = std::sync::mpsc::channel();
        let link = control.clone();
        let peer = other.clone();
        let moved = moved.clone();
        let serve = std::thread::spawn(move || {
            let mut calls = Vec::new();
            loop {
                if let Ok((mut stream, _)) = listener.accept() {
                    let mut reader = BufReader::new(stream.try_clone().unwrap());
                    let mut line = String::new();
                    while reader.read_line(&mut line).unwrap_or(0) > 0 {
                        let q: Value = serde_json::from_str(&line).unwrap();
                        line.clear();
                        let method = q["method"].as_str().unwrap_or("?");
                        let action = q["params"]["action"].as_str().unwrap_or(method);
                        calls.push(action.to_owned());
                        let result = match method {
                            "agent.acpmux" => json!({"socket_path":agent}),
                            "snapshot.get" => {
                                if fs::read_link(&link).unwrap() != peer {
                                    fs::remove_file(&link).unwrap();
                                    std::os::unix::fs::symlink(&peer, &link).unwrap();
                                }
                                let machine = if moved.load(std::sync::atomic::Ordering::Acquire) {
                                    "mac"
                                } else {
                                    "dev"
                                };
                                json!({"topology":{"sessions":[{"machine":"dev","transport":"cloud"}],
                                  "workspaces":[{"machine":machine,"tabs":[{"kind":"conversation","id":"tab_1","agent_session":"owned"}]}]}})
                            }
                            "action.run" => {
                                if action == "cloud bring-back" {
                                    moved.store(true, std::sync::atomic::Ordering::Release);
                                }
                                json!({"loaded":true,"machines":[{"id":"dev","title":"Test"}]})
                            }
                            _ => json!({"pong":true}),
                        };
                        let response = json!({"id":q["id"],"ok":true,"result":result});
                        if writeln!(stream, "{response}").is_err() {
                            break;
                        }
                    }
                }
                if exit.recv_timeout(std::time::Duration::from_millis(5)).is_ok() {
                    return calls;
                }
            }
        });
        servers.push((stop, serve));
    }
    // An ambient daemon must never get even a hello. Drop incoming
    // connections so an incorrect fallback fails immediately.
    let (stop_other, stopped) = std::sync::mpsc::channel();
    let other_worker = std::thread::spawn(move || {
        let mut touched = false;
        loop {
            if unselected.accept().is_ok() {
                touched = true;
            }
            if stopped.recv_timeout(std::time::Duration::from_millis(10)).is_ok() {
                return touched;
            }
        }
    });
    let output = Command::new(bin())
        .env_clear()
        .env("HOME", home)
        .env("PATH", "/usr/bin:/bin")
        .env("ACPMUX_SOCKET", &other_agent)
        .arg("--app-socket")
        .arg(&control)
        .args(if outbound {
            ["--json", "move", "owned", "--to", "cloud:dev", "--dry-run"]
        } else {
            ["--json", "move", "--all-idle", "--to", "here", "--yes"]
        })
        .output()
        .unwrap();
    release.send(()).unwrap();
    worker.join().unwrap();
    stop_other.send(()).unwrap();
    let touched = other_worker.join().unwrap();
    let peers: Vec<_> = servers
        .into_iter()
        .map(|(stop, serve)| {
            stop.send(()).unwrap();
            serve.join().unwrap()
        })
        .collect();
    assert_eq!(fs::read_link(control).unwrap(), other);
    assert!(peers[1].is_empty(), "other app contacted: {peers:?} {output:?}");
    assert!(!touched, "ambient placement daemon contacted: {output:?} {peers:?}");
    if outbound {
        assert!(!output.status.success(), "{output:?} {peers:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("selected machine paused"),
            "{output:?} {peers:?}"
        );
        assert!(peers[0].iter().any(|v| v == "agent.acpmux"));
    } else {
        assert!(output.status.success(), "{output:?} {peers:?}");
        assert_eq!(peers[0].iter().filter(|c| *c == "cloud bring-back").count(), 1, "{peers:?}");
    }
}

#[test]
fn a_headless_chief_keeps_its_bound_mux_for_acp_only_moves() {
    let daemon = machine("move-no-app");
    let id = chat(&daemon, None);
    let home = daemon.dir.join("home");
    let sentinel = home.join("optchat/no-app.sock");
    let invoke = |headless: bool, explicit: bool, words: &[&str]| {
        let mut cmd = cmux_with_home(&daemon, None);
        for key in ["CMUX_TUI_SOCKET", "CMUX_MUX_SOCKET", "CMUX_APP_DAEMON_SOCKET"] {
            cmd.env(key, &daemon.socket);
        }
        cmd.env("CMUX_CHIEF_HOME", &home)
            .env("CMUX_SOCKET_PATH", &sentinel)
            .env_remove("CMUX_CHIEF_OWNER_SOCKET")
            .env_remove("CMUX_CHIEF_APP_SOCKET");
        if headless {
            cmd.env("CMUX_CHIEF_OWNER_SOCKET", &daemon.socket);
        }
        if explicit {
            cmd.arg("--app-socket").arg(&sentinel);
        }
        cmd.arg("--json");
        if words.first() != Some(&"evacuate") {
            cmd.args(["chat", "move", &id]);
        }
        cmd.args(words).arg("--dry-run").output().unwrap()
    };
    for words in [
        &["evacuate", "--to", "peer-mac"][..],
        &["--to", "auto"][..],
        &["--from", "missing-peer", "--to", "here"][..],
    ] {
        let ordinary = invoke(false, false, words);
        let scoped = invoke(true, false, words);
        let refusal = invoke(true, true, words);
        let describe = |s: &Output| {
            format!("{}{}", String::from_utf8_lossy(&s.stdout), String::from_utf8_lossy(&s.stderr))
        };
        let baseline = describe(&ordinary);
        let bound = describe(&scoped);
        assert!(!baseline.contains("socket.no_app"), "{baseline}");
        assert!(!bound.contains("socket.no_app"), "{words:?} ordinary {baseline} headless {bound}");
        assert_eq!(ordinary.status.code(), scoped.status.code(), "{baseline} {bound}");
        let json = |o: &Output| {
            serde_json::from_slice::<Value>(&o.stderr)
                .or_else(|_| serde_json::from_slice(&o.stdout))
                .unwrap_or_else(|_| panic!("{}", describe(o)))
        };
        let expected = json(&ordinary);
        let actual = json(&scoped);
        assert_eq!(expected["code"], "acpmux.failed", "{baseline}");
        assert_eq!(actual["code"], expected["code"], "{baseline} {bound}");
        assert_eq!(
            actual["details"]["answer"], expected["details"]["answer"],
            "{baseline} {bound}"
        );
        if words.first() == Some(&"evacuate") {
            assert!(bound.contains("peer-mac"), "{bound}");
        } else {
            assert!(bound.contains(&id), "{bound}");
        }
        assert!(
            !refusal.status.success() && describe(&refusal).contains("socket.no_app"),
            "{refusal:?}"
        );
    }
}
