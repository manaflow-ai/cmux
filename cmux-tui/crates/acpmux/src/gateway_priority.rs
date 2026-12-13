//! Person priority on a model gateway (`model_gateway.rs`): a chat a person started asks the
//! gateway for its reserve, so agent lanes that drain the gateway's capacity never lock the
//! person out of their own chats (Leo, 2026-11-23: "man i cant even fucking talk to the gui
//! chats rn cuz of alleged "overload@"). The gateway's capacity refusal is what Claude Code
//! shows as "529 Overloaded".
//!
//! The daemon decides it at every spawn from `SessionMeta::created_by`
//! (`hub/created_by.rs`: the app, the proven person, or the person's phone or
//! browser), never from a profile, a preset or a request: [`mark`] sets
//! [`PERSON_ENV`] for a person's chat and removes it from every other, after
//! the session env. A sub-session, a lane an agent started or a script's chat
//! is no person's. The command builder (`agent/command.rs`) takes the mark
//! off the env, as it does acpmux's other markers, so the agent never sees it
//! and a daemon's own env can never pass one on. The launch then sends the
//! deployment's priority header (`Gateway::priority_header`) with `person` in
//! `ANTHROPIC_CUSTOM_HEADERS` ([`custom_headers`]) when the request goes to
//! the gateway: its base URL names it (`model_gateway::is_gateway_url`), or the
//! harness is one of its launchers (`model_gateway::is_launcher`), which keeps
//! every other line.
//! Any other route, or a deployment that names no header, gets nothing. An older priority line
//! is dropped, so a lane never inherits one from its login, except the one acpmux itself set
//! from [`crate::subrouter_priority::ENV`] (a coordinator's `coordinator`, a lane's
//! `background`): until 2026-11-24 this pass dropped that one too, so every coordinator ran as a
//! lane and its `/compact` was refused (Leo, 2026-11-24: "fix 529s properly with better
//! designs").

use crate::subrouter_session::HEADERS_ENV;

/// `1`: this chat is a person's. Set only by [`mark`], read and removed by the command builder.
pub const PERSON_ENV: &str = "ACPMUX_PERSON_CHAT";

/// Set [`PERSON_ENV`] in a spawn's env for a person's chat, remove it otherwise.
pub fn mark(env: &mut std::collections::BTreeMap<String, String>, person: bool) {
    if person {
        env.insert(PERSON_ENV.to_owned(), "1".to_owned());
    } else {
        env.remove(PERSON_ENV);
    }
}

/// The `ANTHROPIC_CUSTOM_HEADERS` value for a launch whose final env is `get`,
/// whose program is a gateway launcher when `launcher`, and that is a person's
/// chat when `person`: the existing lines minus any older priority line, plus
/// this chat's when it is a person's; `None` to leave the value unchanged (not
/// the gateway's route, no header named, or nothing to change).
pub fn custom_headers(
    get: impl Fn(&str) -> Option<String>,
    launcher: bool,
    person: bool,
) -> Option<String> {
    let gw = crate::model_gateway::get();
    let header = gw.priority_header.as_deref().map(str::trim).filter(|h| !h.is_empty())?;
    let gateway = get("ANTHROPIC_BASE_URL").is_some_and(|u| gw.is_url(&u));
    if !gateway && !launcher {
        return None;
    }
    let existing = get(HEADERS_ENV).unwrap_or_default();
    let is_priority =
        |l: &str| l.split(':').next().unwrap_or("").trim().eq_ignore_ascii_case(header);
    // acpmux's own class for this session (subrouter_priority.rs), which a
    // login's line must not replace and this pass must not drop.
    let own =
        get(crate::subrouter_priority::ENV).map(|v| v.trim().to_ascii_lowercase()).filter(|v| {
            crate::subrouter_priority::is_known(v) && !crate::subrouter_priority::is_background(v)
        });
    let want = if person { Some("person".to_owned()) } else { own };
    let mut lines: Vec<String> = existing
        .lines()
        .filter(|l| !l.trim().is_empty() && !is_priority(l))
        .map(str::to_owned)
        .collect();
    if let Some(value) = &want {
        lines.push(format!("{header}: {value}"));
    }
    let joined = lines.join("\n");
    let unchanged =
        existing.lines().filter(|l| !l.trim().is_empty()).collect::<Vec<_>>().join("\n");
    (joined != unchanged).then_some(joined)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "gateway_priority_tests.rs"]
mod tests;
