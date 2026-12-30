//! A small line diff, so `cmux customize diff` and the GUI show what a
//! draft changed without a dependency or a `git` on PATH.

use std::fmt::Write as _;

/// Past this many lines on either side the diff says so instead of
/// computing (a customization file is small; a pasted bundle is not).
const MAX_LINES: usize = 4000;
const CONTEXT: usize = 3;
/// Sentinel marking an unreachable diagonal in Myers trace storage (`MAX_LINES < u16::MAX`).
const UNREACHABLE: u16 = u16::MAX;

#[derive(Clone, Copy)]
enum Op<'a> {
    Same(&'a str),
    Removed(&'a str),
    Added(&'a str),
}

impl Op<'_> {
    fn changed(&self) -> bool {
        !matches!(self, Op::Same(_))
    }
}

/// A unified diff of two texts, without the `---`/`+++` header. `None` when
/// they are equal.
pub fn unified(old: &str, new: &str) -> Option<String> {
    if old == new {
        return None;
    }
    let a: Vec<&str> = old.lines().collect();
    let b: Vec<&str> = new.lines().collect();
    if a.len() > MAX_LINES || b.len() > MAX_LINES {
        return Some(format!(
            "@@ {} lines became {} lines (too long to show) @@\n",
            a.len(),
            b.len()
        ));
    }
    let ops = edit_script(&a, &b);
    let mut out = String::new();
    // A hunk is a run of ops in which no two changes are more than
    // CONTEXT * 2 equal lines apart, with CONTEXT lines around it.
    // Track `(first_change, last_change, first_old_line, first_new_line)` in one pass
    // without allocating auxiliary `numbered` or `changes` vectors.
    let mut group: Option<(usize, usize, usize, usize)> = None;
    let flush =
        |first: usize, last: usize, first_old: usize, first_new: usize, out: &mut String| {
            let start = first.saturating_sub(CONTEXT);
            let end = last.saturating_add(CONTEXT).saturating_add(1).min(ops.len());
            let hunk = ops.get(start..end).unwrap_or_default();
            // Every op in `start..first` is `Op::Same` (otherwise it would have been merged
            // into this hunk), so both 1-based line numbers step back by `first - start`.
            let lead = first.saturating_sub(start);
            let old_start = first_old.saturating_sub(lead);
            let new_start = first_new.saturating_sub(lead);
            let mut old_count = 0usize;
            let mut new_count = 0usize;
            for op in hunk {
                match op {
                    Op::Same(_) => {
                        old_count = old_count.saturating_add(1);
                        new_count = new_count.saturating_add(1);
                    }
                    Op::Removed(_) => old_count = old_count.saturating_add(1),
                    Op::Added(_) => new_count = new_count.saturating_add(1),
                }
            }
            // An empty side starts at the line before, as `diff -u` writes it.
            let at = |start: usize, count: usize| {
                if count == 0 { start.saturating_sub(1) } else { start }
            };
            let _ = writeln!(
                out,
                "@@ -{},{old_count} +{},{new_count} @@",
                at(old_start, old_count),
                at(new_start, new_count)
            );
            for op in hunk {
                let (sign, line) = match op {
                    Op::Same(line) => (' ', *line),
                    Op::Removed(line) => ('-', *line),
                    Op::Added(line) => ('+', *line),
                };
                out.push(sign);
                out.push_str(line);
                out.push('\n');
            }
        };

    let (mut old_line, mut new_line) = (1usize, 1usize);
    let max_gap = CONTEXT.saturating_mul(2).saturating_add(1);
    for (index, op) in ops.iter().enumerate() {
        if op.changed() {
            group = match group {
                Some((first, last, first_old, first_new))
                    if index.saturating_sub(last) <= max_gap =>
                {
                    Some((first, index, first_old, first_new))
                }
                Some((first, last, first_old, first_new)) => {
                    flush(first, last, first_old, first_new, &mut out);
                    Some((index, index, old_line, new_line))
                }
                None => Some((index, index, old_line, new_line)),
            };
        }
        match op {
            Op::Same(_) => {
                old_line = old_line.saturating_add(1);
                new_line = new_line.saturating_add(1);
            }
            Op::Removed(_) => old_line = old_line.saturating_add(1),
            Op::Added(_) => new_line = new_line.saturating_add(1),
        }
    }
    if let Some((first, last, first_old, first_new)) = group {
        flush(first, last, first_old, first_new, &mut out);
    }
    Some(out)
}

#[inline]
fn hash_line(line: &str) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in line.as_bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}

