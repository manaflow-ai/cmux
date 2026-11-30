//! Parity: the Swift this replaces (`ClosedRetention.prune` and `ClosedHistoryRetention.check`'s
//! wait, before this move), transcribed line for line, against the Rust on a grid of inputs.
use super::*;

const DAY: u64 = 86_400_000;

fn swift_prune(f: &Facts) -> Option<Prune> {
    // let full = items.count >= SessionStateMirror.closedLimit
    let full = f.full;
    let mut prune = Prune::default();
    // if maxGroups > 0, full || items.count > maxGroups { prune.keepNewest = maxGroups }
    if f.max_groups > 0 && (full || f.count > f.max_groups) {
        prune.keep_newest = Some(f.max_groups);
    }
    if f.max_age_days > 0 {
        // let age = UInt64(clamping: maxAgeDays).multipliedReportingOverflow(by: 86_400_000)
        let (age, age_overflow) = (f.max_age_days as u64).overflowing_mul(DAY);
        // let cutoff = nowMs.subtractingReportingOverflow(age.partialValue)
        let (cutoff, cutoff_overflow) = f.now_ms.overflowing_sub(age);
        // items.contains(where: { $0.closedAtMs < cutoff.partialValue })
        let any_older = f.oldest_ms.is_some_and(|o| o < cutoff);
        if !age_overflow && !cutoff_overflow && (full || any_older) {
            prune.before_ms = Some(cutoff);
        }
    }
    if prune == Prune::default() { None } else { Some(prune) }
}

fn swift_wait(f: &Facts) -> Option<i64> {
    // if limits.maxAgeDays > 0, let oldest = items.map(\.closedAtMs).min()
    if f.max_age_days > 0
        && let Some(oldest) = f.oldest_ms
    {
        // let due = oldest &+ UInt64(maxAgeDays) * 86_400_000  (the multiply traps in Swift on overflow)
        let due = oldest.wrapping_add((f.max_age_days as u64).checked_mul(DAY)?);
        // Int64(clamping: (due > nowMs ? due - nowMs : 0) &+ 1)
        let wait = (if due > f.now_ms { due - f.now_ms } else { 0 }).wrapping_add(1);
        return Some(i64::try_from(wait).unwrap_or(i64::MAX));
    }
    None
}

fn facts(
    max_groups: i64,
    max_age_days: i64,
    count: i64,
    full: bool,
    oldest_ms: Option<u64>,
    now_ms: u64,
) -> Facts {
    Facts { max_groups, max_age_days, count, full, oldest_ms, now_ms }
}

#[test]
fn no_limits_never_prune_or_wait() {
    assert_eq!(plan(&facts(0, 0, 500, true, Some(0), 10)), Plan { prune: None, after_ms: None });
}

#[test]
fn over_the_group_limit_keeps_the_newest() {
    let p = plan(&facts(3, 0, 4, false, Some(1), 10));
    assert_eq!(p.prune, Some(Prune { before_ms: None, keep_newest: Some(3) }));
    assert_eq!(plan(&facts(3, 0, 3, false, Some(1), 10)).prune, None);
    assert_eq!(plan(&facts(3, 0, 2, true, Some(1), 10)).prune.unwrap().keep_newest, Some(3));
}

#[test]
fn an_old_group_is_cut_at_the_age_limit() {
    let now = 1_795_990_000_000;
    let p = plan(&facts(0, 7, 2, false, Some(now - 8 * DAY), now));
    assert_eq!(p.prune, Some(Prune { before_ms: Some(now - 7 * DAY), keep_newest: None }));
}

#[test]
fn within_the_limits_waits_one_past_the_oldest_groups_birthday() {
    let now = 1_795_990_000_000;
    assert_eq!(
        plan(&facts(0, 1, 1, false, Some(now), now)),
        Plan { prune: None, after_ms: Some(DAY as i64 + 1) }
    );
    assert_eq!(plan(&facts(0, 1, 1, false, Some(now - DAY), now)).after_ms, Some(1));
    assert_eq!(plan(&facts(0, 1, 0, false, None, now)).after_ms, None);
}

#[test]
fn an_age_past_u64_milliseconds_keeps_everything() {
    let now = 1_795_990_000_000;
    assert_eq!(prune(&facts(0, i64::MAX, 3, true, Some(0), now)), None);
    assert_eq!(prune(&facts(0, 30_000, 3, true, Some(0), now)), None);
}

#[test]
fn matches_the_swift_on_a_grid() {
    let now = 1_795_990_000_000_u64;
    let oldests = [
        None,
        Some(0),
        Some(1),
        Some(now - 400 * DAY),
        Some(now - 7 * DAY - 1),
        Some(now - 7 * DAY),
        Some(now - DAY - 1),
        Some(now - DAY),
        Some(now - 1),
        Some(now),
        Some(now + 1),
        Some(u64::MAX - DAY),
        Some(u64::MAX),
    ];
    let mut cases = 0;
    for max_groups in [-1_i64, 0, 1, 3, 100, 1000] {
        for days in [-1_i64, 0, 1, 2, 7, 30, 365, 20_000, 213_503_982_334] {
            for count in [0_i64, 1, 3, 4, 100, 1000] {
                for full in [false, true] {
                    for oldest in oldests {
                        for now in [0, 1, 7 * DAY, now, u64::MAX] {
                            let f = facts(max_groups, days, count, full, oldest, now);
                            let swift_prune = swift_prune(&f);
                            assert_eq!(prune(&f), swift_prune, "{f:?}");
                            if swift_prune.is_none() && swift_wait(&f).is_some() {
                                assert_eq!(plan(&f).after_ms, swift_wait(&f), "{f:?}");
                            }
                            cases += 1;
                        }
                    }
                }
            }
        }
    }
    assert!(cases > 40_000);
}
