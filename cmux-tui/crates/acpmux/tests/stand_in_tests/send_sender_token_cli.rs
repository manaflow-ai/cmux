//! `acpmux send --from NAME` from outside any session, against a real daemon with its inbox on:
//! a send that carries this host's sender token (`sender_token.rs`; `ACPMUX_SENDER_TOKEN` or
//! `--sender-token-file`, the daemon's `ACPMUX_HOME/sender-token`) puts a verified sender in the
//! receiving chat's inbox, verified by the host token. A wrong token leaves it declared.
//! Leo, 2026-11-11: "generally the "unverified sender" things should be more verified".
//! A send that presents none presents its daemon home's own: no sender has to remember to (Leo,
//! 2026-11-20: "sometimes you guys litearlly dont announce your permissions apparently which breaks
//! it up"). Each way a named send leaves a host is a case: `--from`, `ACPMUX_FROM` (what `reach`
//! sets across an ssh hop, and what fleet timers set), and a tool's `--notice`.
#![cfg(unix)]

use crate::daemon_env;
// This process runs stand-in agents (the fake agents under tests/).

use serde_json::{Value, json};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Output;
use std::time::Duration;

fn scratch(tag: &str) -> PathBuf {
    // Short: the socket path must stay under the macOS limit.
    let dir = std::env::temp_dir().join(format!("amx-tok-{tag}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    crate::daemon_env::make_chat_folder(&dir);
    // The daemon refuses a state folder others may write to.
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    fs::write(
        dir.join("config.json"),
        json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake",
               "permissionPolicy": "approve-all", "agentInbox": true})
        .to_string(),
    )
    .unwrap();
    fs::set_permissions(dir.join("config.json"), fs::Permissions::from_mode(0o600)).unwrap();
    dir
}

fn cli(dir: &Path, args: &[&str], token: Option<&str>) -> Output {
    cli_from(dir, args, token, None)
}

fn cli_from(dir: &Path, args: &[&str], token: Option<&str>, from_env: Option<&str>) -> Output {
    let mut cmd = daemon_env::command(dir, daemon_env::Agents::StandIn, &[]);
    cmd.args(args)
        .env("ACPMUX_HOME", dir)
        .env("ACPMUX_LOGIN_ENV", "0")
        .current_dir(crate::daemon_env::chat_folder(dir));
    cmd.env_remove("ACPMUX_SENDER_TOKEN").env_remove("ACPMUX_FROM");
    if let Some(token) = token {
        cmd.env("ACPMUX_SENDER_TOKEN", token);
    }
    if let Some(name) = from_env {
        cmd.env("ACPMUX_FROM", name);
    }
    cmd.output().unwrap()
}

fn text(o: &Output) -> String {
    format!(
        "status {:?}\nstdout: {}\nstderr: {}",
        o.status,
        String::from_utf8_lossy(&o.stdout),
        String::from_utf8_lossy(&o.stderr)
    )
}

struct Shutdown<'a>(&'a Path);

impl Drop for Shutdown<'_> {
    fn drop(&mut self) {
        let _ = cli(self.0, &["daemon", "shutdown", "--end-agents"], None);
        let _ = fs::remove_dir_all(self.0);
    }
}

/// The receiving chat's inbox thread whose sender is `name`.
fn thread_from(dir: &Path, name: &str) -> Option<Value> {
    let out = cli(dir, &["--json", "session", "inbox", "lane"], None);
    let v: Value = serde_json::from_slice(&out.stdout).unwrap_or(Value::Null);
    v["threads"]
        .as_array()?
        .iter()
        .find(|t| {
            t["sender"]["label"] == name
                || t["from"].as_array().is_some_and(|f| f.iter().any(|n| n == name))
        })
        .cloned()
}

