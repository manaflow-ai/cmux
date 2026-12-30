use std::collections::{HashMap, HashSet};

const WIDTH: usize = 6;
const BASE: u64 = 36;
const SPACE: u64 = BASE.pow(6);

/// Stable six-character per-session IDs derived from the numeric object
/// IDs. Collisions in the six-character space probe forward until a free
/// value is found.
pub fn assign_short_ids(ids: impl IntoIterator<Item = u64>) -> HashMap<u64, String> {
    let mut ids = ids.into_iter().collect::<Vec<_>>();
    ids.sort_unstable();
    ids.dedup();
    let mut out = HashMap::with_capacity(ids.len());
    if ids.last().is_none_or(|&max| max < SPACE) {
        for id in ids {
            out.insert(id, encode_base36(id));
        }
        return out;
    }
    let mut used = HashSet::with_capacity(ids.len());
    for id in ids {
        let mut n = id % SPACE;
        while !used.insert(n) {
            n = n.saturating_add(1);
            if n == SPACE {
                n = 0;
            }
        }
        out.insert(id, encode_base36(n));
    }
    out
}

/// The short ID [`assign_short_ids`] gives `id` in any set of IDs, when that does not depend on the
/// other IDs: an ID below the six-character space keeps its own value. IDs are sorted first and every
/// ID below the space takes its own slot, so none of them ever probes and no other ID can take its
/// slot before it. `None` for an ID at or above the space (it may probe: ask the whole set).
pub fn short_id_without_set(id: u64) -> Option<String> {
    (id < SPACE).then(|| encode_base36(id))
}

const BASE36_DIGITS: &[u8; 36] = b"0123456789abcdefghijklmnopqrstuvwxyz";

fn encode_base36(mut n: u64) -> String {
    let mut chars = [b'0'; WIDTH];
    for slot in chars.iter_mut().rev() {
        let idx = usize::try_from(n % BASE).unwrap_or(0);
        *slot = BASE36_DIGITS.get(idx).copied().unwrap_or(b'0');
        n /= BASE;
    }
    std::str::from_utf8(&chars).unwrap_or_default().to_owned()
}

#[cfg(test)]
#[path = "short_id_tests.rs"]
mod tests;
