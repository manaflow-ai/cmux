//! The row-at-a-time feed (#84296) against the byte-at-a-time feed it replaced
//! ([`crate::feed_reference`]): the phone's segments and the whole terminal state must be equal
//! on random streams mixing ASCII runs, escapes, CJK and emoji, wraps at the right margin,
//! insert mode, scroll regions, tabs, the alternate screen and bytes split anywhere.
//! `PROPTEST_CASES` sets the case count (256 here; the scheduled fuzz job runs 100 000).

use proptest::prelude::*;

use crate::feed_reference::{FeedCase, PIECES, check_bytes, check_case};

fn piece() -> impl Strategy<Value = Vec<u8>> {
    prop_oneof![
        6 => (0..PIECES.len()).prop_map(|i| PIECES[i].to_vec()),
        // A printable ASCII run of any length: ends before, at and past the right margin.
        3 => prop::collection::vec(0x20u8..=0x7e, 1..40),
        1 => prop::collection::vec(any::<u8>(), 1..4),
    ]
}

fn case() -> impl Strategy<Value = FeedCase> {
    (
        (1usize..14, 1usize..7, 0usize..10),
        prop::option::of((1usize..20, 1usize..9)),
        prop::collection::vec(piece(), 0..80),
        prop::collection::vec(1usize..48, 1..4),
        any::<bool>(),
        prop::option::of(0.5f64..6.0),
    )
        .prop_map(|((cols, rows, history), viewport, pieces, chunks, paint_each, pan)| {
            FeedCase {
                cols,
                rows,
                history,
                viewport,
                bytes: pieces.concat(),
                chunks,
                paint_each,
                pan,
            }
        })
}

proptest! {
    #[test]
    fn fast_feed_matches_byte_at_a_time(case in case()) {
        check_case(&case).map_err(TestCaseError::fail)?;
    }

    #[test]
    fn fast_feed_matches_byte_at_a_time_on_arbitrary_bytes(
        data in prop::collection::vec(any::<u8>(), 0..600),
    ) {
        check_bytes(&data).map_err(TestCaseError::fail)?;
    }
}

/// The margins by hand: a run that fills the row exactly, one past it, autowrap off, insert
/// mode, a run into a scroll region's last row, tabs to the margin, and a wide glyph's halves
/// written over.
#[test]
fn margin_cases_match_byte_at_a_time() {
    let streams: &[&[u8]] = &[
        b"abcde",
        b"abcdef",
        b"abcdeabcdeabcde\r\nx",
        b"\x1b[?7labcdefghij\x1b[?7hxy",
        b"abc\x1b[4hXYZ\x1b[4lqrs",
        b"\x1b[2;3r\x1b[3;1Habcdefghijklmnop\x1b[r",
        b"\ta\tb\tc\td",
        "\u{4e2d}\u{6587}\u{4e2d}\r ab".as_bytes(),
        "ab\u{4e2d}\x1b[1;2HXY".as_bytes(),
        b"\x1b[1;5Habc\x08\x08zz",
        b"abcde\x1b[3bxy",
        b"\x1b(0qqqq\x1b(Bqq",
        b"\x1b[?1049habcdefghij\x1b[?1049lklmno",
    ];
    for &bytes in streams {
        for cols in [1, 2, 5, 6] {
            for chunks in [vec![1], vec![3], vec![64]] {
                let case = FeedCase {
                    cols,
                    rows: 3,
                    history: 4,
                    viewport: Some((4, 3)),
                    bytes: bytes.to_vec(),
                    chunks,
                    paint_each: true,
                    pan: None,
                };
                if let Err(why) = check_case(&case) {
                    panic!("{why}");
                }
            }
        }
    }
}

/// Every input the fuzz target ever failed on (`fuzz/` writes them to
/// `tests/fuzz_regressions/feed_differential/`), replayed through the same property.
#[test]
fn fuzz_regressions_replay() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fuzz_regressions/feed_differential");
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
