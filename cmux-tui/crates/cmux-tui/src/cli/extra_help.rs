//! Help and guidance for the commands that route before the resource grammar:
//! the app scopes (cli/app.rs), the app's browser pages, `notify`, and the
//! process commands `acp` and `link` that `main` runs before any cmux global
//! option is read.
//!
//! Without this, `cmux settings --help` printed the root help and
//! `cmux window --help` printed the screen help: `window` is a tmux shorthand
//! for `screen` only inside the resource grammar, while the `window` scope the
//! root help lists is the app's.

use super::{Surface, UsageError, parse_globals};

#[cfg(unix)]
mod app_scopes;
#[cfg(unix)]
pub(super) use app_scopes::print;
#[cfg(all(test, unix))]
pub(super) use app_scopes::text;

/// `acp` and `link` parse their own options; `main` routes them only as the
/// first word. A cmux global option before them otherwise reached the
/// resource grammar as "unknown resource scope".
pub(super) fn own_options_scope(scope: &str) -> Option<UsageError> {
    // Every scope `main` routes by its first word: a global option before
    // `github`, `host` or `chats` read "unknown resource scope", which named
    // no fix (docs/cli-conventions.md in cmuxterm-hq).
    matches!(
        scope,
        "acp"
            | "link"
            | "harness"
            | "chats"
            | "github"
            | "gitlab"
            | "host"
            | "repo"
            | "carrier"
            | "autocloud"
    )
    .then(|| {
        UsageError::new(format!(
            "`{scope}` takes its own options after the word {scope}: run `cmux {scope} …` \
             with no cmux global option before it (`cmux {scope} --help`)"
        ))
    })
}

/// Scopes that print their own help (`cmux agents --help`) but route before
/// the parser whose `help <scope>` knows only its own scopes, so `cmux help
/// agents` answered "unknown resource scope".
pub(super) const OWN_HELP_SCOPES: &[&str] = &[
    "agents",
    "chats",
    "board",
    "care",
    "harness",
    "remote",
    "script",
    "host",
    "github",
    "avatar",
    "chief",
    "setup",
    "device",
    "workflow",
    "remote-host",
    "computer-use",
    "chat",
    "vm",
    "env",
    "customize",
    "agent-config",
    "move",
    "teleport",
    "evacuate",
    "artifact",
    "video",
    "usage",
    "feedback",
    "welcome",
];

/// Rewrites `cmux help <scope>` to the scope's own help (`cmux <scope> --help`; `cmux device help`,
/// the one spelling `device` answers) for a scope in [`OWN_HELP_SCOPES`] the parser's help does not
/// take. Global options change no help text and are dropped wherever they stood, so the scope is
/// the first word every early dispatch reads (`raw_args.first()` for `chats` and `harness`). No-op
/// elsewhere.
pub(crate) fn rewrite_help_word(args: &mut Vec<String>) {
    rewrite_help_word_on(args, Surface::current());
}

pub(super) fn rewrite_help_word_on(args: &mut Vec<String>, surface: Surface) {
    let Ok((_, command_args)) = parse_globals(args) else {
        return;
    };
    let [help, scope] = command_args.as_slice() else {
        return;
    };
    if help != "help" || !OWN_HELP_SCOPES.contains(&scope.as_str()) || surface.accepts(scope) {
        return;
    }
    let own_help = if scope == "device" { "help" } else { "--help" };
    *args = vec![scope.clone(), own_help.to_string()];
}
