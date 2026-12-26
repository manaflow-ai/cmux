//! The user's Ghostty `command` and `env` for a new local terminal, with
//! Ghostty's own semantics (`ghostty/src/config/Config.zig`,
//! `config/command.zig`, `termio/Exec.zig`). Classic cmux got them for free
//! because libghostty spawned the shell; in cmux NEXT the daemon spawns it,
//! so the app reads them from the same config files the terminals draw with
//! (its `loadedConfigFiles`, the imported classic-ghostty layer included)
//! and hands them to every spawn ([`crate::terminal_env::spawn`]).
//!
//! - `command`, with the `direct:` and `shell:` prefixes. A command naming an
//!   interactive shell (`/opt/homebrew/bin/fish`, `fish --login`) becomes the
//!   terminal's `SHELL`, so Ghostty's shell integration and the bundled
//!   `cmux` layer apply to it and the daemon starts it as a login shell as it
//!   does the default one. Any other line runs under `/bin/sh -c`. A shell
//!   or a path that is not an executable here falls back to the default
//!   shell, so a typo in the config never leaves terminals that exit at once.
//! - `env`: applied over the login environment, before the integration and
//!   the bundled `cmux` layer, so cmux's `PATH` entry stays first. cmux's own
//!   keys win ([`is_protected`]).
//!
//! The resolved program travels to the daemon in the launch-only env key
//! [`ARGV_KEY`] (cmux-tui-core `split_respawn::take_frontend_argv`), which
//! the daemon takes out before the child starts.

use crate::fs::Fs;
use crate::shell_integration::shell_arguments;
use crate::{Env, last_component};
use serde::Deserialize;

/// The env key carrying the resolved argv (a JSON array of strings).
pub const ARGV_KEY: &str = "CMUX_TUI_ARGV";

/// The shells Ghostty's integration knows (`shell_integration.zig` `detectShell`).
const INTEGRATED_SHELLS: [&str; 5] = ["bash", "elvish", "fish", "nu", "zsh"];

/// `command` and `env` as the config files leave them.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    #[serde(default)]
    pub command: Option<String>,
    /// `env` after every line: a later line for a key wins, `KEY=` removes it.
    #[serde(default)]
    pub env: Env,
}

/// One spawn's launch: the settings, or the config files to read them from.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Launch {
    #[serde(flatten)]
    pub settings: Settings,
    /// The app's loaded Ghostty config files, in load order: when given,
    /// [`Launch::resolved`] reads the settings from them.
    #[serde(default)]
    pub config_files: Option<Vec<String>>,
}

impl Settings {
    /// The settings `texts` (config files, in load order) leave.
    pub fn from_config_texts<S: AsRef<str>>(texts: &[S]) -> Self {
        let mut settings = Self::default();
        for line in texts.iter().flat_map(|text| text.as_ref().lines()) {
            settings.apply_line(line);
        }
        settings
    }

    /// The settings the files at `paths` leave; an unreadable file sets nothing.
    pub fn from_config_files<S: AsRef<str>>(paths: &[S]) -> Self {
        let texts: Vec<String> =
            paths.iter().filter_map(|path| std::fs::read_to_string(path.as_ref()).ok()).collect();
        Self::from_config_texts(&texts)
    }

    fn apply_line(&mut self, raw: &str) {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            return;
        }
        let (key, value) = match line.split_once('=') {
            Some((key, value)) => (key.trim(), unquote(value.trim())),
            None => (line, ""),
        };
        match key {
            // An empty value resets the key.
            "command" => self.command = (!value.is_empty()).then(|| value.to_string()),
            "env" if value.is_empty() => self.env.clear(),
            "env" => {
                let Some((name, value)) = value.split_once('=') else { return };
                let (name, value) = (name.trim(), value.trim());
                if name.is_empty() {
                    return;
                }
                if value.is_empty() {
                    self.env.remove(name);
                } else {
                    self.env.insert(name.into(), value.into());
                }
            }
            _ => {}
        }
    }
}

/// A config value with its surrounding double quotes removed.
fn unquote(value: &str) -> &str {
    value.strip_prefix('"').and_then(|v| v.strip_suffix('"')).unwrap_or(value)
}

/// Ghostty's `Command` (`config/command.zig`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    /// `direct:`: run as given, the arguments split on spaces.
    Direct(Vec<String>),
    /// `shell:` or no prefix: a line for `/bin/sh -c`.
    Shell(String),
}

impl Command {
    /// The command `input` names; none for an empty one.
    pub fn parse(input: &str) -> Option<Self> {
        let trimmed = input.trim_matches(' ');
        let (direct, rest) = match trimmed.split_once(':') {
            Some(("direct", rest)) => (true, rest),
            Some(("shell", rest)) => (false, rest),
            _ => (false, trimmed),
        };
        if direct {
            let argv: Vec<String> =
                rest.split(' ').filter(|a| !a.is_empty()).map(String::from).collect();
            return (!argv.is_empty()).then_some(Self::Direct(argv));
        }
        let line = rest.trim_matches(' ');
        (!line.is_empty()).then(|| Self::Shell(line.into()))
    }

    /// The argv Ghostty runs: a direct one as given, a line under `/bin/sh -c`.
    pub fn argv(&self) -> Vec<String> {
        match self {
            Self::Direct(argv) => argv.clone(),
            Self::Shell(line) => vec!["/bin/sh".into(), "-c".into(), line.clone()],
        }
    }