#[test]
fn a_named_send_with_the_host_token_is_a_verified_sender_in_the_inbox() {
    let dir = scratch("s");
    let _shutdown = Shutdown(&dir);
    // A chat that ran a turn: another agent's message to it goes to its inbox. The daemon this
    // starts makes the host token.
    let made = cli(&dir, &["run", "-n", "lane", "warm up"], None);
    assert!(made.status.success(), "the session: {}", text(&made));
    let path = dir.join("sender-token");
    let token = fs::read_to_string(&path).expect("the daemon made the host token");
    let token = token.trim().to_owned();
    assert_eq!(token.len(), 64, "{token}");
    assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    let wrong = "0".repeat(64);
    let wrong_file = dir.join("wrong-token");
    fs::write(&wrong_file, &wrong).unwrap();
    let path_arg = path.to_string_lossy().into_owned();
    let wrong_arg = wrong_file.to_string_lossy().into_owned();

    // How a case names its sender: `--from`, `ACPMUX_FROM`, or a notice's `--sender`.
    #[derive(Clone, Copy)]
    enum Named {
        Flag,
        Env,
        Notice,
    }
    // One sender: its name, how it is named, its token by the environment, its token file,
    // and whether the host token verifies it.
    struct Case<'a> {
        name: &'a str,
        named: Named,
        env: Option<&'a str>,
        file: Option<&'a str>,
        verified: bool,
    }
    let case = |name, named, env, file, verified| Case { name, named, env, file, verified };
    let cases = [
        case("relay-env", Named::Flag, Some(token.as_str()), None, true),
        case("relay-file", Named::Flag, None, Some(path_arg.as_str()), true),
        case("relay-wrong", Named::Flag, None, Some(wrong_arg.as_str()), false),
        // Presents nothing: its daemon home's own token goes with it.
        case("relay-none", Named::Flag, None, None, true),
        case("reach-hop", Named::Env, None, None, true),
        case("land-notice", Named::Notice, None, None, true),
    ];
    for Case { name, named, env, file, verified } in cases {
        let mut args = vec!["--json", "send", "--no-wait"];
        match named {
            Named::Flag => args.extend(["--from", name]),
            Named::Env => {}
            Named::Notice => args.extend([
                "--notice",
                "--severity",
                "warn",
                "--sender",
                name,
                "--title",
                "merge stopped",
            ]),
        }
        if let Some(file) = file {
            args.extend(["--sender-token-file", file]);
        }
        args.extend(["lane", "status: green"]);
        let from_env = matches!(named, Named::Env).then_some(name);
        let sent = cli_from(&dir, &args, env, from_env);
        assert!(sent.status.success(), "{name}: {}", text(&sent));
        let thread = (0..100).find_map(|_| {
            thread_from(&dir, name).or_else(|| {
                std::thread::sleep(Duration::from_millis(100));
                None
            })
        });
        let thread = thread.unwrap_or_else(|| {
            panic!(
                "{name}: no thread: {}",
                text(&cli(&dir, &["--json", "session", "inbox", "lane"], None))
            )
        });
        let sender = &thread["sender"];
        if verified {
            assert_eq!(
                (&sender["verification"], &sender["verifiedBy"]),
                (&json!("verified"), &json!("host-token")),
                "{name}: {thread}"
            );
        } else {
            assert_eq!(sender["verification"], json!("declared"), "{name}: {thread}");
            assert!(sender.get("verifiedBy").is_none(), "{name}: {thread}");
        }
        // Verified by the token or not, a name is no proven session.
        assert_ne!(sender["authenticated"], json!(true), "{name}: {thread}");
    }
    // The token is in nothing the daemon keeps or shows for the chat.
    let inbox = cli(&dir, &["--json", "session", "inbox", "lane"], None);
    let shown = String::from_utf8_lossy(&inbox.stdout);
    assert!(
        shown.contains("relay-env") && shown.contains("reach-hop"),
        "the inbox was read: {shown}"
    );
    assert!(!shown.contains(&token), "the token was shown: {shown}");
    assert!(!shown.contains("\"senderToken\""), "the token's key was shown: {shown}");
}

