//! The Ghostty keys that decide what a new terminal runs and starts with:
//! `command`, `initial-command`, `env`, `input` and `wait-after-command`,
//! with Ghostty's own semantics (`ghostty/src/config/Config.zig`,
//! `config/command.zig`, `termio/Exec.zig`). Classic cmux got them for free
//! because libghostty spawned the shell; in cmux NEXT the daemon spawns it,
//! so the app reads them from the same resolved config files the terminals
//! draw with (its `loadedConfigFiles`, the imported classic-ghostty layer
//! included) into a [`Settings`] and hands it to every spawn
//! ([`crate::terminal_env::spawn`]).
//!
//! What each key does here:
//! - `command` (and `initial-command` for the first terminal the app
//!   creates in a launch, [`Launch::first`]): a shell or a command, with the
//!   `direct:` and `shell:` prefixes. When it names an interactive shell
//!   (`/opt/homebrew/bin/fish`, `fish --login`), `SHELL` becomes that shell, so
//!   Ghostty's shell integration and the bundled `cmux` layer apply to it, and
//!   the daemon starts it as a login shell as it does the default one.
//! - `env`: applied over the login environment, before the integration and
//!   the bundled `cmux` layer, so cmux's `PATH` entries stay first and a user
//!   `ZDOTDIR` is chained like any other. cmux's own keys win, as classic
//!   protected them ([`is_protected`]): `TERM`, `COLORTERM`, `TERM_PROGRAM`,
//!   `TERM_PROGRAM_VERSION` and every `CMUX_*` key.
//! - `input`: `raw:` (Zig string escapes) and `path:` sources, concatenated,
//!   sent once after the spawn; none when one source cannot be read.
//! - `wait-after-command`: the program runs under a small wrapper that, when
//!   it exits, prints Ghostty's "Process exited" line and waits for one key.
//!
//! The resolved program travels to the daemon in the launch-only env key
//! [`ARGV_KEY`] (cmux-tui-core `split_respawn::take_frontend_argv`), the
//! input in [`INPUT_KEY`], which the app takes out before it sends the create.

use crate::fs::Fs;
use crate::shell_integration::shell_arguments;
use crate::{Env, last_component};
use serde::{Deserialize, Serialize};

/// The env key carrying the resolved argv (a JSON array of strings).
pub const ARGV_KEY: &str = "CMUX_TUI_ARGV";
/// The env key carrying the `input` bytes (standard base64).
pub const INPUT_KEY: &str = "CMUX_TUI_STARTUP_INPUT";
/// The most `input` bytes sent: the daemon's queue for a creating terminal
/// holds this much. Ghostty allows 10 MB from a file; more than this sends
/// nothing rather than a cut script.
pub const MAX_INPUT_BYTES: usize = 64 * 1024;
/// Ghostty's line after the program ended (`Surface.zig`).
pub const EXITED_LINE: &str = "Process exited. Press any key to close the terminal.";

/// The shells Ghostty's integration knows (`shell_integration.zig` `detectShell`).
const INTEGRATED_SHELLS: [&str; 5] = ["bash", "elvish", "fish", "nu", "zsh"];

/// The five keys as the config files set them.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initial_command: Option<String>,
    /// `env` after every line: a later line for a key wins, `KEY=` removes it.
    #[serde(default, skip_serializing_if = "Env::is_empty")]
    pub env: Env,
    /// `input` entries in order, as written (`raw:`, `path:` or bare raw).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub input: Vec<String>,
    #[serde(default)]
    pub wait_after_command: bool,
}

/// One spawn's view of [`Settings`].
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Launch {
    #[serde(flatten)]
    pub settings: Settings,
    /// The first terminal the app creates in this launch: `initial-command`
    /// applies instead of `command` (Ghostty's first surface).
    #[serde(default)]
    pub first: bool,
    /// The app's loaded Ghostty config files, in load order (its
    /// `loadedConfigFiles`, the imported classic-ghostty layer included):
    /// when given, [`Launch::resolved`] reads the settings from them.
    #[serde(default)]
    pub config_files: Option<Vec<String>>,
}

