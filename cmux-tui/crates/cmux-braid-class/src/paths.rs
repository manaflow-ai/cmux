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
    len: usize,
}

impl<Id: Copy> Pick<Id> {
    fn new() -> Self {
        Self { ids: [None; MAX_PICK], len: 0 }
    }

    fn push(&mut self, id: Id) {
        if let Some(slot) = self.ids.get_mut(self.len) {
            *slot = Some(id);
            self.len = self.len.saturating_add(1);
        }
    }

    /// The best path, if any is alive.
    pub fn first(&self) -> Option<Id> {
        self.ids.first().copied().flatten()
    }

    pub fn iter(&self) -> impl Iterator<Item = Id> + '_ {
        self.ids.iter().take(self.len).filter_map(|id| *id)
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }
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
        Class::Bulk => pick_bulk(paths),
        _ if class.duplicates() => pick_two_lowest_rtt(paths),
        _ => pick_one_lowest_rtt(paths),
    }
}

fn pick_one_lowest_rtt<Id: Copy>(paths: &[PathView<Id>]) -> Pick<Id> {
    let mut best_rtt = u128::MAX;
    let mut best_id: Option<Id> = None;
    for path in paths {
        if !path.alive {
            continue;
        }
        let rtt = path.rtt.map_or(u128::MAX, |rtt| rtt.as_nanos());
        if best_id.is_none() || rtt < best_rtt {
            best_rtt = rtt;
            best_id = Some(path.id);
        }
    }
    let mut pick = Pick::new();
    if let Some(id) = best_id {
        pick.push(id);
    }
    pick
}

fn pick_two_lowest_rtt<Id: Copy>(paths: &[PathView<Id>]) -> Pick<Id> {
    let mut first_rtt = u128::MAX;
    let mut first_id: Option<Id> = None;
    let mut second_rtt = u128::MAX;
    let mut second_id: Option<Id> = None;
    for path in paths {
        if !path.alive {
            continue;
        }
        let rtt = path.rtt.map_or(u128::MAX, |rtt| rtt.as_nanos());
        if first_id.is_none() || rtt < first_rtt {
            second_rtt = first_rtt;
            second_id = first_id;
            first_rtt = rtt;
            first_id = Some(path.id);
        } else if second_id.is_none() || rtt < second_rtt {
            second_rtt = rtt;
            second_id = Some(path.id);
        }
    }
    let mut pick = Pick::new();
    if let Some(id) = first_id {
        pick.push(id);
    }
    if let Some(id) = second_id {
        pick.push(id);
    }
    pick
}

fn pick_bulk<Id: Copy>(paths: &[PathView<Id>]) -> Pick<Id> {
    // Higher capacity is better; ties keep the earliest path in caller order.
    let mut caps = [0_u64; MAX_PICK];
    let mut pick = Pick::new();
    for path in paths {
        if !path.alive {
            continue;
        }
        let cap = path.capacity.unwrap_or(0);
        if pick.len == MAX_PICK && caps.last().is_none_or(|&worst| cap <= worst) {
            continue;
        }
        let mut pos = pick.len;
        for (i, &existing) in caps.iter().take(pick.len).enumerate() {
            if cap > existing {
                pos = i;
                break;
            }
        }
        let new_len = (pick.len.saturating_add(1)).min(MAX_PICK);
        let mut idx = new_len.saturating_sub(1);
        while idx > pos {
            let prev = idx.saturating_sub(1);
            if let Some(&c) = caps.get(prev)
                && let Some(dst) = caps.get_mut(idx)
            {
                *dst = c;
            }
            if let Some(&id) = pick.ids.get(prev)
                && let Some(dst) = pick.ids.get_mut(idx)
            {
                *dst = id;
            }
            idx = prev;
        }
        if let Some(dst) = caps.get_mut(pos) {
            *dst = cap;
        }
        if let Some(dst) = pick.ids.get_mut(pos) {
            *dst = Some(path.id);
        }
        pick.len = new_len;
    }
    pick
}

#[cfg(test)]
#[path = "paths_tests.rs"]
mod tests;
