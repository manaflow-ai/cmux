//! The literal fast paths (#84068) against the find as it was ([`crate::reference`]), on
//! generated screens: Unicode and its case-folding traps, wide characters and their spacer
//! cells, soft-wrapped rows, needles across row and fetch-chunk boundaries, overlapping and
//! every-line matches, needles longer than the line, the empty query, paging and evictions.
//! `PROPTEST_CASES` sets the case count (256 here; the scheduled fuzz job runs 100 000).

use proptest::prelude::*;

use crate::reference::{ALPHABET, FindCase, ReferenceMatcher, check_bytes, check_case, layout};
use crate::{FindOptions, Matcher};

fn grapheme() -> impl Strategy<Value = &'static str> {
    (0..ALPHABET.len()).prop_map(|i| ALPHABET[i])
}

fn options() -> impl Strategy<Value = FindOptions> {
    (any::<bool>(), any::<bool>(), prop::bool::weighted(0.1)).prop_map(
        |(case_sensitive, whole_word, regex)| FindOptions { case_sensitive, whole_word, regex },
    )
}

/// A screen whose lines carry the query (sometimes in another letter case) at random places,
/// so matches land on row ends, spacer cells and chunk edges rather than only by chance.
fn seeded_case() -> impl Strategy<Value = FindCase> {
    (
        prop::collection::vec(grapheme(), 0..7),
        options(),
        prop::collection::vec(
            (prop::collection::vec(grapheme(), 0..24), prop::collection::vec(any::<u16>(), 0..4)),
            0..12,
        ),
        2usize..14,
        (
            prop::sample::select(vec![1u64, 2, 3, 5, u64::MAX]),
            prop::sample::select(vec![1usize, 3, usize::MAX]),
        ),
        prop::sample::select(vec![1u64, 2, 3, 7, 64]),
        0usize..3,
        any::<bool>(),
    )
        .prop_map(
            |(query, options, lines, cols, (row_budget, max_matches), chunk, evict, upper)| {
                let needle: Vec<&str> = query.clone();
                let lines: Vec<Vec<&str>> = lines
                    .into_iter()
                    .map(|(mut line, inserts)| {
                        for at in inserts {
                            let at = usize::from(at) % (line.len() + 1);
                            let piece: Vec<&str> = if upper {
                                needle
                                    .iter()
                                    .map(|g| match *g {
                                        "a" => "A",
                                        "b" => "B",
                                        "k" => "K",
                                        "s" => "S",
                                        "x" => "X",
                                        other => other,
                                    })
                                    .collect()
                            } else {
                                needle.clone()
                            };
                            line.splice(at..at, piece);
                        }
                        line
                    })
                    .collect();
                FindCase {
                    query: query.concat(),
                    options,
                    rows: layout(&lines, cols),
                    lines: lines.iter().map(|line| line.concat()).collect(),
                    row_budget,
                    max_matches,
                    chunk,
                    evict,
                }
            },
        )
}

proptest! {
    #[test]
    fn fast_find_matches_reference_on_seeded_screens(case in seeded_case()) {
        check_case(&case).map_err(TestCaseError::fail)?;
    }

    #[test]
    fn fast_find_matches_reference_on_arbitrary_bytes(data in prop::collection::vec(any::<u8>(), 0..512)) {
        check_bytes(&data).map_err(TestCaseError::fail)?;
    }

    #[test]
    fn fast_ranges_match_reference_on_any_text(
        query in "\\PC{1,4}",
        text in "\\PC{0,64}",
        options in options(),
    ) {
        let fast = Matcher::new(&query, options);
        let slow = ReferenceMatcher::new(&query, options);
        match (fast, slow) {
            (Ok(Some(fast)), Ok(Some(slow))) => {
                let got: Vec<_> = fast.ranges(&text).collect();
                let want: Vec<_> = slow.ranges(&text).collect();
                prop_assert_eq!(got, want);
            }
            (Err(a), Err(b)) => prop_assert_eq!(a, b),
            (a, b) => prop_assert!(false, "compile differs: {:?} {:?}", a.is_ok(), b.is_ok()),
        }
    }

    #[test]
    fn fast_ranges_match_reference_on_ascii_case_mixes(
        query in "[aAbBkKsS ]{1,5}",
        text in "[aAbBkKsS \u{212A}\u{17F}]{0,80}",
        case_sensitive in any::<bool>(),
    ) {
        let options = FindOptions { case_sensitive, ..Default::default() };
        let fast = Matcher::new(&query, options).unwrap().unwrap();
        let slow = ReferenceMatcher::new(&query, options).unwrap().unwrap();
        let got: Vec<_> = fast.ranges(&text).collect();
        let want: Vec<_> = slow.ranges(&text).collect();
        prop_assert_eq!(got, want);
    }
}

/// Each line's characters, one grapheme each.
fn graphemes<'a>(text: &[&'a str]) -> Vec<Vec<&'a str>> {
    text.iter().map(|line| line.split("").filter(|g| !g.is_empty()).collect()).collect()
}

#[test]
fn edge_cases_match_reference() {
    let cases: &[(&str, &[&str])] = &[
        ("", &["anything"]),
        ("needle longer than the line", &["needle"]),
        ("aa", &["aaaaa", "aAaA", "a"]),
        ("k", &["k K \u{212A}", "KKK"]),
        ("s", &["\u{17F}s S"]),
        ("ab", &["xxxxxxxa", "bxxxxxxx"]),
        (" ", &["   ", ""]),
        ("\u{4E2D}", &["a\u{4E2D}\u{4E2D}\u{4E2D}"]),
    ];
    for &(query, text) in cases {
        for cols in [2, 3, 8] {
            for case_sensitive in [false, true] {
                for whole_word in [false, true] {
                    let split = graphemes(text);
                    let case = FindCase {
                        query: query.to_owned(),
                        options: FindOptions { case_sensitive, whole_word, regex: false },
                        rows: layout(&split, cols),
                        lines: text.iter().map(|line| (*line).to_owned()).collect(),
                        row_budget: 2,
                        max_matches: usize::MAX,
                        chunk: 1,
                        evict: 0,
                    };
                    if let Err(why) = check_case(&case) {
                        panic!("{why}");
                    }
                }
            }
        }
    }
}

/// Every input the fuzz target ever failed on (`fuzz/` writes them to
/// `tests/fuzz_regressions/find_differential/`), replayed through the same property.
#[test]
fn fuzz_regressions_replay() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fuzz_regressions/find_differential");
    let Ok(entries) = std::fs::read_dir(&dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.file_name().is_some_and(|name| name.to_string_lossy().starts_with('.')) {
            continue;
        }
        let data = std::fs::read(&path).unwrap();
        if let Err(why) = check_bytes(&data) {
            panic!("fuzz regression {} fails: {why}", path.display());
        }
    }
}
