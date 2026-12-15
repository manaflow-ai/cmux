//! Differential tests: the parser after #84256 (linear emphasis marks, tracked backtick
//! scans, borrowed block lines, ASCII fast paths) against the parser before it
//! (`reference/`), on random markdown built from the syntax that matters to those paths.
//! Cases: `PROPTEST_CASES` (256 by default; the scheduled fleet job sets 100000).
//!
//! Every crash the fuzz target finds is committed to `tests/fuzz_regressions/<target>/` and
//! replayed here.

use proptest::prelude::*;

use crate::reference::assert_same;

/// Markdown pieces: emphasis runs of every width, backtick runs, escapes, entities, links,
/// images, autolinks, block starts, tables, multibyte and Unicode whitespace.
const PIECES: &[&str] = &[
    "*",
    "**",
    "***",
    "_",
    "__",
    "___",
    "~",
    "~~",
    "`",
    "``",
    "```",
    "````",
    "\\",
    "\\*",
    "\\`",
    "\\_",
    "[",
    "]",
    "(",
    ")",
    "![",
    "](",
    "<",
    ">",
    "&amp;",
    "&#42;",
    "&#x60;",
    "&nbsp;",
    "&",
    ";",
    "|",
    " | ",
    "\n",
    "\n\n",
    " ",
    "  ",
    "  \n",
    "\t",
    "# ",
    "## ",
    "- ",
    "* ",
    "1. ",
    "2) ",
    "> ",
    ">",
    "---",
    "===",
    "    ",
    "a",
    "b",
    "word",
    "x_y",
    "foo*bar",
    "a.",
    "!",
    "?",
    ",",
    "http://x.y/p_q",
    "https://a.b",
    "HTTP://A.B",
    "www.a.b",
    "WWW.example.com",
    "a@b.co",
    "mailto:a@b.c",
    "<http://a.b>",
    "[a]: http://x.y",
    "[a]",
    "[a][]",
    "[^1]",
    "é",
    "日本",
    "👍🏽",
    "e\u{301}",
    "\u{85}",
    "\u{a0}",
    "\u{2028}",
    "\u{200b}",
    "\r",
    "\r\n",
    "~~~",
    "```rust\n",
    "-",
    "+",
    "=",
    ":",
    "\"",
    "'",
];

fn markdown() -> impl Strategy<Value = String> {
    proptest::collection::vec(proptest::sample::select(PIECES), 0..48).prop_map(|v| v.concat())
}

/// Emphasis-heavy text: nested, unbalanced and adjacent `*`/`_`/`~` runs around words.
fn emphasis() -> impl Strategy<Value = String> {
    let run = (proptest::sample::select(&['*', '_', '~'][..]), 1usize..=7)
        .prop_map(|(c, n)| std::iter::repeat_n(c, n).collect::<String>());
    let piece = prop_oneof![
        3 => run,
        2 => proptest::sample::select(&["a", "b c", " ", "é", "x", ".", "\n", "`", "\\"][..])
            .prop_map(str::to_owned),
    ];
    proptest::collection::vec(piece, 0..40).prop_map(|v| v.concat())
}

/// Backtick runs of many lengths (past the 64-length tracking mask) with escapes, newlines
/// and text between: openers whose closers come later, never, or only after a longer run.
fn backticks() -> impl Strategy<Value = String> {
    let piece = prop_oneof![
        3 => (1usize..=4).prop_map(|n| "`".repeat(n)),
        1 => (60usize..=70).prop_map(|n| "`".repeat(n)),
        2 => proptest::sample::select(&["a", " ", "\\", "\\`", "\n", "*", "<", "[", "](x)"][..])
            .prop_map(str::to_owned),
    ];
    proptest::collection::vec(piece, 0..40).prop_map(|v| v.concat())
}

/// GFM tables: a header, a delimiter row with alignments, rows with code spans and pipes,
/// sometimes after paragraph text.
fn table() -> impl Strategy<Value = String> {
    let cell = proptest::sample::select(
        &["a", "*b*", "`c|d`", "\\|", " ", "", "**x**", "é", "[l](http://x.y)"][..],
    );
    let delim = proptest::sample::select(&["---", ":--", "--:", ":-:", "-", "--"][..]);
    (
        proptest::collection::vec(cell.clone(), 1..4),
        proptest::collection::vec(delim, 1..4),
        proptest::collection::vec(proptest::collection::vec(cell, 0..5), 0..4),
        any::<bool>(),
        any::<bool>(),
    )
        .prop_map(|(head, delims, rows, lead, outer)| {
            let row = |cells: &[&str]| {
                let inner = cells.join("|");
                if outer { format!("|{inner}|") } else { inner }
            };
            let mut s = String::new();
            if lead {
                s.push_str("para *text*\n");
            }
            s.push_str(&row(&head));
            s.push('\n');
            s.push_str(&row(&delims));
            for r in rows {
                s.push('\n');
                s.push_str(&row(&r));
            }
            s
        })
}

/// Containers: quotes and lists with tabs and indents around fenced and indented code.
fn containers() -> impl Strategy<Value = String> {
    let line = prop_oneof![
        proptest::sample::select(
            &[
                "> a",
                ">\tb",
                "> > c",
                ">",
                "- a",
                "-\tb",
                "1. c",
                "  - d",
                "    code",
                "\tcode",
                " \tx",
                "```",
                "~~~ info",
                "```a`b",
                "# h",
                "a",
                "",
                "  ",
                "===",
                "---",
                "* * *",
                "[r]: http://x.y \"t\"",
                "[r]",
                "> ```",
                ">     q",
            ][..]
        )
        .prop_map(str::to_owned),
        markdown(),
    ];
    proptest::collection::vec(line, 0..16).prop_map(|v| v.join("\n"))
}

proptest! {
    #[test]
    fn random_markdown_matches_reference(text in markdown()) {
        assert_same(&text);
    }

    #[test]
    fn emphasis_matches_reference(text in emphasis()) {
        assert_same(&text);
    }

    #[test]
    fn backticks_match_reference(text in backticks()) {
        assert_same(&text);
    }

    #[test]
    fn tables_match_reference(text in table()) {
        assert_same(&text);
    }

    #[test]
    fn containers_match_reference(text in containers()) {
        assert_same(&text);
    }

    #[test]
    fn any_text_matches_reference(text in "\\PC{0,64}") {
        assert_same(&text);
    }
}

/// The worst-case inputs (scripts/measure/worst-case-inputs.md) at test size: pathological
/// emphasis and a backtick staircase.
#[test]
fn worst_case_inputs_match_reference() {
    for n in [1usize, 2, 3, 8, 65, 200] {
        assert_same(&"*a".repeat(n));
        assert_same(&format!("{}x{}", "*".repeat(n), "_".repeat(n)));
        assert_same(&"**a* ".repeat(n));
        assert_same(&(1..=n.min(80)).map(|k| "`".repeat(k) + "x").collect::<String>());
        assert_same(&(1..=n.min(80)).rev().map(|k| "`".repeat(k) + "x").collect::<String>());
    }
}

/// Replays every committed fuzz crash (`tests/fuzz_regressions/<target>/<sha1>`).
#[test]
fn fuzz_regressions_replay() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fuzz_regressions/parse_differential");
    let Ok(entries) = std::fs::read_dir(&dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with('.')) {
            continue;
        }
        let bytes = std::fs::read(&path).unwrap_or_default();
        let text = String::from_utf8_lossy(&bytes);
        let outcome = std::panic::catch_unwind(|| assert_same(&text));
        assert!(outcome.is_ok(), "fuzz regression {} diverges", path.display());
    }
}
