//! The pool launcher for a remote chain: Claude Code itself on the pool gateway.
//!
//! `the pool launcher` (pool launcher) cannot run inside `remote-chain.sb`. Before its
//! `main`, CoreFoundation's initializer asks notifyd for the user's encoding
//! (`getpwuid_r` -> `notify_register_check` -> `bootstrap_look_up3`), a Mach
//! lookup the profile denies, and the reply never comes: the launch sleeps
//! forever with no child (a Mac, 2026-11-28: pool 16861 and 18931, 80743 and
//! 81030 for 88 minutes). When it gets past that, it writes its account store
//! (`~/.model pool/codex/claude.json.lock`), which the profile also denies:
//! "operation not permitted". So a remote chain never runs the launcher: it
//! runs what the launcher would, Claude Code on `pool_wire::LAUNCHER_BASE_URL_ENV`, whose
//! gateway picks the pooled account (tailnet identity) and ignores the client
//! token, as `pool_proxy_plan` does for `sr claude proxy`.

use super::*;

/// The gateway pool reaches (its env, the daemon's or the login's).
pub(super) const ROUTE_ENV: &str = "SUBROUTER2_BASE_URL";
/// The placeholder token pool gives Claude Code (the gateway ignores it).
const TOKEN: &str = "subrouter2";

/// Where the pool launcher (`pool ...`, `claude-pool`) starts in `argv`: its first
/// word, or a later one when a wrapper execs the rest. Every Mac's `claude`
/// profile is such a wrapper: `claude-coord-cap COORD DENY ~/bin/the pool launcher
/// --autocompact N` (leo-workspace machines/harnesses/claude.toml), which a
/// first-word test missed, so pool ran in the sandbox and every remote Claude
/// turn on a Mac died on "model pool: mkdir /tmp/pool-claude2-N: operation
/// not permitted" (2026-11-28 23:32Z on). A flag's value (`--settings x/pool`) is
/// not a launcher.
pub(super) fn launcher_at(argv: &[String]) -> Option<usize> {
    let mut before: Option<&String> = None;
    argv.iter().position(|w| {
        let flag_value = before.is_some_and(|b| b.starts_with('-'));
        before = Some(w);
        crate::pool_person::is_pool_launcher(w) && !flag_value
    })
}

/// Whether `argv` runs the pool launcher, first or behind a wrapper.
pub(super) fn is_pool(argv: &[String]) -> bool {
    launcher_at(argv).is_some()
}

/// The gateway route for `profile`: its own `pool_wire::LAUNCHER_BASE_URL_ENV`, else the
/// daemon's, else the login environment's.
pub(super) fn route(profile: &HarnessProfile) -> Option<String> {
    profile
        .env
        .get(ROUTE_ENV)
        .cloned()
        .or_else(|| std::env::var(ROUTE_ENV).ok())
        .or_else(|| crate::login_env::var(ROUTE_ENV))
        .map(|v| v.trim().to_owned())
        .filter(|v| v.starts_with("http://") || v.starts_with("https://"))
}

/// Whether `word` names pool's Claude agent: `claude`, or `claude` and an
/// account number (`claude2`).
fn claude_word(word: &str) -> bool {
    word.strip_prefix("claude").is_some_and(|n| n.chars().all(|c| c.is_ascii_digit()))
}

/// Whether `words` (after the pool's agent word) are Claude Code's own, which the pool hands
/// Claude Code as they are: `--autocompact N` pairs, and acpmux's own `--disallowedTools NAME`
/// pairs (`tools::disallowed_args`, a tool the chat started without), which `refused_arg` lets
/// a chain keep. Refusing those refused every turn of a chat started without AskUserQuestion on
/// a Mac whose profile is the pool launcher behind a wrapper (2026-11-29 21:55Z).
fn claude_words(words: &[String]) -> bool {
    words.chunks(2).all(|pair| match pair {
        [flag, n] if flag == "--autocompact" => {
            !n.is_empty() && n.chars().all(|c| c.is_ascii_digit())
        }
        [flag, name] if flag == "--disallowedTools" => tool_name(name),
        _ => false,
    })
}

/// The plan for an pool `profile` in a remote chain: `claude` (a Claude Code
/// that is not itself a launcher: acpmux's `claude` profile's first word, else
/// `claude` on PATH) in place of the launcher and its agent word, on `route`.
/// A wrapper before the launcher stays and now execs that Claude Code, so its
/// per-session words (a coordinator's --autocompact and deny list) still apply.
/// Any other pool shape (an option of pool's own, another agent) is refused with
/// the reason, never started.
pub(super) fn pool_plan(
    profile: &HarnessProfile,
    args: Vec<String>,
    claude: Option<String>,
    route: Option<String>,
) -> Result<(String, Vec<String>, HarnessProfile), String> {
    let refused = || {
        format!(
            "the pool launcher cannot run in a remote chain's sandbox, and {:?} is not `[WRAPPER ...] the pool launcher[N] [--autocompact N] [--disallowedTools NAME]` that acpmux can run as Claude Code on the pool gateway; set this harness to Claude Code with ANTHROPIC_BASE_URL",
            profile.argv.join(" ")
        )
    };
    let at = launcher_at(&profile.argv).ok_or_else(refused)?;
    let (wrapper, launcher) = profile.argv.split_at(at);
    let words = launcher.get(1..).unwrap_or_default();
    let kept = match words.split_first() {
        Some((agent, rest)) if claude_word(agent) => rest,
        _ => words,
    };
    let own = profile.argv.get(1..).unwrap_or_default();
    if !claude_words(kept) || !args.starts_with(own) {
        return Err(refused());
    }
    let route = route.ok_or(format!(
        "the pool launcher cannot run in a remote chain's sandbox (its startup is blocked there), and no pool gateway is known to run Claude Code on directly: set {ROUTE_ENV}"
    ))?;
    // A `claude` profile that is itself a launcher (one Mac's is `the pool launcher`), or this
    // profile's own wrapper, is not Claude Code.
    let base = |p: &str| {
        std::path::Path::new(p).file_name().and_then(|n| n.to_str()).unwrap_or(p).to_owned()
    };
    let not_claude = |p: &str| {
        crate::pool_person::is_pool_launcher(p)
            || matches!(base(p).as_str(), "sr" | "claude-sr")
            || wrapper.first().is_some_and(|w| base(w) == base(p))
    };
    let claude = claude.filter(|c| !not_claude(c)).unwrap_or_else(|| "claude".into());
    let extra = args.into_iter().skip(own.len());
    let mut argv: Vec<String> = wrapper.to_vec();
    argv.push(claude);
    argv.extend(kept.iter().cloned());
    let (program, rest) =
        argv.split_first().map(|(p, r)| (p.clone(), r.to_vec())).unwrap_or_default();
    let args = rest.into_iter().chain(extra).collect();
    let mut profile = profile.clone();
    profile.argv = argv;
    profile.env.remove(ROUTE_ENV);
    profile.env.insert("ANTHROPIC_BASE_URL".into(), route);
    profile.env.insert("ANTHROPIC_AUTH_TOKEN".into(), TOKEN.into());
    Ok((program, args, profile))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "remote_sandbox_pool_tests.rs"]
mod tests;
