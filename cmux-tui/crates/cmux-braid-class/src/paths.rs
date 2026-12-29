//! The paths each class rides (RFD 0164: input on the best two, interactive on the short
//! path, bulk on the fat ones).

use std::time::Duration;

use crate::Class;

/// What [`paths_for`] needs to know about one path. Callers fill it from their path set
/// (`cmux_braid_path::PathStats`, the phone link's `Paths`, cmux-wg's mesh paths).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PathView<Id> {
    pub id: Id,
    /// The path answers (alive in `Selector` terms).
    pub alive: bool,
    /// Smoothed round trip; `None` until measured.
    pub rtt: Option<Duration>,
    /// Estimated send rate in bytes per second; `None` until measured.
    pub capacity: Option<u64>,
}

/// The most paths a [`Pick`] holds: cmux-wg's mesh keeps at most eight per peer, the
/// widest path set any link has. A fixed array keeps the hot path allocation-free.
pub const MAX_PICK: usize = 8;

/// The paths a class sends on, best first.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Pick<Id> {
    ids: [Option<Id>; MAX_PICK],
    len: u8,
}

impl<Id: Copy> Pick<Id> {
    fn new() -> Self {
        Self { ids: [None; MAX_PICK], len: 0 }
    }

    #[inline]
    fn push(&mut self, id: Id) {
        let idx = usize::from(self.len);
        if let Some(slot) = self.ids.get_mut(idx) {
            *slot = Some(id);
            self.len = self.len.saturating_add(1);
        }
    }

    /// The best path, if any is alive.
    pub fn first(&self) -> Option<Id> {
        let [first, ..] = self.ids;
        first
    }

    pub fn iter(&self) -> impl Iterator<Item = Id> + '_ {
        self.ids.iter().take(usize::from(self.len)).flatten().copied()
    }

    pub fn len(&self) -> usize {
        usize::from(self.len)
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }
}

/// Returns `true` iff `candidate` has strictly lower RTT than `current`.
/// Measured RTTs always beat unmeasured (`None`) ones; ties keep the earlier path.
#[inline]
fn rtt_strictly_better(candidate: Option<Duration>, current: Option<Duration>) -> bool {
    match (candidate, current) {
        (Some(a), Some(b)) => a < b,
        (Some(_), None) => true,
        (None, _) => false,
    }
}

/// Single-pass lowest-RTT selection of a single live path.
fn pick_best_one_rtt<Id: Copy>(paths: &[PathView<Id>]) -> Pick<Id> {
    let mut best: Option<(Option<Duration>, Id)> = None;
    for path in paths {
        if !path.alive {
            continue;
        }
        let replace = match best {
            None => true,
            Some((best_rtt, _)) => rtt_strictly_better(path.rtt, best_rtt),
        };
        if replace {
            best = Some((path.rtt, path.id));
        }
    }
    let mut pick = Pick::new();
    if let Some((_, id)) = best {
        pick.push(id);
    }
    pick
}

/// Single-pass lowest-RTT selection of the best two live paths.
fn pick_best_two_rtt<Id: Copy>(paths: &[PathView<Id>]) -> Pick<Id> {
    let mut first: Option<(Option<Duration>, Id)> = None;
    let mut second: Option<(Option<Duration>, Id)> = None;
    for path in paths {
        if !path.alive {
            continue;
        }
        match first {
            None => {
                first = Some((path.rtt, path.id));
            }
            Some((first_rtt, _)) if rtt_strictly_better(path.rtt, first_rtt) => {
                second = first;
                first = Some((path.rtt, path.id));
            }
            Some(_) => {
                let replace_second = match second {
                    None => true,
                    Some((second_rtt, _)) => rtt_strictly_better(path.rtt, second_rtt),
                };
                if replace_second {
                    second = Some((path.rtt, path.id));
                }
            }
        }
    }
    let mut pick = Pick::new();
    if let Some((_, id)) = first {
        pick.push(id);
    }
    if let Some((_, id)) = second {
        pick.push(id);
    }
    pick
}

/// Single-pass top-`MAX_PICK` highest-capacity selection (ties keep caller order).
fn pick_bulk_capacity<Id: Copy>(paths: &[PathView<Id>]) -> Pick<Id> {
    let mut top: [(u64, Option<Id>); MAX_PICK] = [(0, None); MAX_PICK];
    let mut len: usize = 0;

    for path in paths {
        if !path.alive {
            continue;
        }
        let cap = path.capacity.unwrap_or(0);
        if len == MAX_PICK
            && let Some(&(last_cap, _)) = top.last()
            && cap <= last_cap
        {
            continue;
        }

        // Find the first slot whose capacity is strictly less than `cap` so ties keep caller order.
        let mut insert_at = len;
        for (idx, &(slot_cap, _)) in top.iter().take(len).enumerate() {
            if cap > slot_cap {
                insert_at = idx;
                break;
            }
        }

        if insert_at < MAX_PICK {
            let new_len = if len < MAX_PICK { len.saturating_add(1) } else { MAX_PICK };
            let shift_end = new_len.saturating_sub(1);
            if insert_at < shift_end {
                top.copy_within(insert_at..shift_end, insert_at.saturating_add(1));
            }
            if let Some(slot) = top.get_mut(insert_at) {
                *slot = (cap, Some(path.id));
            }
            len = new_len;
        }
    }

    let mut pick = Pick::new();
    for &(_, id) in top.iter().take(len) {
        if let Some(id) = id {
            pick.push(id);
        }
    }
    pick
}

/// The paths `class` sends on, best first, from `paths` (dead ones are skipped). Every
/// supplied path is considered, however many there are.
///
/// - Input: the two lowest-RTT paths (each keystroke on both; first copy wins).
/// - State and Ordered: the lowest-RTT path.
/// - Bulk: every live path (up to [`MAX_PICK`]), most capacity first, to stripe over.
///
/// An unmeasured round trip sorts after every measured one, unmeasured capacity after every
/// measured one. Ties keep the caller's order, so a caller that lists its current path
/// first stays on it.
pub fn paths_for<Id: Copy>(class: Class, paths: &[PathView<Id>]) -> Pick<Id> {
    match class {
        Class::Bulk => pick_bulk_capacity(paths),
        Class::Input => pick_best_two_rtt(paths),
        Class::State | Class::Ordered => pick_best_one_rtt(paths),
    }
}

#[cfg(test)]
#[path = "paths_tests.rs"]
mod tests;
