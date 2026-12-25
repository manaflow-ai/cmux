//! Differential tests: the fast parsers in `parse.rs` (#84266: SWAR NUL/newline/tab search,
//! zero-alloc NUL tokens, single-pass patch + fingerprint sections) against the parsers they
//! replaced (`parse_reference.rs`), on generated git output and on hostile bytes. Cases:
//! `PROPTEST_CASES` (256 by default; the scheduled fleet job sets 100000).
//!
//! Every crash the fuzz targets find is committed to `tests/fuzz_regressions/<target>/` and
//! replayed here.

use proptest::prelude::*;

use super::parse_reference::{assert_diff_sections_same, assert_nul_records_same, assert_same};

// MARK: Generators

/// Path bytes as git can see them: ASCII, spaces, tabs, newlines, quotes, backslashes,
/// UTF-8 and non-UTF-8 bytes, never NUL (git paths cannot hold one).
fn path_bytes() -> impl Strategy<Value = Vec<u8>> {
    let piece = prop_oneof![
        8 => proptest::sample::select(&b"abcxyz019._-"[..]).prop_map(|b| vec![b]),
        2 => Just(b"/".to_vec()),
        1 => Just(b" ".to_vec()),
        1 => Just(b"\t".to_vec()),
        1 => Just(b"\n".to_vec()),
        1 => Just(b"\r".to_vec()),
        1 => Just(b"\"".to_vec()),
        1 => Just(b"\\".to_vec()),
        1 => Just(b"\x0b".to_vec()),
        1 => Just("é".as_bytes().to_vec()),
        1 => Just("日本".as_bytes().to_vec()),
        1 => Just(b"\xff".to_vec()),
        1 => Just(b"\xe2\x80".to_vec()),
        1 => (1u8..=255).prop_map(|b| vec![b]),
    ];
    proptest::collection::vec(piece, 1..12).prop_map(|v| v.concat())
}

/// git's C-style quoting (`core.quotePath`): a name with a control byte, `"`, `\` or a byte
/// over 0x7f is quoted and escaped.
fn git_quote(prefix: &[u8], path: &[u8]) -> Vec<u8> {
    let mut name = prefix.to_vec();
    name.extend_from_slice(path);
    let needs = name.iter().any(|&b| !(0x20..0x7f).contains(&b) || b == b'"' || b == b'\\');
    if !needs {
        return name;
    }
    let mut out = vec![b'"'];
    for &b in &name {
        match b {
            b'\n' => out.extend_from_slice(b"\\n"),
            b'\t' => out.extend_from_slice(b"\\t"),
            b'\r' => out.extend_from_slice(b"\\r"),
            0x07 => out.extend_from_slice(b"\\a"),
            0x08 => out.extend_from_slice(b"\\b"),
            0x0c => out.extend_from_slice(b"\\f"),
            0x0b => out.extend_from_slice(b"\\v"),
            b'"' => out.extend_from_slice(b"\\\""),
            b'\\' => out.extend_from_slice(b"\\\\"),
            b if !(0x20..0x7f).contains(&b) => {
                out.extend_from_slice(format!("\\{b:03o}").as_bytes());
            }
            b => out.push(b),
        }
    }
    out.push(b'"');
    out
}

/// A `---`/`+++` header name: quoted when needed, else ending in a tab when it has a space.
fn header_name(prefix: &[u8], path: &[u8]) -> Vec<u8> {
    let mut name = git_quote(prefix, path);
    if name.first() != Some(&b'"') && name.contains(&b' ') {
        name.push(b'\t');
    }
    name
}

fn status_code() -> impl Strategy<Value = Vec<u8>> {
    prop_oneof![
        4 => proptest::sample::select(vec![&b"M"[..], b"A", b"D", b"T", b"U", b"X"])
            .prop_map(<[u8]>::to_vec),
        2 => (0u16..=100).prop_map(|s| format!("R{s:03}").into_bytes()),
        2 => (0u16..=100).prop_map(|s| format!("C{s:03}").into_bytes()),
        1 => Just(b"R".to_vec()),
        1 => Just(Vec::new()),
    ]
}

