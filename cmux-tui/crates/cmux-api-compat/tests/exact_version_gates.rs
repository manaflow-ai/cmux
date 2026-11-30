//! No new exact protocol-version gates.
//!
//! A peer whose protocol number differs from ours by one is refused outright
//! when a link compares it with `==` or `!=`. That is how a phone from last
//! week stops reaching tonight's Mac, and how a relay deploy ends every older
//! app's sessions while CI stays green. The rule (hq RFD draft
//! `compat-rules-capabilities`, rules 2 and 7): links carry a range, features
//! gate on capabilities, and a refusal happens only outside the supported
//! window, typed.
//!
//! This lint reads the Rust sources of `cmux-tui/crates` and
//! `cmux-next-ios/rust/crates` and counts, per file, comparisons with `==` or
//! `!=` against a constant whose name ends in `PROTOCOL_VERSION`. Today's
//! gates are listed in [`GATES`] with what each becomes. The list is a
//! ratchet: a file over its count, or a file not listed, fails; a file under
//! its count fails too, so the list shrinks as the gates turn into ranges.
//! Test files (`*_tests.rs`, `tests.rs`, `tests/`, `benches/`) are skipped.

use std::fs;
use std::path::{Path, PathBuf};

/// Each file with exact protocol-version comparisons today, relative to the
/// repo root, its count, and what the RFD says it becomes.
const GATES: &[(&str, usize, &str)] = &[
    (
        "cmux-tui/crates/cmux-daemon-conn-core/src/handshake.rs",
        3,
        "daemon socket: drop the equality, keep a minimum; the capability check that follows already decides features",
    ),
    (
        "cmux-tui/crates/cmux-relay/src/relay.rs",
        1,
        "CMXR relay: forward any version in the supported range, so a relay deploy cannot end older apps' sessions",
    ),
    (
        "cmux-tui/crates/cmux-remote-protocol/src/frame.rs",
        1,
        "CMXR frame header: decode accepts min..=max",
    ),
    (
        "cmux-tui/crates/cmux-remote/src/crypto.rs",
        1,
        "CMXR prelude: carries proto {min,max} and caps; pick the highest common version",
    ),
    (
        "cmux-tui/crates/cmux-remote/src/services.rs",
        1,
        "terminal-host selection over CMXR: accept the range",
    ),
    (
        "cmux-tui/crates/cmux-remote/src/ssh_bootstrap.rs",
        1,
        "SSH bootstrap probe: accept the remote's range, typed version.incompatible outside it",
    ),
    (
        "cmux-tui/crates/cmux-tui-core/src/provider_management.rs",
        2,
        "provider management: range plus capabilities before its first bump",
    ),
    (
        "cmux-tui/crates/cmux-tui-core/src/terminal_host_runtime/shared/attachment/connect.rs",
        1,
        "terminal metadata: gate on FLAG_TERMINAL_METADATA, not on == PROTOCOL_VERSION",
    ),
    (
        "cmux-tui/crates/cmux-tui-core/src/terminal_host_runtime/shared/clipboard_read.rs",
        1,
        "clipboard read: gate on a hello flag or capability",
    ),
    (
        "cmux-tui/crates/cmux-tui-core/src/terminal_host_runtime/shared/host_serve.rs",
        2,
        "terminal host serve: accept the range; metadata on its flag",
    ),
    (
        "cmux-tui/crates/cmux-tui-core/src/terminal_host_runtime/shared/host_state.rs",
        1,
        "terminal host state: accept the range",
    ),
    (
        "cmux-tui/crates/cmux-tui-core/src/terminal_host_runtime/unix/pty_custody.rs",
        5,
        "PTY custody: accept the range the snapshot codec already takes (LEGACY..=current)",
    ),
    (
        "cmux-tui/crates/cmux-tui-machine-agent-protocol/src/lib.rs",
        1,
        "machine-agent protocol: range plus capabilities before its first bump",
    ),
    (
        "cmux-tui/crates/cmux-tui-machine-protocol/src/lib.rs",
        1,
        "machine-provider protocol: range plus capabilities before its first bump",
    ),
    (
        "cmux-tui/crates/cmux-tui/src/session/remote.rs",
        1,
        "remote session: accept the daemon's range; skew_refusal only outside it",
    ),
];

const ROOTS: &[&str] = &["cmux-tui/crates", "cmux-next-ios/rust/crates"];

fn repo_root() -> PathBuf {
    // cmux-tui/crates/cmux-api-compat -> repo root
    Path::new(env!("CARGO_MANIFEST_DIR")).ancestors().nth(3).expect("repo root").to_path_buf()
}

fn is_ident(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}

