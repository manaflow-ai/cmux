//! Step 3b's exec, asked again when the exec itself fails on the way ([`super::apply_settings`]).
//!
//! "Couldn't reach cmux Cloud", "the Cloud service is busy", "the machine did not answer": 32 of 33
//! `chat.settings_refused` in 24 h (2026-11-28) were that, with the chat already started. The script only sets two
//! values, so asking again is safe. A script that ran and was refused (`@@exit` not 0) comes back `Ok` and is judged
//! by the caller; a missing or forbidden machine and a command too long are never asked again. Never past the deadline.

use std::time::Duration;

use serde_json::{Value, json};

use super::{
    Deadline, GUEST_PRELUDE, Machine, Outcome, Request, Runner, at, command_too_long, exec, failed,
    link_wait, name_refused, name_script, out_of_time, sections, send_over_link, shell_quote,
};

/// How many times [`exec_settings`] runs its exec when the exec itself fails (not when the script refuses).
pub(super) const SETTINGS_EXEC_TRIES: u32 = 4;

/// [`exec`] of `script` on `machine_id`, up to [`SETTINGS_EXEC_TRIES`] times while the exec fails on the way and the
/// deadline holds; else the last error's words.
pub(super) fn exec_settings(
    runner: &mut dyn Runner,
    machine_id: &str,
    script: &str,
    deadline: Deadline,
) -> Result<String, String> {
    let mut tries = 1;
    loop {
        match exec(runner, machine_id, script) {
            Ok(ran) => return Ok(ran),
            Err(error) => {
                let final_refusal = matches!(
                    at(&error, "code").as_str().unwrap_or_default(),
                    "vm_not_found" | "vm_forbidden"
                ) || command_too_long(&error);
                if final_refusal || tries >= SETTINGS_EXEC_TRIES || deadline.passed(runner) {
                    return Err(at(&error, "message")
                        .as_str()
                        .unwrap_or("cloud exec failed")
                        .to_owned());
                }
                let pause = deadline.bound(runner, Duration::from_secs(2 * u64::from(tries)));
                runner.pause(pause);
                tries += 1;
            }
        }
    }
}

/// The `acp session set` script for `request`'s effort and mode on `session` (after
/// [`GUEST_PRELUDE`]), or None when neither is asked. Mode first: a harness may offer other
/// efforts in another mode. The first refusal stops it, its words under `@@set`.
pub(super) fn settings_script(request: &Request, session: &str) -> Option<String> {
    let named = request.chat_name.as_ref().map(|chat| name_script(chat, session));
    let sets: Vec<String> = [("mode", &request.mode), ("effort", &request.effort)]
        .into_iter()
        .filter_map(|(key, value)| {
            value.as_ref().map(|value| {
                format!(
                    "\"$c\" acp session set {} {} 2>&1",
                    shell_quote(session),
                    shell_quote(&format!("{key}={value}"))
                )
            })
        })
        .collect();
    let set = match sets.as_slice() {
        [] if named.is_none() => return None,
        [] => "echo \"@@exit 0\"".to_owned(),
        sets => format!("echo @@set; {}; x=$?; echo \"@@exit $x\"", sets.join(" && ")),
    };
    Some(format!("{GUEST_PRELUDE}{}{set}", named.unwrap_or_default()))
}

/// `request`'s effort and mode as the link sets them ([`link_wait::Setting`]), in [`settings_script`]'s order: mode
/// first. Empty when neither is asked.
pub(super) fn link_settings(request: &Request) -> Vec<link_wait::Setting> {
    [("mode", &request.mode), ("effort", &request.effort)]
        .into_iter()
        .filter_map(|(key, value)| {
            value.as_ref().map(|value| link_wait::Setting { key, value: value.clone() })
        })
        .collect()
}

/// What [`apply_settings`] did: how the effort and mode went (`link` or `exec`; None when none was asked), and the
/// chat's name the exec gave it (`--name`).
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Applied {
    pub(super) route: Option<&'static str>,
    pub(super) chat_name: Option<String>,
}

/// Step 3b, `--effort` and `--mode` on the new session (the composer's picks, applied as its chip would), before
/// the first prompt: over the machine's link when the chat's tab `tab` is known and no `--name` asks for the exec
/// (one round trip in the app's held link), else, or when the link does not take them, in one exec
/// ([`settings_script`], which also names the chat). A refusal there fails the start with the chat's answer so far,
/// so nothing runs at an effort or in a mode that was not asked for.
pub(super) fn apply_settings(
    runner: &mut dyn Runner,
    request: &Request,
    machine_id: &str,
    session: &str,
    tab: Option<u64>,
    answer: &Value,
    deadline: Deadline,
) -> Result<Applied, Outcome> {
    let Some(script) = settings_script(request, session) else { return Ok(Applied::default()) };
    if deadline.passed(runner) {
        return Err(out_of_time(request, &Machine::Target(machine_id.to_owned()), answer.clone()));
    }
    // Any link failure leaves a setting maybe untaken: the exec below sets them all (setting one twice is the same).
    if let Some(tab) = tab.filter(|_| request.chat_name.is_none())
        && send_over_link(runner, machine_id, tab, &link_settings(request), None, deadline).is_ok()
    {
        return Ok(Applied { route: Some("link"), chat_name: None });
    }
    let refused = |words: String| {
        failed(
            "chat.settings_refused",
            format!(
                "the chat started, but its effort or mode was not set: {}; nothing was sent \
                 (`cmux chat send {session} TEXT` sends it as it is)",
                words.trim()
            ),
            json!({"answer": answer, "effort": request.effort, "mode": request.mode}),
            1,
        )
    };
    let ran = exec_settings(runner, machine_id, &script, deadline).map_err(refused)?;
    let reported = sections(&ran);
    let chat_name = reported.get("chat_name").map(|name| name.trim().to_owned());
    if reported.get("exit").map(|code| code.trim()) == Some("0") {
        let route = (request.effort.is_some() || request.mode.is_some()).then_some("exec");
        return Ok(Applied { route, chat_name });
    }
    if let Some(chat) = request.chat_name.as_ref().filter(|_| chat_name.is_none()) {
        return Err(name_refused(
            chat,
            session,
            reported.get("name").map_or("", |w| w.trim()),
            answer,
        ));
    }
    Err(refused(reported.get("set").cloned().unwrap_or_default()))
}