/// `git diff --name-status -z`, sometimes cut short or missing its trailing NUL.
fn name_status_output() -> impl Strategy<Value = Vec<u8>> {
    let record = (status_code(), path_bytes(), path_bytes());
    (proptest::collection::vec(record, 0..8), any::<bool>(), any::<u8>()).prop_map(
        |(records, trailing_nul, cut)| {
            let mut out = Vec::new();
            for (code, a, b) in records {
                let paired = matches!(code.first(), Some(b'R' | b'C'));
                out.extend_from_slice(&code);
                out.push(0);
                out.extend_from_slice(&a);
                out.push(0);
                if paired {
                    out.extend_from_slice(&b);
                    out.push(0);
                }
            }
            if !trailing_nul {
                out.pop();
            }
            if cut % 4 == 0 && !out.is_empty() {
                out.truncate(usize::from(cut) % out.len());
            }
            out
        },
    )
}

fn count_field() -> impl Strategy<Value = Vec<u8>> {
    prop_oneof![
        6 => any::<u32>().prop_map(|n| n.to_string().into_bytes()),
        2 => Just(b"-".to_vec()),
        1 => Just(b"18446744073709551616".to_vec()),
        1 => Just(b"18446744073709551615".to_vec()),
        1 => Just(b"+7".to_vec()),
        1 => Just(b"007".to_vec()),
        1 => Just(Vec::new()),
        1 => Just(b" 1".to_vec()),
    ]
}

/// `git diff --numstat -z`: `adds\tdels\tpath\0`, or for a rename `adds\tdels\t\0old\0new\0`;
/// binary files count `-\t-`.
fn numstat_output() -> impl Strategy<Value = Vec<u8>> {
    let record = (count_field(), count_field(), any::<bool>(), path_bytes(), path_bytes());
    (proptest::collection::vec(record, 0..8), any::<bool>()).prop_map(|(records, trailing_nul)| {
        let mut out = Vec::new();
        for (adds, dels, rename, a, b) in records {
            out.extend_from_slice(&adds);
            out.push(b'\t');
            out.extend_from_slice(&dels);
            out.push(b'\t');
            if rename {
                out.push(0);
                out.extend_from_slice(&a);
                out.push(0);
                out.extend_from_slice(&b);
            } else {
                out.extend_from_slice(&a);
            }
            out.push(0);
        }
        if !trailing_nul {
            out.pop();
        }
        out
    })
}

/// `git status --porcelain=v2 --branch -z` headers and entries.
fn status_output() -> impl Strategy<Value = Vec<u8>> {
    let token = prop_oneof![
        Just(b"# branch.oid 0123456789abcdef0123456789abcdef01234567".to_vec()),
        Just(b"# branch.oid (initial)".to_vec()),
        Just(b"# branch.head (detached)".to_vec()),
        path_bytes().prop_map(|p| [&b"# branch.head "[..], &p].concat()),
        path_bytes().prop_map(|p| [&b"# branch.upstream origin/"[..], &p].concat()),
        (count_field(), count_field())
            .prop_map(|(a, b)| [&b"# branch.ab +"[..], &a, b" -", &b].concat()),
        path_bytes().prop_map(|p| [&b"? "[..], &p].concat()),
        path_bytes(),
        Just(b"sub/".to_vec()),
        Just(Vec::new()),
    ];
    (proptest::collection::vec(token, 0..8), any::<bool>()).prop_map(|(tokens, trailing_nul)| {
        let mut out = tokens.join(&0u8);
        if trailing_nul {
            out.push(0);
        }
        out
    })
}

/// A hunk body line: context, added, removed, a "no newline" marker, and bodies that look
/// like headers (`+diff --git`, `++++ b/x`, `+index`, `-- a/x`).
fn body_line() -> impl Strategy<Value = Vec<u8>> {
    let content = prop_oneof![
        6 => path_bytes(),
        1 => Just(b"diff --git a/fake b/fake".to_vec()),
        1 => Just(b"++ b/not-a-header".to_vec()),
        1 => Just(b"-- a/not-a-header".to_vec()),
        1 => Just(b"index 1111111..2222222".to_vec()),
        1 => Just(b"@@ -1 +1 @@".to_vec()),
        1 => Just(Vec::new()),
    ];
    (proptest::sample::select(vec![&b" "[..], b"+", b"-", b"++", b"--", b" +"]), content)
        .prop_map(|(lead, c)| [lead, &c[..]].concat())
}

#[derive(Debug, Clone)]
enum SectionKind {
    Modify,
    Add,
    Delete,
    Rename,
    ModeOnly,
    Binary,
    Combined,
}

