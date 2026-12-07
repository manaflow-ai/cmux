//! Readers ignore what they don't know; requests are strict.
//!
//! In 30 days five version-skew breaks came from a reader that refused a newer peer's unknown
//! field or event (cmuxterm-hq `docs/findings/2026-11-29-version-skew-30d.md`). This ratchet lists
//! every type a wire file deserializes from a peer that a newer peer can break:
//!
//! - **strict**: a `#[serde(deny_unknown_fields)]` type whose name is not a request
//!   (`…Request`, `…Params`, `…Args`, `…Command`, `…Input`, `…Options`, `…Config` stay strict).
//! - **closed**: an event, kind, response, reply, update, frame or message enum with no
//!   `#[serde(other)]` catch-all (and not `untagged`, `try_from` or `from`).
//!
//! Each file is held at its count. A file over its count, or a file not listed, fails: give the
//! new reader a `#[serde(other)] Unknown` the caller skips, or drop `deny_unknown_fields`. A file
//! under its count also fails, so the list only shrinks. A type meant to stay strict
//! (authentication, flow control, signed tokens) is listed with that reason.
//!
//! A wire file is one whose path names `protocol`, `wire`, `proto.rs`, `rpc.rs`, `events.rs` or
//! `frame`. Same walk as `exact_version_gates.rs`.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

/// Every wire file that still has strict or closed peer readers: path from the repo root, how
/// many, and why (or what each becomes).
const STRICT_READERS: &[(&str, usize, &str)] = &[
    (
        "cmux-tui/crates/cmux-tui-machine-agent-protocol/src/lib.rs",
        16,
        "intended strict: a newer field must not weaken authentication, generation migration or flow control (module doc)",
    ),
    (
        "cmux-tui/crates/cmux-remote-browser/src/proto.rs",
        6,
        "MenuKind, DialogKind, PermissionKind, SurfaceKind, PointerKind, InputEvent: each becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/cmux-remote-protocol/src/rpc.rs",
        5,
        "WorkspaceResponse, FileKind, StructuredDiffLineKind, ProcessIoKind, ProcessEvent: each becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/cmux-pane-protocol/src/git/mod.rs",
        4,
        "GitFileStatus, GitStatus, GitDiffFile, GitDiff: drop deny_unknown_fields",
    ),
    (
        "cmux-tui/crates/chatmux-relay/src/relay_wire.rs",
        3,
        "TagFsWatchEvent, FsTreeEntryKind, FsWatchChangeKind: each becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/cmux-tui-machine-protocol/src/lib.rs",
        3,
        "ScopeKind, ActionFieldKind: become `#[serde(other)] Unknown`; TransportHandshake: drop deny_unknown_fields",
    ),
    (
        "cmux-tui/crates/acpmux/src/protocol/composer_status.rs",
        2,
        "StatusKind, FactKind: become `#[serde(other)] Unknown` once renderers skip it",
    ),
    (
        "cmux-tui/crates/cmux-pane-protocol/src/token.rs",
        2,
        "intended strict: signed token Header and Claims",
    ),
    (
        "cmux-tui/crates/cmux-terminal-host-protocol/src/terminal_host_protocol.rs",
        2,
        "TerminalExitOutcome, TerminalExit: drop deny_unknown_fields",
    ),
    ("cmux-tui/crates/acpmux/src/wireguard.rs", 1, "StaticPeer: drop deny_unknown_fields"),
    (
        "cmux-tui/crates/acpmux/src/placement/sub_fork_wire.rs",
        1,
        "Frame: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/acpmux/src/protocol/auth.rs",
        1,
        "SessionAuthLoginKind: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/acpmux/src/protocol/here.rs",
        1,
        "HereKind: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/acpmux/src/protocol/session.rs",
        1,
        "RetryKind: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/cmux-auto-session/src/wire/owner.rs",
        1,
        "AssignmentKind: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/cmux-home-rules/src/mapping/wire.rs",
        1,
        "ReactionKind: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/cmux-layout-reducer/src/geometry/wire.rs",
        1,
        "RectKind: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/cmux-pane-protocol/src/example.rs",
        1,
        "HelloResult: drop deny_unknown_fields",
    ),
    (
        "cmux-tui/crates/cmux-pane-protocol/src/router/ops.rs",
        1,
        "EndpointKind: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-tui/crates/cmux-tui-core/src/protocol_key.rs",
        1,
        "ProtocolModifiers: drop deny_unknown_fields",
    ),
    (
        "cmux-tui/crates/cmux-vmd/src/proto.rs",
        1,
        "GuestResponse: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-next-ios/rust/crates/cmux-mobile-link/src/dial/wireguard_multipath.rs",
        1,
        "InterfaceKind: becomes `#[serde(other)] Unknown`",
    ),
    (
        "cmux-next-ios/rust/crates/cmux-mobile-link/src/dial/wireguard_roam.rs",
        1,
        "RoamMessage: becomes `#[serde(other)] Unknown`",
    ),
];

