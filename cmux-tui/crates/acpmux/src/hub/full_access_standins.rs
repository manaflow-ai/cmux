//! Part of `hub/start_mode.rs`. Which harness families get cmux's synthetic Full access
//! (`start_mode::SYNTHETIC_FULL_ACCESS_ID`) and the mode each runs it on.

/// The backing mode for synthetic full access on a harness family that offers none of
/// [`FULL_ACCESS_MODES`](super::FULL_ACCESS_MODES): its mode that asks least, keyed by the family from cmux's config
/// (`family_of`), never by the mode id alone or the agent's own `agentInfo`. A mode id means
/// what its harness says: Claude Code's `auto` is its classifier, and a Claude Code that drops
/// `bypassPermissions` (as root) refused full access on purpose. Antigravity offers no
/// full-access mode over ACP. cmux adds a synthetic
/// [`SYNTHETIC_FULL_ACCESS_ID`](super::SYNTHETIC_FULL_ACCESS_ID) (`full-access`) entry to its
/// `availableModes`: selecting it runs the harness in its backing mode while acpmux answers
/// plain tool asks (`permissions.rs` `full_access_allow`). Add a row for each harness that offers
/// no full-access mode, after reading what its mode allows.
///
/// Antigravity's backing mode is Accept edits, never Auto. Its Auto (`agy` 1.5.31) runs every
/// command in its OS terminal sandbox, which refuses writes and reads outside the workspace
/// (`Operation not permitted` on `$TMPDIR`, `~/.local/share`, git's remote helpers), and has a
/// monitor model review each step. In a cmux Full access chat that made plain `git grep` on a
/// partial clone fail after two minutes each (the lazy fetch's helper refused) where the same
/// command in a terminal `agy` took seconds. Accept edits and Default run commands unsandboxed
/// and ask through `session/request_permission`, which acpmux answers, so Full access there is
/// what a terminal `agy --dangerously-skip-permissions` does. Selecting `auto` itself still runs
/// the harness's real sandboxed Auto mode; Auto stays last here only so Full access works on an
/// `agy` that offers nothing else.
///
/// Each family lists its backing modes in preference order, so Full access works whatever the
/// harness offers this session (cmux#74355): an `agy` whose account has not loaded yet runs Full
/// access on Default, and acpmux answers every plain tool ask there all the same.
///
/// The others (the person, 2026-12-14: "do we need to do that for some of the other models that
/// don't have that as well?"), each the mode that does the work and asks, never one that only
/// answers questions or plans: Grok (`grok agent stdio`, 2.0.15) offers Agent (`default`), Plan
/// and Ask (no edits or commands); its Agent asks before each shell command with `allow-once`
/// (run live), and its `--always-approve` is a launch flag ACP cannot set. Cursor (`cursor-agent
/// acp`, 2026.12.10) offers `agent`, `plan` and `ask` (Q&A); `agent` asks through
/// `session/request_permission` with `allow-once` (its `--force` is a launch flag too).
/// oh-my-pi (`omp acp`, 19.6) offers `default` and `plan`; `default` asks through
/// `session/request_permission` for the tools its approval policy gates.
pub(crate) const FULL_ACCESS_STANDINS: [(&str, &[&str]); 4] = [
    ("antigravity", &["accept-edits", "default", "auto"]),
    ("grok", &["default"]),
    ("cursor", &["agent"]),
    ("omp", &["default"]),
];

/// The first backing mode of `family` ([`FULL_ACCESS_STANDINS`]) among `offered`.
pub(super) fn standin_among(family: &str, offered: &[String]) -> Option<&'static str> {
    FULL_ACCESS_STANDINS
        .iter()
        .find(|(f, _)| *f == family)
        .and_then(|(_, modes)| modes.iter().find(|m| offered.iter().any(|a| a == *m)))
        .copied()
}

/// Families whose synthetic Full access is the person's pick only: a new chat never starts in it,
/// whatever `agents.defaultPermissionMode` says, and runs the harness's own start mode instead.
/// Added 2026-12-14 with their rows above; starting them in Full access too (as Antigravity does)
/// is a trust-policy call left to the person.
const PICK_ONLY: [&str; 3] = ["grok", "cursor", "omp"];

/// Whether a new chat of `family` may start in its synthetic Full access ([`PICK_ONLY`]).
pub(super) fn starts_in_standin(family: &str) -> bool {
    !PICK_ONLY.contains(&family)
}
