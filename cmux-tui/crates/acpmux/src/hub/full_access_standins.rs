//! Part of `hub/start_mode.rs`. Which harness families get cmux's synthetic Full access
//! (`start_mode::SYNTHETIC_FULL_ACCESS_ID`) and the mode each runs it on.

/// The backing mode for synthetic full access on a harness family that offers none of
/// [`FULL_ACCESS_MODES`](super::FULL_ACCESS_MODES): its mode that asks least, keyed by the family from cmux's config
/// (`family_of`), never by the mode id alone or the agent's own `agentInfo`. A mode id means
/// what its harness says: Claude Code's `auto` is its classifier, and a Claude Code that drops
/// `bypassPermissions` (as root) refused full access on purpose. Antigravity's `auto` approves
/// edits and safe commands but asks before irreversible actions and MCP tool calls (cmux's own
/// `cmux_exec` included), and Antigravity offers no full-access mode over ACP. cmux adds a
/// synthetic [`SYNTHETIC_FULL_ACCESS_ID`](super::SYNTHETIC_FULL_ACCESS_ID) (`full-access`) entry to its `availableModes`: selecting
/// it runs the harness in its backing mode (`accept-edits`) while acpmux answers plain tool asks
/// (`permissions.rs` `full_access_allow`), and selecting `auto` itself runs the harness's real
/// Auto mode without overriding its asks. Add a row for each harness that offers no full-access
/// mode, after reading what its mode allows.
///
/// Antigravity's Full access backs onto Accept edits, never Auto first: Auto runs every command
/// in agy's OS terminal sandbox ("Auto mode is not available: it needs the OS terminal
/// sandbox"), so a command that writes outside the workspace fails or does nothing while
/// reporting success. Run live on agy 1.5.31 (2026-12-15), the same prompt in each mode with
/// every ask answered: in `auto`, `rm -rf ~/DIR` exited 0 and left DIR in place, `git init`
/// failed with "could not lock config file ... Operation not permitted" and `nice` with
/// "setpriority: Operation not permitted"; in `accept-edits` each command asked once
/// (`execute`, `allow_once`), acpmux answers that, and DIR was gone. Antigravity's own Turbo
/// (`toolPermission: always-proceed`, or `agy acp --dangerously-skip-permissions`) runs
/// unsandboxed with no asks but is fixed for the whole agy process, so a chat switched out of
/// Full access would stop asking too; Accept edits plus acpmux's answers is the per-chat form.
/// Leo, 2026-12-15: "we like the full access mode cuz agy is actually limited right now
/// compared to even the antigravity gui".
///
/// Each family lists its backing modes in preference order, so Full access works whatever the
/// harness offers this session (cmux#74355): an `agy` without Accept edits runs Full access on
/// Default, and acpmux answers every plain tool ask there all the same; Auto is the last resort.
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
