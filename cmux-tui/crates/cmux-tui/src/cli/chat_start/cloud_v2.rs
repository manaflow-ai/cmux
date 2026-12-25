//! `cmux chat --on cloud|vm|vm:new|vm:NAME` on Cloud v2.
//!
//! The Cloud start of `cloud_start_chat.rs` drives a VM through the app's `cloud start-session` and
//! `cloud exec`, which the app no longer has. A Cloud chat is a Cloud v2 thread now, and the app's
//! bundle has its command line beside this `cmux` (`cmux-cloud-v2-bridge cloud start-chat`), the one
//! `cmux move --to cloud` runs. This file checks the start's words as `cloud start-chat` does
//! ([`cloud_start_chat::parse`]), gives them to the bridge signed in as the app is
//! ([`agent_move_v2::Bridge`]), and answers in `cloud start-chat`'s fields. What the bridge cannot do
//! is refused with a sentence before anything starts, never dropped.

use std::time::Duration;

use cmux_json::{JsonGet as _, JsonSet as _};
use serde_json::{Value, json};

use super::super::agent_move_v2::{self, Bridge};
use super::super::cloud_start_chat::{self, Machine, Parsed, Request};
use super::super::{GlobalArgs, OutputMode, wire};
use super::{Start, USAGE, UsageError, cloud_words, read_stdin, usage_failure};

/// What the bridge gets past the start's own timeout to sign in and answer.
const SLACK: Duration = Duration::from_secs(60);
/// What a VM's `workspace` starts with when Cloud v2 made it; its Cloud v2 id follows.
const WORKSPACE: &str = "cv2-";

/// Runs the start on Cloud v2 when the bridge is beside this `cmux` (a bundled app); None leaves it
/// to the start this `cmux` had before.
pub(super) fn run_if_bundled(global: &GlobalArgs, start: &Start, machine: &Machine) -> Option<i32> {
    let exe = std::env::current_exe().ok()?;
    let path = agent_move_v2::bridge_beside(&exe)?;
    let request = match cloud_words(start, machine)
        .and_then(|words| cloud_start_chat::parse(&words, read_stdin))
    {
        Ok(Parsed::Run(request)) => request,
        Ok(Parsed::Help) => {
            print!("{}", USAGE.get());
            return Some(0);
        }
        Err(error) => return Some(usage_failure(&error, global.output)),
    };
    if let Some(error) = not_possible(&request) {
        return Some(usage_failure(&error, global.output));
    }
    // The app's list says whether Cloud is on for this account, and which VM a name is.
    let (listed, bridge) = std::thread::scope(|scope| {
        let listed = scope.spawn(|| cloud_start_chat::app_machines(global));
        let bridge = Bridge::of(global, &exe, path);
        (listed.join().unwrap_or(Ok(Value::Null)), bridge)
    });
    let answer = listed
        .and_then(|listed| on_machine(machine, &listed))
        .and_then(|on| Ok((bridge.map_err(chat_error)?, on)))
        .and_then(|(bridge, on)| {
            let words = bridge_words(&request, on.as_deref());
            let output =
                bridge.command(&words).output_within(request.timeout + SLACK).map_err(|error| {
                    json!({"code": "chat.cloud_unreachable", "retryable": true, "details": {},
                           "message": format!("the Cloud chat did not answer: {error}; `cmux vm ls` shows whether its VM was made")})
                })?;
            read_answer(
                &request,
                output.status.code(),
                &String::from_utf8_lossy(&output.stdout),
                &String::from_utf8_lossy(&output.stderr),
            )
        });
    Some(match answer {
        Ok(answer) => {
            let id = |key: &str| answer.get_str(key);
            if let Some(session) = id("session_id") {
                super::super::last_chat::remember(session, id("machine_id"));
            }
            print(&answer, &request, global.output)
        }
        Err(error) => {
            let exit = error.get("exit").and_then(Value::as_i64).unwrap_or(1);
            wire::print_local_error(&error, global.output, i32::try_from(exit).unwrap_or(1))
        }
    })
}