impl Settings {
    /// The settings `texts` (config files, in load order) leave.
    pub fn from_config_texts<S: AsRef<str>>(texts: &[S]) -> Self {
        let mut settings = Self::default();
        for text in texts {
            for line in text.as_ref().lines() {
                settings.apply_line(line);
            }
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
            Some((key, value)) => (key.trim(), Some(unquote(value.trim()))),
            None => (line, None),
        };
        match key {
            "command" => self.command = command_value(value),
            "initial-command" => self.initial_command = command_value(value),
            "env" => match value {
                None | Some("") => self.env.clear(),
                Some(entry) => {
                    if let Some((name, value)) = entry.split_once('=') {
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
                }
            },
            "input" => match value {
                None | Some("") => self.input.clear(),
                Some(entry) => self.input.push(entry.into()),
            },
            "wait-after-command" => {
                self.wait_after_command = match value {
                    None => true,
                    Some("true") => true,
                    // An empty value resets the key to its default; an invalid one is refused by Ghostty.
                    Some("false") | Some("") => false,
                    Some(_) => self.wait_after_command,
                };
            }
            _ => {}
        }
    }
}

/// A config value with its surrounding double quotes removed.
fn unquote(value: &str) -> &str {
    if value.len() >= 2 && value.starts_with('"') && value.ends_with('"') {
        &value[1..value.len() - 1]
    } else {
        value
    }
}

/// `command` and `initial-command`: an empty value resets the key.
fn command_value(value: Option<&str>) -> Option<String> {
    value.map(str::trim).filter(|v| !v.is_empty()).map(String::from)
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

    /// The argv Ghostty runs for this command (`Exec.zig` `execCommand`):
    /// a direct one as given, a shell line under `/bin/sh -c`.
    pub fn argv(&self) -> Vec<String> {
        match self {
            Self::Direct(argv) => argv.clone(),
            Self::Shell(line) => vec!["/bin/sh".into(), "-c".into(), line.clone()],
        }
    }

    /// The words of a shell line made only of plain words, which is what
    /// `/bin/sh -c` would run: so `command = fish --login` can start as
    /// cmux's own shell does (through login(1), integrated). None for a
    /// direct command or a line with quoting, expansion or operators.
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
/// shell with only option arguments, no `-c` (Ghostty's `setupBash` gives up
/// on those too).
fn interactive_shell(argv: &[String]) -> bool {
    let Some((program, arguments)) = argv.split_first() else { return false };
    INTEGRATED_SHELLS.contains(&last_component(program))
        && arguments.iter().all(|argument| {
            argument.starts_with('-')
                && argument != "--command"
                && (argument.starts_with("--") || !argument.contains('c'))
        })
}

/// `program` as a path: itself when it names one, else the first executable
/// of that name on `env`'s `PATH`.
fn resolve(program: &str, env: &Env, fs: &Fs) -> Option<String> {
    if program.contains('/') {
        return Some(program.into());
    }
    let path = env.get("PATH")?;
    path.split(':')
        .filter(|dir| !dir.is_empty())
        .map(|dir| format!("{}/{program}", dir.trim_end_matches('/')))
        .find(|candidate| fs.is_executable(candidate))
}

/// What [`Launch::prepare`] decided before the integration runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Prepared {
    /// The configured program; none runs the default shell.
    pub argv: Option<Vec<String>>,
    /// Whether that program is an interactive shell (its path is now `SHELL`).
    pub shell: bool,
}

impl Prepared {
    /// The `shell` to integrate ([`crate::shell_integration::Integration::apply`]):
    /// none for the default shell (the env's `SHELL`), and an empty name for a
    /// program that is not an interactive shell, which no detection integrates.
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

    /// The configured command for this terminal.
    pub fn command(&self) -> Option<Command> {
        let settings = &self.settings;
        let line = if self.first {
            settings.initial_command.as_ref().or(settings.command.as_ref())
        } else {
            settings.command.as_ref()
        };
        line.and_then(|line| Command::parse(line))
    }

    /// Step one, before the integration: the user's `env` over `env` (cmux's
    /// keys kept), and `SHELL` set to the configured shell.
    pub fn prepare(&self, env: &mut Env, fs: &Fs) -> Prepared {
        for (key, value) in &self.settings.env {
            if !is_protected(key) {
                env.insert(key.clone(), value.clone());
            }
        }
        let Some(command) = self.command() else {
            return Prepared { argv: None, shell: false };
        };
        if let Some(mut words) = command.plain_words().filter(|words| interactive_shell(words))
            && let Some(path) = resolve(&words[0], env, fs)
        {
            env.insert("SHELL".into(), path.clone());
            words[0] = path;
            return Prepared { argv: Some(words), shell: true };
        }
        let mut argv = command.argv();
        // A direct program found on the terminal's `PATH` (execvp's lookup, done here
        // against the login `PATH` rather than the daemon's).
        if let Some(path) = resolve(&argv[0], env, fs) {
            argv[0] = path;
        }
        Prepared { argv: Some(argv), shell: false }
    }

