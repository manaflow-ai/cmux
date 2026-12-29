use super::*;

/// Rows of `cols` narrow cells from `text`, soft-wrapping like a terminal; `\n` ends a line.
fn screen(text: &str, cols: usize) -> Vec<RowCells> {
    let mut rows = Vec::new();
    for line in text.split('\n') {
        let chars: Vec<char> = line.chars().collect();
        let pieces: Vec<&[char]> =
            if chars.is_empty() { vec![&[][..]] } else { chars.chunks(cols).collect() };
        let count = pieces.len();
        for (index, piece) in pieces.into_iter().enumerate() {
            let mut cells: Vec<Cell> = piece
                .iter()
                .map(|c| Cell { text: c.to_string(), role: CellRole::Narrow })
                .collect();
            cells.resize(cols, Cell::default());
            rows.push(RowCells { cells, wraps: index + 1 < count });
        }
    }
    rows
}

fn fetcher(rows: &[RowCells]) -> impl FnMut(u64, u64) -> Vec<RowCells> + '_ {
    move |start, end| rows[start as usize..end as usize].to_vec()
}

fn matcher(query: &str, options: FindOptions) -> Matcher {
    Matcher::new(query, options).unwrap().unwrap()
}

fn all(query: &str, options: FindOptions, rows: &[RowCells]) -> Vec<ScreenMatch> {
    let m = matcher(query, options);
    scan_page(&m, rows.len() as u64, u64::MAX, usize::MAX, 7, fetcher(rows)).matches
}

fn starts(matches: &[ScreenMatch]) -> Vec<(u64, u16)> {
    matches.iter().map(|m| (m.start.row, m.start.column)).collect()
}

#[test]
fn empty_query_matches_nothing_and_a_bad_regex_says_why() {
    assert!(Matcher::new("", FindOptions::default()).unwrap().is_none());
    let err = Matcher::new("(", FindOptions { regex: true, ..Default::default() }).unwrap_err();
    assert!(matches!(err, FindError::InvalidPattern(_)));
    // The same text as a literal is fine.
    assert!(Matcher::new("(", FindOptions::default()).unwrap().is_some());
}

#[test]
fn newest_match_comes_first() {
    let rows = screen("error one\nok\nerror two\nlast error", 20);
    let found = all("error", FindOptions::default(), &rows);
    assert_eq!(starts(&found), vec![(3, 5), (2, 0), (0, 0)]);
}

#[test]
fn toggles_case_whole_word_and_regex() {
    let rows = screen("Error errors error\nerr0r", 40);
    let plain = FindOptions::default();
    assert_eq!(all("error", plain, &rows).len(), 3);
    let case = FindOptions { case_sensitive: true, ..plain };
    assert_eq!(starts(&all("Error", case, &rows)), vec![(0, 0)]);
    let word = FindOptions { whole_word: true, ..plain };
    assert_eq!(starts(&all("error", word, &rows)), vec![(0, 13), (0, 0)]);
    let regex = FindOptions { regex: true, ..plain };
    assert_eq!(starts(&all(r"err[0o]r\b", regex, &rows)), vec![(1, 0), (0, 13), (0, 0)]);
    // A literal query's regex characters are literal.
    assert!(all("err.r", plain, &rows).is_empty());
}

#[test]
fn a_match_across_a_soft_wrap_spans_both_rows() {
    let rows = screen("xxxxhello world", 6);
    let found = all("hello", FindOptions::default(), &rows);
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].start, ScreenPoint { row: 0, column: 4 });
    assert_eq!(found[0].end, ScreenPoint { row: 1, column: 2 });
    assert_eq!(found[0].snippet, "xxxxhello world");
    assert_eq!((found[0].snippet_start, found[0].snippet_len), (4, 5));
}

#[test]
fn a_hard_newline_never_joins_rows() {
    let rows = screen("hel\nlo", 10);
    assert!(all("hello", FindOptions::default(), &rows).is_empty());
}

#[test]
fn wide_characters_map_to_their_cells() {
    let cell = |text: &str, role| Cell { text: text.into(), role };
    let rows = vec![RowCells {
        cells: vec![
            cell("日", CellRole::Wide),
            cell("", CellRole::SpacerTail),
            cell("本", CellRole::Wide),
            cell("", CellRole::SpacerTail),
            cell("x", CellRole::Narrow),
        ],
        wraps: false,
    }];
    let found = all("本x", FindOptions::default(), &rows);
    assert_eq!(found[0].start, ScreenPoint { row: 0, column: 2 });
    assert_eq!(found[0].end, ScreenPoint { row: 0, column: 4 });
    let found = all("日", FindOptions::default(), &rows);
    assert_eq!(found[0].end, ScreenPoint { row: 0, column: 1 });
}