    /// The words `/bin/sh -c` would run for a line made only of plain words
    /// (no quoting, expansion or operators), or a direct command's argv.
    pub fn plain_words(&self) -> Option<Vec<String>> {
        match self {
            Self::Shell(line) if line.chars().all(is_plain_word_char) => {
                Some(line.split_whitespace().map(String::from).collect())
            }
            Self::Shell(_) => None,
            Self::Direct(argv) => Some(argv.clone()),
        }
    }
}

/// A character `/bin/sh` reads literally in an unquoted word (or a blank).
fn is_plain_word_char(c: char) -> bool {
    c.is_ascii_alphanumeric()
        || matches!(c, '/' | '.' | '_' | '-' | '+' | ',' | ':' | '@' | '%' | '=' | ' ' | '\t')
}

/// Whether `key` stays cmux's whatever the user's `env` says.
pub fn is_protected(key: &str) -> bool {
    matches!(key, "TERM" | "COLORTERM" | "TERM_PROGRAM" | "TERM_PROGRAM_VERSION")
        || key.starts_with("CMUX_")
}

/// Whether `argv` starts an interactive shell Ghostty integrates: a known
/// shell with only option arguments and no `-c`.
fn interactive_shell(argv: &[String]) -> bool {
    let Some((program, arguments)) = argv.split_first() else { return false };
    INTEGRATED_SHELLS.contains(&last_component(program))
        && arguments.iter().all(|argument| {
            argument.starts_with('-')
                && argument != "--command"
                && (argument.starts_with("--") || !argument.contains('c'))
        })
}

/// `program` as an executable path: itself when it names a path, else the
/// first executable of that name on `env`'s `PATH` (execvp's lookup, done
/// against the terminal's `PATH` rather than the daemon's).
fn resolve(program: &str, env: &Env, fs: &Fs) -> Option<String> {
    if program.contains('/') {
        return fs.is_executable(program).then(|| program.into());
    }
    env.get("PATH")?
        .split(':')
        .filter(|dir| !dir.is_empty())
        .map(|dir| format!("{}/{program}", dir.trim_end_matches('/')))
        .find(|candidate| fs.is_executable(candidate))
}

/// What [`Launch::prepare`] decided before the integration runs.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Prepared {
    /// The configured program; none runs the default shell.
    pub argv: Option<Vec<String>>,
    /// Whether that program is an interactive shell (its path is now `SHELL`).
    pub shell: bool,
}

impl Prepared {
    /// The `shell` to integrate: none for the default shell (the env's
    /// `SHELL`), an empty name for a program that is not a shell.
    pub fn integration_shell(&self) -> Option<&str> {
        match (&self.argv, self.shell) {
            (None, _) => None,
            (Some(argv), true) => argv.first().map(String::as_str),
            (Some(_), false) => Some(""),
        }
    }
}

impl Launch {
    /// This launch with its settings read from [`Launch::config_files`] when it names them.
    pub fn resolved(&self) -> Self {
        let mut launch = self.clone();
        if let Some(files) = launch.config_files.take() {
            launch.settings = Settings::from_config_files(&files);
        }
        launch
    }

    /// Step one, before the integration: the user's `env` over `env` (cmux's
    /// keys kept) and `SHELL` set to a configured shell.
    pub fn prepare(&self, env: &mut Env, fs: &Fs) -> Prepared {
        for (key, value) in &self.settings.env {
            if !is_protected(key) {
                env.insert(key.clone(), value.clone());
            }
        }
        let Some(command) = self.settings.command.as_deref().and_then(Command::parse) else {
            return Prepared::default();
        };
        let words = command.plain_words();
        let program = words.as_ref().and_then(|words| words.first());
        // A program named by path, a direct one or a shell must exist here;
        // other words are left to `/bin/sh` as Ghostty leaves them.
        let checked = program.is_some_and(|program| {
            matches!(command, Command::Direct(_))
                || program.contains('/')
                || INTEGRATED_SHELLS.contains(&last_component(program))
        });
        let path = program.and_then(|program| resolve(program, env, fs));
        if checked && path.is_none() {
            return Prepared::default();
        }
        if let (Some(words), Some(path)) = (words, path)
            && let Some((_, arguments)) = words.split_first()
        {
            let shell = interactive_shell(&words);
            if shell || matches!(command, Command::Direct(_)) {
                if shell {
                    env.insert("SHELL".into(), path.clone());
                }
                let argv = std::iter::once(path).chain(arguments.iter().cloned()).collect();
                return Prepared { argv: Some(argv), shell };
            }
        }
        Prepared { argv: Some(command.argv()), shell: false }
    }

    /// Step two, after the integration and the bundled `cmux` layer: the
    /// argv ([`ARGV_KEY`]), with the integration's arguments for a shell.
    pub fn finish(&self, env: &mut Env, prepared: &Prepared) {
        let Some((program, arguments)) = prepared.argv.as_deref().and_then(<[String]>::split_first)
        else {
            return;
        };
        let mut full = vec![program.clone()];
        if prepared.shell {
            full.extend(shell_arguments(env).unwrap_or_default());
        }
        full.extend(arguments.iter().cloned());
        if let Ok(json) = serde_json::to_string(&full) {
            env.insert(ARGV_KEY.into(), json);
        }
    }
}

#[cfg(test)]
#[path = "ghostty_launch_tests.rs"]
mod tests;
