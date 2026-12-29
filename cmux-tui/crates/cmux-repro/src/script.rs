//! The replay: one bash script that a fresh machine runs with nothing but git and the capsule's
//! prerequisites. It makes a new checkout of the base commit, applies the capsule's diff (and the
//! candidate fix, for the green run), checks the prerequisites and the fingerprint, runs the setup
//! and then the command under its timeout, and prints marker lines [`crate::judge`] reads.
//!
//! The patches are not in the script: they sit next to it as `diff.patch` and `candidate.patch`, so
//! the script stays readable and nothing the capsule captured is ever interpreted as shell. Every
//! value from the capsule goes into the script single-quoted ([`quote`]).

use crate::{Capsule, DRIFT_MARKER, EXIT_MARKER, PREREQ_EXIT, PREREQ_MARKER, ROOT_MARKER};
use std::fmt::Write as _;

/// The patch files the script reads from its own directory.
pub const DIFF_FILE: &str = "diff.patch";
pub const CANDIDATE_FILE: &str = "candidate.patch";

/// Append `value` as a single-quoted shell word directly into `out`.
fn push_quoted(out: &mut String, value: &str) {
    out.push('\'');
    push_quoted_inner(out, value);
    out.push('\'');
}

/// Append `parts` concatenated as a single-quoted shell word directly into `out`.
fn push_quoted_parts(out: &mut String, parts: &[&str]) {
    out.push('\'');
    for part in parts {
        push_quoted_inner(out, part);
    }
    out.push('\'');
}

