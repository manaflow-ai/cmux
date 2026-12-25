//! A per-machine git smart-HTTP cache.
//!
//! Nothing intercepted an agent's `git clone https://github.com/...`, so every one went to
//! GitHub. With this crate's include in the machine's git config (`gitconfig`), git's
//! `url.<proxy>.insteadOf` sends `https://github.com/`, `git@github.com:` and
//! `ssh://git@github.com/` fetches to `http://127.0.0.1:PORT/github.com/OWNER/REPO`, and the
//! proxy answers them in this order:
//!
//! 1. this machine's mirror (`<cache>/<tenant>/github.com/<owner>/<repo>.git`, a full,
//!    non-partial bare clone, so a present commit has its whole closure);
//! 2. a fleet peer's proxy (`--peer URL`, the same protocol, which checks the caller itself);
//! 3. GitHub (or the platform edge), only for what nobody has. A whole clone's pack is written
//!    into the mirror as it streams to the caller (`Mirrors::keep`; clones that start meanwhile
//!    wait for it and are served locally), and a miss starts one bounded, resumable background
//!    fill of the whole mirror at the lowest CPU and I/O priority (`Mirrors::fill_later`), so
//!    the first clone never waits on a full mirror download and the second is local.
//!
//! Tenant safety: the ref advertisement (`GET info/refs`) and `ls-refs` always go upstream
//! under the caller's credentials. A cached object is served only after the upstream answered
//! 200 to that caller for that repository (`auth::AuthCache`, keyed by the hash of the
//! caller's `Authorization` value, the tenant and the repository, for a short TTL); a caller
//! upstream refuses gets upstream's refusal and nothing from the cache. Tokens are never
//! logged or written: only a short hash prefix appears in logs.
//!
//! Visible and switchable: a pack served from the mirror ends with a sideband line, so the
//! clone itself prints `remote: cmux git cache: served by cache, N s`. Any error of the
//! cache's (upstream unreachable for the ref advertisement, a mirror short of objects, a
//! local upload-pack failure) falls back to github.com and counts in `fallbacks`, which goes
//! with the other counters to `stats.json` beside the include (and `/_cmux/git-cache/health`)
//! for NOW. `CMUX_GIT_CACHE=0` in one chat's environment sends that chat's git to github.com
//! (`switch`: the proxy's credential helper, which git runs in the chat's environment, says
//! so); `/etc/cmux/git-cache.disabled` turns the whole machine's proxy off.
//!
//! The same listener serves cargo's crates.io sparse index and `.crate` downloads (`crates`),
//! with its own cargo config written while it listens.
//!
//! Pushes never come here (`pushInsteadOf` keeps them on their own URL), and a proxy that is
//! not listening has no include file, so git goes straight to GitHub as before.
//!
//! The same proxy caches GitHub release assets and source archives (`archive`): callers that
//! read the base file it writes beside the include (`cmux_transport_rewrite`) try it first.

#[cfg(feature = "server")]
pub mod archive;
pub mod auth;
pub mod breaker;
#[cfg(feature = "server")]
mod busy_mac;
#[cfg(feature = "server")]
pub mod cli;
pub mod cpu;
#[cfg(feature = "server")]
pub mod crates;
#[cfg(feature = "server")]
pub mod credential;
pub mod gitconfig;
#[cfg(feature = "server")]
pub mod lazy;
#[cfg(feature = "server")]
mod low_priority;
#[cfg(feature = "server")]
pub mod mirror;
pub mod pkt;
#[cfg(feature = "server")]
pub mod quiet;
#[cfg(feature = "server")]
pub mod room;
pub mod route;
#[cfg(feature = "server")]
pub mod server;
#[cfg(feature = "server")]
pub mod share;
pub mod switch;

#[cfg(feature = "server")]
pub use server::{Config, State, app, router};

#[cfg(test)]
mod feature_gate_tests {
    use std::time::Duration;

    #[test]
    fn lean_git_cache_modules_work_without_server_feature() {
        let parsed = crate::route::parse("/github.com/Manaflow-AI/cmux.git/info/refs").unwrap();
        assert_eq!(parsed.key(), "manaflow-ai/cmux");

        let pkt_line = crate::pkt::encode("command=fetch\n");
        assert!(crate::pkt::parse(pkt_line.as_bytes()).is_some());

        let include = crate::gitconfig::include_text(47_380, "!helper");
        assert!(include.contains("127.0.0.1:47380"));

        let breaker = crate::breaker::Breaker::new(Duration::from_secs(1));
        assert!(breaker.allow());

        let key = crate::auth::caller_key(Some(b"Basic dXNlcjpwYXNz"));
        assert!(!key.is_empty());

        assert_eq!(crate::switch::classify(None), crate::switch::Caller::Unasked);
    }
}
