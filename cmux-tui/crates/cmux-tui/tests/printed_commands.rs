//! Every `cmux` command the extension surface prints for a person to type parses and runs: the
//! lines of `cmux ext --help`, the `next:` hints and other commands in the CLI's extension sources,
//! and the README a new extension gets (`ext new`, then `ext publish --write-badge`, the README
//! manaflow-ai/cmux-extension-sample was made from). cmux-power-mode's FEEDBACK.md (items 1 and
//! 10): `cmux ext dev`'s hint and the sample README said `cmux apps install …`, which answered
//! `unknown resource scope "apps"`.
//!
//! Each command runs in an isolated home with no cmux app, no daemon and no network, from inside a
//! fresh extension folder. A command may fail for those reasons (no cmux, a fetch that cannot
//! connect); it may not fail as a usage error (exit 2 or 64, or a refusal of its words).

#![cfg(unix)]

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

fn bin() -> &'static str {
    env!("CARGO_BIN_EXE_cmux-tui")
}

/// Words a usage error says; none may appear in a printed command's answer.
const REFUSALS: &[&str] = &[
    "unknown resource scope",
    "unknown option",
    "unknown flag",
    "unknown verb",
    "is not an argument of",
    "unexpected argument",
    "usage.invalid",
    "usage.not_a_verb",
    "is not a CLI verb",
    "one too many",
];

/// Placeholders in help lines and hints, and the value each stands for in the test folder.
const PLACEHOLDERS: &[(&str, &str)] = &[
    ("<scheme>", "cmux"),
    ("commit=SHA", "commit=0123456789abcdef0123456789abcdef01234567"),
    ("HOST/OWNER/REPO", "github.com/acme/hello"),
    ("github.com/OWNER/REPO", "github.com/acme/hello"),
    ("OWNER/REPO", "acme/hello"),
    ("local/NAME", "local/hello"),
    ("FILE...", "scene.json"),
    ("SOURCE", "acme/hello"),
    ("WORDS", "notes"),
    ("NAME", "hello"),
    ("DIR", "."),
    ("ID", "local/hello"),
];

struct Sandbox {
    root: PathBuf,
}

impl Sandbox {
    fn new() -> Self {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let root = PathBuf::from("/tmp").join(format!("cmux-pc-{}-{stamp}", std::process::id()));
        for sub in ["home", "state", "runtime", "config", "cache", "gh", "work"] {
            fs::create_dir_all(root.join(sub)).unwrap();
        }
        Self { root }
    }

