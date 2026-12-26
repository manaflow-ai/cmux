//! `cmux chat send SESSION TEXT` to a chat on Cloud v2.
//!
//! A chat that moved to Cloud refuses a prompt here (`chat.in_cloud`, acpmux `hub/in_cloud.rs`).
//! That refusal is what sends it on ([`follow`]), so a send to a chat here pays nothing for it.
//! With `--on vm:ID|NAME|cloud` the prompt goes to Cloud at once; a chat on a VM that Cloud v2 does
//! not know goes the way it did before ([`send`]). A chat still on its way there, or one Cloud has
//! not answered for, keeps the refusal's own words.
//!
//! The route is the bridge beside this `cmux`, as the move's is: `cmux-cloud-v2-bridge cloud send
//! CHAT TEXT [--wait --timeout S] --json` (cloud-ts cli-cloud.ts), signed in as the app is
//! (agent_move_v2's `Bridge`). The bridge finds a moved chat's thread by any id of it.

use std::path::Path;
use std::time::Duration;

use serde_json::{Value, json};

use super::super::agent_move_v2::{self, Bridge};
use super::super::agents::{chat, turn};
use super::super::{GlobalArgs, OutputMode, wire};
use super::Send;

/// What the bridge gets past `--wait`'s own timeout to start, sign in and answer.
const START_SLACK: Duration = Duration::from_secs(60);
/// A send without `--wait` returns once Cloud has the prompt (a chat not ready yet waits up to 60 s).
const SEND_DEADLINE: Duration = Duration::from_secs(120);

/// Whether `--on` names Cloud: `cloud`, or a VM (`vm:ID|NAME`, never `vm:new` for a running chat).
pub(super) fn names_cloud(on: &str) -> bool {
    on == "cloud" || on.strip_prefix("vm:").is_some_and(|vm| !vm.is_empty() && vm != "new")
}