#[inline]
fn push_quoted_inner(out: &mut String, value: &str) {
    if !value.as_bytes().contains(&b'\'') {
        out.push_str(value);
        return;
    }
    let mut rest = value;
    while let Some(idx) = rest.find('\'') {
        if let Some(before) = rest.get(..idx) {
            out.push_str(before);
        }
        out.push_str(r#"'\''"#);
        rest = rest.get(idx.saturating_add(1)..).unwrap_or("");
    }
    out.push_str(rest);
}

fn push_missing(out: &mut String, what: &[&str]) {
    out.push_str("{ echo '");
    push_quoted_inner(out, PREREQ_MARKER);
    for part in what {
        push_quoted_inner(out, part);
    }
    out.push_str("'; echo '");
    out.push_str(EXIT_MARKER);
    let _ = write!(out, "{PREREQ_EXIT}'; exit {PREREQ_EXIT}; }}");
}

/// A shell word that is exactly `value`.
pub fn quote(value: &str) -> String {
    let mut out = String::with_capacity(value.len().saturating_add(2));
    push_quoted(&mut out, value);
    out
}

/// The runner script. `with_candidate` makes it apply `candidate.patch` after the capsule's diff.
pub fn runner(capsule: &Capsule, with_candidate: bool) -> String {
    let mut s = String::with_capacity(2048);
    s.push_str("#!/usr/bin/env bash\n# cmux repro capsule ");
    s.push_str(&capsule.id);
    s.push_str(" (");
    if capsule.title.as_bytes().contains(&b'\n') {
        for (i, part) in capsule.title.split('\n').enumerate() {
            if i > 0 {
                s.push(' ');
            }
            s.push_str(part);
        }
    } else {
        s.push_str(&capsule.title);
    }
    s.push_str(")\nset -u\nhere=\"$(cd \"$(dirname \"$0\")\" && pwd)\"\nexport GIT_TERMINAL_PROMPT=0\ncommand -v git >/dev/null 2>&1 || ");
    push_missing(&mut s, &["git"]);
    s.push_str("\nabsent=0\n");

    for p in &capsule.prerequisites {
        s.push_str("bash -c ");
        push_quoted(&mut s, &p.check);
        s.push_str(" >/dev/null 2>&1 || { echo ");
        push_quoted_parts(&mut s, &[PREREQ_MARKER, &p.name]);
        s.push_str("; absent=1; }\n");
    }

    let _ = writeln!(
        s,
        "[ \"$absent\" = 0 ] || {{ echo '{EXIT_MARKER}{PREREQ_EXIT}'; exit {PREREQ_EXIT}; }}"
    );
    s.push_str("work=\"$(mktemp -d \"${TMPDIR:-/tmp}/capsule-work.XXXXXX\")/repo\"\nmkdir -p \"$work\" && cd \"$work\" || ");
    push_missing(&mut s, &["a writable temp directory"]);
    s.push_str("\necho \"");
    s.push_str(ROOT_MARKER);
    s.push_str("$work\"\ngit init -q . && git remote add origin ");
    push_quoted(&mut s, &capsule.repo.url);
    s.push_str("\ngit fetch -q --depth 1 origin ");
    push_quoted(&mut s, &capsule.repo.base_sha);
    s.push_str(" || ");
    push_missing(&mut s, &["base commit ", &capsule.repo.base_sha, " from ", &capsule.repo.url]);
    s.push_str("\ngit -c advice.detachedHead=false checkout -q FETCH_HEAD || ");
    push_missing(&mut s, &["checkout of the base commit"]);
    s.push_str("\nif [ -s \"$here/");
    s.push_str(DIFF_FILE);
    s.push_str("\" ]; then git apply --whitespace=nowarn \"$here/");
    s.push_str(DIFF_FILE);
    s.push_str("\" || ");
    push_missing(&mut s, &["the capsule's diff applies to the base commit"]);
    s.push_str("; fi\n");

    if with_candidate {
        s.push_str("git apply --whitespace=nowarn \"$here/");
        s.push_str(CANDIDATE_FILE);
        s.push_str("\" || ");
        push_missing(&mut s, &["the candidate patch applies on top of the capsule's diff"]);
        s.push('\n');
    }

    for (path, sha) in &capsule.fingerprint.files {
        s.push_str("[ \"$(sha256sum ");
        push_quoted(&mut s, path);
        s.push_str(" 2>/dev/null | cut -d' ' -f1)\" = ");
        push_quoted(&mut s, sha);
        s.push_str(" ] || echo ");
        push_quoted_parts(&mut s, &[DRIFT_MARKER, path]);
        s.push('\n');
    }

    for (tool, version) in &capsule.fingerprint.tools {
        s.push_str("v=\"$(");
        push_quoted(&mut s, tool);
        s.push_str(" --version 2>&1 | head -n1)\"; [ \"$v\" = ");
        push_quoted(&mut s, version);
        s.push_str(" ] || echo \"");
        s.push_str(DRIFT_MARKER);
        s.push_str(tool);
        s.push_str(": \"");
        push_quoted(&mut s, version);
        s.push_str("\" here: $v\"\n");
    }

    let cwd = if capsule.command.cwd.is_empty() { "." } else { capsule.command.cwd.as_str() };
    s.push_str("cd ");
    push_quoted(&mut s, cwd);
    s.push_str(" || ");
    push_missing(&mut s, &["directory ", cwd]);
    s.push('\n');

    for (name, value) in &capsule.command.env {
        if is_env_name(name) {
            s.push_str("export ");
            s.push_str(name);
            s.push('=');
            push_quoted(&mut s, value);
            s.push('\n');
        }
    }

    if !capsule.setup.is_empty() {
        s.push_str("bash -c ");
        push_quoted(&mut s, &capsule.setup);
        s.push_str(" 2>&1 || ");
        push_missing(&mut s, &["setup succeeds"]);
        s.push('\n');
    }

    let _ = write!(s, "timeout --kill-after=10 {} bash -c ", capsule.command.timeout_s.max(1));
    push_quoted(&mut s, &capsule.command.shell);
    s.push_str(" 2>&1\ncode=$?\necho \"");
    s.push_str(EXIT_MARKER);
    s.push_str("$code\"\nexit \"$code\"\n");
    s
}

fn is_env_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    matches!(bytes.first(), Some(&first) if first.is_ascii_alphabetic() || first == b'_')
        && bytes.iter().all(|&b| b.is_ascii_alphanumeric() || b == b'_')
}