fn section() -> impl Strategy<Value = Vec<Vec<u8>>> {
    let kind = prop_oneof![
        Just(SectionKind::Modify),
        Just(SectionKind::Add),
        Just(SectionKind::Delete),
        Just(SectionKind::Rename),
        Just(SectionKind::ModeOnly),
        Just(SectionKind::Binary),
        Just(SectionKind::Combined),
    ];
    let hunks = proptest::collection::vec(
        (0u32..50, 0u32..50, proptest::collection::vec(body_line(), 0..6)),
        0..3,
    );
    (kind, path_bytes(), path_bytes(), any::<bool>(), hunks, any::<bool>()).prop_map(
        |(kind, old, new, index_extra_ws, hunks, no_newline)| {
            let mut lines: Vec<Vec<u8>> = Vec::new();
            let a = git_quote(b"a/", &old);
            let b = git_quote(b"b/", &new);
            let index = if index_extra_ws {
                b"index 1111111111111111111111111111111111111111..2222222222222222222222222222222222222222 100644  ".to_vec()
            } else {
                b"index 1111111..2222222 100644".to_vec()
            };
            match kind {
                SectionKind::Combined => {
                    lines.push([&b"diff --cc "[..], &git_quote(b"", &new)].concat());
                    lines.push(b"index 1111111,2222222..3333333".to_vec());
                    lines.push([&b"--- "[..], &header_name(b"a/", &new)].concat());
                    lines.push([&b"+++ "[..], &header_name(b"b/", &new)].concat());
                }
                _ => {
                    lines.push([&b"diff --git "[..], &a, b" ", &b].concat());
                }
            }
            match kind {
                SectionKind::Modify => {
                    lines.push(index);
                    lines.push([&b"--- "[..], &header_name(b"a/", &old)].concat());
                    lines.push([&b"+++ "[..], &header_name(b"b/", &new)].concat());
                }
                SectionKind::Add => {
                    lines.push(b"new file mode 100644".to_vec());
                    lines.push(b"index 0000000..2222222".to_vec());
                    lines.push(b"--- /dev/null".to_vec());
                    lines.push([&b"+++ "[..], &header_name(b"b/", &new)].concat());
                }
                SectionKind::Delete => {
                    lines.push(b"deleted file mode 100755".to_vec());
                    lines.push(b"index 1111111..0000000".to_vec());
                    lines.push([&b"--- "[..], &header_name(b"a/", &old)].concat());
                    lines.push(b"+++ /dev/null".to_vec());
                }
                SectionKind::Rename => {
                    lines.push(b"similarity index 90%".to_vec());
                    lines.push([&b"rename from "[..], &git_quote(b"", &old)].concat());
                    lines.push([&b"rename to "[..], &git_quote(b"", &new)].concat());
                    lines.push(index);
                    lines.push([&b"--- "[..], &header_name(b"a/", &old)].concat());
                    lines.push([&b"+++ "[..], &header_name(b"b/", &new)].concat());
                }
                SectionKind::ModeOnly => {
                    lines.push(b"old mode 100644".to_vec());
                    lines.push(b"new mode 100755".to_vec());
                }
                SectionKind::Binary => {
                    lines.push(index);
                    lines.push(
                        [&b"Binary files "[..], &git_quote(b"a/", &old), b" and ", &git_quote(b"b/", &new), b" differ"]
                            .concat(),
                    );
                }
                SectionKind::Combined => {}
            }
            if !matches!(kind, SectionKind::ModeOnly | SectionKind::Binary) {
                let combined = matches!(kind, SectionKind::Combined);
                for (old_start, new_start, body) in hunks {
                    if combined {
                        lines.push(format!("@@@ -{old_start},1 -{old_start},1 +{new_start},1 @@@").into_bytes());
                    } else {
                        lines.push(format!("@@ -{old_start},3 +{new_start},4 @@ fn x()").into_bytes());
                    }
                    lines.extend(body);
                    if no_newline {
                        lines.push(b"\\ No newline at end of file".to_vec());
                    }
                }
            }
            lines
        },
    )
}