/// Exact comparisons against a `*PROTOCOL_VERSION` constant on one line.
fn gates_in_line(line: &str) -> usize {
    let code = match line.find("//") {
        Some(i) => &line[..i],
        None => line,
    };
    let needle = "PROTOCOL_VERSION";
    let mut count = 0;
    let mut from = 0;
    while let Some(off) = code[from..].find(needle) {
        let at = from + off;
        let end = at + needle.len();
        from = end;
        if code[end..].chars().next().is_some_and(is_ident) {
            continue;
        }
        // Walk back over the rest of the name and any path (`a::B_PROTOCOL_VERSION`).
        let start = code[..at]
            .char_indices()
            .rev()
            .take_while(|&(_, c)| is_ident(c) || c == ':')
            .last()
            .map_or(at, |(i, _)| i);
        let after = code[end..].trim_start();
        let before = code[..start].trim_end().trim_end_matches(['&', '*']).trim_end();
        let compared = |s: &str| s.starts_with("==") || s.starts_with("!=");
        if compared(after) || before.ends_with("==") || before.ends_with("!=") {
            count += 1;
        }
    }
    count
}

fn gates_in_source(source: &str) -> usize {
    source.lines().map(gates_in_line).sum()
}

fn is_test_path(rel: &str) -> bool {
    rel.ends_with("_tests.rs")
        || rel.ends_with("/tests.rs")
        || rel.contains("/tests/")
        || rel.contains("/benches/")
}

fn rust_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name();
        if name == "target" || name == "node_modules" {
            continue;
        }
        if path.is_dir() {
            rust_files(&path, out);
        } else if path.extension().is_some_and(|e| e == "rs") {
            out.push(path);
        }
    }
}

fn current_gates() -> Vec<(String, usize)> {
    let root = repo_root();
    let mut found = Vec::new();
    for r in ROOTS {
        let dir = root.join(r);
        assert!(
            dir.is_dir(),
            "lint root {} is missing: the lint would pass by reading nothing",
            dir.display()
        );
        let mut files = Vec::new();
        rust_files(&dir, &mut files);
        for file in files {
            let rel = file.strip_prefix(&root).unwrap().to_string_lossy().replace('\\', "/");
            if is_test_path(&rel) {
                continue;
            }
            let Ok(source) = fs::read_to_string(&file) else { continue };
            let n = gates_in_source(&source);
            if n > 0 {
                found.push((rel, n));
            }
        }
    }
    found.sort();
    found
}

#[test]
fn no_new_exact_protocol_version_gates() {
    let found = current_gates();
    let mut problems = Vec::new();
    for (file, n) in &found {
        match GATES.iter().find(|(f, _, _)| f == file) {
            None => problems.push(format!(
                "{file}: {n} new exact protocol-version comparison(s). Gate the feature on a capability and accept a \
                 version range instead (hq RFD draft compat-rules-capabilities, rules 2 and 7)"
            )),
            Some((_, listed, _)) if n > listed => problems.push(format!(
                "{file}: {n} exact protocol-version comparisons, {listed} listed. The new one should be a capability \
                 or range check (hq RFD draft compat-rules-capabilities)"
            )),
            Some((_, listed, _)) if n < listed => problems.push(format!(
                "{file}: {n} exact protocol-version comparisons, {listed} listed. Lower its count in GATES: the \
                 ratchet only shrinks"
            )),
            Some(_) => {}
        }
    }
    for (file, listed, _) in GATES {
        if !found.iter().any(|(f, _)| f == file) {
            problems.push(format!(
                "{file}: listed with {listed} but has none now. Remove it from GATES"
            ));
        }
    }
    assert!(problems.is_empty(), "exact protocol-version gates:\n{}", problems.join("\n"));
}

#[test]
fn every_listed_gate_says_what_it_becomes() {
    for (file, _, becomes) in GATES {
        assert!(becomes.len() > 20, "{file}: say what it becomes");
    }
}

#[test]
fn the_matcher_finds_planted_gates_and_skips_the_rest() {
    let refused = [
        "    if prelude.protocol != REMOTE_PROTOCOL_VERSION {",
        "    if protocol == REMOTE_PROTOCOL_VERSION {",
        "        || reply.version != PROTOCOL_VERSION",
        "    if PROTOCOL_VERSION == peer {",
        "    if v != *PROTOCOL_VERSION {",
        "    if v != &PROTOCOL_VERSION {",
        "    if v != cmux_remote_protocol::REMOTE_PROTOCOL_VERSION {",
        "        protocol_version == PROTOCOL_VERSION && record.supports_terminal_metadata;",
    ];
    for line in refused {
        assert_eq!(gates_in_line(line), 1, "missed: {line}");
    }
    let allowed = [
        "pub const PROTOCOL_VERSION: u16 = 4;",
        "        protocol: REMOTE_PROTOCOL_VERSION,",
        "    if !(LEGACY_PROTOCOL_VERSION..=PROTOCOL_VERSION).contains(&v) {",
        "    // if v != PROTOCOL_VERSION we used to refuse",
        "    if v == PROTOCOL_VERSION_RANGE.start() {",
        "    if supports(&caps, \"size-lease-v2\") {",
    ];
    for line in allowed {
        assert_eq!(gates_in_line(line), 0, "false hit: {line}");
    }
    assert_eq!(gates_in_line("a == PROTOCOL_VERSION || b != PROTOCOL_VERSION"), 2);
}
