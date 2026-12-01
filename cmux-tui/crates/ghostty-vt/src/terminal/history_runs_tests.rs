//! A whole-history read (Cmd-F's row fetch over every retained row,
//! copy-all, a scrollback page walk) costs lookups linear in the history's
//! pages, not two a row; and the runs read every row the same as a lookup
//! per row, on random screens and after a reflowing resize (RFD 0199,
//! section 10).

use std::time::Instant;

use super::*;
use crate::ScreenRowText;

/// A terminal of `cols` columns holding about `lines` rows of history.
fn filled(cols: u16, lines: usize) -> Terminal {
    let mut term = Terminal::new(cols, 50, 1 << 31, Callbacks::default()).unwrap();
    let mut chunk = String::new();
    for index in 0..lines {
        chunk.push_str(&format!(
            "\x1b[1;3{}m{index:07}\x1b[0m cargo build: compiling crate-{} v0.{}.0 \
             \x1b[33mwarning\x1b[0m: unused\r\n",
            index % 8,
            index % 977,
            index % 31
        ));
        if chunk.len() > 1 << 20 {
            term.vt_write(chunk.as_bytes());
            chunk.clear();
        }
    }
    term.vt_write(chunk.as_bytes());
    term
}

fn screen_total(term: &Terminal) -> u64 {
    term.scrollback_rows() as u64 + u64::from(term.rows())
}

/// Every lookup's count and the page-list hops libghostty-vt walked for
/// them: a lookup on the page at ordinal `i` walks `i` hops from the first.
struct Cost {
    lookups: u64,
    hops: u64,
    pages: u64,
}

fn measure<T>(term: &Terminal, read: impl FnOnce() -> T) -> (T, Cost) {
    // Page ordinals, top to bottom, from one lookup a row.
    let mut ordinal = HashMap::new();
    for row in 0..screen_total(term) {
        let node = term.grid_ref(sys::GHOSTTY_POINT_TAG_SCREEN, 0, row).unwrap().node as usize;
        let next = ordinal.len() as u64;
        ordinal.entry(node).or_insert(next);
    }
    HISTORY_GRID_LOOKUPS.with(|lookups| lookups.set(0));
    GRID_LOOKUPS.with(|lookups| lookups.set(0));
    LOOKUP_NODES.with(|nodes| *nodes.borrow_mut() = Some(Vec::new()));
    let out = read();
    let nodes = LOOKUP_NODES.with(|nodes| nodes.borrow_mut().take()).unwrap();
    let lookups =
        HISTORY_GRID_LOOKUPS.with(std::cell::Cell::get) + GRID_LOOKUPS.with(std::cell::Cell::get);
    let hops = nodes.iter().map(|node| ordinal[node]).sum();
    (out, Cost { lookups, hops, pages: ordinal.len() as u64 })
}

/// The whole history in the daemon's 8 192-row pages.
fn read_history(term: &Terminal) -> Vec<Vec<Cell>> {
    let total = term.history_rows();
    let mut rows = Vec::new();
    let mut start = 0;
    while start < total {
        rows.extend(term.styled_history_rows(start, 8_192).unwrap());
        start += 8_192;
    }
    rows
}

fn per_row_screen(term: &Terminal) -> Vec<ScreenRowText> {
    (0..screen_total(term)).map_while(|row| term.screen_row_text(row)).collect()
}

