//! Repro capsules (cmuxterm-hq#23808).
//!
//! A capsule is one failing command written down so another machine can run it again: the
//! repository and the base commit it ran on, the local diff on top of that commit, the command and
//! its directory, the lockfile and tool fingerprint, and the failure's signature (the normalized
//! lines that say what broke). A fresh machine replays it ([`script::runner`]) and the output is
//! judged against the signature ([`judge`]): `reproduced` (red), `passed` (green), `failed
//! differently`, or `missing prerequisite` with the prerequisite named. The same probe then runs
//! with a candidate fix applied, and the pair of verdicts is the repair's receipt ([`Receipt`]).
//!
//! The capsule is a local JSON file. Nothing here uploads it. Before it is written, every string in
//! it goes through the caller's masker (the CLI passes acpmux's `secret_scan::mask`) and has every
//! secret value the caller names replaced ([`Capsule::scrub`]); [`Capsule::leaks`] then reads the
//! serialized bytes back and refuses the capsule if any of those values is still there (the secret
//! canary). Captured output is untrusted: it is data in the manifest and never runs.

pub mod create;
pub mod script;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

/// The manifest's version. A reader refuses a capsule with a newer schema.
pub const SCHEMA: u32 = 1;
/// The output kept in the manifest: its last this many bytes.
pub const OUTPUT_TAIL_BYTES: usize = 8 * 1024;
/// At most this many lines make a derived signature.
pub const SIGNATURE_LINES: usize = 4;
/// What a removed or masked value becomes.
pub const REDACTED: &str = "[REDACTED]";
/// The runner script's marker lines (stdout), read by [`judge`].
pub const EXIT_MARKER: &str = "CAPSULE-EXIT: ";
pub const PREREQ_MARKER: &str = "CAPSULE-PREREQ-MISSING: ";
/// The replay checkout's absolute path, so [`judge`] can write it `<ROOT>`.
pub const ROOT_MARKER: &str = "CAPSULE-ROOT: ";
pub const DRIFT_MARKER: &str = "CAPSULE-FINGERPRINT-DIFFERS: ";
/// The runner's exit status when a prerequisite is absent (the command never ran).
pub const PREREQ_EXIT: i32 = 97;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Capsule {
    pub schema: u32,
    /// The first 16 hex digits of the SHA-256 of the manifest without this field.
    pub id: String,
    pub created_at: String,
    pub title: String,
    /// The cmux that made it (`cmux-tui 1.0.0`).
    pub made_by: String,
    pub repo: Repo,
    /// `git diff --binary BASE` plus the untracked files, as one patch; empty when the tree was clean.
    pub diff: String,
    /// The files the diff touches, for `cmux repro drop diff:PATH`.
    pub diff_files: Vec<String>,
    pub command: Command,
    /// Runs in the checkout before the command (installs, a build step); its failure is a missing
    /// prerequisite, not the bug.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub setup: String,
    #[serde(default)]
    pub prerequisites: Vec<Prerequisite>,
    pub expected: Expected,
    pub observed: Observed,
    #[serde(default)]
    pub fingerprint: Fingerprint,
    /// What the person took out before sharing (`diff:PATH`, `output`, `env:NAME`, ...).
    #[serde(default)]
    pub removed: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Repo {
    /// A fetchable URL with no credentials in it (an https GitHub URL for a GitHub remote).
    pub url: String,
    pub base_sha: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Command {
    /// One shell line, run with `bash -c`.
    pub shell: String,
    /// Relative to the repository root; empty for the root.
    #[serde(default)]
    pub cwd: String,
    pub timeout_s: u64,
    /// Only the variables the person named (`--env NAME`), after scrubbing.
    #[serde(default)]
    pub env: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Prerequisite {
    pub name: String,
    /// A shell check that exits 0 when the prerequisite is there (`command -v cargo`).
    pub check: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Expected {
    /// The exit status that counts as the failure; `None` means any non-zero status.
    pub exit_code: Option<i32>,
    /// Normalized lines ([`normalize`]) that must all appear in the run's normalized output.
    pub signature: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Observed {
    pub exit_code: i32,
    pub duration_ms: u64,
    /// The last [`OUTPUT_TAIL_BYTES`] of stdout and stderr together, scrubbed.
    pub output_tail: String,
    pub os: String,
    pub arch: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Fingerprint {
    /// Lockfiles and manifests, path relative to the repository root, to their SHA-256.
    #[serde(default)]
    pub files: BTreeMap<String, String>,
    /// Tool name to the first line of its `--version`.
    #[serde(default)]
    pub tools: BTreeMap<String, String>,
}

/// A replay's verdict.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "verdict", rename_all = "snake_case")]
pub enum Verdict {
    /// The expected exit status and every signature line: red.
    Reproduced,
    /// Exit 0 and none of the signature: green.
    Passed,
    /// It failed, but not the way the capsule says.
    FailedDifferently { exit_code: i32, missing: Vec<String> },
    /// The command never ran: these prerequisites were absent.
    MissingPrerequisite { missing: Vec<String> },
    /// The runner wrote no exit marker (killed, timed out at the transport).
    NoAnswer,
}

impl Verdict {
    pub fn word(&self) -> &'static str {
        match self {
            Verdict::Reproduced => "red (reproduced)",
            Verdict::Passed => "green (passed)",
            Verdict::FailedDifferently { .. } => "failed differently",
            Verdict::MissingPrerequisite { .. } => "missing prerequisite",
            Verdict::NoAnswer => "no answer",
        }
    }
}

/// One replay: where it ran, what ran, and the verdict.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Run {
    /// `original` or `candidate`.
    pub phase: String,
    /// `local fresh checkout`, or the Cloud machine id and backend.
    pub place: String,
    /// The candidate patch's SHA-256 (empty for the original).
    #[serde(default)]
    pub candidate_sha256: String,
    pub exit_code: Option<i32>,
    pub duration_ms: u64,
    #[serde(flatten)]
    pub verdict: Verdict,
    /// Fingerprint entries that differ on the replaying machine.
    #[serde(default)]
    pub drift: Vec<String>,
    pub output_tail: String,
}

/// The repair's receipt: the same probe, red on the original and green with the candidate.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Receipt {
    pub schema: u32,
    pub capsule_id: String,
    pub repo: Repo,
    pub command: String,
    pub runs: Vec<Run>,
    /// True only when the original reproduced and the candidate passed.
    pub repair_verified: bool,
}

impl Receipt {
    pub fn new(capsule: &Capsule, runs: Vec<Run>) -> Self {
        let original = runs.iter().find(|r| r.phase == "original");
        let candidate = runs.iter().find(|r| r.phase == "candidate");
        let repair_verified = matches!(original.map(|r| &r.verdict), Some(Verdict::Reproduced))
            && matches!(candidate.map(|r| &r.verdict), Some(Verdict::Passed));
        Receipt {
            schema: SCHEMA,
            capsule_id: capsule.id.clone(),
            repo: capsule.repo.clone(),
            command: capsule.command.shell.clone(),
            runs,
            repair_verified,
        }
    }
}

impl Capsule {
    /// Reads a capsule, refusing one from a newer cmux.
    pub fn from_json(text: &str) -> Result<Self, String> {
        let capsule: Capsule =
            serde_json::from_str(text).map_err(|e| format!("not a repro capsule: {e}"))?;
        if capsule.schema > SCHEMA {
            return Err(format!(
                "capsule schema {} is newer than this cmux reads ({SCHEMA}); read it with the `cmux repro` that wrote it",
                capsule.schema
            ));
        }
        Ok(capsule)
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string_pretty(self).unwrap_or_default() + "\n"
    }

    /// Sets `id` from the rest of the manifest.
    pub fn seal(&mut self) {
        struct Sha256Writer {
            hasher: Sha256,
            buf: [u8; 1024],
            len: usize,
        }

        impl Sha256Writer {
            fn flush_buf(&mut self) {
                if self.len > 0 {
                    if let Some(filled) = self.buf.get(..self.len) {
                        self.hasher.update(filled);
                    }
                    self.len = 0;
                }
            }
        }

        impl std::io::Write for Sha256Writer {
            fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
                if data.len() >= self.buf.len() {
                    self.flush_buf();
                    self.hasher.update(data);
                    return Ok(data.len());
                }
                let end = self.len.saturating_add(data.len());
                if end > self.buf.len() {
                    self.flush_buf();
                }
                let next_end = self.len.saturating_add(data.len());
                if let Some(dst) = self.buf.get_mut(self.len..next_end) {
                    dst.copy_from_slice(data);
                    self.len = next_end;
                }
                Ok(data.len())
            }

            fn flush(&mut self) -> std::io::Result<()> {
                self.flush_buf();
                Ok(())
            }
        }

        self.id.clear();
        let mut writer = Sha256Writer { hasher: Sha256::new(), buf: [0u8; 1024], len: 0 };
        let _ = serde_json::to_writer(&mut writer, self);
        writer.flush_buf();
        let digest = writer.hasher.finalize();
        self.id = hex(digest.as_slice().get(..8).unwrap_or(digest.as_slice()));
    }

    /// Masks every free-text field with `mask` and replaces each of `secrets` (exact values) with
    /// [`REDACTED`]. Values shorter than 6 bytes are skipped: they are not credentials and would
    /// shred ordinary text.
    pub fn scrub(&mut self, secrets: &[String], mask: &dyn Fn(&str) -> String) {
        let secrets: Vec<&str> =
            secrets.iter().map(String::as_str).filter(|s| s.len() >= 6).collect();
        let clean = |text: &str| -> String {
            let mut out = mask(text);
            for secret in &secrets {
                if out.contains(secret) {
                    out = out.replace(secret, REDACTED);
                }
            }
            out
        };
        self.title = clean(&self.title);
        self.diff = clean(&self.diff);
        self.command.shell = clean(&self.command.shell);
        self.setup = clean(&self.setup);
        for value in self.command.env.values_mut() {
            *value = clean(value);
        }
        for p in &mut self.prerequisites {
            p.check = clean(&p.check);
        }
        for line in &mut self.expected.signature {
            *line = clean(line);
        }
        self.observed.output_tail = clean(&self.observed.output_tail);
        self.repo.url = strip_url_credentials(&self.repo.url);
    }

    /// The secrets (by their position in `secrets`) still present anywhere in the serialized
    /// capsule, including JSON-escaped forms. Empty means the canary check passed.
    pub fn leaks(&self, secrets: &[String]) -> Vec<usize> {
        if !secrets.iter().any(|s| s.len() >= 6) {
            return Vec::new();
        }
        let cap =
            self.diff.len().saturating_add(self.observed.output_tail.len()).saturating_add(1024);
        let mut raw = Vec::with_capacity(cap);
        let _ = serde_json::to_writer(&mut raw, self);
        let bytes = String::from_utf8(raw).unwrap_or_default();
        let mut found = Vec::new();
        for (i, s) in secrets.iter().enumerate() {
            if s.len() < 6 {
                continue;
            }
            if bytes.contains(s.as_str()) {
                found.push(i);
                continue;
            }
            // JSON compact serialization only escapes `"`, `\`, and ASCII control bytes < 0x20.
            if s.bytes().any(|b| b == b'"' || b == b'\\' || b < 0x20)
                && serde_json::to_string(s).ok().is_some_and(|esc| {
                    let trimmed = esc.trim_matches('"');
                    !trimmed.is_empty() && bytes.contains(trimmed)
                })
            {
                found.push(i);
            }
        }
        found
    }

    /// Takes one entry out before sharing: `diff` (all of it), `diff:PATH`, `output`, `env:NAME`,
    /// `fingerprint`, `setup`. Returns false when there was no such entry.
    pub fn drop_entry(&mut self, entry: &str) -> bool {
        let done = match entry.split_once(':') {
            Some(("diff", path)) => {
                let before = self.diff.len();
                self.diff = drop_patch_file(&self.diff, path);
                self.diff_files.retain(|f| f != path);
                self.diff.len() != before
            }
            Some(("env", name)) => self.command.env.remove(name).is_some(),
            None if entry == "diff" => {
                let had = !self.diff.is_empty();
                self.diff.clear();
                self.diff_files.clear();
                had
            }
            None if entry == "output" => {
                let had = !self.observed.output_tail.is_empty();
                self.observed.output_tail.clear();
                had
            }
            None if entry == "fingerprint" => {
                let had = !self.fingerprint.files.is_empty() || !self.fingerprint.tools.is_empty();
                self.fingerprint = Fingerprint::default();
                had
            }
            None if entry == "setup" => {
                let had = !self.setup.is_empty();
                self.setup.clear();
                had
            }
            _ => false,
        };
        if done {
            self.removed.push(entry.to_owned());
            self.seal();
        }
        done
    }
}

/// Judges a replay's output (the runner script's stdout and stderr together).
pub fn judge(capsule: &Capsule, output: &str) -> (Option<i32>, Verdict, Vec<String>) {
    let mut exit = None;
    let mut missing_prereqs = Vec::new();
    let mut drift = Vec::new();
    let mut root = None;
    for line in output.lines() {
        if let Some(path) = line.strip_prefix(ROOT_MARKER) {
            root = Some(path.trim().to_owned());
        } else if let Some(code) = line.strip_prefix(EXIT_MARKER) {
            exit = code.trim().parse::<i32>().ok();
        } else if let Some(name) = line.strip_prefix(PREREQ_MARKER) {
            missing_prereqs.push(name.trim().to_owned());
        } else if let Some(entry) = line.strip_prefix(DRIFT_MARKER) {
            drift.push(entry.trim().to_owned());
        }
    }
    if !missing_prereqs.is_empty() {
        return (exit, Verdict::MissingPrerequisite { missing: missing_prereqs }, drift);
    }
    let Some(code) = exit else { return (None, Verdict::NoAnswer, drift) };
    let normalized = normalize(output, root.as_deref());
    let missing: Vec<String> = capsule
        .expected
        .signature
        .iter()
        .filter(|line| !normalized.contains(line.as_str()))
        .cloned()
        .collect();
    let exit_matches = match capsule.expected.exit_code {
        Some(expected) => code == expected,
        None => code != 0,
    };
    let verdict = if exit_matches && missing.is_empty() {
        Verdict::Reproduced
    } else if code == 0 && missing.len() == capsule.expected.signature.len() {
        Verdict::Passed
    } else {
        // Includes exit 0 with part of the failure's text still printed: not a clean pass.
        Verdict::FailedDifferently { exit_code: code, missing }
    };
    (Some(code), verdict, drift)
}

/// Normalizes output so a replay on another machine compares equal: no ANSI escapes, no
/// durations, addresses or thread ids, the checkout's absolute path (`root`) written `<ROOT>`, and
/// whitespace collapsed.
pub fn normalize(text: &str, root: Option<&str>) -> String {
    let stripped = strip_ansi_cow(text);
    let replaced = match root.map(|r| r.trim_end_matches('/')).filter(|r| r.len() > 1) {
        Some(root) => replace_cow(stripped, root, "<ROOT>"),
        None => stripped,
    };
    let mut out = String::with_capacity(replaced.len());
    for line in replaced.lines() {
        normalize_line_into(line, &mut out);
    }
    out
}

fn replace_cow<'a>(
    text: std::borrow::Cow<'a, str>,
    needle: &str,
    replacement: &str,
) -> std::borrow::Cow<'a, str> {
    let Some(first) = text.find(needle) else {
        return text;
    };
    let mut out = String::with_capacity(text.len());
    if let Some(prefix) = text.get(..first) {
        out.push_str(prefix);
    }
    out.push_str(replacement);
    let mut rest = text.get(first.saturating_add(needle.len())..).unwrap_or("");
    while let Some(pos) = rest.find(needle) {
        if let Some(before) = rest.get(..pos) {
            out.push_str(before);
        }
        out.push_str(replacement);
        rest = rest.get(pos.saturating_add(needle.len())..).unwrap_or("");
    }
    out.push_str(rest);
    std::borrow::Cow::Owned(out)
}