/// Shortest edit script over the lines between the common prefix and suffix using
/// Eugene Myers' `O((N + M) * D)` algorithm with compact `u16` parity-only trace
/// storage and 64-bit FNV-1a line hashes for fast inequality rejection.
fn edit_script<'a>(a: &[&'a str], b: &[&'a str]) -> Vec<Op<'a>> {
    let prefix = a.iter().zip(b).take_while(|(x, y)| x == y).count();
    let suffix = a
        .iter()
        .skip(prefix)
        .rev()
        .zip(b.iter().skip(prefix).rev())
        .take_while(|(x, y)| x == y)
        .count();
    let mid_a = a.get(prefix..a.len().saturating_sub(suffix)).unwrap_or_default();
    let mid_b = b.get(prefix..b.len().saturating_sub(suffix)).unwrap_or_default();
    let (n, m) = (mid_a.len(), mid_b.len());

    let mut ops = Vec::with_capacity(a.len().max(b.len()));
    ops.extend(a.iter().take(prefix).copied().map(Op::Same));

    if n == 0 {
        ops.extend(mid_b.iter().copied().map(Op::Added));
    } else if m == 0 {
        ops.extend(mid_a.iter().copied().map(Op::Removed));
    } else {
        myers_middle(mid_a, mid_b, &mut ops);
    }

    ops.extend(a.iter().skip(a.len().saturating_sub(suffix)).copied().map(Op::Same));
    ops
}

#[inline]
fn myers_choose_step(
    prev: &[u16],
    step: usize,
    idx: usize,
    n: usize,
    m: usize,
) -> Option<(usize, bool)> {
    // `down` (insert from `b`): arrives from `(step - 1, idx)` with `x = prev[idx]`, `y = py + 1`.
    let down_x = if idx < step {
        prev.get(idx).copied().filter(|&px| px != UNREACHABLE).and_then(|px| {
            let py = usize::from(px)
                .saturating_add(step.saturating_sub(1))
                .checked_sub(idx.saturating_mul(2))?;
            (py < m).then_some(usize::from(px))
        })
    } else {
        None
    };
    // `right` (delete from `a`): arrives from `(step - 1, idx - 1)` with `x = prev[idx - 1] + 1`.
    let right_x = if let Some(prev_idx) = idx.checked_sub(1) {
        prev.get(prev_idx)
            .copied()
            .filter(|&px| px != UNREACHABLE && usize::from(px) < n)
            .map(|px| usize::from(px).saturating_add(1))
    } else {
        None
    };
    // Prefer `down` on tie (`rx <= dx`), which places deletions before insertions
    // when backtracking (`-old` before `+new`).
    match (down_x, right_x) {
        (Some(dx), Some(rx)) => {
            if rx > dx {
                Some((rx, true))
            } else {
                Some((dx, false))
            }
        }
        (None, Some(rx)) => Some((rx, true)),
        (Some(dx), None) => Some((dx, false)),
        (None, None) => None,
    }
}

fn myers_middle<'a>(mid_a: &[&'a str], mid_b: &[&'a str], ops: &mut Vec<Op<'a>>) {
    let (n, m) = (mid_a.len(), mid_b.len());
    let max_d = n.saturating_add(m);
    let ha: Vec<u64> = mid_a.iter().map(|line| hash_line(line)).collect();
    let hb: Vec<u64> = mid_b.iter().map(|line| hash_line(line)).collect();

    let lines_eq =
        |x: usize, y: usize| -> bool { ha.get(x) == hb.get(y) && mid_a.get(x) == mid_b.get(y) };

    // Compact parity-only trace: step `d` stores `d + 1` reachable diagonals
    // `k = -d, -d + 2, ..., +d` at index `idx = (k + d) / 2`.
    let mut trace: Vec<u16> = Vec::with_capacity(64);
    let mut x0 = 0usize;
    while x0 < n && x0 < m && lines_eq(x0, x0) {
        x0 = x0.saturating_add(1);
    }
    trace.push(u16::try_from(x0).unwrap_or(UNREACHABLE));
    if x0 == n && x0 == m {
        ops.extend(mid_a.iter().copied().map(Op::Same));
        return;
    }

    let mut prev_start = 0usize;
    let mut found: Option<(usize, usize)> = None;

    'outer: for step in 1..=max_d {
        let cur_start = trace.len();
        trace.reserve(step.saturating_add(1));
        for idx in 0..=step {
            let prev = trace.get(prev_start..cur_start).unwrap_or_default();
            let Some((mut x, _)) = myers_choose_step(prev, step, idx, n, m) else {
                trace.push(UNREACHABLE);
                continue;
            };
            let Some(mut y) = x.saturating_add(step).checked_sub(idx.saturating_mul(2)) else {
                trace.push(UNREACHABLE);
                continue;
            };
            while x < n && y < m && lines_eq(x, y) {
                x = x.saturating_add(1);
                y = y.saturating_add(1);
            }
            trace.push(u16::try_from(x).unwrap_or(UNREACHABLE));
            if x == n && y == m {
                found = Some((step, idx));
                break 'outer;
            }
        }
        prev_start = cur_start;
    }

    let Some((found_d, mut idx)) = found else {
        ops.extend(mid_a.iter().copied().map(Op::Removed));
        ops.extend(mid_b.iter().copied().map(Op::Added));
        return;
    };

    let mut rev_ops: Vec<Op<'a>> = Vec::with_capacity(n.saturating_add(m));
    let mut cur_x = n;
    let mut cur_y = m;
    for step in (1..=found_d).rev() {
        let prev = trace.get(prev_start..prev_start.saturating_add(step)).unwrap_or_default();
        let Some((start_x, is_right)) = myers_choose_step(prev, step, idx, n, m) else {
            break;
        };
        while cur_x > start_x {
            cur_x = cur_x.saturating_sub(1);
            cur_y = cur_y.saturating_sub(1);
            if let Some(&line) = mid_a.get(cur_x) {
                rev_ops.push(Op::Same(line));
            }
        }
        if is_right {
            cur_x = cur_x.saturating_sub(1);
            if let Some(&line) = mid_a.get(cur_x) {
                rev_ops.push(Op::Removed(line));
            }
            idx = idx.saturating_sub(1);
        } else {
            cur_y = cur_y.saturating_sub(1);
            if let Some(&line) = mid_b.get(cur_y) {
                rev_ops.push(Op::Added(line));
            }
        }
        prev_start = prev_start.saturating_sub(step.saturating_sub(1));
    }
    while cur_x > 0 {
        cur_x = cur_x.saturating_sub(1);
        if let Some(&line) = mid_a.get(cur_x) {
            rev_ops.push(Op::Same(line));
        }
    }
    ops.extend(rev_ops.into_iter().rev());
}

#[cfg(test)]
#[path = "diff_tests.rs"]
mod tests;