/// `git diff --patch --full-index` output: sections joined with LF (or CRLF), maybe without
/// the final newline, maybe with junk before the first section.
fn patch_output() -> impl Strategy<Value = Vec<u8>> {
    (
        proptest::collection::vec(section(), 0..5),
        any::<bool>(),
        any::<bool>(),
        proptest::option::of(path_bytes()),
    )
        .prop_map(|(sections, crlf, final_newline, preamble)| {
            let eol: &[u8] = if crlf { b"\r\n" } else { b"\n" };
            let mut out = Vec::new();
            if let Some(p) = preamble {
                out.extend_from_slice(&p);
                out.extend_from_slice(eol);
            }
            for line in sections.into_iter().flatten() {
                out.extend_from_slice(&line);
                out.extend_from_slice(eol);
            }
            if !final_newline && !out.is_empty() {
                out.truncate(out.len().saturating_sub(eol.len()));
            }
            out
        })
}

/// Hostile bytes: git's keywords and delimiters mixed with arbitrary bytes.
fn hostile_bytes() -> impl Strategy<Value = Vec<u8>> {
    let token = prop_oneof![
        4 => any::<u8>().prop_map(|b| vec![b]),
        2 => proptest::sample::select(&b"\0\n\t\r \"\\/abAMDRC0123456789-+\x0b\xff"[..])
            .prop_map(|b| vec![b]),
        1 => proptest::sample::select(vec![
                &b"diff --git "[..],
                b"diff --cc ",
                b"index ",
                b"+++ ",
                b"--- ",
                b"+++ /dev/null",
                b"--- /dev/null",
                b"@@",
                b"old mode ",
                b"new mode ",
                b"new file mode ",
                b"deleted file mode ",
                b"Binary files ",
                b" and ",
                b" differ",
                b"a/",
                b"b/",
                b"# branch.",
                b"oid ",
                b"head ",
                b"upstream ",
                b"ab +",
                b" -",
                b"\xc3\xa9",
                b"\xe2\x80",
                b"\xc2\x85",
                b"\xc2\xa0",
            ],
        )
        .prop_map(<[u8]>::to_vec),
    ];
    proptest::collection::vec(token, 0..80).prop_map(|v| v.concat())
}

/// Tokens of every length from 0 to 17 bytes, starting at every offset within an 8-byte word,
/// so delimiters land in every SWAR lane and tokens straddle word boundaries.
fn swar_lengths() -> impl Strategy<Value = Vec<u8>> {
    let delim = proptest::sample::select(&b"\0\n\t"[..]);
    let fill = proptest::sample::select(&b"x\x01\x80\xff\x7f\t"[..]);
    (0usize..8, proptest::collection::vec((0usize..=17, delim, fill), 0..10)).prop_map(
        |(offset, tokens)| {
            let mut out = vec![b'p'; offset];
            for (len, delim, fill) in tokens {
                out.extend(std::iter::repeat_n(fill, len));
                out.push(delim);
            }
            out
        },
    )
}

// MARK: Properties

/// Generated bytes that print as a byte-string literal in a failure.
#[derive(Clone)]
struct Bytes(Vec<u8>);

impl std::fmt::Debug for Bytes {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&super::parse_reference::show(&self.0))
    }
}

proptest! {
    #[test]
    fn name_status_matches_reference(bytes in name_status_output().prop_map(Bytes)) {
        assert_nul_records_same(&bytes.0);
    }

    #[test]
    fn numstat_matches_reference(bytes in numstat_output().prop_map(Bytes)) {
        assert_nul_records_same(&bytes.0);
    }

    #[test]
    fn status_headers_and_file_list_match_reference(bytes in status_output().prop_map(Bytes)) {
        assert_nul_records_same(&bytes.0);
    }

    #[test]
    fn patches_and_fingerprints_match_reference(bytes in patch_output().prop_map(Bytes)) {
        assert_diff_sections_same(&bytes.0);
    }

    #[test]
    fn hostile_bytes_match_reference(bytes in hostile_bytes().prop_map(Bytes)) {
        assert_same(&bytes.0);
    }

    #[test]
    fn swar_word_boundaries_match_reference(bytes in swar_lengths().prop_map(Bytes)) {
        assert_same(&bytes.0);
    }
}

