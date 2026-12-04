//! A row range of the history or the screen as runs of consecutive rows on
//! one page node: the page index a range read walks (RFD 0199, section 10).
//!
//! libghostty-vt resolves a point by walking the page list from its first
//! page, so every lookup costs a hop per page above the row. A read that
//! looked up each row (Cmd-F over the whole history, copy-all) made
//! rows x pages hops, quadratic in the history. Here a range is looked up
//! about twice per page instead: the rows of one page node are consecutive,
//! so when row `s` and row `s + k - 1` resolve to the same node `k - 1` rows
//! apart, every row between them is on that node at its offset. Standard
//! pages all hold the same number of rows, so the next page's length is
//! guessed from the last one and checked with two lookups (its last row on
//! the page, the row after it off); a wrong guess (a resized or split page)
//! falls back to galloping and bisection inside that page only.
//!
//! The probe at each page's end looks up the last column, so the same
//! lookup tells whether the page is as wide as the terminal (a page a
//! reflow has not reached yet is narrower): no extra lookup per run.
//!
//! Measured at 100k rows of 200 columns (433 pages), Cmd-F's whole-history
//! row fetch: 200 002 lookups and 43.2M page hops -> 876 lookups and 187k
//! hops; the lookups alone 140 ms -> 0.7 ms (`history_whole_read_bench`).
//! What this cannot remove without a cursor in libghostty-vt itself: each
//! lookup still walks from the first page, so the hops stay about pages^2.
//! A `ghostty_grid_ref_next_row` in the fork would make them pages.

use super::*;

/// The first guess at how many rows a page holds from a row, before any
/// page boundary has been seen: a gallop from here finds the boundary.
const FIRST_GUESS: u32 = 64;

/// Row `y`: its column-0 ref and whether its page has the terminal's width.
#[derive(Clone, Copy)]
struct Probe {
    first: sys::GhosttyGridRef,
    wide: bool,
}

impl Terminal {
    /// History rows `start..end` as runs of consecutive rows on one page.
    pub(super) fn history_row_runs(&self, start: u32, end: u32) -> Result<Vec<HistoryRowRun>> {
        self.row_runs(sys::GHOSTTY_POINT_TAG_HISTORY, start, end)
    }

    /// Rows `start..end` in `tag`'s coordinates (history or screen: both
    /// count from the first page) as runs on one page each, about two
    /// lookups a page.
    pub(super) fn row_runs(
        &self,
        tag: sys::GhosttyPointTag,
        start: u32,
        end: u32,
    ) -> Result<Vec<HistoryRowRun>> {
        let mut runs = Vec::new();
        let cols = self.cols();
        if end <= start || cols == 0 {
            return Ok(runs);
        }
        let mut s = start;
        let mut sp = self.row_probe(tag, cols, s)?;
        // Rows of the last whole page seen; 0 until a boundary is found.
        let mut page_rows = 0u32;
        loop {
            let left = end.saturating_sub(s);
            let on_page = page_rows.saturating_sub(u32::from(sp.first.y));
            let guess = if on_page > 0 { on_page } else { FIRST_GUESS }.clamp(1, left.max(1));
            let (len, next) = self.run_len(tag, cols, s, sp, guess, left)?;
            push_history_run(&mut runs, s, sp.first, sp.wide, u16::try_from(len).unwrap_or(0));
            let Some(next) = next else { break };
            page_rows = u32::from(sp.first.y).saturating_add(len);
            s = s.saturating_add(len);
            sp = next;
        }
        Ok(runs)
    }

    /// How many of rows `s..s + left` are on `sp`'s page, and the probe of
    /// the first row past them when that row is still in range.
    fn run_len(
        &self,
        tag: sys::GhosttyPointTag,
        cols: u16,
        s: u32,
        sp: Probe,
        guess: u32,
        left: u32,
    ) -> Result<(u32, Option<Probe>)> {
        // Row s + k - 1 is on sp's page, k - 1 rows below it.
        let on = |k: u32, p: &Probe| {
            p.first.node == sp.first.node
                && u32::from(p.first.y) == u32::from(sp.first.y).saturating_add(k.saturating_sub(1))
        };
        if left <= 1 {
            return Ok((left, None));
        }
        // `good` rows from s are known on the page; `bad` is the least k
        // known off it, with the probe of row s + bad - 1.
        let mut good = 1u32;
        let mut k = guess.clamp(2, left);
        let (mut bad, mut bad_probe) = loop {
            let p = self.row_probe(tag, cols, s.saturating_add(k).saturating_sub(1))?;
            if !on(k, &p) {
                break (k, p);
            }
            good = k;
            if good >= left {
                return Ok((left, None));
            }
            let q = self.row_probe(tag, cols, s.saturating_add(k))?;
            if !on(k.saturating_add(1), &q) {
                return Ok((k, Some(q)));
            }
            good = k.saturating_add(1);
            if good >= left {
                return Ok((left, None));
            }
            // The guess was short: gallop.
            k = k.saturating_mul(2).max(good.saturating_add(1)).min(left);
        };
        while bad.saturating_sub(good) > 1 {
            let mid = good.saturating_add(bad.saturating_sub(good) / 2);
            let p = self.row_probe(tag, cols, s.saturating_add(mid).saturating_sub(1))?;
            if on(mid, &p) {
                good = mid;
            } else {
                (bad, bad_probe) = (mid, p);
            }
        }
        // bad == good + 1: bad_probe is row s + good, the next page's first.
        Ok((good, Some(bad_probe)))
    }

