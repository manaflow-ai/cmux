//! `cmux host run`: the bind agent and session host supervisor of a cmux
//! machine (plans/cmux-next/vm-image.md 6.2-6.4).
//!
//! A machine created from a memory snapshot resumes the snapshot's
//! processes, so it cannot tell it was cloned except through the metadata
//! service's instance id. The agent blocks in one epoll set over the
//! realtime clock-set timer, rtnetlink, inotify on the driver's and the
//! bake's files, a signalfd and the session host's pidfd. On each wake it
//! reads the instance id once and lets the pure `machine` decide: bind a
//! new id (reseed, drop inherited identity, write the bound id, spawn the
//! session host, then re-key off the critical path), park for a snapshot,
//! or keep supervising. There is no tick.
//!
//! Modules:
//! - `machine`: the decision state machine (pure, property-tested).
//! - `retry`: restart backoff and the bounded clock-set re-arm (pure).
//! - `metadata`: the single-reader metadata client.
//! - `daemon_spec`: the session host's exact argv and environment (pure).
//! - `announce`: the private network announce filter (pure).
//! - `remote_entry`: the session host's --remote-ws bind and auth mode (pure).
//! - `agent`: the event loop over the `agent::Platform` trait.
//! - `roles`: role supervision (order, deadlines, last errors).
//! - `proc_roles`: process roles from `server.json` (server.md 5.1).
//! - `run_roles`: `cmux host run` without a bind agent (macOS).
//! - `status`: `cmux host status`.
//! - [`cloud`]: the Cloud machine agent role (bind, status reports, events).
//! - `updater`: the Cloud machine's self-update from the signed channel.
//! - `team_ssh`: sshd trust files, fail-closed principals and revoked-session reaping.
//! - `cli`: the verbs; also the standalone `cmux-host` binary.
//! - `github_cli`: `cmux github credential|gh|setup` (git and gh with
//!   tokens the Cloud agent gets for this machine).
//! - `gitlab_cli`: `cmux gitlab credential` (git for GitLab and other
//!   hosts with the token sealed to this machine).
//! - `linux`: the Linux platform (descriptors, spawn, identity, `/proc`).
//!
//! Known limits (security review notes):
//! - Adoption after an agent restart trusts only the agent's root-owned pid
//!   file in `/run/cmux-host`; there is no `/proc` fallback, so a session
//!   host whose pid file was lost is not adopted (a second one would fail
//!   to take the session and exit, and the backoff applies).
//! - `/run/cmux` belongs to the work user, so that user can write
//!   `/run/cmux/instance-id` and cause metadata reads. Each wake costs one
//!   bounded read; the id itself always comes from the metadata service.

#[cfg(feature = "daemon")]
pub mod agent;
#[cfg(feature = "daemon")]
pub mod announce;
pub mod carrier_entry;
#[cfg(feature = "daemon")]
pub mod cli;
pub mod cloud;
pub mod commit_stamp;
#[cfg(feature = "daemon")]
pub mod config;
#[cfg(feature = "daemon")]
pub mod daemon_spec;
#[cfg(unix)]
pub mod github_cli;
/// How to connect GitHub, on every platform (`github_cli` is unix-only; acpmux's errors use it
/// everywhere).
pub mod github_connect {
    /// How to connect GitHub, in the words every surface uses: the app's action (Settings,
    /// Accounts, GitHub, or the command palette) and the CLI command that runs the same action.
    pub const CONNECT_GITHUB: &str = "in cmux choose Connect GitHub (Settings > Accounts > GitHub, \
or the command palette), or run `cmux accounts github-connect` on your Mac";
}
#[cfg(all(feature = "git-cache", target_os = "linux"))]
pub mod git_cache;
/// `cmux github credential`: git's credential helper on a Cloud machine.
#[cfg(unix)]
pub mod github_cli_credential;
#[cfg(unix)]
pub mod github_cli_identity;
/// `cmux github` on a joined (non-Cloud) machine: the hub's machine token route.
#[cfg(unix)]
pub mod github_cli_joined;
/// `cmux github` on a machine a Mac lends GitHub to: the ask goes to its acpmux daemon.
#[cfg(unix)]
pub mod github_cli_lane;
/// `cmux github login [status|forget]`: the gh login sync state and any leftover carried login.
#[cfg(unix)]
pub mod github_login;
/// The machine's GitHub state, checked with the create (`cmux github check`), for its agents.
#[cfg(unix)]
pub mod github_machine_state;
/// The Mac app's GitHub calls as data: what acpmux's `_acpmux/github_rest` runs with an App token.
pub mod github_rest;
#[cfg(all(unix, feature = "daemon"))]
pub mod github_wiring;
#[cfg(unix)]
pub mod gitlab_cli;
pub mod identity;
mod json;
#[cfg(all(target_os = "linux", feature = "daemon"))]
pub mod linux;
#[cfg(feature = "daemon")]
pub mod machine;
pub mod metadata;
#[cfg(all(target_os = "linux", feature = "daemon"))]
pub mod package_upgrade;
#[cfg(feature = "daemon")]
pub mod proc_roles;
#[cfg(feature = "daemon")]
pub mod remote_entry;
#[cfg(feature = "daemon")]
pub mod retry;
#[cfg(feature = "daemon")]
pub mod roles;
#[cfg(feature = "daemon")]
pub mod run_roles;
pub mod sccache_env;
#[cfg(feature = "daemon")]
pub mod status;
#[cfg(feature = "daemon")]
pub mod team_ssh;
#[cfg(all(unix, feature = "daemon"))]
pub mod turn_scope;
#[cfg(feature = "daemon")]
pub mod updater;

