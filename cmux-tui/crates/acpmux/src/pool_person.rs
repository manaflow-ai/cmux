    cmux_upstream_error::pool_wire::is_launcher(program)//! pool person priority: a chat a person started asks the pool gateway for the
//! last usable Claude accounts, so agent lanes that drain the pool never lock
//! the person out of their own chats (Leo, 2026-11-23: "man i cant even
//! fucking talk to the gui chats rn cuz of alleged "overload@"). The pool's
//! "no non-exhausted claude accounts" 503 is what Claude Code shows as
//! "529 Overloaded".
//!
//! The daemon decides it at every spawn from `SessionMeta::created_by`
//! (`hub/created_by.rs`: the app, the proven person, or the person's phone or
//! browser), never from a profile, a preset or a request: [`mark`] sets
//! [`PERSON_ENV`] for a person's chat and removes it from every other, after
//! the session env. A sub-session, a lane an agent started or a script's chat
//! is no person's. The command builder (`agent/command.rs`) takes the mark
//! off the env, as it does acpmux's other markers, so the agent never sees it
//! and a daemon's own env can never pass one on. The launch then sends `pool_wire::PRIORITY_HEADER: person` in
//! `ANTHROPIC_CUSTOM_HEADERS` ([`custom_headers`]) when the request goes to
//! the pool gateway: its base URL names the gateway
//! (`pool_cost_labels::is_pool_gateway`), or the harness is the pool launcher
//! ([`is_pool_launcher`]: `pool`, the `claude-pool` wrapper the app's default chat
//! profile runs, or a profile named for it), which keeps every line that is not
//! `X-Cmux-*`.
//! Any other route gets nothing. An older priority line is dropped, so a lane
//! never inherits one from its login, except the one acpmux itself set from
//! [`crate::pool_wire::PRIORITY_ENV::ENV`] (a coordinator's `coordinator`, a
//! lane's `background`): until 2026-11-24 this pass dropped that one too, so
//! on pool every coordinator ran as a lane and its `/compact` got the pool's
//! 503 (Leo, 2026-11-24: "fix 529s properly with better designs"). The
//! gateway reads the header as an admission class (model pool
//! `internal/proxy/admission_class.go`).

use crate::pool_session::HEADERS_ENV;

/// `1`: this chat is a person's. Set only by [`mark`], read and removed by the command builder.
pub const PERSON_ENV: &str = "ACPMUX_POOL_PERSON";
const HEADER: &str = "X-Cmux-Pool-Priority";

/// Set [`PERSON_ENV`] in a spawn's env for a person's chat, remove it otherwise.
pub fn mark(env: &mut std::collections::BTreeMap<String, String>, person: bool) {
    if person {
        env.insert(PERSON_ENV.to_owned(), "1".to_owned());
    } else {
        env.remove(PERSON_ENV);
    }
}

/// Whether `program` (or a profile or family name) is the pool launcher: `pool`
/// itself (`the pool launcher ...`), or the `claude-pool` wrapper and the profiles
/// named for it (`claude-pool`, `claude-pool-pipe`). The app's default chat
/// profile is a `claude-stdio` one whose argv is `~/.local/bin/claude-pool`, so
/// its family derives to plain `claude`: the program and profile name are what
/// say it goes to pool.
pub fn is_pool_launcher(program: &str) -> bool {
    let base = std::path::Path::new(program.trim()).file_name().and_then(|n| n.to_str());
    base.is_some_and(|b| b == "pool" || b == "claude-pool" || b.starts_with("claude-pool-"))
}

/// The `ANTHROPIC_CUSTOM_HEADERS` value for a launch whose final env is `get`,
/// whose program is the pool launcher when `launcher`, and that is a person's
/// chat when `person`: the existing lines minus any older priority line, plus
/// this chat's when it is a person's; `None` to leave the value unchanged (not
/// an pool route, or nothing to change).
pub fn custom_headers(
    get: impl Fn(&str) -> Option<String>,
    launcher: bool,
    person: bool,
) -> Option<String> {
    let gateway =
        get("ANTHROPIC_BASE_URL").is_some_and(|u| crate::pool_cost_labels::is_pool_gateway(&u));
    if !gateway && !launcher {
        return None;
    }
    let existing = get(HEADERS_ENV).unwrap_or_default();
    let is_priority =
        |l: &str| l.split(':').next().unwrap_or("").trim().eq_ignore_ascii_case(HEADER);
    // acpmux's own class for this session (pool_wire::PRIORITY_ENV.rs), which a
    // login's line must not replace and this pass must not drop.
    let own = get(crate::pool_priority::ENV)
        .map(|v| v.trim().to_ascii_lowercase())
        .filter(|v| crate::pool_priority::is_known(v));
    let want = if person { Some("person".to_owned()) } else { own };
    let mut lines: Vec<String> = existing
        .lines()
        .filter(|l| !l.trim().is_empty() && !is_priority(l))
        .map(str::to_owned)
        .collect();
    if let Some(value) = &want {
        lines.push(format!("{HEADER}: {value}"));
    }
    let joined = lines.join("\n");
    let unchanged =
        existing.lines().filter(|l| !l.trim().is_empty()).collect::<Vec<_>>().join("\n");
    (joined != unchanged).then_some(joined)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "pool_person_tests.rs"]
mod tests;
