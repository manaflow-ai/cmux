//! `acpmux identify`, `acpmux pane current …`, `acpmux vm ls`: a cmux word given to acpmux runs
//! as that `cmux` command, the way `cmux last NAME` runs `acpmux last NAME` (cmux-tui's
//! `TOP_LEVEL_ENGINE_VERBS`). One command line reaches the right program under either name (Leo,
//! 2026-11-29: "cmux and acpmux need to be able to talk to each other there should plenty of
//! aliases and stuff"). Only a root word acpmux does not have is handed on, so no acpmux command
//! changes meaning; `cmux` never hands one of these words back (cmux-tui's cli tests check
//! [`CMUX_WORDS`] against cmux's own scopes), and [`FORWARDED_ENV`] stops a second hop anyway.

use std::ffi::OsString;

/// cmux's own top-level words that are no acpmux command: its scopes and the root help's rows.
/// cmux-tui's `cmux_words_acpmux_forwards_are_cmux_words` keeps the list true.
pub const CMUX_WORDS: &[&str] = &[
    "accounts",
    "action",
    "agent-config",
    "agents",
    "app",
    "attention",
    "auth",
    "avatar",
    "billing",
    "bookmark",
    "browser",
    "chat",
    "chief",
    "client",
    "closed",
    "completion",
    "computer-use",
    "customize",
    "device",
    "docs",
    "env",
    "errors",
    "evacuate",
    "git",
    "github",
    "identify",
    "keybinding",
    "link",
    "login",
    "logout",
    "mcp",
    "move",
    "notification",
    "notify",
    "pane",
    "ping",
    "project",
    "remote",
    "remote-host",
    "room",
    "screen",
    "script",
    "settings",
    "setup",
    "space",
    "tab",
    "teleport",
    "terminal",
    "token",
    "usage",
    "video",
    "vm",
    "whoami",
    "window",
    "workflow",
    "workspace",
];

/// Set on the `cmux` this hands a command to: a command that comes back is refused, not handed
/// on again.
pub const FORWARDED_ENV: &str = "CMUX_ACPMUX_FORWARDED";

/// The `cmux` argv for `argv` (acpmux's, program first) when its root word, at `at`, is a cmux
/// word: every word after the program, global flags included (`acpmux --json identify` is
/// `cmux --json identify`, which reads `--json` anywhere). None for any other word, and inside a
/// forwarded call.
pub(crate) fn cmux_args(argv: &[OsString], at: usize, forwarded: bool) -> Option<Vec<OsString>> {
    if forwarded {
        return None;
    }
    let word = argv.get(at)?.to_str()?;
    CMUX_WORDS.contains(&word).then(|| argv.iter().skip(1).cloned().collect())
}

/// When `error` is clap refusing an unknown root word that is a cmux word, becomes that cmux
/// command (exec: cmux gets this terminal and gives the shell its own exit code). Returns only
/// when it is not one, or `cmux` could not start, so the caller refuses the word as before.
pub(crate) fn forward_cmux_word(error: &clap::Error, argv: &[OsString], at: usize, name: &str) {
    if error.kind() != clap::error::ErrorKind::InvalidSubcommand {
        return;
    }
    let forwarded = std::env::var_os(FORWARDED_ENV).is_some();
    let Some(args) = cmux_args(argv, at, forwarded) else { return };
    #[cfg(not(unix))]
    eprintln!("{name}: `{}` is a cmux command: run `cmux` for it", args[0].to_string_lossy());
    #[cfg(unix)]
    exec_cmux(args, name);
}

#[cfg(unix)]
fn exec_cmux(args: Vec<OsString>, name: &str) {
    let cmux = std::path::PathBuf::from(crate::login_env::cmux_cli());
    let Some(program) = resolve(&cmux, std::env::var_os("PATH").as_deref()) else {
        eprintln!(
            "{name}: `{}` is a cmux command, and no cmux CLI was found",
            args.first().map(|arg| arg.to_string_lossy()).unwrap_or_default()
        );
        return;
    };
    let env = std::env::vars_os()
        .filter(|(key, _)| key != FORWARDED_ENV)
        .chain(std::iter::once((FORWARDED_ENV.into(), "1".into())));
    let error = cmux_process::exec_replace(&program, &args, env);
    eprintln!("{name}: cannot run {} for this cmux command: {error}", program.display());
}

#[cfg(unix)]
/// `program` itself when it names a path, else its first executable file on `path`.
fn resolve(
    program: &std::path::Path,
    path: Option<&std::ffi::OsStr>,
) -> Option<std::path::PathBuf> {
    if program.components().count() > 1 {
        return program.is_file().then(|| program.to_path_buf());
    }
    std::env::split_paths(path?).map(|dir| dir.join(program)).find(|candidate| {
        use std::os::unix::fs::PermissionsExt as _;
        candidate.metadata().is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
    })
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "cmux_forward_tests.rs"]
mod tests;