const ROOTS: &[&str] = &["cmux-tui/crates", "cmux-next-ios/rust/crates"];

const REQUEST_SUFFIXES: &[&str] =
    &["Request", "Params", "Args", "Command", "Input", "Options", "Config"];

const READER_SUFFIXES: &[&str] = &[
    "Event",
    "EventKind",
    "Kind",
    "Notification",
    "Response",
    "Reply",
    "Update",
    "Frame",
    "Message",
];

fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("cmux-tui/crates/cmux-api-compat sits three levels under the repo root")
        .to_path_buf()
}

fn is_test_path(rel: &str) -> bool {
    rel.ends_with("_tests.rs")
        || rel.ends_with("/tests.rs")
        || rel.contains("/tests/")
        || rel.contains("/benches/")
}

fn is_wire_path(rel: &str) -> bool {
    rel.contains("protocol")
        || rel.contains("wire")
        || rel.contains("/proto.rs")
        || rel.contains("/rpc.rs")
        || rel.contains("/events.rs")
        || rel.contains("/frame")
}

fn rust_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name();
        if path.is_dir() {
            if name != "target" && name != "node_modules" {
                rust_files(&path, out);
            }
        } else if path.extension().is_some_and(|ext| ext == "rs") {
            out.push(path);
        }
    }
}

/// `struct Name` or `enum Name` at the start of a line (after `pub`, `pub(crate)` …).
fn item(line: &str) -> Option<(&'static str, &str)> {
    let mut rest = line.trim_start();
    if let Some(after) = rest.strip_prefix("pub") {
        let after = if let Some(scoped) = after.strip_prefix('(') {
            &scoped[scoped.find(')')? + 1..]
        } else {
            after
        };
        if !after.starts_with(char::is_whitespace) {
            return None;
        }
        rest = after.trim_start();
    }
    let (kind, after) = if let Some(after) = rest.strip_prefix("struct") {
        ("struct", after)
    } else if let Some(after) = rest.strip_prefix("enum") {
        ("enum", after)
    } else {
        return None;
    };
    if !after.starts_with(char::is_whitespace) {
        return None;
    }
    let after = after.trim_start();
    let end = after.find(|c: char| !(c.is_ascii_alphanumeric() || c == '_')).unwrap_or(after.len());
    (end > 0).then(|| (kind, &after[..end]))
}

/// The attributes and doc comments right above line `at`, multi-line attributes included.
fn attributes(lines: &[&str], at: usize) -> String {
    let mut attrs: Vec<&str> = Vec::new();
    let mut j = at;
    while j > 0 {
        let line = lines[j - 1].trim();
        let attr_or_doc = line.starts_with("#[") || line.starts_with("//");
        let continuation =
            !attrs.is_empty() && !line.ends_with(';') && !line.ends_with('}') && !line.is_empty();
        if !(attr_or_doc || continuation) {
            break;
        }
        attrs.push(lines[j - 1]);
        j -= 1;
        if attrs.len() > 40 {
            break;
        }
    }
    attrs.join("\n")
}

/// `#[serde(` … `deny_unknown_fields` within one attribute.
fn denies_unknown_fields(attrs: &str) -> bool {
    attrs.match_indices("#[serde(").any(|(start, _)| {
        let rest = &attrs[start..];
        let end = rest.find(']').unwrap_or(rest.len());
        rest[..end].contains("deny_unknown_fields")
    })
}

/// The enum's body from line `at` to its closing brace.
fn body(lines: &[&str], at: usize) -> String {
    let mut depth: i64 = 0;
    let mut started = false;
    let mut out = Vec::new();
    for line in lines.iter().skip(at).take(2000) {
        out.push(*line);
        depth += line.matches('{').count() as i64 - line.matches('}').count() as i64;
        if line.contains('{') {
            started = true;
        }
        if started && depth <= 0 {
            break;
        }
    }
    out.join("\n")
}