#[inline]
fn normalize_line_into(line: &str, out: &mut String) {
    let mut wrote_any = false;
    for word in line.split_whitespace() {
        if wrote_any {
            out.push(' ');
        }
        normalize_word_into(word, out);
        wrote_any = true;
    }
    if wrote_any {
        out.push('\n');
    }
}

#[inline]
fn is_word_punct(byte: u8) -> bool {
    matches!(byte, b'(' | b')' | b'[' | b']' | b',' | b';')
}

#[inline]
fn normalize_word_into(word: &str, out: &mut String) {
    let bytes = word.as_bytes();
    let mut start = 0usize;
    while start < bytes.len() && bytes.get(start).is_some_and(|&b| is_word_punct(b)) {
        start = start.saturating_add(1);
    }
    let mut end = bytes.len();
    while end > start && bytes.get(end.saturating_sub(1)).is_some_and(|&b| is_word_punct(b)) {
        end = end.saturating_sub(1);
    }
    let trimmed = word.get(start..end).unwrap_or("");
    let replacement = if trimmed.len() > 4
        && trimmed.starts_with("0x")
        && trimmed.as_bytes().get(2..).is_some_and(|h| h.iter().all(u8::is_ascii_hexdigit))
    {
        Some("<HEX>")
    } else if is_duration(trimmed) {
        Some("<T>")
    } else if let Some(id) = trimmed.strip_prefix("ThreadId(")
        && id.trim_end_matches(')').bytes().all(|b| b.is_ascii_digit())
    {
        Some("ThreadId(<N>")
    } else {
        None
    };

    if let Some(repl) = replacement {
        if let Some(prefix) = word.get(..start) {
            out.push_str(prefix);
        }
        out.push_str(repl);
        if let Some(suffix) = word.get(end..) {
            out.push_str(suffix);
        }
    } else {
        out.push_str(word);
    }
}