/// Every token length 0..=17 at every start offset 0..8, delimited by each SWAR needle, with
/// and without a trailing delimiter: exhaustive, not sampled.
#[test]
fn swar_lengths_exhaustive() {
    for offset in 0..8usize {
        for len in 0..=17usize {
            for &delim in b"\0\n\t" {
                for trailing in [true, false] {
                    let mut bytes = vec![b'p'; offset];
                    bytes.extend(std::iter::repeat_n(b'x', len));
                    bytes.push(delim);
                    bytes.extend(std::iter::repeat_n(b'y', len));
                    if trailing {
                        bytes.push(delim);
                    }
                    assert_same(&bytes);
                }
            }
        }
    }
}

/// Replays every committed fuzz crash (`tests/fuzz_regressions/<target>/<sha1>`) through
/// its target's property.
#[test]
fn fuzz_regressions_replay() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fuzz_regressions");
    type Property = fn(&[u8]);
    let targets: [(&str, Property); 2] =
        [("nul_records", assert_nul_records_same), ("diff_sections", assert_diff_sections_same)];
    for (target, property) in targets {
        let Ok(entries) = std::fs::read_dir(root.join(target)) else { continue };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with('.')) {
                continue;
            }
            let bytes = std::fs::read(&path).unwrap_or_default();
            let outcome = std::panic::catch_unwind(|| property(&bytes));
            assert!(outcome.is_ok(), "fuzz regression {} diverges", path.display());
        }
    }
}

// MARK: Worst-case inputs (scripts/measure/worst-case-inputs.md)

/// One file whose hunk body is `body_lines` lines (the section scan must skip it without
/// splitting lines), and `sections` tiny sections after it (per-section overhead).
fn worst_patch(body_lines: usize, sections: usize) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(
        b"diff --git a/big.rs b/big.rs\nindex 1111111..2222222 100644\n--- a/big.rs\n+++ b/big.rs\n@@ -1,1 +1,1 @@\n",
    );
    for i in 0..body_lines {
        out.extend_from_slice(
            format!("+line {i} with some text in it, long enough to be real\n").as_bytes(),
        );
    }
    for i in 0..sections {
        out.extend_from_slice(
            format!("diff --git a/f{i} b/f{i}\nindex 1111111..2222222 100644\n--- a/f{i}\n+++ b/f{i}\n@@ -1 +1 @@\n-a\n+b\n")
                .as_bytes(),
        );
    }
    out
}

/// `n` NUL records cycling through every token length 0..=17, so delimiters land in every
/// SWAR lane and most tokens straddle an 8-byte word.
fn worst_nul_records(n: usize) -> Vec<u8> {
    let mut out = Vec::new();
    for i in 0..n {
        out.extend_from_slice(b"M\0");
        out.extend(std::iter::repeat_n(b'p', i % 18));
        out.push(0);
    }
    out
}

#[test]
fn worst_case_inputs_match_reference() {
    assert_diff_sections_same(&worst_patch(2_000, 200));
    assert_nul_records_same(&worst_nul_records(5_000));
}

/// Fast vs reference time on the worst-case inputs at full size:
/// `cargo test --release -p cmux-git --lib worst_case_bench -- --ignored --nocapture`.
#[test]
#[ignore = "bench: run by hand with --ignored --nocapture"]
fn worst_case_bench() {
    use std::time::Instant;
    fn time(f: impl Fn()) -> u128 {
        let mut best = u128::MAX;
        for _ in 0..5 {
            let start = Instant::now();
            f();
            best = best.min(start.elapsed().as_micros());
        }
        best
    }
    let big = worst_patch(1_000_000, 0);
    let many = worst_patch(0, 100_000);
    let nul = worst_nul_records(1_000_000);
    for (name, bytes) in [("50 MB hunk body", &big), ("100k sections", &many)] {
        let fast =
            time(|| drop(std::hint::black_box(crate::parse::patches_and_fingerprints(bytes))));
        let old = time(|| {
            drop(std::hint::black_box(super::parse_reference::patches(bytes)));
            drop(std::hint::black_box(super::parse_reference::blob_fingerprints(bytes)));
        });
        println!(
            "patches+fingerprints {name} ({} KiB): fast {fast} us, reference {old} us",
            bytes.len() / 1024
        );
    }
    let fast = time(|| drop(std::hint::black_box(crate::parse::name_status(&nul))));
    let old = time(|| drop(std::hint::black_box(super::parse_reference::name_status(&nul))));
    println!(
        "name_status 1M records ({} KiB): fast {fast} us, reference {old} us",
        nul.len() / 1024
    );
}