/// A named send from a shell whose own acpmux home is not the daemon's: a Chief's turn runs with
/// its home's `ACPMUX_HOME` and reaches the app's daemon (`cmux agents chat new` from a Chief's
/// shell, or `ACPMUX_SOCKET` naming another daemon). It presents the token of the daemon it
/// reached, from the home that daemon names at `initialize`, never its own home's, which that
/// daemon would not match: the first prompt drew as "Unverified sender". Its caller token, for
/// another daemon, proves nothing here either.
#[test]
fn a_named_send_from_another_home_presents_the_reached_daemons_token() {
    let dir = scratch("x");
    let _shutdown = Shutdown(&dir);
    let made = cli(&dir, &["run", "-n", "lane", "warm up"], None);
    assert!(made.status.success(), "the session: {}", text(&made));
    let socket = dir.join("acpmux.sock");
    assert!(socket.exists(), "the daemon's socket is in its home");
    // The Chief's own home, with a token of its own the app's daemon does not know.
    let chief = dir.join("chief-home");
    fs::create_dir_all(&chief).unwrap();
    fs::set_permissions(&chief, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(chief.join("sender-token"), "c".repeat(64)).unwrap();
    fs::set_permissions(chief.join("sender-token"), fs::Permissions::from_mode(0o600)).unwrap();
    let chief_arg = chief.to_string_lossy().into_owned();
    let socket_arg = socket.to_string_lossy().into_owned();

    let mut cmd = daemon_env::command(&dir, daemon_env::Agents::StandIn, &[]);
    cmd.env("ACPMUX_HOME", &chief_arg)
        .env("ACPMUX_SOCKET", &socket_arg)
        .env("ACPMUX_LOGIN_ENV", "0")
        // The Chief turn's own caller token, issued by its own daemon.
        .env("ACPMUX_SESSION_ID", "0199aaaa-0000-7000-8000-00000000c4ef")
        .env("ACPMUX_SESSION_TOKEN", "b".repeat(64))
        .env("ACPMUX_SESSION_TOKEN_SOCKET", chief.join("acpmux.sock"))
        .env_remove("ACPMUX_SENDER_TOKEN")
        .env_remove("ACPMUX_FROM")
        .current_dir(crate::daemon_env::chat_folder(&dir))
        .args(["--json", "send", "--no-wait", "--from", "Chief", "lane", "status: from a chief"]);
    let sent = cmd.output().unwrap();
    assert!(sent.status.success(), "{}", text(&sent));
    let thread = (0..100).find_map(|_| {
        thread_from(&dir, "Chief").or_else(|| {
            std::thread::sleep(Duration::from_millis(100));
            None
        })
    });
    let thread = thread.unwrap_or_else(|| {
        panic!("no thread: {}", text(&cli(&dir, &["--json", "session", "inbox", "lane"], None)))
    });
    let sender = &thread["sender"];
    assert_eq!(
        (&sender["verification"], &sender["verifiedBy"]),
        (&json!("verified"), &json!("host-token")),
        "{thread}"
    );
}

/// `cmux agents chat new`'s first prompt (`acpmux::deliver::deliver_from`, what the cmux CLI
/// links): named, it proves its sender with the reached daemon's token by itself, whatever this
/// process's own home is; unnamed (the person's own terminal), it names and presents nothing.
#[test]
fn a_first_prompt_the_cmux_cli_names_presents_the_daemons_token_by_itself() {
    let dir = scratch("n");
    let _shutdown = Shutdown(&dir);
    let made = cli(&dir, &["--json", "new", "-n", "fresh", "-d"], None);
    assert!(made.status.success(), "the session: {}", text(&made));
    let created: Value = serde_json::from_slice(&made.stdout).unwrap();
    let session = created["sessionId"].as_str().expect("sessionId").to_owned();
    let socket = dir.join("acpmux.sock");
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let first = runtime.block_on(async {
        let client = acpmux::client::Client::connect(&socket).await.unwrap();
        let none: &[PathBuf] = &[];
        acpmux::deliver::deliver_from(
            client.clone(),
            &session,
            "first work from a chief",
            "p-first",
            false,
            None,
            Some("Chief"),
            none,
            &|_| {},
        )
        .await
        .unwrap();
        for _ in 0..100 {
            let page = client
                .request("_acpmux/events", json!({"sessionId": session, "kinds": ["user_message"]}))
                .await
                .unwrap();
            let found = page["events"].as_array().and_then(|events| {
                events.iter().map(|e| e["msg"].clone()).find(|m| {
                    m["text"].as_str().is_some_and(|t| t.contains("first work from a chief"))
                })
            });
            if let Some(found) = found {
                return found;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        panic!("no user_message for the first prompt");
    });
    let provenance = &first["_meta"]["provenance"];
    assert_eq!(
        (&provenance["fromName"], &provenance["verified"], &provenance["verifiedBy"]),
        (&json!("Chief"), &json!(true), &json!("host-token")),
        "{first}"
    );
    assert!(!first.to_string().contains("senderToken"), "the token was kept: {first}");
}