#[inline]
fn is_duration(word: &str) -> bool {
    let bytes = word.as_bytes();
    let (Some(&first), Some(&last)) = (bytes.first(), bytes.last()) else {
        return false;
    };
    if !first.is_ascii_digit() || !matches!(last, b's' | b'm') {
        return false;
    }
    let (number, needs_dot) = if let Some(n) = word
        .strip_suffix("ms")
        .or_else(|| word.strip_suffix("µs"))
        .or_else(|| word.strip_suffix("us"))
        .or_else(|| word.strip_suffix("ns"))
    {
        (n, false)
    } else if let Some(n) = word.strip_suffix('s').or_else(|| word.strip_suffix('m')) {
        (n, true)
    } else {
        return false;
    };
    if number.is_empty() {
        return false;
    }
    let mut has_dot = false;
    for &b in number.as_bytes() {
        if b == b'.' {
            has_dot = true;
        } else if !b.is_ascii_digit() {
            return false;
        }
    }
    !needs_dot || has_dot
}

fn strip_ansi_cow(text: &str) -> std::borrow::Cow<'_, str> {
    let bytes = text.as_bytes();
    let Some(first) = bytes.iter().position(|&b| b == 0x1b || b == b'\r') else {
        return std::borrow::Cow::Borrowed(text);
    };
    let mut out = String::with_capacity(text.len());
    let mut pos = 0usize;
    let mut hit = first;
    loop {
        if let Some(chunk) = text.get(pos..hit) {
            out.push_str(chunk);
        }
        let b = bytes.get(hit).copied();
        let mut next = hit.saturating_add(1);
        if b == Some(0x1b) && bytes.get(next) == Some(&b'[') {
            next = next.saturating_add(1);
            if let Some(tail) = bytes.get(next..) {
                match tail.iter().position(u8::is_ascii_alphabetic) {
                    Some(end) => next = next.saturating_add(end).saturating_add(1),
                    None => next = bytes.len(),
                }
            }
        }
        pos = next;
        match bytes.get(pos..).and_then(|rest| rest.iter().position(|&c| c == 0x1b || c == b'\r')) {
            Some(rel) => hit = pos.saturating_add(rel),
            None => {
                if let Some(tail) = text.get(pos..) {
                    out.push_str(tail);
                }
                break;
            }
        }
    }
    std::borrow::Cow::Owned(out)
}