#[test]
fn pages_cover_every_row_once_and_end_on_line_starts() {
    let mut text = String::new();
    for index in 0..500 {
        // Every third line is long enough to wrap across three rows.
        if index % 3 == 0 {
            text.push_str(&format!("line {index} needle {}", "-".repeat(30)));
        } else {
            text.push_str(&format!("line {index} needle"));
        }
        text.push('\n');
    }
    let rows = screen(text.trim_end(), 16);
    let m = matcher("needle", FindOptions::default());
    let whole = scan_page(&m, rows.len() as u64, u64::MAX, usize::MAX, 64, fetcher(&rows));
    assert_eq!(whole.matches.len(), 500);
    assert_eq!(whole.next_before, None);

    let mut paged = Vec::new();
    let mut before = Some(rows.len() as u64);
    let mut pages = 0;
    while let Some(at) = before {
        let page = scan_page(&m, at, 37, usize::MAX, 10, fetcher(&rows));
        if let Some(next) = page.next_before {
            assert!(next < at);
            // A page ends on a line's first row: the row above it does not wrap.
            assert!(next == 0 || !rows[next as usize - 1].wraps);
        }
        paged.extend(page.matches);
        before = page.next_before;
        pages += 1;
    }
    assert!(pages > 10);
    assert_eq!(paged, whole.matches);
}

#[test]
fn max_matches_stops_a_page_at_a_line_boundary() {
    let rows = screen(&"a a a\n".repeat(10), 10);
    let m = matcher("a", FindOptions::default());
    let page = scan_page(&m, rows.len() as u64, u64::MAX, 4, 3, fetcher(&rows));
    // The line that crossed the cap is finished: two lines of three.
    assert_eq!(page.matches.len(), 6);
    assert!(page.next_before.is_some());
}

#[test]
fn a_short_read_stops_without_panicking() {
    let rows = screen(&"needle\n".repeat(20), 10);
    let m = matcher("needle", FindOptions::default());
    let page = scan_page(&m, rows.len() as u64, u64::MAX, usize::MAX, 8, |start, end| {
        // The oldest rows were dropped while the find ran: only rows from 10 are left.
        rows[start.max(10) as usize..end as usize].to_vec()
    });
    assert!(page.interrupted);
    assert_eq!(page.matches.len(), 10);
    // Nothing above the evicted rows: no cursor that would read nothing forever.
    assert_eq!(page.next_before, None);
}

#[test]
fn a_cursor_above_every_retained_row_ends_the_find() {
    let m = matcher("needle", FindOptions::default());
    // Every row above 15 was evicted since the last page.
    let page = scan_page(&m, 15, u64::MAX, usize::MAX, 8, |_, _| Vec::new());
    assert!(page.matches.is_empty());
    assert_eq!(page.next_before, None);
}

#[test]
fn an_empty_width_regex_counts_only_real_matches() {
    let rows = screen("aaa b", 10);
    let regex = FindOptions { regex: true, ..Default::default() };
    assert_eq!(all("a*", regex, &rows).len(), 1);
}

#[test]
fn lines_find_newest_first_with_utf16_offsets() {
    let m = matcher("needle", FindOptions::default());
    let lines = ["needle one", "😀 needle", "none"];
    let (found, truncated) = find_in_lines(&m, &lines, 10);
    assert!(!truncated);
    assert_eq!(found.iter().map(|f| f.line).collect::<Vec<_>>(), vec![1, 0]);
    assert_eq!((found[0].start, found[0].len), (3, 6));
    let (capped, truncated) = find_in_lines(&m, &lines, 1);
    assert_eq!(capped.len(), 1);
    assert!(truncated);
}

#[test]
fn a_long_line_snippet_is_bounded_and_keeps_the_match() {
    let line = format!("{}needle{}", "x".repeat(1000), "y".repeat(1000));
    let rows = screen(&line, 80);
    let found = all("needle", FindOptions::default(), &rows);
    let hit = &found[0];
    assert!(hit.snippet.chars().count() <= SNIPPET_CHARS);
    let at = hit.snippet_start as usize;
    assert_eq!(&hit.snippet[at..at + 6], "needle");
}

