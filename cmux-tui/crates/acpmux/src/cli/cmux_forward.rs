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
            args[0].to_string_lossy()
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
mod tests {
    use super::*;

    fn os(words: &[&str]) -> Vec<OsString> {
        words.iter().map(OsString::from).collect()
    }

    #[test]
    fn a_cmux_word_goes_to_cmux_with_every_word_after_the_program() {
        let argv = os(&["acpmux", "--json", "identify"]);
        assert_eq!(cmux_args(&argv, 2, false), Some(os(&["--json", "identify"])));
        let argv = os(&["acpmux", "pane", "current", "neighbor", "right"]);
        assert_eq!(cmux_args(&argv, 1, false), Some(os(&["pane", "current", "neighbor", "right"])));
    }

    #[test]
    fn other_words_and_a_forwarded_call_stay_acpmux_s() {
        assert_eq!(cmux_args(&os(&["acpmux", "identify"]), 1, true), None);
        assert_eq!(cmux_args(&os(&["acpmux", "not-a-word"]), 1, false), None);
        assert_eq!(cmux_args(&os(&["acpmux"]), 1, false), None);
    }

    #[test]
    fn no_cmux_word_is_an_acpmux_command() {
        // Handing on only words acpmux lacks keeps every acpmux command as it was.
        for word in CMUX_WORDS {
            assert!(!crate::cli::entry::is_command(word), "{word} is an acpmux command");
        }
    }
}