/// The failure lines of `output`, normalized: Rust panics and test failures, compiler errors,
/// assertion and exception lines. Falls back to the last non-empty line.
pub fn derive_signature(output: &str, root: Option<&str>) -> Vec<String> {
    const MARKS: &[&str] = &[
        "panicked at",
        "assertion",
        "error[E",
        "error:",
        "Error:",
        "FAILED",
        "FAIL ",
        "AssertionError",
        "Traceback",
        "Exception",
        "failures:",
        "---- ",
    ];
    let normalized = normalize(output, root);
    let mut lines: Vec<String> = Vec::new();
    for line in normalized.lines() {
        if line.starts_with("CAPSULE-") {
            continue;
        }
        if MARKS.iter().any(|m| line.contains(m)) && !lines.iter().any(|l| l == line) {
            // A panic line names the test thread; the message after it is the signature.
            let line = match line.find("panicked at ") {
                Some(at) => line.get(at..).unwrap_or(line),
                None => line,
            };
            lines.push(take_chars(line, 240));
            if lines.len() == SIGNATURE_LINES {
                break;
            }
        }
    }
    if lines.is_empty()
        && let Some(last) = normalized.lines().rev().find(|l| !l.starts_with("CAPSULE-"))
    {
        lines.push(take_chars(last, 240));
    }
    lines
}