/// Whether the prompt goes to Cloud with no word from here: `--on` names Cloud, or the session is a
/// Cloud thread's own id (`th_...`) and `--on` names nothing else.
pub(super) fn lives_there(session: &str, on: Option<&str>) -> bool {
    let thread = session.strip_prefix("th_").is_some_and(|id| !id.is_empty());
    on.map_or(thread, names_cloud)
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

/// What a person reads when nothing says whether Cloud has the prompt: sent again, it could run twice.
const UNCONFIRMED: &str = "Cloud didn't confirm this message. It may have arrived. Check the chat before you send it again.";

fn failed(code: &str, message: &str, details: Value, retryable: bool, exit: i32) -> turn::Outcome {
    let error =
        json!({"code": code, "message": message, "details": details, "retryable": retryable});
    turn::Outcome::Failed { error, exit: if exit == 0 { 1 } else { exit } }
}

fn unconfirmed(cause: &str, exit: i32) -> turn::Outcome {
    failed("chat.cloud_unconfirmed", UNCONFIRMED, json!({"cause": cause}), false, exit)
}

/// The bridge's answer as `chat send`'s: on success its `{thread_id, session_id, sent, state,
/// reply, timed_out, ...}` with `session` (the id the person named) and the route, and its exit
/// (0 ok, 1 the turn failed, 3 the wait ran out); else its refusal `{"error", "code", "sent"}`
/// (cli-cloud.ts `refusalOf`) and exit. A bridge that ended without a word may have sent it.
pub(super) fn read_answer(
    code: Option<i32>,
    session: &str,
    stdout: &str,
    stderr: &str,
) -> turn::Outcome {
    let exit = code.unwrap_or(1);
    let said = serde_json::from_str::<Value>(stdout.trim()).ok().filter(Value::is_object);
    let Some(mut answer) = said else {
        let cause = [stderr.trim(), stdout.trim()].into_iter().find(|text| !text.is_empty());
        return unconfirmed(cause.unwrap_or("no answer"), exit);
    };
    // A turn's answer has the thread it ran in; its `error` is a failed turn's words.
    if answer.get("thread_id").is_none() {
        return refused(&answer, exit);
    }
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
    let message = answer.get("error").and_then(Value::as_str).unwrap_or(message).to_owned();
    failed(code, &message, json!({"answer": answer}), timed_out, exit)
}

/// The bridge's refusal in its own words. Only one that says Cloud never got the prompt can be worth
/// a retry; one with no `sent` came before the bridge asked Cloud.
fn refused(answer: &Value, exit: i32) -> turn::Outcome {
    let text = |key: &str| answer.get(key).and_then(Value::as_str);
    let why = text("error").unwrap_or("no reason given");
    match answer.get("sent") {
        Some(Value::Bool(true)) => failed(
            "chat.cloud_reply_unread",
            &format!("Cloud has this message, but its reply could not be read: {why}"),
            json!({"cause": text("code")}),
            false,
            exit,
        ),
        Some(Value::Null) => unconfirmed(why, exit),
        _ => {
            let code = text("code").unwrap_or("chat.cloud_refused");
            let retryable = matches!(code, "chat.not_ready" | "server.unreachable");
            failed(code, why, json!({}), retryable, exit)
        }
    }
}

/// What a bridge that gave no output says. Only one that was never there, or may not run, has
/// certainly sent nothing.
pub(super) fn no_run(error: &std::io::Error) -> turn::Outcome {
    use std::io::ErrorKind::{NotFound, PermissionDenied};
    if matches!(error.kind(), NotFound | PermissionDenied) {
        let message = format!("could not run Cloud v2's send: {error}");
        return failed("chat.cloud_v2_unreachable", &message, json!({}), true, 1);
    }
    unconfirmed(&error.to_string(), 1)
}

/// Whether Cloud v2 has no such chat, said before anything was sent. (`not_found` alone can also
/// be a chat that went while its reply was waited for.)
pub(super) fn knows_no_such_chat(outcome: &turn::Outcome) -> bool {
    matches!(outcome, turn::Outcome::Failed { error, .. } if error["code"] == "chat.not_found")
}

/// Whether `receipt` says the chat refused the prompt because it is, or may be, in Cloud.
pub(super) fn refused_for_cloud(receipt: &Value) -> bool {
    receipt
        .pointer("/result/error")
        .and_then(Value::as_str)
        .is_some_and(|error| error.starts_with("chat.in_cloud"))
}

/// Whether `session` runs in a Cloud thread now (acpmux `hub/in_cloud.rs`), so its copy here takes
/// no prompt. A chat still on its way there runs in none yet.
fn in_cloud(session: &str, socket: Option<&Path>) -> Result<bool, String> {
    chat::acp::read_on(socket, async |client| {
        let ask = json!({"sessionId": session, "fromCloud": "ask"});
        let answer = client.request("_acpmux/wake", ask).await?;
        Ok(answer.pointer("/inCloud/threadId").is_some_and(Value::is_string))
    })
}

/// Sends on to Cloud a prompt the chat here refused, when it runs there now, and says so on
/// stderr; None leaves the refusal to be printed.
pub(super) fn follow(global: &GlobalArgs, send: &Send, receipt: &Value) -> Option<i32> {
    if !refused_for_cloud(receipt) {
        return None;
    }
    let found = chat::scoped_chat(global, &send.session).ok()?;
    if !in_cloud(&found.id, found.socket()).ok()? {
        return None;
    }
    let exe = std::env::current_exe().ok()?;
    let bridge = agent_move_v2::bridge_beside(&exe)?;
    eprintln!("This chat runs in Cloud now; sending it there.");
    Some(match Bridge::of(global, &exe, bridge) {
        Ok(bridge) => report(global, send, &found.id, run(&bridge, &found.id, send)),
        Err(error) => wire::print_local_error(&error, global.output, 1),
    })
}

/// Sends on Cloud v2 when the bridge is beside this `cmux` (a bundled app); None leaves the send
/// to `chat_send`'s routes, with nothing sent. A `--on vm:` that Cloud v2 cannot be asked about, or
/// whose chat it does not know, is one of those: the VM may be from before Cloud v2.
pub(super) fn send(global: &GlobalArgs, send: &Send) -> Option<i32> {
    let exe = std::env::current_exe().ok()?;
    let bridge = agent_move_v2::bridge_beside(&exe)?;
    let on_vm = send.on.as_deref().is_some_and(|on| on.starts_with("vm:"));
    let bridge = match Bridge::of(global, &exe, bridge) {
        Ok(bridge) => bridge,
        Err(_) if on_vm => return None,
        Err(error) => return Some(wire::print_local_error(&error, global.output, 1)),
    };
    let outcome = run(&bridge, &send.session, send);
    if on_vm && knows_no_such_chat(&outcome) {
        return None;
    }
    Some(report(global, send, &send.session, outcome))
}

fn run(bridge: &Bridge, chat: &str, send: &Send) -> turn::Outcome {
    let mut command = bridge.command(&bridge_words(chat, &send.text, send.wait, send.timeout));
    let deadline = if send.wait {
        send.timeout.unwrap_or(turn::DEFAULT_TIMEOUT).min(turn::MAX_TIMEOUT) + START_SLACK
    } else {
        SEND_DEADLINE
    };
    match command.output_within(deadline) {
        Ok(output) => read_answer(
            output.status.code(),
            &send.session,
            &String::from_utf8_lossy(&output.stdout),
            &String::from_utf8_lossy(&output.stderr),
        ),
        Err(error) => no_run(&error),
    }
}

fn report(global: &GlobalArgs, send: &Send, chat: &str, outcome: turn::Outcome) -> i32 {
    if matches!(outcome, turn::Outcome::Done(_)) {
        super::super::last_chat::remember(&send.session, None);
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
#[path = "cloud_v2_tests.rs"]
mod tests;
