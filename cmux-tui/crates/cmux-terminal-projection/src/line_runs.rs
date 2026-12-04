//! Settled lines as a reset writes them at one view's width, kept as runs
//! of consecutive lines (by the host row each starts at, absolute).
//!
//! A reset from older rows (the reader scrolling up, [`crate::View::load_older`])
//! writes the rows it has not written before, then each run it has, from
//! the line it starts at to the run's end, in one copy. Its cost is the new
//! rows plus a copy of the rest, not a lookup and a check per line: the
//! oldest step at 100k host rows was 35 ms walking 50,000 cached lines one
//! by one (`tests/bench.rs`, `scrolling_up_after_a_rotation`).

/// Consecutive settled lines: host rows `from..to` (absolute).
struct Run {
    from: u64,
    to: u64,
    bytes: Vec<u8>,
    /// Per line: its first host row, its offset in `bytes`, and the phone
    /// rows of the lines before it in the run.
    lines: Vec<(u64, usize, u64)>,
    rows: u64,
}

/// What a reset copies from a run: the bytes from a line to the run's end,
/// the phone rows they make, and the host row after the run.
pub struct Cached<'a> {
    pub bytes: &'a [u8],
    pub rows: u64,
    pub to: u64,
}

#[derive(Default)]
pub struct LineRuns {
    /// By `from`, not overlapping.
    runs: Vec<Run>,
}

impl LineRuns {
    pub fn clear(&mut self) {
        self.runs.clear();
    }

    /// Forgets runs whose rows all left the scrollback (`base`: the first
    /// host row it still holds). A run that starts below `base` keeps its
    /// later lines; its older ones are never asked for.
    pub fn drop_before(&mut self, base: u64) {
        self.runs.retain(|run| run.to > base);
    }

    /// Bytes cached in runs that end past host row `at`: what a reset from
    /// `at` copies at most (its output reserves it once, not by doubling).
    pub fn bytes_from(&self, at: u64) -> usize {
        self.runs.iter().filter(|run| run.to > at).map(|run| run.bytes.len()).sum()
    }

    /// The cached lines from the line starting at host row `at` to its run's end.
    pub fn find(&self, at: u64) -> Option<Cached<'_>> {
        let run = self.runs.get(self.run_at(at)?)?;
        let i = run.lines.binary_search_by_key(&at, |line| line.0).ok()?;
        let &(_, offset, rows_before) = run.lines.get(i)?;
        Some(Cached {
            bytes: run.bytes.get(offset..)?,
            rows: run.rows.saturating_sub(rows_before),
            to: run.to,
        })
    }

    /// Keeps the line of host rows `at..to`, written as `bytes` (`rows` phone rows).
    pub fn push(&mut self, at: u64, to: u64, bytes: &[u8], rows: u64) {
        if let Some(i) = self.run_at(at) {
            // Rows a cached run covers, not at one of its lines' starts:
            // the run is not this content's.
            self.runs.remove(i);
        }
        // A run that ends where this line starts takes it.
        let next = self.runs.partition_point(|run| run.from < at);
        let joins =
            next.checked_sub(1).filter(|&i| self.runs.get(i).is_some_and(|run| run.to == at));
        let i = joins.unwrap_or_else(|| {
            let run = Run { from: at, to: at, bytes: Vec::new(), lines: Vec::new(), rows: 0 };
            self.runs.insert(next, run);
            next
        });
        let Some(run) = self.runs.get_mut(i) else { return };
        run.lines.push((at, run.bytes.len(), run.rows));
        run.bytes.extend_from_slice(bytes);
        run.rows = run.rows.saturating_add(rows);
        run.to = to;
        // A run grown into the next one's rows: the next one's are stale.
        let after = i.saturating_add(1);
        while self.runs.get(after).is_some_and(|next| next.from < to) {
            self.runs.remove(after);
        }
    }

    /// The run covering host row `at`.
    fn run_at(&self, at: u64) -> Option<usize> {
        let i = self.runs.partition_point(|run| run.from <= at).checked_sub(1)?;
        self.runs.get(i).is_some_and(|run| at < run.to).then_some(i)
    }
}

#[cfg(test)]
#[path = "line_runs_tests.rs"]
mod tests;
