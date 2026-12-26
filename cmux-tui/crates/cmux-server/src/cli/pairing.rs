//! The server pairing catalog's local CLI entrypoints. Approval stays remote.

use std::io::Write;

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::{Args, Context, Output, lifecycle};
use crate::error::{Error, Result};
use crate::pairing::{self, Network, messages};

fn path(ctx: &Context<'_>, mutating: bool) -> Result<std::path::PathBuf> {
    let layout = if mutating {
        lifecycle::mutating_layout(ctx, false)?
    } else {
        lifecycle::layout(ctx, false)?
    };
    Ok(crate::fsx::local(&layout.state).join("pairing/identity.json"))
}

fn output(value: Value, invited_as: Option<&str>) -> Output {
    let messages = messages::current();
    // Approved is not reachable: "paired" is only said once this machine joined the team's machines.
    if value.pointer("/machine/state").and_then(Value::as_str) == Some("failed") {
        let code = value.pointer("/machine/code").and_then(Value::as_str).unwrap_or_default();
        let human = messages.not_joined(code);
        return Output::new(value, human);
    }
    let human = match value.get("state").and_then(Value::as_str) {
        Some("paired") if invited_as.is_some() => {
            format!("{} {}\n", messages.paired_as, invited_as.unwrap_or_default())
        }
        Some("paired") => {
            format!(
                "{} {}\n",
                messages.paired,
                value.get("host").and_then(Value::as_str).unwrap_or_default()
            )
        }
        Some("pending") => format!("{}\n", messages.pending),
        Some("network_pending") => format!("{}\n", messages.network_pending),
        Some("indeterminate") => format!("{}\n", messages.indeterminate),
        _ => format!("{}\n", messages.unpaired),
    };
    // Paired and joined, but the box does not keep itself on the newest build: why, as acpmux said.
    let human = match value.pointer("/machine/note").and_then(Value::as_str) {
        Some(note) => format!("{human}{note}\n"),
        None => human,
    };
    Output::new(value, human)
}

pub(super) fn status(ctx: &Context<'_>) -> Result<Output> {
    pairing::status(&path(ctx, false)?).map(|value| output(value, None))
}

/// The pairing entry of `server status --json`; an unreadable identity reads as unpaired.
pub(super) fn app_view(ctx: &Context<'_>) -> Value {
    path(ctx, false)
        .and_then(|path| pairing::app_view(&path, ctx.now_ms))
        .unwrap_or_else(|_| json!({"state": "unpaired"}))
}

pub(super) fn begin(ctx: &Context<'_>, args: &Args) -> Result<Output> {
    // Validate before creating a directory, key, HTTP client or socket.
    let api = pairing::named_api_origin(args.value("api-origin"))?;
    let invite = args.value("invite").map(pairing::invite::normalize).transpose()?;
    let name = args.value("name").map(str::to_owned).unwrap_or_else(pairing::info::name);
    if name.trim().is_empty()
        || name.encode_utf16().count() > 80
        || name.chars().any(char::is_control)
    {
        return Err(Error::usage("server.pair.invalid_name"));
    }
    let path = path(ctx, true)?;
    let info = json!({"name":name,"platform":std::env::consts::OS,
        "os_version":pairing::info::os_version(),"arch":std::env::consts::ARCH,"cmux_version":ctx.running_cmux});
    let network = Network::with_client_version(&ctx.running_cmux)?;
    let messages = messages::current();
    let mut value = pairing::enroll_with_invite(
        &path,
        &api,
        info,
        args.idempotency_key.as_deref(),
        invite.as_deref(),
        &network,
        ctx.now_ms,
        |progress| {
            let mut stderr = std::io::stderr().lock();
            if args.json {
                writeln!(stderr, "{progress}")
            } else {
                let words = progress
                    .get("words")
                    .and_then(Value::as_array)
                    .map(|values| {
                        values.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" ")
                    })
                    .unwrap_or_default();
                progress_text(&messages, progress, &words, &mut stderr)
            }
            .map_err(|_| Error::unreachable("server.pair.progress_unavailable"))?;
            stderr.flush().map_err(|_| Error::unreachable("server.pair.progress_unavailable"))
        },
    )?;
    if value.get("state").and_then(Value::as_str) == Some("paired")
        && value.get("machine").is_none()
    {
        value.set("machine", pairing::machine_join::recorded(&api));
    }
    Ok(output(value, invite.is_some().then_some(name.as_str())))
}

