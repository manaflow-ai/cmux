//! The subrouter priority of a Claude Code session: `X-Subrouter-Priority:
//! interactive` or `background` on every model request, so the gateways keep
//! a reserved share of accounts and call slots for the chats Leo talks to
//! ("I can't even talk to the GUI chats right now because of alleged
//! overload", 2026-11-23). Interactive: a chat the person made (the app, the
//! phone) and a coordinator (`claude-sr2-coord`, `interim-coord`, any name
//! ending in `-coord`, or `-coord-old`), and a priority lane: a dictator (a
//! name containing `dictator`, e.g. `ci-217x-dictator`, whose merges stalled
//! 14:27Z-17:01Z on 2026-11-23 gateway 503s) or an ask lane (a name starting
//! `ask-`). Lanes a coordinator starts stay background: that is nearly every
//! lane, and a reserve everyone holds reserves nothing. Everything else acpmux launches
//! (lanes, helpers, subagents, relays, scripts) is background.
//!
//! The hub decides at spawn ([`profile_with`], from what the session records)
//! and puts [`ENV`] into the profile's env; the launch turns it into the
//! header line in `ANTHROPIC_CUSTOM_HEADERS` ([`custom_headers`]), after any
//! lines already there. A value a profile or login set itself wins.
//!
//! Only a request that goes through a gateway carries the header ([`via_gateway`]): a base
//! URL that is not Anthropic's own API, or the sr/sr2 launcher. A plain Claude Code chat on
//! a person's own login sends nothing; until 2026-11-26 every Claude chat of every user sent
//! it (Leo, 2026-11-26: "identify all the weird opinoinated fleet things we shipped into the
//! app and remove them").

use crate::subrouter_session::HEADERS_ENV;
use cmux_upstream_error::contains_ascii_ci;

fn starts_with_ascii_ci(s: &str, prefix: &str) -> bool {
    s.as_bytes()
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
}

fn ends_with_ascii_ci(s: &str, suffix: &str) -> bool {
    s.len()
        .checked_sub(suffix.len())
        .and_then(|at| s.as_bytes().get(at..))
        .is_some_and(|tail| tail.eq_ignore_ascii_case(suffix.as_bytes()))
}

fn canonical_known(value: &str) -> Option<&'static str> {
    let value = value.trim();
    if value.eq_ignore_ascii_case(INTERACTIVE) {
        Some(INTERACTIVE)
    } else if value.eq_ignore_ascii_case(BACKGROUND) {
        Some(BACKGROUND)
    } else if value.eq_ignore_ascii_case("coordinator") {
        Some("coordinator")
    } else if value.eq_ignore_ascii_case("batch") {
        Some("batch")
    } else {
        None
    }
}

/// `interactive` or `background`: the priority this process's requests carry.
/// A profile may also name one of subrouter's other classes, `coordinator` or
/// `batch` (subrouter-internal `internal/proxy/admission_class.go`; the
/// gateway finds a `/compact` from the request body itself).
pub const ENV: &str = "SUBROUTER_PRIORITY";
const HEADER: &str = "X-Subrouter-Priority";
pub const INTERACTIVE: &str = "interactive";
pub const BACKGROUND: &str = "background";

/// Whether `value` (lowercase) is a priority [`ENV`] may carry.
pub fn is_known(value: &str) -> bool {
    matches!(value, INTERACTIVE | BACKGROUND | "coordinator" | "batch")
}

/// Whether `value` (any case) names the background class (`background`, or the gateway's own
/// name for it, `lane`). acpmux never exports it in an agent's env nor sends it as a header,
/// whoever set it (the hub's class, a profile, a login, this daemon's own env): a child the
/// agent starts (`claude -p` in its shell, a helper) inherited it and was a background request
/// too. A session of the background class sends no priority at all, which every gateway reads
/// as the same lane class (subrouter-internal `admission_class.go`: empty is lane), and a
/// gateway that knows the caller is a person raises it (Lawrence, 2026-12-04: "every request
/// we make goes to sr2 at interactive priority ... never send background").
pub fn is_background(value: &str) -> bool {
    let value = value.trim();
    value.eq_ignore_ascii_case(BACKGROUND) || value.eq_ignore_ascii_case("lane")
}