/// The strict and closed peer readers in one file's source.
fn readers(source: &str) -> Vec<String> {
    let lines: Vec<&str> = source.split('\n').collect();
    let mut found = Vec::new();
    for (i, line) in lines.iter().enumerate() {
        let Some((kind, name)) = item(line) else { continue };
        let attrs = attributes(&lines, i);
        if !attrs.contains("Deserialize") {
            continue;
        }
        if denies_unknown_fields(&attrs) {
            if !REQUEST_SUFFIXES.iter().any(|s| name.ends_with(s)) {
                found.push(format!("strict {name}"));
            }
            continue;
        }
        if kind != "enum" || !READER_SUFFIXES.iter().any(|s| name.ends_with(s)) {
            continue;
        }
        let body = body(&lines, i);
        if body.contains("serde(other)")
            || body.contains("untagged")
            || attrs.contains("untagged")
            || attrs.contains("try_from")
            || attrs.contains("from =")
        {
            continue;
        }
        found.push(format!("closed {name}"));
    }
    found
}

fn current_readers() -> BTreeMap<String, Vec<String>> {
    let root = repo_root();
    let mut readers_by_file = BTreeMap::new();
    for scan_root in ROOTS {
        let dir = root.join(scan_root);
        assert!(dir.is_dir(), "{scan_root} is missing: the lint would pass by reading nothing");
        let mut files = Vec::new();
        rust_files(&dir, &mut files);
        for path in files {
            let rel = path.strip_prefix(&root).unwrap().to_string_lossy().replace('\\', "/");
            if is_test_path(&rel) || !is_wire_path(&rel) {
                continue;
            }
            let Ok(source) = fs::read_to_string(&path) else { continue };
            let found = readers(&source);
            if !found.is_empty() {
                readers_by_file.insert(rel, found);
            }
        }
    }
    readers_by_file
}

#[test]
fn peer_readers_only_shrink() {
    let current = current_readers();
    let allowed: BTreeMap<&str, usize> =
        STRICT_READERS.iter().map(|(file, count, _)| (*file, *count)).collect();
    let mut problems = Vec::new();
    for (file, found) in &current {
        match allowed.get(file.as_str()) {
            None => problems.push(format!(
                "{file}: new strict or closed peer reader(s) {found:?}. Readers ignore what they \
                 don't know: give the enum a `#[serde(other)] Unknown` its caller skips, or drop \
                 `deny_unknown_fields` (requests stay strict)."
            )),
            Some(&count) if found.len() > count => problems.push(format!(
                "{file}: {} strict or closed peer readers, {count} allowed: {found:?}. Give the \
                 new one a `#[serde(other)] Unknown` its caller skips.",
                found.len()
            )),
            Some(&count) if found.len() < count => problems.push(format!(
                "{file}: {} strict or closed peer readers now, {count} listed: lower its count in \
                 STRICT_READERS (the list only shrinks).",
                found.len()
            )),
            Some(_) => {}
        }
    }
    for (file, _, _) in STRICT_READERS {
        if !current.contains_key(*file) {
            problems.push(format!(
                "{file}: no strict or closed peer readers left: remove it from STRICT_READERS."
            ));
        }
    }
    assert!(problems.is_empty(), "tolerant readers ratchet:\n{}", problems.join("\n"));
}

#[test]
fn the_scan_sees_each_shape() {
    let strict = "#[derive(Deserialize)]\n#[serde(rename_all = \"camelCase\", deny_unknown_fields)]\npub struct Hello {\n    a: u8,\n}\n";
    assert_eq!(readers(strict), vec!["strict Hello"]);
    let request =
        "#[derive(Deserialize)]\n#[serde(deny_unknown_fields)]\npub struct HelloRequest {}\n";
    assert!(readers(request).is_empty());
    let schema_only = "#[derive(Deserialize, JsonSchema)]\n#[schemars(deny_unknown_fields)]\npub struct Hello {}\n";
    assert!(readers(schema_only).is_empty());
    let closed = "#[derive(Deserialize)]\n#[serde(tag = \"kind\")]\npub enum Event {\n    A,\n    B { x: u8 },\n}\n";
    assert_eq!(readers(closed), vec!["closed Event"]);
    let open = "#[derive(Deserialize)]\n#[serde(tag = \"kind\")]\npub enum Event {\n    A,\n    #[serde(other)]\n    Unknown,\n}\n";
    assert!(readers(open).is_empty());
    let unread = "#[derive(Serialize)]\npub enum Event {\n    A,\n}\n";
    assert!(readers(unread).is_empty());
    assert_eq!(item("pub(crate) enum FooKind {"), Some(("enum", "FooKind")));
    assert_eq!(item("    struct Bar;"), Some(("struct", "Bar")));
    assert_eq!(item("pub structure"), None);
}