/// `cmux server unpair [--local]` (`cmux unpair`): sign this machine out of
/// cmux Cloud, then forget its pairing here, and say what was done.
pub(super) fn unpair(ctx: &Context<'_>, args: &Args) -> Result<Output> {
    let path = path(ctx, true)?;
    let local_only = args.has("local");
    let value = if local_only {
        pairing::unpair(&path, &NoBackend, true)?
    } else {
        pairing::unpair(&path, &Network::with_client_version(&ctx.running_cmux)?, false)?
    };
    let human = unpair_text(&messages::current(), &value);
    Ok(Output::new(value, human))
}

/// `--local` never reaches the backend.
struct NoBackend;

impl pairing::Transport for NoBackend {
    fn health(&self, _api: &str) -> Result<Value> {
        Err(Error::unreachable(pairing::unpair::UNREACHABLE))
    }
    fn begin(&self, _api: &str, _body: &Value) -> Result<Value> {
        Err(Error::unreachable(pairing::unpair::UNREACHABLE))
    }
    fn wait(
        &self,
        _api: &str,
        _begun: &cmux_server_core::pairing::enrollment::Begun,
    ) -> Result<cmux_server_core::pairing::enrollment::Waited> {
        Err(Error::unreachable(pairing::unpair::UNREACHABLE))
    }
}

/// One line per thing done: Cloud first, then the local record.
fn unpair_text(messages: &messages::Messages, value: &Value) -> String {
    let host = value.get("host").and_then(Value::as_str).unwrap_or_default();
    let mut out = String::new();
    match value.get("cloud").and_then(Value::as_str) {
        Some("signed_out") => out.push_str(&messages.unpair_signed_out.replace("{host}", host)),
        Some("already_revoked") => out.push_str(messages.unpair_already_revoked),
        Some("skipped") => out.push_str(messages.unpair_skipped),
        _ => {}
    }
    if !out.is_empty() {
        out.push('\n');
    }
    out.push_str(if value.get("removed").and_then(Value::as_bool) == Some(true) {
        messages.unpair_removed
    } else {
        messages.unpair_nothing
    });
    out.push('\n');
    out
}

/// What a person reads while the machine waits: the code to type into Add
/// Server, or after an invite, who confirms this machine and the words to
/// compare with theirs.
fn progress_text(
    messages: &messages::Messages,
    progress: &Value,
    words: &str,
    out: &mut impl Write,
) -> std::io::Result<()> {
    if progress.get("invited").and_then(Value::as_bool) == Some(true) {
        let who = match progress.get("inviter").and_then(Value::as_str) {
            Some(inviter) => messages.invite_confirm.replace("{inviter}", inviter),
            None => messages.invite_confirm_anyone.to_owned(),
        };
        return writeln!(out, "{who}\n{} {words}", messages.words);
    }
    writeln!(
        out,
        "{} {}\n{} {}\n{}",
        messages.code,
        progress.get("code").and_then(Value::as_str).unwrap_or_default(),
        messages.words,
        words,
        messages.approve
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn paired(machine: Value) -> Value {
        json!({"state":"paired","host":"host_1","machine":machine})
    }

    #[test]
    fn paired_is_only_said_once_the_machine_joined() {
        let messages = messages::current();
        let joined = || paired(json!({"state":"joined","machine_id":"machine_1"}));
        assert_eq!(output(joined(), Some("box")).human, format!("{} box\n", messages.paired_as));
        assert_eq!(output(joined(), None).human, format!("{} host_1\n", messages.paired));
        for (code, reason) in [
            ("server.pair.machine_join_no_acpmux", messages.join_no_acpmux),
            ("server.pair.machine_join_timeout", messages.join_timeout),
            ("server.pair.machine_join_missing", messages.join_no_credential),
            ("server.pair.machine_join_refused", messages.join_failed),
        ] {
            for invited_as in [Some("box"), None] {
                let value = paired(json!({"state":"failed","code":code}));
                let out = output(value.clone(), invited_as);
                assert!(!out.human.contains(messages.paired_as), "{}", out.human);
                assert!(!out.human.contains("host_1"), "{}", out.human);
                assert!(out.human.contains(reason) && out.human.contains(code), "{}", out.human);
                assert!(out.human.ends_with(&format!("{}\n", messages.join_next)), "{}", out.human);
                assert_eq!(out.json, value);
            }
        }
    }

    #[test]
    fn every_language_names_the_reason_and_the_next_step() {
        let mut seen = std::collections::BTreeSet::new();
        for locale in ["en", "ja", "de", "fr", "es", "ar", "ko", "zh-Hant", "zh-Hans"] {
            let messages = messages::for_locale(locale);
            let text = messages.not_joined("server.pair.machine_join_no_acpmux");
            assert!(text.contains("acpmux") && text.contains("`cmux server unpair`"), "{text}");
            assert!(!text.contains("{reason}"), "{text}");
            assert!(seen.insert(text), "{locale} repeats another language");
        }
    }
}