#[inline]
fn take_chars(line: &str, max_chars: usize) -> String {
    match line.char_indices().nth(max_chars) {
        Some((end, _)) => line.get(..end).unwrap_or(line).to_owned(),
        None => line.to_owned(),
    }
}

#[inline]
fn contains_ascii_icase(haystack: &[u8], needle_upper: &[u8]) -> bool {
    haystack.windows(needle_upper.len()).any(|window| {
        window.iter().zip(needle_upper.iter()).all(|(&h, &n)| h.to_ascii_uppercase() == n)
    })
}

/// Environment variable names that look like they hold a credential.
pub fn secret_shaped_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.len() < 4 {
        return false;
    }
    const NEEDLES: &[&[u8]] = &[
        b"TOKEN",
        b"SECRET",
        b"PASSWORD",
        b"PASSWD",
        b"API_KEY",
        b"APIKEY",
        b"PRIVATE",
        b"CREDENTIAL",
        b"COOKIE",
        b"SESSION",
        b"AUTH",
        b"_KEY",
    ];
    NEEDLES.iter().any(|needle| contains_ascii_icase(bytes, needle))
}

/// The secret values to scrub and check for: every secret-shaped environment variable plus the
/// ones the person named with `--deny-env`.
pub fn secret_values<I: IntoIterator<Item = (String, String)>>(
    env: I,
    deny: &[String],
) -> Vec<String> {
    let mut values: Vec<String> = env
        .into_iter()
        .filter(|(name, value)| {
            value.len() >= 6 && (secret_shaped_name(name) || deny.iter().any(|d| d == name))
        })
        .map(|(_, value)| value)
        .collect();
    values.sort_unstable();
    values.dedup();
    // Longest first, so a secret that contains another is replaced whole.
    values.sort_by_key(|v| std::cmp::Reverse(v.len()));
    values
}

