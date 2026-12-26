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
    let run = (proptest::sample::select(vec!['*', '_', '~']), 1usize..=7)
        .prop_map(|(c, n)| std::iter::repeat_n(c, n).collect::<String>());
    let piece = prop_oneof![
        3 => run,
        2 => proptest::sample::select(vec!["a", "b c", " ", "é", "x", ".", "\n", "`", "\\"])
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
        2 => proptest::sample::select(vec!["a", " ", "\\", "\\`", "\n", "*", "<", "[", "](x)"])
            .prop_map(str::to_owned),
    ];
    proptest::collection::vec(piece, 0..40).prop_map(|v| v.concat())
}

/// GFM tables: a header, a delimiter row with alignments, rows with code spans and pipes,
/// sometimes after paragraph text.
fn table() -> impl Strategy<Value = String> {
    let cell = proptest::sample::select(vec![
        "a",
        "*b*",
        "`c|d`",
        "\\|",
        " ",
        "",
        "**x**",
        "é",
        "[l](http://x.y)",
    ]);
    let delim = proptest::sample::select(vec!["---", ":--", "--:", ":-:", "-", "--"]);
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
        proptest::sample::select(vec![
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
        ])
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

/// Naive reference oracle for `might_contain` to verify the LUT/chunked fast path bit-for-bit.
fn might_contain_reference(text: &[u8]) -> bool {
    let mut line_start = true;
    let mut indent = 0u32;
    for &b in text {
        if b == 10 || b == 13 {
            line_start = true;
            indent = 0;
            continue;
        }
        if line_start && (b == 32 || b == 9) {
            indent = indent.saturating_add(if b == 9 { 4 } else { 1 });
            if indent >= 4 {
                return true;
            }
            continue;
        }
        match b {
            b'*' | b'_' | b'`' | b'~' | b'|' | b'[' | b'\\' | b'&' | b'<' => return true,
            b'#' | b'>' | b'+' | b'-' | b'=' | b'0'..=b'9' if line_start => return true,
            _ => {}
        }
        line_start = false;
    }
    false
}

#[test]
fn byte_native_edge_cases_and_encode_exact_sizing() {
    let cases = [
        "*`\n`_",
        "``````a``\n``\\",
        "\r\nwww.a.b",
        "> a\nwww.a.b~",
        "\r\n<a@b.co>\n\r",
        "| |\n|---|\n| a |",
        "|\n---|",
        "- [x] émoji 👍🏽\n- [ ] plain\n- [X]",
        "\tcode\n \tindented\n>\tquoted",
        "`` \u{0301} `` and ` a ` and `  `",
        "snake_case_identifier *unmatched and **bold** and ~~strike~~",
        "`[``*](x)````*`````",
        "a@b.co",
        "x_ya@b.co*",
        "`http://x.y/p_qa@b.co",
        "<http://x.y/p_q\r\n> ",
    ];
    for text in cases {
        assert_same(text);
        let doc = crate::parse(text, &crate::DefaultPolicy);
        let ref_doc = crate::reference::parse(text, &crate::DefaultPolicy);
        assert_eq!(doc, ref_doc, "doc mismatch on {text:?}");
        let enc = crate::encode::document(&doc);
        let ref_enc = crate::encode::document(&ref_doc);
        assert_eq!(enc, ref_enc, "encoded bytes mismatch on {text:?}");
        assert_eq!(enc.len(), enc.capacity(), "encode::document must pre-size exact capacity");
        let blk_enc = crate::encode::blocks(&doc.blocks);
        assert_eq!(
            blk_enc.len(),
            blk_enc.capacity(),
            "encode::blocks must pre-size exact capacity"
        );
    }
}

#[test]
fn bench_corpus_matches_reference_bit_exact() {
    let mut reply = String::new();
    for i in 0..8 {
        reply.push_str(&format!("## Step {i}: what changed\n\n"));
        reply.push_str("The daemon now keeps **one** buffer per session and writes it with a single `write_all`, so a burst of updates costs one syscall instead of one per line. See [the PR](https://github.com/manaflow-ai/cmux/pull/1) for the numbers.\n\n");
        reply.push_str("- first item with `inline code` and *emphasis*\n- second item, a longer one that wraps past eighty columns of text in the pane\n- third\n\n");
        reply.push_str("```rust\nfn main() {\n    let mut out = Vec::new();\n    for line in text.lines() {\n        out.push(line.to_owned());\n    }\n}\n```\n\n");
        reply.push_str("| stage | before | after |\n|---|---:|---:|\n| send | 1.2 ms | 0.8 ms |\n| render | 3.4 ms | 2.1 ms |\n\n");
    }
    let worst_openers = "*a".repeat(256);
    let worst_partial = "**a* ".repeat(128);
    let worst_ticks: String = (1..=80).map(|k| "`".repeat(k) + "x").collect();
    for sample in
        [reply.as_str(), worst_openers.as_str(), worst_partial.as_str(), worst_ticks.as_str()]
    {
        let doc = crate::parse(sample, &crate::DefaultPolicy);
        let ref_doc = crate::reference::parse(sample, &crate::DefaultPolicy);
        assert_eq!(doc, ref_doc);
        assert_eq!(crate::encode::document(&doc), crate::encode::document(&ref_doc));
    }
}

proptest! {
    #[test]
    fn might_contain_matches_naive_oracle(bytes in proptest::collection::vec(any::<u8>(), 0..128)) {
        prop_assert_eq!(crate::might_contain(&bytes), might_contain_reference(&bytes));
    }
}