#[test]
fn history_whole_read_looks_up_each_page_not_each_row() {
    for lines in [10_000, 100_000] {
        let term = filled(200, lines);
        let total = screen_total(&term);
        let calls = u64::from(term.history_rows()).div_ceil(8_192);

        let (rows, styled) = measure(&term, || read_history(&term));
        assert_eq!(rows.len() as u64, u64::from(term.history_rows()));
        // A correct guess of a page's length costs two lookups (its last row
        // on the page, the next off); the first page of each call gallops.
        assert!(
            styled.lookups <= 3 * styled.pages + 24 * calls,
            "styled history of {total} rows on {} pages: {} lookups",
            styled.pages,
            styled.lookups
        );

        let (rows, screen) = measure(&term, || term.screen_rows_text(0, total));
        assert_eq!(rows.len() as u64, total);
        assert!(
            screen.lookups <= 3 * screen.pages + 24,
            "screen rows of {total} rows on {} pages: {} lookups",
            screen.pages,
            screen.lookups
        );
        // Each lookup walks at most every page, so the hops stay quadratic
        // in pages only (the bound a cursor in the fork would flatten), and
        // under the rows x pages a lookup per row walked.
        let pages = screen.pages;
        assert!(screen.hops <= 2 * pages * pages, "{} hops on {pages} pages", screen.hops);
        assert!(screen.hops * 20 < total * pages, "{} hops for {total} rows", screen.hops);
    }
}

/// xorshift64*: a reproducible stream with no dependency.
struct Rng(u64);

impl Rng {
    fn below(&mut self, n: u64) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D) % n
    }
}

const PIECES: &[&str] =
    &["a", "Z", "0", " ", "  ", "橋", "界", "😀", "e\u{301}", "\t", "-", "\x1b[1m", "\x1b[0m"];

fn random_screen(rng: &mut Rng, cols: u16, rows: u16) -> Terminal {
    let mut term = Terminal::new(cols, rows, 8 << 20, Callbacks::default()).unwrap();
    for _ in 0..200 + rng.below(3_000) {
        let mut line = String::new();
        for _ in 0..rng.below(u64::from(cols) * 3) {
            line.push_str(PIECES[rng.below(PIECES.len() as u64) as usize]);
        }
        line.push_str("\r\n");
        term.vt_write(line.as_bytes());
    }
    term
}

fn assert_runs_match_rows(term: &Terminal, case: &str, rng: &mut Rng) {
    let total = screen_total(term);
    let whole = per_row_screen(term);
    assert_eq!(term.screen_rows_text(0, total + 3), whole, "{case}: every row");
    for _ in 0..8 {
        let first = rng.below(total + 2);
        let last = first + rng.below(total + 2 - first + 1);
        let want: Vec<_> = (first..last).map_while(|row| term.screen_row_text(row)).collect();
        assert_eq!(term.screen_rows_text(first, last), want, "{case}: rows {first}..{last}");
    }
    // Each run's width flag is the per-row check it replaces.
    let cols = term.cols();
    let history = term.history_rows();
    for run in term.history_row_runs(0, history).unwrap() {
        for offset in 0..run.len {
            let y = run.start + u32::from(offset);
            let first = term.history_grid_ref(0, y).unwrap();
            let wide = cols == 1
                || term.history_grid_ref(cols - 1, y).is_ok_and(|last| {
                    last.node == first.node && last.y == first.y && last.x == cols - 1
                });
            assert_eq!(run.wide, wide, "{case}: history row {y}'s width");
        }
    }
    let styled = term.styled_history_rows(0, u16::try_from(history.min(8_192)).unwrap());
    let oracle = term.styled_history_rows_per_cell(0, u16::try_from(history.min(8_192)).unwrap());
    assert_eq!(styled.unwrap(), oracle.unwrap(), "{case}: styled history");
}

#[test]
fn history_runs_read_the_same_as_a_lookup_per_row_on_random_screens() {
    let mut rng = Rng(0x9E37_79B9_7F4A_7C15);
    for case in 0..24 {
        let cols = 1 + rng.below(160) as u16;
        let rows = 1 + rng.below(40) as u16;
        let mut term = random_screen(&mut rng, cols, rows);
        assert_runs_match_rows(&term, &format!("case {case} at {cols}x{rows}"), &mut rng);
        // A resize reflows: pages of another width, rewrapped lines.
        let (new_cols, new_rows) = (1 + rng.below(200) as u16, 1 + rng.below(40) as u16);
        term.resize(new_cols, new_rows, 8, 16).unwrap();
        let case = format!("case {case} resized to {new_cols}x{new_rows}");
        assert_runs_match_rows(&term, &case, &mut rng);
    }
}

