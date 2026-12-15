//! The find's worst cases, timed (`cargo test --release -p cmux-terminal-find --test
//! worst_case_bench -- --ignored --nocapture`); listed in scripts/measure/worst-case-inputs.md.
//! Each runs a whole find, paged as the daemon pages it, over 100 000 rows of 120 columns.

use std::time::Instant;

use cmux_terminal_find::{
    Cell, CellRole, FindOptions, MATCH_CAP, Matcher, RowCells, find_in_lines, scan_page,
};

const ROWS: usize = 100_000;
const COLS: usize = 120;

fn row(text: &str, wraps: bool) -> RowCells {
    let mut cells: Vec<Cell> =
        text.chars().map(|c| Cell { text: c.to_string(), role: CellRole::Narrow }).collect();
    cells.resize(COLS, Cell::default());
    RowCells { cells, wraps }
}

fn screen(line: impl Fn(usize) -> String, wraps: bool) -> Vec<RowCells> {
    (0..ROWS).map(|i| row(&line(i), wraps && i + 1 < ROWS)).collect()
}

fn find_all(query: &str, options: FindOptions, rows: &[RowCells]) -> (usize, u128) {
    let matcher = Matcher::new(query, options).unwrap().unwrap();
    let started = Instant::now();
    let mut before = Some(rows.len() as u64);
    let mut total = 0;
    while let Some(at) = before {
        let page = scan_page(&matcher, at, 5_000, MATCH_CAP - total, 512, |start, end| {
            rows[start as usize..end as usize].to_vec()
        });
        total += page.matches.len();
        before = if total >= MATCH_CAP { None } else { page.next_before };
    }
    (total, started.elapsed().as_micros())
}

#[test]
#[ignore = "bench"]
fn worst_case_inputs() {
    let log = |i: usize| {
        format!("{i:>8} INFO request handled path=/api/v1/items/{i} status=200 in {} ms", i % 97)
    };
    let plain = screen(log, false);
    let insensitive = FindOptions::default();
    let sensitive = FindOptions { case_sensitive: true, ..Default::default() };
    let report = |name: &str, (matches, micros): (usize, u128)| {
        println!("FINDBENCH {name}: {matches} matches, {:.2} ms", micros as f64 / 1e3);
    };
    report(
        "100k rows, needle not found, case-insensitive",
        find_all("needle-absent", insensitive, &plain),
    );
    report(
        "100k rows, needle not found, case-sensitive",
        find_all("needle-absent", sensitive, &plain),
    );
    report("100k rows, every line matches (capped)", find_all("INFO", insensitive, &plain));
    report("100k rows, first-byte hits everywhere, no match", find_all("ix", insensitive, &plain));
    let wrapped = screen(log, true);
    report(
        "100k rows soft-wrapped into one line, not found",
        find_all("needle-absent", insensitive, &wrapped),
    );
    let unicode =
        screen(|i| format!("{i:>8} \u{4E2D}\u{6587} caf\u{E9} \u{212A}elvin status=200"), false);
    report(
        "100k non-ASCII rows, regex fallback, not found",
        find_all("needle-absent", insensitive, &unicode),
    );
    report(
        "100k non-ASCII rows, every line matches (capped)",
        find_all("status", insensitive, &unicode),
    );
    let lines: Vec<String> = (0..ROWS).map(log).collect();
    let matcher = Matcher::new("needle-absent", insensitive).unwrap().unwrap();
    let started = Instant::now();
    let (found, _) = find_in_lines(&matcher, &lines, MATCH_CAP);
    report("100k plain lines, not found", (found.len(), started.elapsed().as_micros()));
}