/// Why this start cannot run on Cloud v2: an option its command line has no word for.
fn not_possible(request: &Request) -> Option<UsageError> {
    let named = matches!(request.machine, Machine::Named(_));
    let (option, instead) = [
        (named, "--on vm:new:NAME", "use --on vm:new"),
        (request.cwd.is_some(), "--cwd", "bring a folder with --from-folder DIR, or --repo"),
        (request.snapshot.is_some(), "--snapshot", "leave it out"),
        (request.team.is_some(), "--team", "choose the team in the app"),
        (request.account.is_some(), "--account", "choose the account in the app"),
        (request.topic.is_some(), "--topic", "leave it out"),
        (request.make_room, "--make-room", "pause a VM first with `cmux vm pause NAME`"),
        (request.provider.is_some(), "--provider", "leave it out"),
        (request.connection.is_some(), "--connection", "leave it out"),
        (request.chat_name.as_ref().is_some_and(|name| name.force), "--force", "leave it out"),
    ]
    .into_iter()
    .find_map(|(given, option, instead)| given.then_some((option, instead)))?;
    Some(UsageError::new(format!(
        "{option} is not possible for a Cloud chat yet, so nothing was started; {instead}"
    )))
}

/// The Cloud v2 id of the VM `machine` names in the app's list; None for a new one.
fn on_machine(machine: &Machine, listed: &Value) -> Result<Option<String>, Value> {
    let Machine::Target(id) = machine else { return Ok(None) };
    let rows = listed.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    let row = rows.iter().find(|row| row.get_str("machine_id") == Some(id));
    if let Some(on) = row
        .and_then(|row| row.get_str("workspace"))
        .and_then(|workspace| workspace.strip_prefix(WORKSPACE))
    {
        return Ok(Some(on.to_owned()));
    }
    let name = row.and_then(|row| row.get_str("title")).unwrap_or(id);
    Err(json!({"code": "chat_target.vm_without_chats", "retryable": false,
               "message": format!("{name} was made without Cloud chats, so a new chat cannot start on it; \
                                   use --on vm:new"),
               "details": {"vm": id}}))
}

/// The bridge's words for `request`. A value goes in its flag's own word, so a prompt that starts
/// with `-` stays a prompt.
fn bridge_words(request: &Request, on: Option<&str>) -> Vec<String> {
    let mut words: Vec<String> = ["cloud", "start-chat", "--json"].map(str::to_owned).into();
    let (repo, reference) = match &request.repo {
        Some((repo, reference)) => (Some(repo.as_str()), reference.as_deref()),
        None => (None, None),
    };
    for (flag, value) in [
        ("machine", on),
        ("agent", Some(request.agent.as_str()).filter(|agent| !agent.is_empty())),
        ("model", request.model.as_deref()),
        ("effort", request.effort.as_deref()),
        ("mode", request.mode.as_deref()),
        ("folder", request.from_folder.as_deref()),
        ("repo", repo),
        ("ref", reference),
        ("environment", request.environment.as_deref()),
        ("size", request.size.as_deref()),
        ("title", request.chat_name.as_ref().map(|name| name.name.as_str())),
        ("prompt", request.prompt.as_deref()),
    ] {
        words.extend(value.map(|value| format!("--{flag}={value}")));
    }
    if request.wait {
        let seconds = request.timeout.as_secs().max(1);
        words.extend(["--wait".to_owned(), format!("--timeout={seconds}")]);
    }
    words
}

