//! `cmux chat --brief FILE` and `--done-merged|--done-in-nightly|--done-readback TEXT`: a chat
//! started with a written brief and a typed done-when, as a coordinator starts a lane (Leo,
//! 2026-11-29: "autocloud needs to be able to be at least as good if not better than lane
//! start").
//!
//! `--brief FILE` is the first prompt, read from FILE (a missing, unreadable or empty file starts
//! nothing). A start with `--brief` or any `--done-*` carries a typed done-when: the block a
//! coordinator's brief ends with, in the schema the fleet's tools read (`brief/v1`):
//!
//! ```text
//! ## Done when (schema brief/v1)
//! - merged: ...
//! - in_nightly: ...
//! - readback: ...
//! - decide: ...
//! ```
//!
//! A clause the start names is that clause; one it leaves out gets its default ([`DEFAULTS`]),
//! and the block ends with the `decide` line, so the agent goes on inside its done-when instead of
//! ending its turn to ask. A prompt that already has a typed block keeps it as written: given
//! `--done-*` too, the start is refused rather than send two that disagree.

use super::{Start, UsageError};

/// The schema the block names; the fleet's readers match it by this header.
pub(super) const HEADER: &str = "## Done when (schema brief/v1)";

/// The clauses in the order the block lists them, with each one's default.
pub(super) const DEFAULTS: [(&str, &str); 3] = [
    ("merged", "the pull request(s) this chat opens for its brief, merged"),
    (
        "in_nightly",
        "in the nightly app when the change ships in the cmux app; otherwise n/a (tooling or docs)",
    ),
    ("readback", "the session that started this chat"),
];

/// The line every block ends with.
pub(super) const DECIDE: &str = "inside this done-when, without waiting on whoever started this \
     chat: make each call yourself and report what you chose; a reply, ack or hand-over you asked \
     for is not a stop (send it and go on)";

/// The typed done-when a start names (`--done-*`); an empty clause is unset.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(in crate::cli) struct DoneWhen {
    pub merged: Option<String>,
    pub in_nightly: Option<String>,
    pub readback: Option<String>,
}

impl DoneWhen {
    fn any(&self) -> bool {
        self.merged.is_some() || self.in_nightly.is_some() || self.readback.is_some()
    }

    /// The `--done-*` slot `flag` names, None for any other flag.
    pub(super) fn slot(&mut self, flag: &str) -> Option<&mut Option<String>> {
        match flag {
            "--done-merged" => Some(&mut self.merged),
            "--done-in-nightly" => Some(&mut self.in_nightly),
            "--done-readback" => Some(&mut self.readback),
            _ => None,
        }
    }
}

/// One clause's text on one line (a block item is one line), None when blank.
pub(super) fn clause(text: &str) -> Option<String> {
    let line = text.split_whitespace().collect::<Vec<_>>().join(" ");
    (!line.is_empty()).then_some(line)
}

/// Whether `prompt` already has a typed done-when block (any `brief/vN` schema).
fn has_block(prompt: &str) -> bool {
    prompt.lines().any(|line| {
        let line = line.trim();
        line.strip_prefix("##")
            .map(str::trim_start)
            .and_then(|rest| rest.strip_prefix("Done when"))
            .map(str::trim_start)
            .is_some_and(|rest| rest.starts_with("(schema brief/v"))
    })
}

/// The block for `done`, each clause it leaves out at its default.
pub(super) fn render(done: &DoneWhen) -> String {
    let given = [&done.merged, &done.in_nightly, &done.readback];
    let mut block = format!("{HEADER}\n");
    for ((name, default), value) in DEFAULTS.iter().zip(given) {
        block.push_str(&format!("- {name}: {}\n", value.as_deref().unwrap_or(default)));
    }
    block.push_str(&format!("- decide: {DECIDE}\n"));
    block
}

/// The start's first prompt with its brief and done-when in place: `--brief`'s file read with
/// `read_file` (a prompt of `-` read with `read_stdin` first, when a block goes after it), then
/// the block appended. A start with neither is left as it is.
pub(super) fn settle(
    start: &mut Start,
    read_file: impl FnOnce(&str) -> Result<String, String>,
    read_stdin: impl FnOnce() -> Result<String, String>,
) -> Result<(), UsageError> {
    let Some(brief) = start.brief.clone() else {
        if !start.done.any() {
            return Ok(());
        }
        return add_block(start, read_stdin);
    };
    if start.prompt.is_some() {
        return Err(UsageError::new(
            "--brief is the first prompt: give --brief FILE or a prompt, not both",
        ));
    }
    let text = read_file(&brief)
        .map_err(|error| UsageError::new(format!("--brief {brief}: {error}; nothing started")))?;
    if text.trim().is_empty() {
        return Err(UsageError::new(format!(
            "--brief {brief}: the file is empty; nothing started"
        )));
    }
    start.prompt = Some(text);
    add_block(start, read_stdin)
}

fn add_block(
    start: &mut Start,
    read_stdin: impl FnOnce() -> Result<String, String>,
) -> Result<(), UsageError> {
    let prompt = match start.prompt.take() {
        Some(prompt) if prompt == "-" => read_stdin().map_err(UsageError::new)?,
        Some(prompt) => prompt,
        None => {
            return Err(UsageError::new(
                "--done-* names when a chat's work is done: give the work too (--brief FILE or a prompt)",
            ));
        }
    };
    if has_block(&prompt) {
        if start.done.any() {
            return Err(UsageError::new(
                "the prompt already has a typed done-when (## Done when (schema brief/v1)): \
                 drop --done-*, or the block",
            ));
        }
        start.prompt = Some(prompt);
        return Ok(());
    }
    let mut text = prompt.trim_end().to_owned();
    text.push_str("\n\n");
    text.push_str(&render(&start.done));
    start.prompt = Some(text);
    Ok(())
}

/// `--brief`'s file, as text.
pub(super) fn read_file(path: &str) -> Result<String, String> {
    std::fs::read_to_string(path).map_err(|error| match error.kind() {
        std::io::ErrorKind::NotFound => "no such file".to_owned(),
        _ => error.to_string(),
    })
}

#[cfg(test)]
#[path = "brief_tests.rs"]
mod tests;
