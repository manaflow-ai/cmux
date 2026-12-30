//! Frecency decay and learned-pick lifting for command-palette ranking.

use crate::Frecency;
use crate::text::{collapsed_lower, js_string_cmp, js_trim_end};

const MAXIMUM_BOOST: i64 = 60;
const DEFAULT_HALF_LIFE: f64 = 3.0 * 24.0 * 60.0 * 60.0;
/// A row picked at least this often (decayed) for the query's longest known start lifts,
const LIFT_PICKS: f64 = 2.0;
/// or the latest pick for that start while at least this much of it is left.
const LIFT_LATEST_PICK: f64 = 0.5;
/// Learned picks are kept for query starts of at most this many characters (the daemon's bound).
const PICK_PREFIX_CHARS: usize = 8;
const DEFAULT_PICK_HALF_LIFE: f64 = 7.0 * 24.0 * 60.0 * 60.0;

pub(super) fn frecency_score(store: Option<&Frecency>, key: Option<&str>, now: f64) -> f64 {
    let (Some(store), Some(key)) = (store, key.filter(|key| !key.is_empty())) else { return 0.0 };
    let Some(entry) = store.entries.as_ref().and_then(|entries| entries.get(key)) else {
        return 0.0;
    };
    decayed_frecency(entry, now, store.half_life.unwrap_or(DEFAULT_HALF_LIFE))
}

fn decayed_frecency(entry: &crate::FrecencyEntry, now: f64, half_life: f64) -> f64 {
    let elapsed = (now - entry.last_used).max(0.0);
    entry.score * 2f64.powf(-elapsed / half_life)
}

/// Converts a non-negative `f64` clamped to `0..=MAXIMUM_BOOST` to `i64` without truncating casts.
#[inline]
fn boost_to_i64(v: f64) -> i64 {
    if v.is_nan() || v < 1.0 {
        return 0;
    }
    if v >= 60.0 {
        return MAXIMUM_BOOST;
    }
    const MANT_MASK: u64 = 0x000f_ffff_ffff_ffff;
    const MANT_LEAD: u64 = 1u64 << 52;
    let bits = v.to_bits();
    let exp = ((bits >> 52) & 0x7ff).wrapping_sub(1023);
    let mant = (bits & MANT_MASK) | MANT_LEAD;
    let val =
        if exp >= 52 { mant << exp.wrapping_sub(52) } else { mant >> 52u64.wrapping_sub(exp) };
    i64::try_from(val).unwrap_or(MAXIMUM_BOOST).min(MAXIMUM_BOOST)
}

pub(super) fn frecency_boost(store: Option<&Frecency>, key: Option<&str>, now: f64) -> i64 {
    let score = frecency_score(store, key, now);
    if score <= 0.01 {
        return 0;
    }
    boost_to_i64((18.0 * (1.0 + score).log2()).round())
}

pub(super) fn top_frecency_keys(store: Option<&Frecency>, limit: usize, now: f64) -> Vec<String> {
    if limit == 0 {
        return Vec::new();
    }
    let Some(store) = store else { return Vec::new() };
    let Some(entries) = store.entries.as_ref() else { return Vec::new() };
    let half_life = store.half_life.unwrap_or(DEFAULT_HALF_LIFE);
    let mut scored: Vec<(&String, f64)> = entries
        .iter()
        .filter(|(key, _)| !key.is_empty())
        .map(|(key, entry)| (key, decayed_frecency(entry, now, half_life)))
        .filter(|(_, score)| *score >= 0.05)
        .collect();
    let order = |a: &(&String, f64), b: &(&String, f64)| {
        b.1.partial_cmp(&a.1)
            .filter(|order| order.is_ne())
            .unwrap_or_else(|| js_string_cmp(a.0, b.0))
    };
    // The score filter excludes NaN, and distinct keys have a unique UTF-16 order.
    // Select the same prefix as a full sort, then sort only the retained keys.
    if scored.len() > limit {
        scored.select_nth_unstable_by(limit, order);
        scored.truncate(limit);
    }
    scored.sort_unstable_by(order);
    scored.into_iter().map(|(key, _)| key.clone()).collect()
}

/// The rows that may lift for `raw`, strongest first.
pub(super) fn lift_candidates<'a>(
    store: Option<&'a Frecency>,
    raw: &str,
    now: f64,
) -> Vec<&'a str> {
    let Some(picks) =
        store.and_then(|store| store.picks.as_ref()).filter(|picks| !picks.is_empty())
    else {
        return Vec::new();
    };
    let lowered = collapsed_lower(raw);
    let mut ends = [0usize; PICK_PREFIX_CHARS];
    let mut count = 0usize;
    for (byte_idx, ch) in lowered.char_indices().take(PICK_PREFIX_CHARS) {
        if let Some(slot) = ends.get_mut(count) {
            *slot = byte_idx.saturating_add(ch.len_utf8());
            count = count.saturating_add(1);
        }
    }
    let half_life = store.and_then(|store| store.pick_half_life).unwrap_or(DEFAULT_PICK_HALF_LIFE);
    for &end in ends.get(..count).unwrap_or_default().iter().rev() {
        let prefix = js_trim_end(lowered.get(..end).unwrap_or_default());
        let mut rows: Vec<(&crate::LearnedPick, f64)> = picks
            .iter()
            .filter(|pick| pick.prefix == prefix)
            .map(|pick| {
                (pick, pick.score * 2f64.powf(-(now - pick.last_used).max(0.0) / half_life))
            })
            .collect();
        if rows.is_empty() {
            continue;
        }
        rows.retain(|(pick, score)| {
            *score >= LIFT_PICKS || (pick.last && *score >= LIFT_LATEST_PICK)
        });
        rows.sort_by(|a, b| {
            b.1.partial_cmp(&a.1)
                .filter(|order| order.is_ne())
                .unwrap_or_else(|| js_string_cmp(&a.0.key, &b.0.key))
        });
        return rows.into_iter().map(|(pick, _)| pick.key.as_str()).collect();
    }
    Vec::new()
}