/// `https://user:token@github.com/o/r.git` and `git@github.com:o/r.git` become
/// `https://github.com/o/r.git`.
pub fn strip_url_credentials(url: &str) -> String {
    let url = url.trim();
    if let Some(rest) = url.strip_prefix("git@github.com:") {
        return format!("https://github.com/{rest}");
    }
    if let Some(rest) = url.strip_prefix("ssh://git@github.com/") {
        return format!("https://github.com/{rest}");
    }
    for scheme in ["https://", "http://"] {
        if let Some(rest) = url.strip_prefix(scheme) {
            let (host_part, path) = rest.split_once('/').unwrap_or((rest, ""));
            let host = host_part.rsplit_once('@').map(|(_, h)| h).unwrap_or(host_part);
            return format!("{scheme}{host}/{path}");
        }
    }
    url.to_owned()
}

/// Removes one file's section from a `git diff` patch.
pub fn drop_patch_file(patch: &str, path: &str) -> String {
    let mut out = String::with_capacity(patch.len());
    let mut skipping = false;
    let mut keep_start: Option<usize> = Some(0);
    let mut offset = 0usize;
    for line in patch.split_inclusive('\n') {
        if let Some(header) = line.strip_prefix("diff --git ") {
            let should_skip =
                header.trim_end().strip_suffix(path).is_some_and(|prefix| prefix.ends_with(" b/"));
            if should_skip && !skipping {
                if let Some(start) = keep_start.take()
                    && let Some(chunk) = patch.get(start..offset)
                {
                    out.push_str(chunk);
                }
                skipping = true;
            } else if !should_skip && skipping {
                keep_start = Some(offset);
                skipping = false;
            }
        }
        offset = offset.saturating_add(line.len());
    }
    if let Some(start) = keep_start
        && let Some(chunk) = patch.get(start..)
    {
        out.push_str(chunk);
    }
    out
}

