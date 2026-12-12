//! `cmux chat send SESSION TEXT` to a chat on Cloud v2.
//!
//! #76577 removed Cloud v1 from cmux NEXT, and with it `cloudListMachines`, which `chat send --on
//! vm:ID` asked to find the VM (`locate_with`, `cloud_start_chat::app_machines`): a NIGHTLY
//! answers `unavailable: cloudListMachines unavailable`. A chat `cmux move SESSION --to cloud`
//! moved (agent_move_v2.rs) is a thread of Cloud v2, and with no `--on` the session id reads as
//! this Mac's chat, which `agents chat send` refuses (`chat.out_of_scope`). The cloud move probe
//! failed 14 of 20 runs on these two from 2026-12-11T20:05Z (cmuxterm-hq goal
//! cloud-move-to-cloud-budget).
//!
//! Cloud v2's route is the bridge beside this `cmux`, as the move's is: `cmux-cloud-v2-bridge cloud
//! send CHAT TEXT [--wait --timeout S] --json` (cloud-ts cli-cloud.ts `cloud_send`), signed in as
//! the app is (agent_move_v2's `bridge_env`). The chat is the thread the bridge's move registry
//! (`moves.json`, cloud-ts moves.ts `MoveRegistry`) records for the session, found as the bridge's
//! own `find` finds it; with `--on vm:ID|cloud` and no record, the session id itself, which Cloud
//! v2 takes for its chat too. A file read decides the route: a send to a chat here pays no Cloud
//! round trip.

use std::path::{Path, PathBuf};
use std::time::Duration;

use cmux_process::Command;
use serde_json::{Value, json};

use super::agent_move_v2;
use super::agents::turn;
use super::chat_send::Send;
use super::{GlobalArgs, OutputMode, wire};

/// What the bridge gets past `--wait`'s own timeout to start, sign in and answer.
const START_SLACK: Duration = Duration::from_secs(60);
/// A send without `--wait` returns once Cloud has the prompt (a chat not ready yet waits up to 60 s).
const SEND_DEADLINE: Duration = Duration::from_secs(120);
/// The registry keys the bridge's `find` matches a chat by.
const KEYS: &[&str] = &["chatId", "threadId", "local", "session", "shown"];

/// The bridge's move registry: `$CMUX_CLOUD_V2_STATE/moves.json`, else `~/.cmux/cloud-v2/moves.json`
/// (cloud-ts config.ts `stateDir`, moves.ts `movePaths`).
pub(super) fn registry_path(state: Option<PathBuf>, home: Option<PathBuf>) -> Option<PathBuf> {
    let dir = state
        .filter(|dir| !dir.as_os_str().is_empty())
        .or_else(|| Some(home?.join(".cmux").join("cloud-v2")))?;
    Some(dir.join("moves.json"))
}

/// The Cloud v2 thread of `session` when this computer moved it to Cloud and it is still there.
pub(super) fn moved_thread(registry: &Value, session: &str) -> Option<String> {
    let chats = registry.get("chats")?.as_object()?;
    let entry = chats.values().find(|entry| {
        entry.get("place").and_then(Value::as_str) == Some("cloud")
            && KEYS.iter().any(|key| entry.get(*key).and_then(Value::as_str) == Some(session))
    })?;
    entry.get("threadId").and_then(Value::as_str).filter(|id| !id.is_empty()).map(str::to_owned)
}

/// Whether `--on` names Cloud: `cloud`, or a VM (`vm:ID|NAME`, never `vm:new` for a running chat).
fn names_cloud(on: &str) -> bool {
    on == "cloud" || on.strip_prefix("vm:").is_some_and(|vm| !vm.is_empty() && vm != "new")
}

/// The Cloud v2 chat this send goes to, or None for `chat_send`'s other routes: the moved thread
/// (with no `--on`, or `--on` naming Cloud), else with `--on` naming Cloud the session id itself.
pub(super) fn chat_for(
    on: Option<&str>,
    session: &str,
    registry: Option<&Value>,
) -> Option<String> {
    let cloud = match on {
        None => false,
        Some(on) if names_cloud(on) => true,
        Some(_) => return None,
    };
    registry
        .and_then(|registry| moved_thread(registry, session))
        .or_else(|| cloud.then(|| session.to_owned()))
}

/// The bridge's words for the send. The chat keeps the model login it moved or started with, so
/// none goes again (`--no-model-login`), and `--` keeps a prompt that starts with `-` a prompt.
pub(super) fn bridge_words(
    chat: &str,
    text: &str,
    wait: bool,
    timeout: Option<Duration>,
) -> Vec<String> {
    let mut words: Vec<String> =
        ["cloud", "send", "--no-model-login", "--json"].map(str::to_owned).into();
    if wait {
        let timeout = timeout.unwrap_or(turn::DEFAULT_TIMEOUT).min(turn::MAX_TIMEOUT);
        words.extend([
            "--wait".to_owned(),
            "--timeout".to_owned(),
            timeout.as_secs().max(1).to_string(),
        ]);
    }
    words.extend(["--".to_owned(), chat.to_owned(), text.to_owned()]);
    words
}