/// The bridge's answer in `cloud start-chat`'s fields, or its error with the exit code beside it.
fn read_answer(
    request: &Request,
    code: Option<i32>,
    stdout: &str,
    stderr: &str,
) -> Result<Value, Value> {
    let parsed =
        |text: &str| serde_json::from_str::<Value>(text.trim()).ok().filter(Value::is_object);
    let Some(said) = parsed(stdout).filter(|said| said.get_str("session_id").is_some()) else {
        let refused = [stdout, stderr]
            .into_iter()
            .filter_map(parsed)
            .find_map(|said| said.get("error").filter(|error| error.is_object()).cloned());
        let mut error = refused.unwrap_or_else(|| {
            let line = stderr.trim().lines().last().unwrap_or("no answer").to_owned();
            json!({"code": "chat.cloud_unreachable", "message": format!("the Cloud chat did not start: {line}"),
                   "retryable": true})
        });
        if error.get("details").is_none() {
            error.set("details", json!({}));
        }
        error.set("exit", json!(code.filter(|code| *code != 0).unwrap_or(1)));
        return Err(error);
    };
    let mut answer = said.clone();
    let machine = said.get_str("machine_id").map(str::to_owned);
    let session = said.get_str("session_id").unwrap_or_default().to_owned();
    // What the bridge says of the folder it brought goes beside the word this command always had.
    if let Some(folder) = said.get("folder").filter(|folder| folder.is_object()) {
        answer.set("folder_sent", folder.clone());
    }
    let folder = if request.from_folder.is_some() { "copied" } else { "fresh" };
    let target = machine.as_ref().map(|id| format!("machine:{id}"));
    for (key, value) in [
        ("machine_id", json!(machine)),
        ("machine_name", said.get("machine_name").cloned().unwrap_or(Value::Null)),
        ("target", json!(target)),
        // The app shows a Cloud chat in its list; a start from here opens no tab.
        ("workspace_id", Value::Null),
        ("tab_id", Value::Null),
        ("host", Value::Null),
        ("agent", json!(request.agent)),
        ("folder", json!(folder)),
        (
            "follow_up",
            json!({"send": format!("cmux chat send {session} 'PROMPT' --on cloud --wait")}),
        ),
        ("path", json!("cloud_v2")),
    ] {
        answer.set(key, value);
    }
    for (key, value) in
        [("model", &request.model), ("effort", &request.effort), ("mode", &request.mode)]
    {
        if let Some(value) = value {
            answer.set(key, json!(value));
        }
    }
    if let Some(object) = answer.as_object_mut() {
        object.remove("exit");
    }
    let exit = said.get("exit").and_then(Value::as_i64).or(code.map(i64::from)).unwrap_or(1);
    if exit == 0 {
        return Ok(answer);
    }
    let failed = |code: &str, message: String| {
        json!({"code": code, "message": message, "retryable": false, "exit": exit,
               "details": {"answer": answer}})
    };
    Err(match said.get_str("state") {
        Some("permission_waiting" | "question_waiting") => failed(
            "chat.permission_waiting",
            "the agent asks for an answer: give it in the chat in the cmux app".to_owned(),
        ),
        _ if said.get("timed_out") == Some(&Value::Bool(true)) => failed(
            "chat.wait_timeout",
            format!(
                "the turn is still running after {}s of --timeout (machine start counts); the chat goes on in the cmux app",
                request.timeout.as_secs()
            ),
        ),
        _ => failed(
            "chat.turn_failed",
            wire::sanitize_remote_text(
                said.get_str("error").unwrap_or("the Cloud chat's turn failed"),
            ),
        ),
    })
}

/// The move's sign-in refusals under the chat's own name.
fn chat_error(mut error: Value) -> Value {
    if let Some(rest) = error.get_str("code").and_then(|code| code.strip_prefix("move.")) {
        let code = format!("chat.{rest}");
        error.set("code", json!(code));
    }
    error
}

fn print(answer: &Value, request: &Request, output: OutputMode) -> i32 {
    if request.timings {
        let stages = answer.get("stages").and_then(Value::as_object).into_iter().flatten();
        for (stage, ms) in stages.filter_map(|(stage, ms)| Some((stage, ms.as_f64()?))) {
            eprintln!("{stage:<24} {ms:>8.0} ms");
        }
    }
    if output != OutputMode::Human {
        return wire::print_local_success(answer, output);
    }
    let text = |key: &str| wire::sanitize_remote_text(answer.get_str(key).unwrap_or_default());
    match answer.get_str("reply") {
        Some(_) => println!("{}", text("reply")),
        None => println!("Started {} in Cloud.", text("session_id")),
    }
    eprintln!("vm {}  session_id {}", text("machine_id"), text("session_id"));
    0
}

#[cfg(test)]
#[path = "cloud_v2_tests.rs"]
mod tests;