#[inline]
fn hex_digit_lower(nibble: u8) -> u8 {
    if nibble < 10 { b'0' + nibble } else { b'a' + (nibble - 10) }
}

/// Encodes a 32-byte digest into 64 lowercase ASCII hex bytes on the stack.
pub(crate) fn hex_lower_32(digest: &[u8; 32]) -> [u8; 64] {
    let mut out = [0u8; 64];
    for (pair, &byte) in out.chunks_exact_mut(2).zip(digest.iter()) {
        if let [hi, lo] = pair {
            *hi = hex_digit_lower(byte >> 4);
            *lo = hex_digit_lower(byte & 0x0f);
        }
    }
    out
}

/// Encodes `bytes` as lowercase ASCII hex in a single allocation.
#[cfg(feature = "daemon")]
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    let mut stack = [0u8; 128];
    for chunk in bytes.chunks(64) {
        for (pair, &byte) in stack.chunks_exact_mut(2).zip(chunk) {
            if let [hi, lo] = pair {
                *hi = hex_digit_lower(byte >> 4);
                *lo = hex_digit_lower(byte & 0x0f);
            }
        }
        if let Some(hex_bytes) = stack.get(..chunk.len() * 2)
            && let Ok(text) = std::str::from_utf8(hex_bytes)
        {
            out.push_str(text);
        }
    }
    out
}

/// Returns true if `haystack` contains `needle_lower` (an all-lowercase ASCII slice),
/// matching ASCII letters case-insensitively with zero heap allocations.
pub(crate) fn contains_ascii_ignore_case(haystack: &[u8], needle_lower: &[u8]) -> bool {
    let Some((&first, rest)) = needle_lower.split_first() else {
        return true;
    };
    if haystack.len() < needle_lower.len() {
        return false;
    }
    let last_start = haystack.len() - needle_lower.len();
    for (idx, &b) in haystack.iter().take(last_start + 1).enumerate() {
        if b.to_ascii_lowercase() == first
            && let Some(tail) = haystack.get(idx + 1..idx + needle_lower.len())
            && tail.iter().zip(rest).all(|(&h, &n)| h.to_ascii_lowercase() == n)
        {
            return true;
        }
    }
    false
}

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn git_cache_is_gated_behind_feature() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in [
            "cmux-git-cache",
            "cmux-apps",
            "cmux-signed-envelope",
            "cmux-vault-e2e",
            "cmux-link",
            "cmux-supervise-core",
            "cmux-server-core",
            "ring",
            "x25519-dalek",
        ] {
            let needle = format!("\"dep:{dep}\"");
            assert!(manifest.contains(&needle), "Cargo.toml must gate {dep} via {needle}");
            let dep_line = deps
                .lines()
                .find(|line| line.trim().starts_with(&format!("{dep} =")))
                .unwrap_or_else(|| panic!("Cargo.toml missing {dep}"));
            assert!(
                dep_line.contains("optional = true"),
                "Cargo.toml {dep} must be optional = true so lean callers skip it: {dep_line}"
            );
        }
    }
}

/// Whether `arg` mentions a `.ghe.com` or `ghe.com:` tenancy host (case-insensitive, zero-alloc).
#[cfg(unix)]
pub(crate) fn mentions_ghe_host(arg: &str) -> bool {
    let b = arg.as_bytes();
    contains_ascii_ignore_case(b, ".ghe.com".as_bytes())
        || contains_ascii_ignore_case(b, "ghe.com:".as_bytes())
}

#[cfg(test)]
#[path = "hex_tests.rs"]
mod hex_tests;