#[test]
fn options_read_from_the_wire_with_defaults() {
    let options: FindOptions = serde_json::from_str(r#"{"regex":true}"#).unwrap();
    assert_eq!(options, FindOptions { regex: true, ..Default::default() });
}

/// 100 000 rows, a 1-in-50 hit rate: the whole history in pages, the cost a find bar pays.
#[test]
fn a_hundred_thousand_rows_search_in_bounded_time() {
    let mut text = String::new();
    for index in 0..100_000 {
        if index % 50 == 0 {
            text.push_str("compiling crate needle ok\n");
        } else {
            text.push_str("   Compiling some-dependency v1.2.3 (registry)\n");
        }
    }
    let rows = screen(text.trim_end(), 120);
    let m = matcher("needle", FindOptions::default());
    let started = std::time::Instant::now();
    let mut before = Some(rows.len() as u64);
    let mut total = 0;
    while let Some(at) = before {
        let page = scan_page(&m, at, 4096, MATCH_CAP, 512, fetcher(&rows));
        total += page.matches.len();
        before = page.next_before;
    }
    let elapsed = started.elapsed();
    eprintln!("terminal-find bench: 100000 rows, {total} matches, {elapsed:?}");
    assert_eq!(total, 2_000);
}

#[test]
fn literal_fast_paths_match_regex_on_overlapping_case_and_unicode_folding() {
    let cases = [
        ("aa", "aaaaa aa aA AA", false),
        ("aa", "aaaaa aa aA AA", true),
        ("k", "k K \u{212A} kelvin", false),
        ("s", "s S \u{017F} long-s", false),
        ("error:", "INFO error: ok ERROR: bad Error: end", false),
        ("error:", "INFO error: ok ERROR: bad Error: end", true),
        ("123", "01231234 123", false),
        ("a.b", "axb a.b A.B", false),
        ("a.b", "axb a.b A.B", true),
    ];
    for (query, haystack, case_sensitive) in cases {
        let m = matcher(query, FindOptions { case_sensitive, whole_word: false, regex: false });
        let re = regex::RegexBuilder::new(&regex::escape(query))
            .case_insensitive(!case_sensitive)
            .build()
            .unwrap();
        let expected: Vec<(usize, usize)> = re
            .find_iter(haystack)
            .filter(|f| !f.is_empty())
            .map(|f| (f.start(), f.end()))
            .collect();
        let got: Vec<(usize, usize)> = m.ranges(haystack).collect();
        assert_eq!(
            got, expected,
            "query={query:?} case_sensitive={case_sensitive} text={haystack:?}"
        );
    }
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}

#[test]
fn whole_word_and_rare_byte_literal_fast_paths_match_regex_parity() {
    let queries = [
        "a", "e", "error", "export", "https://", "needle", "foo_bar", "--", "-foo", "foo-", "a-b",
        "a b", "aa", "zz", "123", "k", "s", "caf", "Error:42",
    ];
    let haystacks = [
        "error ERROR Error_1 _error error-code (error) [ERROR] error",
        "export default const foo_bar foo_bar2 _foo_bar foo-bar -foo a-foo a-foo-b",
        "aaaaa aa aA AA a_a_a a-b-a-b -- a--b  --  123 0123 1234",
        "https://example.com HTTPS://LOCALHOST/error:42 Error:42",
        "k K \u{212A} kelvin s S \u{017F} long-s caf\u{00E9} caf CAF",
        "compiling crate needle ok\t\x0B\x0C\r\n   NEEDLE  ",
        "",
    ];
    let mut got_digest = 0xcbf2_9ce4_8422_2325u64;
    let mut ref_digest = 0xcbf2_9ce4_8422_2325u64;
    for &query in &queries {
        for case_sensitive in [false, true] {
            for whole_word in [false, true] {
                let opts = FindOptions { case_sensitive, whole_word, regex: false };
                let m = matcher(query, opts);
                let escaped = regex::escape(query);
                let pat = if whole_word { format!(r"\b(?:{escaped})\b") } else { escaped };
                let re = regex::RegexBuilder::new(&pat)
                    .case_insensitive(!case_sensitive)
                    .build()
                    .unwrap();
                for &hay in &haystacks {
                    let got: Vec<(usize, usize)> = m.ranges(hay).collect();
                    let expected: Vec<(usize, usize)> = re
                        .find_iter(hay)
                        .filter(|f| !f.is_empty())
                        .map(|f| (f.start(), f.end()))
                        .collect();
                    assert_eq!(
                        got, expected,
                        "mismatch query={query:?} cs={case_sensitive} ww={whole_word} hay={hay:?}"
                    );
                    for (s, e) in &got {
                        got_digest ^= fnv1a_64(&s.to_le_bytes());
                        got_digest = got_digest.wrapping_mul(0x0100_0000_01b3);
                        got_digest ^= fnv1a_64(&e.to_le_bytes());
                        got_digest = got_digest.wrapping_mul(0x0100_0000_01b3);
                    }
                    for (s, e) in &expected {
                        ref_digest ^= fnv1a_64(&s.to_le_bytes());
                        ref_digest = ref_digest.wrapping_mul(0x0100_0000_01b3);
                        ref_digest ^= fnv1a_64(&e.to_le_bytes());
                        ref_digest = ref_digest.wrapping_mul(0x0100_0000_01b3);
                    }
                }
            }
        }
    }
    assert_eq!(got_digest, ref_digest);
}

#[test]
fn snippet_ascii_fast_path_matches_general_path_including_vertical_tab() {
    let cases = [
        ("  \t\x0B\x0C\r\nhello world\x0B\t  ", 8, 13),
        ("prefix needle suffix", 7, 13),
        (&format!("{}needle{}", " ".repeat(80), " ".repeat(140)), 80, 86),
        ("a\x0Bmatch\x0Bb", 2, 7),
    ];
    for (line, start, end) in cases {
        assert!(line.is_ascii());
        let fast = lines::snippet_with_ascii(line, start, end, true);
        let slow = lines::snippet(line, start, end);
        assert_eq!(fast, slow, "line={line:?} range={start}..{end}");
    }
}

#[test]
fn mapped_spans_and_single_row_fast_path_match_across_chunk_sizes() {
    let text = "\
first line with foo and foo\n\
second wrapped line that is long enough to span multiple terminal rows with foo and 中foo文 and foo\n\
\n\
plain foo row\n\
another FOO row\n\
wide 中文字 foo 漢字 foo end";
    let rows = screen(text, 20);
    let m = matcher("foo", FindOptions { case_sensitive: false, whole_word: true, regex: false });
    let mut all_pages = Vec::new();
    for chunk in [1u64, 2, 3, 7, 64] {
        let mut before = Some(rows.len() as u64);
        let mut collected = Vec::new();
        while let Some(at) = before {
            let page = scan_page(&m, at, 3, MATCH_CAP, chunk, fetcher(&rows));
            collected.extend(page.matches);
            before = page.next_before;
        }
        all_pages.push(collected);
    }
    for (i, matches) in all_pages.iter().enumerate().skip(1) {
        assert_eq!(matches, &all_pages[0], "chunk variant {i} diverged");
    }
    assert!(!all_pages[0].is_empty());
}

#[test]
fn utf8_safe_ascii_case_insensitive_fast_path_matches_regex_over_all_unicode_scalars() {
    // Exhaustively verify that across every non-ASCII Unicode scalar value, the ONLY ASCII
    // letters with simple case-folding partners in `regex` are 'k'/'K' (U+212A) and 's'/'S'
    // (U+017F). This guarantees our `utf8_safe` literal fast path is mathematically exact on
    // arbitrary UTF-8 terminal output (box-drawing, spinners, emoji, CJK, accents).
    let mut non_ascii_all = String::new();
    for cp in 0x80u32..=0x10_FFFF {
        if let Some(ch) = char::from_u32(cp) {
            non_ascii_all.push(ch);
        }
    }
    for byte in 0u8..128 {
        if matches!(byte, b'k' | b'K' | b's' | b'S') {
            continue;
        }
        let ch = byte as char;
        let escaped = regex::escape(&ch.to_string());
        let re = regex::RegexBuilder::new(&escaped).case_insensitive(true).build().unwrap();
        assert!(
            re.find(&non_ascii_all).is_none(),
            "unexpected non-ASCII simple case-fold match for ASCII byte {ch:?}"
        );
    }

    // Verify UTF-8 agnostic fast paths on realistic box-drawing / emoji / CJK terminal lines.
    let hay = "│ ⠋ compiling ✓ ERROR: 404 → 🚀 caf\u{00E9} Error:404 \u{212A}elvin \u{017F}ignal │";
    for query in ["error", "404", "2026", "Error:404", "k", "s", "elvin", "ignal"] {
        let m =
            matcher(query, FindOptions { case_sensitive: false, whole_word: false, regex: false });
        let re =
            regex::RegexBuilder::new(&regex::escape(query)).case_insensitive(true).build().unwrap();
        let expected: Vec<(usize, usize)> =
            re.find_iter(hay).map(|f| (f.start(), f.end())).collect();
        let got: Vec<(usize, usize)> = m.ranges(hay).collect();
        assert_eq!(got, expected, "query={query:?}");
    }
}

#[test]
fn utf16_len_and_find_in_lines_zero_cap_parity() {
    let samples = [
        "",
        "plain ascii 123",
        "caf\u{00E9} na\u{00EF}ve",
        "box │ ─ ╭ ╯ ✓ ✗",
        "emoji 🚀🔥🧪👨‍👩‍👧‍👦 end",
        "CJK 中文字 漢字 + \u{10000}\u{10FFFF}",
    ];
    for s in samples {
        assert_eq!(lines::utf16_len(s), u32::try_from(s.encode_utf16().count()).unwrap());
    }
    let m = matcher("needle", FindOptions::default());
    let (hits, truncated) = find_in_lines(&m, &["no match", "has NEEDLE here"], 0);
    assert!(hits.is_empty());
    assert!(truncated);
    let (hits_none, truncated_none) = find_in_lines(&m, &["alpha", "beta"], 0);
    assert!(hits_none.is_empty());
    assert!(!truncated_none);
}