/// Before -> after in one harness: the whole history read at 1k, 10k and
/// 100k rows of a 200-column terminal, styled (the daemon's 8 192-row
/// `read-scrollback` pages) and as Cmd-F's screen rows. Before: the
/// bisection over page nodes plus a width lookup a run (styled), a row
/// lookup pair a row (screen rows). Measured on a loaded 96-core lane at
/// 100k rows (433 pages): screen rows 200 002 -> 876 lookups, 43.2M -> 187k
/// hops, the lookups alone 140 ms -> 0.7 ms, the read 1 571 -> 1 452 ms
/// (the cell reads both share are the rest); styled 4 265 -> 993 lookups,
/// 922k -> 215k hops. Run:
/// `cargo test -p ghostty-vt --lib history_whole_read_bench -- --ignored --nocapture`
#[test]
#[ignore = "bench: run with --ignored --nocapture"]
fn history_whole_read_bench() {
    // Before and after run in turn, five times each: the least of each, in
    // ms, so a busy host slows both alike.
    let ms = |old: &dyn Fn(), new: &dyn Fn()| {
        let time = |read: &dyn Fn()| {
            let started = Instant::now();
            read();
            started.elapsed().as_secs_f64() * 1e3
        };
        (0..5).fold((f64::MAX, f64::MAX), |(o, n), _| (o.min(time(old)), n.min(time(new))))
    };
    for lines in [1_000, 10_000, 100_000] {
        let term = filled(200, lines);
        let total = screen_total(&term);
        FORCE_BISECT_RUNS.with(|force| force.set(true));
        let (old, old_cost) = measure(&term, || read_history(&term));
        FORCE_BISECT_RUNS.with(|force| force.set(false));
        let (new, new_cost) = measure(&term, || read_history(&term));
        let bisect = |on: bool| FORCE_BISECT_RUNS.with(|force| force.set(on));
        let (old_ms, new_ms) = ms(
            &|| {
                bisect(true);
                drop(read_history(&term));
                bisect(false);
            },
            &|| drop(read_history(&term)),
        );
        assert_eq!(old, new);
        println!(
            "styled history {total} rows, {} pages: lookups {} -> {}, hops {} -> {}, \
             {old_ms:.1} ms -> {new_ms:.1} ms",
            new_cost.pages, old_cost.lookups, new_cost.lookups, old_cost.hops, new_cost.hops
        );

        let (old, old_cost) = measure(&term, || per_row_screen(&term));
        let (new, new_cost) = measure(&term, || term.screen_rows_text(0, total));
        let (old_ms, new_ms) =
            ms(&|| drop(per_row_screen(&term)), &|| drop(term.screen_rows_text(0, total)));
        assert_eq!(old, new);
        // The row lookups alone, without the cell reads both paths share.
        let tag = sys::GHOSTTY_POINT_TAG_SCREEN;
        let end = u32::try_from(total).unwrap();
        let (old_walk_ms, new_walk_ms) = ms(
            &|| {
                for row in 0..total {
                    assert!(term.grid_ref(tag, 0, row).is_some());
                    assert!(term.grid_ref(tag, 199, row).is_some());
                }
            },
            &|| drop(term.row_runs(tag, 0, end).unwrap()),
        );
        println!("row lookups    {total} rows: {old_walk_ms:.2} ms -> {new_walk_ms:.3} ms");
        println!(
            "screen rows    {total} rows, {} pages: lookups {} -> {}, hops {} -> {}, \
             {old_ms:.1} ms -> {new_ms:.1} ms",
            new_cost.pages, old_cost.lookups, new_cost.lookups, old_cost.hops, new_cost.hops
        );
    }
}
