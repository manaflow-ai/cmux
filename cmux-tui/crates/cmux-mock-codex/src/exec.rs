//! `cmux-mock-codex exec ...`: the mock's answer to acpmux's own `codex exec` completions (chat
//! titles, task names, the prompt coach). The real `codex exec` sends its prompt to a model; the
//! mock answers with one of its made-up titles, picked from the prompt, written to
//! `--output-last-message FILE` (where acpmux reads Codex's answer) and printed. No model, no
//! network, no account. Each one adds a line to `<scratch>/exec.log` ([`record`]): when it ran, the
//! program that answered and the title, so a stress run can count its completions and show that
//! every one was the mock.

use std::io::Write;
use std::path::{Path, PathBuf};

use crate::content::TITLES;
use crate::rng::Rng;

/// What the mock reads from the words after `exec`.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Exec {
    /// `--output-last-message FILE` (`-o`): where the answer goes as well as stdout.
    pub output_last_message: Option<PathBuf>,
    /// The prompt when it is an argument; None reads it from stdin (`-`, or no prompt word).
    pub prompt: Option<String>,
}

/// `codex exec` options that take the next word as their value.
const WITH_VALUE: [&str; 20] = [
    "-c",
    "--config",
    "-m",
    "--model",
    "-s",
    "--sandbox",
    "-p",
    "--profile",
    "-C",
    "--cd",
    "-i",
    "--image",
    "-a",
    "--ask-for-approval",
    "--color",
    "--output-schema",
    "--add-dir",
    "--enable",
    "--disable",
    "--local-provider",
];

impl Exec {
    /// Reads the words after `exec` as `codex exec` does: `--flag=value` is one word, a flag in
    /// [`WITH_VALUE`] takes the next one, the first other word is the prompt (`-`: stdin).
    pub fn parse(args: &[String]) -> Self {
        let mut out = Self::default();
        let mut i = 0;
        while let Some(a) = args.get(i) {
            i += 1;
            if let Some(file) = a.strip_prefix("--output-last-message=") {
                out.output_last_message = Some(PathBuf::from(file));
            } else if a == "--output-last-message" || a == "-o" {
                out.output_last_message = args.get(i).map(PathBuf::from);
                i += 1;
            } else if a == "-" {
                // The prompt is on stdin.
            } else if a.starts_with('-') {
                if !a.contains('=') && WITH_VALUE.contains(&a.as_str()) {
                    i += 1;
                }
            } else if out.prompt.is_none() {
                out.prompt = Some(a.clone());
            }
        }
        out
    }
}

/// The log of answered `exec`s in `scratch`: one JSON line each.
pub fn log_file(scratch: &Path) -> PathBuf {
    scratch.join("exec.log")
}

/// Adds this `exec` to [`log_file`]: when (Unix ms), the answering program, the prompt's size and
/// the title. Never the prompt itself.
pub fn record(scratch: &Path, program: &Path, prompt: &str, title: &str) -> std::io::Result<()> {
    std::fs::create_dir_all(scratch)?;
    let at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX));
    let line = serde_json::json!({
        "at": at,
        "program": program.to_string_lossy(),
        "promptBytes": prompt.len(),
        "title": title,
    });
    let mut file = std::fs::OpenOptions::new().create(true).append(true).open(log_file(scratch))?;
    writeln!(file, "{line}")
}

/// The answer for `prompt`: one of the made-up titles, the same for the same prompt.
pub fn answer(prompt: &str) -> &'static str {
    Rng::from_text(prompt).pick::<&str>(&TITLES)
}