    fn command(&self, cwd: &Path, args: &[String]) -> Command {
        let mut command = Command::new(bin());
        command
            .args(args)
            .current_dir(cwd)
            .env_clear()
            .env("PATH", std::env::var_os("PATH").unwrap_or_default())
            .env("HOME", self.root.join("home"))
            .env("TMPDIR", self.root.join("runtime"))
            .env("XDG_RUNTIME_DIR", self.root.join("runtime"))
            .env("XDG_CONFIG_HOME", self.root.join("config"))
            .env("XDG_CACHE_HOME", self.root.join("cache"))
            .env("XDG_STATE_HOME", self.root.join("state"))
            .env("CMUX_TUI_STATE_DIR", self.root.join("state"))
            .env("CMUX_SOCKET_PATH", self.root.join("no-app.sock"))
            .env("CMUX_TUI_SOCKET", self.root.join("no-daemon.sock"))
            // No network: a fetch or a GitHub call fails at once, and gh has no login.
            .env("GH_CONFIG_DIR", self.root.join("gh"))
            .env("HTTPS_PROXY", "http://127.0.0.1:9")
            .env("HTTP_PROXY", "http://127.0.0.1:9")
            .env("ALL_PROXY", "http://127.0.0.1:9")
            .env("https_proxy", "http://127.0.0.1:9")
            .env("http_proxy", "http://127.0.0.1:9")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@example.com")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@example.com")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        command
    }

    /// Runs `args`; a command still running after `limit` (a watch) parsed and ran, so it is
    /// stopped and counts as run. Returns the exit code (`None`: stopped) and the output.
    fn run(&self, cwd: &Path, args: &[String], limit: Duration) -> (Option<i32>, String) {
        let child = self.command(cwd, args).spawn().unwrap();
        let pid = child.id();
        let (sender, receiver) = mpsc::channel();
        std::thread::spawn(move || {
            let _ = sender.send(child.wait_with_output());
        });
        match receiver.recv_timeout(limit) {
            Ok(Ok(output)) => (
                output.status.code(),
                format!(
                    "{}{}",
                    String::from_utf8_lossy(&output.stdout),
                    String::from_utf8_lossy(&output.stderr)
                ),
            ),
            Ok(Err(error)) => panic!("{args:?}: {error}"),
            Err(_) => {
                // Our own child, by its pid.
                let _ = Command::new("kill").arg(pid.to_string()).status();
                let _ = receiver.recv_timeout(Duration::from_secs(10));
                (None, String::new())
            }
        }
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

/// `text` without its `[...]` groups (nested ones too).
fn without_optional(text: &str) -> String {
    let mut depth = 0usize;
    let mut out = String::new();
    for character in text.chars() {
        match character {
            '[' => depth += 1,
            ']' => depth = depth.saturating_sub(1),
            _ if depth == 0 => out.push(character),
            _ => {}
        }
    }
    out
}

fn substituted(text: &str) -> String {
    let mut text = text.to_owned();
    for (placeholder, value) in PLACEHOLDERS {
        text = text.replace(placeholder, value);
    }
    text
}

/// The commands one printed line names: its usage before the description column (two spaces),
/// optional groups dropped, `a | b` alternatives split (`cmux ext list | remove ID` is `cmux ext
/// list` and `cmux ext remove ID`), placeholders filled.
fn commands_of_usage(line: &str) -> Vec<Vec<String>> {
    let usage = line.trim_start();
    let usage = usage.split("  ").next().unwrap_or(usage);
    let usage = usage.split(" #").next().unwrap_or(usage);
    let words: Vec<String> =
        substituted(&without_optional(usage)).split_whitespace().map(str::to_owned).collect();
    let Some(bar) = words.iter().position(|word| word == "|") else {
        return vec![words];
    };
    let prefix = &words[..bar.saturating_sub(1)];
    words[bar.saturating_sub(1)..]
        .split(|word| word == "|")
        .map(|alternative| prefix.iter().chain(alternative).cloned().collect())
        .collect()
}

/// Every `cmux ext …` / `cmux apps …` command the CLI's extension sources print: a string
/// literal that starts with one (`"next: cmux apps install {app}"`, the README line `ext publish`
/// writes), and one in backticks inside a message. A format argument stands for the extension's id
/// after `apps install` or `ext remove`, and for its folder after the other verbs.
fn commands_in_sources() -> Vec<(String, Vec<String>)> {
    let src = Path::new(
        std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR").leak(),
    )
    .join("src/cli");
    let mut files = vec![src.join("ext.rs"), src.join("community.rs")];
    for entry in fs::read_dir(src.join("ext")).unwrap() {
        let path = entry.unwrap().path();
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        // Test files hold the commands the tests type, not ones cmux prints.
        if path.extension().is_some_and(|ext| ext == "rs") && !name.contains("tests") {
            files.push(path);
        }
    }
    let literal = regex::Regex::new(r#""(?:[a-z ]+: )?(cmux (?:ext|apps) [^"\\`]*)"#).unwrap();
    let quoted = regex::Regex::new(r"`(cmux (?:ext|apps) [^`]*)`").unwrap();
    let mut found = Vec::new();
    for file in files {
        let text = fs::read_to_string(&file).unwrap();
        for (number, line) in text.lines().enumerate() {
            if line.trim_start().starts_with("//") {
                continue;
            }
            let commands = literal
                .captures_iter(line)
                .chain(quoted.captures_iter(line))
                .map(|captures| captures[1].to_owned());
            for command in commands {
                // The command ends where its note starts (two spaces, or a parenthesis).
                let command = command.split("  ").next().unwrap_or_default();
                let command = command.split(" (").next().unwrap_or_default();
                let command = command.split(", ").next().unwrap_or_default();
                let command = command.trim_end_matches([' ', '.', ':', ';', ',']);
                let words: Vec<&str> =
                    command.split_whitespace().map(|word| word.trim_matches('\'')).collect();
                // A status line (`cmux ext dev: watching DIR`), not a command.
                if words.len() < 3 || words.iter().take(3).any(|word| word.ends_with(':')) {
                    continue;
                }
                let id_verb =
                    matches!((words[1], words[2]), ("apps", "install") | ("ext", "remove"));
                let filled: Vec<String> = words
                    .iter()
                    .flat_map(|word| {
                        if word.starts_with('{') && word.ends_with('}') {
                            vec![if id_verb { "local/hello" } else { "." }.to_owned()]
                        } else {
                            substituted(&without_optional(word))
                                .split_whitespace()
                                .map(str::to_owned)
                                .collect()
                        }
                    })
                    .collect();
                let place = format!(
                    "{}:{}",
                    file.strip_prefix(
                        std::env::var("CARGO_MANIFEST_DIR")
                            .expect("cargo sets CARGO_MANIFEST_DIR")
                            .leak()
                    )
                    .unwrap_or(&file)
                    .display(),
                    number + 1
                );
                found.push((place, filled));
            }
        }
    }
    found
}

#[test]
fn every_printed_extension_command_parses_and_runs() {
    let sandbox = Sandbox::new();
    let work = sandbox.root.join("work");
    let quick = Duration::from_secs(60);
    let args = |words: &[&str]| words.iter().map(|w| (*w).to_owned()).collect::<Vec<_>>();

    // The folder every command runs in: a new extension with its published README.
    let (code, out) =
        sandbox.run(&work, &args(&["ext", "new", "hello", "--repo", "acme/hello"]), quick);
    assert_eq!(code, Some(0), "ext new: {out}");
    let folder = work.join("hello");
    let (code, out) = sandbox.run(
        &folder,
        &args(&["ext", "publish", ".", "--repo", "acme/hello", "--write-badge"]),
        quick,
    );
    assert!(code.is_some_and(|code| code != 2), "ext publish: {code:?} {out}");
    let readme = fs::read_to_string(folder.join("README.md")).unwrap();
    assert!(
        readme.contains("cmux apps install github.com/acme/hello"),
        "the published README says how to install it:\n{readme}"
    );

    let mut commands: Vec<(String, Vec<String>)> = Vec::new();
    let (code, help) = sandbox.run(&folder, &args(&["ext", "--help"]), quick);
    assert_eq!(code, Some(0), "{help}");
    assert!(help.contains("cmux apps install"), "cmux ext --help says how to install:\n{help}");
    // Usage lines (`cmux ext dev [DIR]`), not the title (`cmux ext: make a cmux extension ...`).
    let usage_line = |line: &&str| {
        let line = line.trim_start();
        line.starts_with("cmux ")
            && !line.split_whitespace().nth(1).is_some_and(|w| w.ends_with(':'))
    };
    for line in help.lines().filter(usage_line) {
        for words in commands_of_usage(line) {
            commands.push((format!("cmux ext --help: {}", line.trim()), words));
        }
    }
    let mut in_block = false;
    for line in readme.lines() {
        if line.trim_start().starts_with("```") {
            in_block = !in_block;
            continue;
        }
        if in_block && line.trim_start().starts_with("cmux ") {
            for words in commands_of_usage(line) {
                commands.push((format!("README: {}", line.trim()), words));
            }
        }
    }
    commands.extend(commands_in_sources());
    assert!(commands.len() > 20, "found too few printed commands: {commands:?}");

    let mut seen = BTreeSet::new();
    let mut failures = Vec::new();
    for (place, words) in commands {
        let Some(rest) = words.strip_prefix(&["cmux".to_owned()]) else { continue };
        // These start something that stays: a new folder each, a GitHub repository.
        if rest.first().is_some_and(|w| w == "ext")
            && rest.get(1).is_some_and(|w| matches!(w.as_str(), "new" | "share" | "remix"))
            && rest.len() > 2
            && rest.iter().any(|w| w == "--name" || w == "--private")
        {
            continue;
        }
        if !seen.insert(rest.to_vec()) {
            continue;
        }
        let (code, out) = sandbox.run(&folder, rest, Duration::from_secs(20));
        let refused = REFUSALS.iter().find(|refusal| out.contains(*refusal));
        if matches!(code, Some(2 | 64)) || refused.is_some() {
            failures.push(format!(
                "{place}\n  ran: cmux {}\n  exit {code:?}: {}",
                rest.join(" "),
                out.trim()
            ));
        }
    }
    assert!(failures.is_empty(), "printed commands that do not parse:\n{}", failures.join("\n"));
}

#[test]
fn an_app_action_refuses_a_flag_it_does_not_take() {
    let sandbox = Sandbox::new();
    let work = sandbox.root.join("work");
    let args = |words: &[&str]| words.iter().map(|w| (*w).to_owned()).collect::<Vec<_>>();
    let quick = Duration::from_secs(30);
    for words in [
        // `--json` first: after a flag it would be that flag's value.
        &["--json", "action", "run", "app.install", "--app", "local/hello", "--bogus", "1"][..],
        &["--json", "action", "run", "app.install", "--arg", "ap=local/hello"],
        &["--json", "apps", "install", "local/hello", "--bogus"],
        &["--json", "apps", "install", "local/hello", "extra"],
    ] {
        let (code, out) = sandbox.run(&work, &args(words), quick);
        assert_eq!(code, Some(2), "{words:?}: {out}");
        assert!(out.contains("usage.invalid"), "{words:?}: {out}");
        assert!(
            out.contains("cmux apps install --app <value>"),
            "{words:?} names the usage: {out}"
        );
        assert!(!out.contains("unknown resource scope"), "{words:?}: {out}");
    }
    // The forms the action takes still reach the app (here: none runs, so it says so).
    for words in [
        &["apps", "install", "local/hello", "--json"][..],
        &["apps", "install", "--app", "local/hello", "--json"],
        &["action", "run", "app.install", "--arg", "app=local/hello", "--json"],
        &[
            "action",
            "run",
            "app.install",
            "--app",
            "local/hello",
            "--deploy",
            "self-hosted:h",
            "--json",
        ],
    ] {
        let (code, out) = sandbox.run(&work, &args(words), quick);
        assert_ne!(code, Some(2), "{words:?}: {out}");
        assert!(!out.contains("usage.invalid"), "{words:?}: {out}");
        assert!(
            out.contains("app.unreachable") || out.contains("needs the cmux app"),
            "{words:?}: {out}"
        );
    }
}