/// The bridge's answer as `chat send`'s: on success its `{thread_id, session_id, sent, state,
/// reply, timed_out, ...}` with `session` (the id the person named) and the route, and its exit
/// (0 ok, 1 the turn failed, 3 the wait ran out); else its `{"error": ...}` and exit.
pub(super) fn read_answer(
    code: Option<i32>,
    session: &str,
    stdout: &str,
    stderr: &str,
) -> turn::Outcome {
    let parsed =
        |text: &str| serde_json::from_str::<Value>(text.trim()).ok().filter(Value::is_object);
    let exit = code.unwrap_or(1);
    match parsed(stdout) {
        // A turn's answer (its `error` a failed turn's words); `{"error": {...}}` is a refusal.
        Some(mut answer) if !answer.get("error").is_some_and(Value::is_object) => {
            let exit = answer.get("exit").and_then(Value::as_i64).map_or(exit, |exit| exit as i32);
            if let Some(object) = answer.as_object_mut() {
                object.remove("exit");
                object.insert(
                    "cloud_session_id".into(),
                    object.get("session_id").cloned().unwrap_or(Value::Null),
                );
                object.insert("session_id".into(), json!(session));
                object.insert("path".into(), json!("cloud_v2"));
            }
            if exit == 0 {
                return turn::Outcome::Done(answer);
            }
            let timed_out = answer.get("timed_out") == Some(&json!(true));
            let (code, message) = if timed_out {
                ("chat.wait_timeout", "the Cloud chat's turn did not end before --timeout")
            } else {
                ("chat.turn_failed", "the Cloud chat's turn failed")
            };
            let error = json!({"code": code, "message": answer.get("error").and_then(Value::as_str).unwrap_or(message),
                               "details": {"answer": answer}, "retryable": timed_out});
            turn::Outcome::Failed { error, exit: if exit == 0 { 1 } else { exit } }
        }
        stdout_error => {
            let error = stdout_error
                .or_else(|| parsed(stderr))
                .and_then(|value| value.get("error").cloned())
                .filter(Value::is_object)
                .unwrap_or_else(|| {
                    let said = [stderr.trim(), stdout.trim()].into_iter().find(|text| !text.is_empty()).unwrap_or("no answer");
                    json!({"code": "chat.cloud_v2_unreachable", "message": format!("Cloud v2's send did not answer: {said}"),
                           "details": {}, "retryable": true})
                });
            turn::Outcome::Failed { error, exit: if exit == 0 { 1 } else { exit } }
        }
    }
}

fn registry(path: Option<PathBuf>) -> Option<Value> {
    serde_json::from_slice(&std::fs::read(path?).ok()?).ok()
}

/// Sends on Cloud v2 when it is this send's route and the bridge is beside this `cmux` (a bundled
/// app); None leaves the send to `chat_send`'s routes.
pub(super) fn run_if_routed(global: &GlobalArgs, send: &Send) -> Option<i32> {
    let exe = std::env::current_exe().ok()?;
    let bridge = agent_move_v2::bridge_beside(&exe)?;
    let path = registry_path(
        std::env::var_os("CMUX_CLOUD_V2_STATE").map(PathBuf::from),
        std::env::var_os("HOME").map(PathBuf::from),
    );
    let chat = chat_for(send.on.as_deref(), &send.session, registry(path).as_ref())?;
    Some(send_on(global, &exe, &bridge, &chat, send))
}

fn send_on(global: &GlobalArgs, exe: &Path, bridge: &Path, chat: &str, send: &Send) -> i32 {
    let env = match agent_move_v2::bridge_env(global, exe) {
        Ok(env) => env,
        Err(error) => return wire::print_local_error(&error, global.output, 1),
    };
    let mut command = Command::new(bridge);
    command.args(bridge_words(chat, &send.text, send.wait, send.timeout));
    for key in agent_move_v2::DROPPED_ENV {
        command.env_remove(key);
    }
    for (key, value) in &env {
        command.env(key, value);
    }
    let deadline = if send.wait {
        send.timeout.unwrap_or(turn::DEFAULT_TIMEOUT).min(turn::MAX_TIMEOUT) + START_SLACK
    } else {
        SEND_DEADLINE
    };
    let outcome = match command.output_within(deadline) {
        Ok(output) => read_answer(
            output.status.code(),
            &send.session,
            &String::from_utf8_lossy(&output.stdout),
            &String::from_utf8_lossy(&output.stderr),
        ),
        Err(error) => turn::Outcome::Failed {
            error: json!({"code": "chat.cloud_v2_unreachable",
                          "message": format!("could not run Cloud v2's send ({}): {error}", bridge.display()),
                          "details": {}, "retryable": true}),
            exit: 1,
        },
    };
    if matches!(outcome, turn::Outcome::Done(_)) {
        super::last_chat::remember(&send.session, None);
    }
    match outcome {
        turn::Outcome::Done(answer) if global.output == OutputMode::Human => {
            match answer.get("reply").and_then(Value::as_str) {
                Some(reply) => println!("{}", wire::sanitize_remote_text(reply)),
                None => println!(
                    "Sent to Cloud chat {}.",
                    answer.get("thread_id").and_then(Value::as_str).unwrap_or(chat)
                ),
            }
            0
        }
        outcome => turn::report(&outcome, global.output),
    }
}

#[cfg(test)]
#[path = "chat_send_v2_tests.rs"]
mod tests;
