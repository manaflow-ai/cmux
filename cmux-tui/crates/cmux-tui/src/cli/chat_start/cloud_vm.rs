//! The Cloud VM a start's `--on vm` (`my_vm`) and `--on cloud` (`cloud_vm`) pick from the app's
//! `cloud list-machines` answer (moved from chat_start.rs as is), and the app's New Cloud Chat spelled as
//! the `--on vm:new` start it is ([`new_cloud_chat_words`]).

use std::borrow::Cow;

use cmux::ChatTargetRefusal;
use cmux_json::JsonGet as _;
use serde_json::{Value, json};

use super::super::cloud_start_chat::Machine;
use super::{not_loaded, refusal, refused, retryable};

/// The VM statuses `--on vm` does not reuse: a VM that is failing or going away.
const NOT_REUSED: &[&str] = &["failed", "deleting", "deleted", "destroyed"];

/// `--on vm`, "my VM" (Leo's CLI walkthrough, 2026-11-07): the one VM
/// of yours the app lists, a new one when you have none, or the one running VM of several. Several VMs and not
/// one running is refused with their names, never guessed; a paused VM resumes when the chat
/// starts on it (the app's `start-chat --target`).
pub(super) fn my_vm(listed: &Value) -> Result<Machine, Value> {
    let usable = usable_vms(listed)?;
    let running: Vec<&Value> =
        usable.iter().copied().filter(|row| row.get_str("status") == Some("running")).collect();
    // A VM the app is still making (`creating`, not failed) is mine too: never start a second.
    let making = listed
        .get("creating")
        .and_then(Value::as_array)
        .is_some_and(|rows| rows.iter().any(|row| row.get_str("status") != Some("failed")));
    let id = match (usable.as_slice(), running.as_slice()) {
        ([], _) if making => {
            return Err(retryable(refusal(
                "chat_target.vm_starting",
                "your Cloud VM is still being made".to_owned(),
                "run this command again once `cmux vm ls` lists it",
                json!({}),
            )));
        }
        ([], _) => return Ok(Machine::New),
        ([only], _) | (_, [only]) => only.get_str("machine_id"),
        _ => None,
    };
    if let Some(id) = id {
        return Ok(Machine::Target(id.to_owned()));
    }
    let names: Vec<&str> = usable
        .iter()
        .map(|row| row.get_str("title").or(row.get_str("machine_id")).unwrap_or(""))
        .collect();
    Err(refusal(
        "chat_target.which_vm",
        format!("you have {} Cloud VMs: {}", usable.len(), names.join(", ")),
        "name one with --on vm:NAME (`cmux vm ls`), or use --on vm:new",
        json!({"names": names}),
    ))
}

/// The VMs `listed` (the app's `cloud list-machines` answer) has that a chat may reuse: not
/// failing or going away. Refused when the list says signed out, or is not loaded yet.
pub(super) fn usable_vms(listed: &Value) -> Result<Vec<&Value>, Value> {
    if listed.pointer("/account/signed_in") == Some(&Value::Bool(false)) {
        return Err(refused(&ChatTargetRefusal::SignedOut));
    }
    if let Some(error) = not_loaded(listed) {
        return Err(error);
    }
    let rows = listed.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    Ok(rows
        .iter()
        .filter(|row| !row.get_str("status").is_some_and(|status| NOT_REUSED.contains(&status)))
        .collect())
}

/// `--on cloud`: cmux Cloud picks the place, so the person is never asked which VM (the help:
/// "cmux Cloud runs it; where may change"; `--on vm` may still ask). It is always a new VM, never
/// one of the person's others (the user, 2026-11-29: "never reuse any machines"): an old paused one
/// may run an image the carrier refuses, and its resume alone takes about a minute. The list is still
/// read so a signed-out or not-yet-loaded app is refused, never answered with a new VM.
/// With AutoCloud on (`cloud.autoCloud`, default off), the person's agent VM instead, the one their
/// provider login is on, paused too (the start resumes it), never a second while one is being made
/// (`auto_place::agent_vm_for_cloud`).
pub(super) fn cloud_vm(listed: &Value, auto_cloud: bool) -> Result<Machine, Value> {
    usable_vms(listed)?;
    if !auto_cloud {
        return Ok(Machine::New);
    }
    super::auto_place::agent_vm_for_cloud(listed).ok_or_else(|| {
        retryable(refusal(
            "chat_target.vm_starting",
            "your Cloud VM is still being made".to_owned(),
            "run this command again once `cmux vm ls` lists it",
            json!({}),
        ))
    })
}

#[cfg(test)]
#[path = "cloud_vm_tests.rs"]
mod tests;

/// The app's New Cloud Chat with a prompt, from the CLI: `cmux action palette-new-cloud-chat --prompt TEXT`
/// is `cmux chat --on vm:new --prompt TEXT`, word for word, so the action and the command are one start
/// (Leo, 2026-12-01: "creating a machine in gui is not that slow? i think? so what's happening?"). Every
/// `cmux chat` flag after it applies. With no prompt the action stays the app's own (a new tab whose
/// composer has Cloud picked), and any other words come back as they are.
pub(super) fn new_cloud_chat_words(args: &[String]) -> Cow<'_, [String]> {
    let Some(at) =
        args.windows(2).position(|pair| pair[0] == "action" && pair[1] == "palette-new-cloud-chat")
    else {
        return Cow::Borrowed(args);
    };
    let rest = &args[at + 2..];
    let prompted = rest
        .iter()
        .take_while(|word| *word != "--")
        .any(|word| matches!(word.as_str(), "--prompt" | "-p") || word.starts_with("--prompt="));
    if !prompted {
        return Cow::Borrowed(args);
    }
    let mut words = args[..at].to_vec();
    words.extend(["chat", "--on", "vm:new"].map(str::to_owned));
    words.extend_from_slice(rest);
    Cow::Owned(words)
}