    /// The bisection [`Self::history_row_runs`] replaced, kept for the
    /// bench's "before" (with its extra lookup a run for the width check).
    ///
    /// A history lookup walks the page list from the top of the history, so
    /// a lookup per row made a page of a long history cost a walk per row.
    /// The rows of one page node are consecutive, in order, so when rows
    /// `lo` and `hi` resolve to the same node `hi - lo` rows apart, every
    /// row between them is on that node too, at its offset. The range is
    /// bisected until each piece passes that check: a page of rows costs
    /// O(pages x log rows) lookups, not one per row.
    #[cfg(test)]
    pub(super) fn history_row_runs_bisect(
        &self,
        start: u32,
        end: u32,
    ) -> Result<Vec<HistoryRowRun>> {
        let mut runs = Vec::new();
        let Some(last) = end.checked_sub(1).filter(|last| *last >= start) else {
            return Ok(runs);
        };
        // Pieces still to place, newest first so `pop` takes the oldest:
        // (lo, hi, ref of lo, ref of hi). A piece places rows lo..hi (hi
        // excluded: it is the next piece's lo); the last row goes on after.
        let last_ref = self.history_grid_ref(0, last)?;
        let mut pending = Vec::new();
        if last > start {
            pending.push((start, last, self.history_grid_ref(0, start)?, last_ref));
        }
        while let Some((lo, hi, lo_ref, hi_ref)) = pending.pop() {
            let span = hi.saturating_sub(lo);
            let one_page = lo_ref.node == hi_ref.node
                && hi_ref.y >= lo_ref.y
                && u32::from(hi_ref.y.saturating_sub(lo_ref.y)) == span;
            if one_page || span <= 1 {
                // A one-page span is a difference of two u16 page rows.
                push_history_run(
                    &mut runs,
                    lo,
                    lo_ref,
                    true,
                    u16::try_from(span).unwrap_or(u16::MAX),
                );
            } else {
                let mid = lo.saturating_add(span / 2);
                let mid_ref = self.history_grid_ref(0, mid)?;
                pending.push((mid, hi, mid_ref, hi_ref));
                pending.push((lo, mid, lo_ref, mid_ref));
            }
        }
        push_history_run(&mut runs, last, last_ref, true, 1);
        let cols = self.cols();
        for run in &mut runs {
            run.wide = cols == 1
                || self.history_grid_ref(cols.saturating_sub(1), run.start).is_ok_and(|last| {
                    last.node == run.first.node
                        && last.y == run.first.y
                        && last.x == cols.saturating_sub(1)
                });
        }
        Ok(runs)
    }

    /// Looks row `y` up at its last column, so the one lookup also tells
    /// whether its page is as wide as the terminal; a narrower page (a
    /// reflow not done yet) takes a second lookup at column 0.
    fn row_probe(&self, tag: sys::GhosttyPointTag, cols: u16, y: u32) -> Result<Probe> {
        let last = cols.saturating_sub(1);
        match self.point_grid_ref(tag, last, y) {
            Ok(r) => Ok(Probe { first: sys::GhosttyGridRef { x: 0, ..r }, wide: true }),
            Err(error) if last == 0 => Err(error),
            Err(_) => Ok(Probe { first: self.point_grid_ref(tag, 0, y)?, wide: false }),
        }
    }

    /// The grid ref of (`x`, `y`) in `tag`'s coordinates.
    fn point_grid_ref(
        &self,
        tag: sys::GhosttyPointTag,
        x: u16,
        y: u32,
    ) -> Result<sys::GhosttyGridRef> {
        if tag == sys::GHOSTTY_POINT_TAG_HISTORY {
            return self.history_grid_ref(x, y);
        }
        let point = sys::GhosttyPoint {
            tag,
            value: sys::GhosttyPointValue { coordinate: sys::GhosttyPointCoordinate { x, y } },
        };
        let mut out = sys::GhosttyGridRef::default();
        #[cfg(test)]
        GRID_LOOKUPS.with(|lookups| lookups.set(lookups.get().saturating_add(1)));
        check(unsafe { sys::ghostty_terminal_grid_ref(self.raw, point, &mut out) })?;
        #[cfg(test)]
        record_lookup_node(&out);
        Ok(out)
    }
}

/// Appends `len` rows from row `start` (page ref `first`) to `runs`,
/// extending the last run when they continue it on the same page.
pub(super) fn push_history_run(
    runs: &mut Vec<HistoryRowRun>,
    start: u32,
    first: sys::GhosttyGridRef,
    wide: bool,
    len: u16,
) {
    if len == 0 {
        return;
    }
    if let Some(run) = runs.last_mut()
        && run.first.node == first.node
        && run.start.saturating_add(u32::from(run.len)) == start
        && run.first.y.checked_add(run.len) == Some(first.y)
    {
        run.len = run.len.saturating_add(len);
        return;
    }
    runs.push(HistoryRowRun { start, first, wide, len });
}

/// Consecutive rows on one page: row `start` is `first` (column 0), and row
/// `start + i` is the same page's row `first.y + i`. `wide`: the page has
/// the terminal's width, so every column of these rows is on its row.
pub(super) struct HistoryRowRun {
    pub(super) start: u32,
    pub(super) first: sys::GhosttyGridRef,
    pub(super) wide: bool,
    pub(super) len: u16,
}

/// Tests: note the page node a lookup resolved to, so a test can count the
/// hops libghostty-vt walked (a lookup walks one hop per page above it).
#[cfg(test)]
pub(super) fn record_lookup_node(grid_ref: &sys::GhosttyGridRef) {
    LOOKUP_NODES.with(|nodes| {
        if let Some(nodes) = nodes.borrow_mut().as_mut() {
            nodes.push(grid_ref.node as usize);
        }
    });
}

#[cfg(test)]
thread_local! {
    /// Tests: when `Some`, the page node of every grid lookup since.
    pub(super) static LOOKUP_NODES: std::cell::RefCell<Option<Vec<usize>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
#[path = "history_runs_tests.rs"]
mod tests;