/// The files a patch touches (its `diff --git a/X b/X` headers).
pub fn patch_files(patch: &str) -> Vec<String> {
    patch
        .lines()
        .filter_map(|l| l.strip_prefix("diff --git "))
        .filter_map(|h| h.rsplit_once(" b/").map(|(_, b)| b.to_owned()))
        .collect()
}

#[inline]
const fn hex_nibble(nibble: u8) -> u8 {
    let n = nibble & 0x0f;
    if n < 10 { b'0'.wrapping_add(n) } else { b'a'.wrapping_add(n.wrapping_sub(10)) }
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    hex(&Sha256::digest(bytes))
}

fn hex(bytes: &[u8]) -> String {
    let mut out = Vec::with_capacity(bytes.len().saturating_mul(2));
    for &b in bytes {
        out.push(hex_nibble(b >> 4));
        out.push(hex_nibble(b));
    }
    String::from_utf8(out).unwrap_or_default()
}

/// The last `max` bytes of `text`, cut at a character boundary.
pub fn tail_bytes(text: &str, max: usize) -> String {
    if text.len() <= max {
        return text.to_owned();
    }
    let mut start = text.len().saturating_sub(max);
    while !text.is_char_boundary(start) {
        start = start.saturating_add(1);
    }
    text.get(start..).unwrap_or_default().to_owned()
}

#[cfg(test)]
mod tests;

/// Now, as `2026-11-25T04:30:00Z` (no date crate for one timestamp).
pub fn now_rfc3339() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    rfc3339(secs)
}

#[inline]
fn two_digits(value: u64) -> [u8; 2] {
    let tens = u8::try_from((value / 10) % 10).unwrap_or(0);
    let ones = u8::try_from(value % 10).unwrap_or(0);
    [b'0'.wrapping_add(tens), b'0'.wrapping_add(ones)]
}

/// Unix seconds as RFC 3339 UTC (Howard Hinnant's civil-from-days).
pub fn rfc3339(secs: u64) -> String {
    // `secs / 86_400` is at most ~2.13e14 for `u64::MAX`, well within `i64::MAX` (~9.22e18).
    let days = i64::try_from(secs / 86_400).unwrap_or(0);
    let rem = secs % 86_400;
    let z = days.wrapping_add(719_468);
    let era = z.div_euclid(146_097);
    let doe = z.wrapping_sub(era.wrapping_mul(146_097));
    let yoe =
        doe.wrapping_sub(doe / 1460).wrapping_add(doe / 36_524).wrapping_sub(doe / 146_096) / 365;
    let doy = doe.wrapping_sub(yoe.wrapping_mul(365).wrapping_add(yoe / 4).wrapping_sub(yoe / 100));
    let mp = doy.wrapping_mul(5).wrapping_add(2) / 153;
    let day = doy.wrapping_sub(mp.wrapping_mul(153).wrapping_add(2) / 5).wrapping_add(1);
    let month = if mp < 10 { mp.wrapping_add(3) } else { mp.wrapping_sub(9) };
    let year = yoe.wrapping_add(era.wrapping_mul(400)).wrapping_add(i64::from(month <= 2));

    let hour = rem / 3600;
    let minute = (rem % 3600) / 60;
    let second = rem % 60;

    if (0..=9999).contains(&year) {
        let y = u64::try_from(year).unwrap_or(0);
        let m = u64::try_from(month).unwrap_or(0);
        let d = u64::try_from(day).unwrap_or(0);
        let [y0, y1] = two_digits(y / 100);
        let [y2, y3] = two_digits(y % 100);
        let [m0, m1] = two_digits(m);
        let [d0, d1] = two_digits(d);
        let [h0, h1] = two_digits(hour);
        let [mi0, mi1] = two_digits(minute);
        let [s0, s1] = two_digits(second);
        let buf = [
            y0, y1, y2, y3, b'-', m0, m1, b'-', d0, d1, b'T', h0, h1, b':', mi0, mi1, b':', s0, s1,
            b'Z',
        ];
        return std::str::from_utf8(&buf).unwrap_or_default().to_owned();
    }
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}