/// Whether the header line `line` is a background priority line.
fn is_background_line(line: &str) -> bool {
    let (name, value) = line.split_once(':').unwrap_or((line, ""));
    name.trim().eq_ignore_ascii_case(HEADER) && is_background(value)
}

/// Whether `name` is a coordinator session's name.
pub fn is_coordinator(name: &str) -> bool {
    let name = name.trim();
    name.eq_ignore_ascii_case("interim-coord")
        || ends_with_ascii_ci(name, "-coord")
        || ends_with_ascii_ci(name, "-coord-old")
}

/// Whether `name` is a priority lane that keeps the interactive share: a
/// dictator or an ask lane.
pub fn is_priority_lane(name: &str) -> bool {
    let name = name.trim();
    contains_ascii_ci(name, "dictator") || starts_with_ascii_ci(name, "ask-")
}

/// The priority of a session named `name`; `for_person`: the person made it
/// (`host_level::made_for_a_person`).
pub fn classify(name: &str, for_person: bool) -> &'static str {
    if for_person || is_coordinator(name) || is_priority_lane(name) {
        INTERACTIVE
    } else {
        BACKGROUND
    }
}

/// The session tag that sets a session's priority by hand: `interactive` or `background`.
pub const TAG: &str = "priority";

/// The [`TAG`] a `session/new` asks for in `_meta.acpmux.tags` (`interactive` or `background`),
/// which the hub keeps on the chat before its agent first spawns (`NewRequest::priority`).
///
/// The tags the create carries were applied only after `new_session_with_id` had spawned the
/// agent, whose priority is fixed at spawn (`lifecycle_cold_start.rs`), so a create's own tag
/// never reached its first process. On a Cloud machine every chat the person starts (the app,
/// `cmux cloud start-chat`, the phone) arrives from the cmux daemon over the unix socket, which
/// proves no person: it was created by a script, ran `background`, and the gateway refused it
/// from the interactive reserve (cloud-chat-replies-production, 2026-11-28 02:49Z: "Request
/// rejected (429) · background requests are held out of the interactive reserve"). The tag is
/// already writable by any local client (`_acpmux/tag`), so taking it at create grants nothing new.
pub fn asked_tag(acpmux_meta: Option<&serde_json::Value>) -> Option<String> {
    let value = acpmux_meta?.get("tags")?.get(TAG)?.as_str()?.trim();
    if value.eq_ignore_ascii_case(INTERACTIVE) {
        Some(INTERACTIVE.to_owned())
    } else if value.eq_ignore_ascii_case(BACKGROUND) {
        Some(BACKGROUND.to_owned())
    } else {
        None
    }
}

/// Whether a session's role makes it a coordinator, whatever its name.
///
/// On 2026-11-24 at 21:1xZ the interim coordinator's `/compact` failed with "503 no
/// non-exhausted claude accounts available; next account frees up in 29m". The interim
/// coordinator runs as `cosmic-gray/interim-coord-2`, and its deputies as `coord-deputy*`,
/// `coord-successor` and `coord-dispatcher`. None of them matched [`is_coordinator`]'s names, so
/// they were sent as background, and the gateway's interactive reserve
/// (subrouter-internal#85) held nothing back for them. A role is now read from what the
/// session is: `leads` (live sessions report to it through `lane.reportsTo`, as `acpmux ls
/// --leads` derives a leader), an `interim-` name (each interim coordinator's generated name)
/// or `chief`. The tag [`TAG`] overrides all of it.
pub fn classify_role(
    name: &str,
    for_person: bool,
    leads: usize,
    tag: Option<&str>,
) -> &'static str {
    if let Some(t) = tag.map(str::trim) {
        if t.eq_ignore_ascii_case(INTERACTIVE) {
            return INTERACTIVE;
        }
        if t.eq_ignore_ascii_case(BACKGROUND) {
            return BACKGROUND;
        }
    }
    // A sub-session's name carries its parent's (`coord-successor/ws-disk`): only its own
    // last segment names its role.
    let own = name.rsplit('/').next().unwrap_or(name).trim();
    if leads > 0
        || starts_with_ascii_ci(own, "interim-")
        || own.eq_ignore_ascii_case("chief")
        || starts_with_ascii_ci(own, "chief-")
    {
        return INTERACTIVE;
    }
    classify(own, for_person)
}