    /// Step two, after the integration and the bundled `cmux` layer: the
    /// argv ([`ARGV_KEY`]) when a command or `wait-after-command` decides it,
    /// with the integration's arguments for a shell, and the `input` bytes
    /// ([`INPUT_KEY`]). `home` expands a `path:` that starts with `~/`.
    pub fn finish(&self, env: &mut Env, prepared: &Prepared, home: &str) {
        let integration_args = |env: &Env| shell_arguments(env).unwrap_or_default();
        let argv = match &prepared.argv {
            Some(argv) if prepared.shell => {
                let mut full = vec![argv[0].clone()];
                full.extend(integration_args(env));
                full.extend(argv[1..].iter().cloned());
                Some(full)
            }
            Some(argv) => Some(argv.clone()),
            None if self.settings.wait_after_command => env
                .get("SHELL")
                .filter(|shell| !shell.is_empty())
                .map(|shell| std::iter::once(shell.clone()).chain(integration_args(env)).collect()),
            None => None,
        };
        if let Some(argv) = argv {
            let login = prepared.argv.is_none() || prepared.shell;
            let argv =
                if self.settings.wait_after_command { wait_wrapper(argv, login) } else { argv };
            if let Ok(json) = serde_json::to_string(&argv) {
                env.insert(ARGV_KEY.into(), json);
            }
        }
        if let Some(bytes) =
            input_bytes(&self.settings.input, home).filter(|bytes| !bytes.is_empty())
        {
            env.insert(INPUT_KEY.into(), base64(&bytes));
        }
    }
}

/// `argv` under `wait-after-command`: when it exits, Ghostty's line and one
/// key. A shell keeps its login start (`exec -l`, as Ghostty runs one on
/// macOS); it runs in a subshell so the wrapper outlives it.
pub fn wait_wrapper(argv: Vec<String>, login: bool) -> Vec<String> {
    let run = if login { "(exec -l \"$@\")" } else { "\"$@\"" };
    let script = format!("{run}; printf '\\r\\n%s' '{EXITED_LINE}'; IFS= read -rsn1 _");
    let mut wrapped: Vec<String> =
        ["/bin/bash", "--noprofile", "--norc", "-c"].into_iter().map(String::from).collect();
    wrapped.push(script);
    wrapped.push("cmux-wait-after-command".into());
    wrapped.extend(argv);
    wrapped
}

/// The bytes `input` sends: every source in order, or none when one cannot
/// be read or decoded, or they pass [`MAX_INPUT_BYTES`].
pub fn input_bytes(sources: &[String], home: &str) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    for source in sources {
        if let Some(path) = source.strip_prefix("path:") {
            let path = zig_string(path)?;
            let path = String::from_utf8(path).ok()?;
            let path = match path.strip_prefix("~/") {
                Some(rest) => format!("{}/{rest}", home.trim_end_matches('/')),
                None => path,
            };
            let metadata = std::fs::metadata(&path).ok()?;
            if !metadata.is_file() || metadata.len() as usize > MAX_INPUT_BYTES {
                return None;
            }
            bytes.extend(std::fs::read(&path).ok()?);
        } else {
            bytes.extend(zig_string(source.strip_prefix("raw:").unwrap_or(source))?);
        }
        if bytes.len() > MAX_INPUT_BYTES {
            return None;
        }
    }
    Some(bytes)
}

/// A Zig string literal body (`std.zig.string_literal`): `\n`, `\r`, `\t`,
/// `\\`, `\'`, `\"`, `\xNN` and `\u{N...}`; none for any other escape.
pub fn zig_string(text: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(text.len());
    let mut chars = text.chars();
    while let Some(c) = chars.next() {
        if c != '\\' {
            let mut buffer = [0; 4];
            out.extend_from_slice(c.encode_utf8(&mut buffer).as_bytes());
            continue;
        }
        match chars.next()? {
            'n' => out.push(b'\n'),
            'r' => out.push(b'\r'),
            't' => out.push(b'\t'),
            '\\' => out.push(b'\\'),
            '\'' => out.push(b'\''),
            '"' => out.push(b'"'),
            'x' => {
                let hex: String = [chars.next()?, chars.next()?].into_iter().collect();
                out.push(u8::from_str_radix(&hex, 16).ok()?);
            }
            'u' => {
                if chars.next()? != '{' {
                    return None;
                }
                let mut hex = String::new();
                loop {
                    match chars.next()? {
                        '}' => break,
                        digit => hex.push(digit),
                    }
                }
                let scalar = char::from_u32(u32::from_str_radix(&hex, 16).ok()?)?;
                let mut buffer = [0; 4];
                out.extend_from_slice(scalar.encode_utf8(&mut buffer).as_bytes());
            }
            _ => return None,
        }
    }
    Some(out)
}

/// Standard base64 with padding.
pub fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        for (index, shift) in [18, 12, 6, 0].into_iter().enumerate() {
            if index <= chunk.len() {
                out.push(ALPHABET[((n >> shift) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

#[cfg(test)]
#[path = "ghostty_launch_tests.rs"]
mod tests;