/// `profile` with [`ENV`] set to this session's priority, unless the profile names a priority
/// itself. A background value is never set: the hub's background class leaves [`ENV`] unset,
/// and a profile's own background value is removed, so `priority` takes its place when it is
/// not background ([`is_background`]).
pub fn profile_with(
    profile: &crate::config::HarnessProfile,
    priority: &'static str,
) -> crate::config::HarnessProfile {
    let mut profile = profile.clone();
    set_value(&mut profile.env, priority);
    profile
}

/// [`ENV`] in a profile's `env`, unless it names one already; never a background one
/// ([`is_background`]).
pub fn set(env: &mut std::collections::BTreeMap<String, String>, name: &str, for_person: bool) {
    set_value(env, classify(name, for_person));
}

fn set_value(env: &mut std::collections::BTreeMap<String, String>, priority: &str) {
    if env.get(ENV).is_some_and(|v| is_background(v)) {
        env.remove(ENV);
    }
    if !is_background(priority) {
        env.entry(ENV.to_owned()).or_insert_with(|| priority.to_owned());
    }
}

/// Whether a launch whose final env is `get` reaches a gateway that reads the header: its
/// `ANTHROPIC_BASE_URL` names a host other than Anthropic's API, or `launcher` (the program
/// is the sr or sr2 launcher, which adds its own gateway). A direct Anthropic request, the
/// default for anyone not on our gateways, is not one.
pub fn via_gateway(get: impl Fn(&str) -> Option<String>, launcher: bool) -> bool {
    if launcher {
        return true;
    }
    let Some(url) = get("ANTHROPIC_BASE_URL") else { return false };
    let rest = url.trim().split_once("://").map_or(url.trim(), |(_, r)| r);
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    let name = host.rsplit_once(':').map_or(host, |(n, _)| n);
    !name.is_empty() && !name.eq_ignore_ascii_case("api.anthropic.com")
}

/// The `ANTHROPIC_CUSTOM_HEADERS` value for a process whose final env is
/// `get`: the existing lines (an older priority line dropped) plus this
/// one, or `None` when [`ENV`] is unset or not a known priority, or the
/// request goes to no gateway ([`via_gateway`]; `launcher` as there).
/// A background priority ([`is_background`]) is never sent: a background line already
/// there (a login's) is dropped, and none is added.
pub fn custom_headers(get: impl Fn(&str) -> Option<String>, launcher: bool) -> Option<String> {
    let existing = get(HEADERS_ENV).unwrap_or_default();
    let raw_priority = get(ENV);
    let priority = raw_priority
        .as_deref()
        .and_then(canonical_known)
        .filter(|p| !is_background(p) && via_gateway(&get, launcher));
    let Some(priority) = priority else {
        // No line of ours: only a background line goes.
        if !existing.lines().any(is_background_line) {
            return None;
        }
        let kept: Vec<&str> =
            existing.lines().filter(|l| !l.trim().is_empty() && !is_background_line(l)).collect();
        return Some(kept.join("\n"));
    };
    let mut lines: Vec<String> = existing
        .lines()
        .filter(|l| {
            let name = l.split(':').next().unwrap_or("").trim();
            !l.trim().is_empty() && !name.eq_ignore_ascii_case(HEADER)
        })
        .map(str::to_owned)
        .collect();
    lines.push(format!("{HEADER}: {priority}"));
    Some(lines.join("\n"))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "subrouter_priority_tests.rs"]
mod tests;
