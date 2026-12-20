//! Recheck the host's live census before issuing a conditional text interrupt.
//! Unlike an idle census it may race a tool that is just starting.

use crate::agent_host::tree::Under;
use std::collections::BTreeMap;

// A large tree can wait for a tool boundary.
const LIMIT: usize = 64;

/// Include start times and exact identities in the comparison. A child can
/// exec a different command without changing pid or parent. Classify exactly
/// the identities that are rechecked, with no fallback to truncated ps output.
pub(super) fn check<T: Eq>(
    root: u32,
    mut read: impl FnMut() -> Option<Vec<Under>>,
    identity: impl Fn(u32) -> Option<T>,
    clear: impl FnOnce(&[Under], &BTreeMap<u32, T>) -> bool,
) -> Option<bool> {
    let mut snapshot = || {
        let mut known = BTreeMap::from([(root, identity(root)?)]);
        let members = read()?;
        if members.len() >= LIMIT {
            return None;
        }
        for p in &members {
            if p.pid <= 1 || p.pid == p.ppid || known.insert(p.pid, identity(p.pid)?).is_some() {
                return None;
            }
        }
        Some((members, known))
    };
    let before = snapshot()?;
    Some(clear(&before.0, &before.1) && before == snapshot()?)
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    use crate::agent_host::tree::under_in;
    use std::cell::Cell;

    const TABLE: &str = "10 2 10 S\n11 10 10 S\n12 1 10 S\n13 12 13 R\n14 11 14 R\n";

    #[test]
    fn a_text_interrupt_checks_reparented_members_and_detached_descendants() {
        for (own, expected) in [(2, vec![11, 12, 13, 14]), (10, vec![11, 14])] {
            let read = || under_in(TABLE, 10, own);
            assert_eq!(
                check(10, read, Some, |found, _| {
                    let pids: Vec<_> = found.iter().map(|p| p.pid).collect();
                    assert_eq!(pids, expected);
                    !pids.contains(&14)
                }),
                Some(false)
            );
            assert_eq!(check(10, read, Some, |_, _| true), Some(true));
        }
    }

    #[test]
    fn a_text_interrupt_refuses_a_partial_tree_or_an_unexpected_parent() {
        for partial in ["", "11 10 10 S", "10 2 10 S\n13 12", "10 2 10 Z", "10 2 10 S\n11 11 10 R"]
        {
            assert_eq!(check(10, || under_in(partial, 10, 2), Some, |_, _| true), None);
        }
        for missing in [10, 11, 13, 14] {
            let identity = |pid| (pid != missing).then_some(pid);
            assert_eq!(check(10, || under_in(TABLE, 10, 2), identity, |_, _| true), None);
        }
        let large =
            (20..20 + LIMIT).fold(String::from(TABLE), |s, id| s + &format!("{id} 10 10 S\n"));
        assert_eq!(check(10, || under_in(&large, 10, 2), Some, |_, _| true), None);
        let changed = TABLE.replace("14 11", "14 13");
        let mut snapshots = [TABLE, changed.as_str()].into_iter();
        assert_eq!(
            check(10, || under_in(snapshots.next()?, 10, 2), Some, |_, _| true),
            Some(false)
        );
    }

    #[test]
    fn a_text_interrupt_refuses_a_reused_pid_or_work_started_during_classification() {
        for changed in [10, 14, 0] {
            let classified = Cell::new(false);
            let identity = |pid| Some((pid, classified.get() && changed == pid));
            let read = || {
                let mut found = under_in(TABLE, 10, 2)?;
                if changed == 0 && !classified.get() {
                    found.retain(|p| p.pid != 14);
                }
                Some(found)
            };
            assert_eq!(
                check(10, read, identity, |_, _| {
                    classified.set(true);
                    true
                }),
                Some(false)
            );
        }
    }

    #[test]
    fn a_text_interrupt_rechecks_for_a_new_job_under_the_server() {
        let working = Cell::new(false);
        let read = || {
            let mut found = vec![Under { pid: 2, ppid: 1, args: "server".into() }];
            if working.get() {
                found.push(Under { pid: 3, ppid: 2, args: "new job".into() });
            }
            Some(found)
        };
        assert_eq!(check(1, read, Some, |_, _| true), Some(true));
        let clear = check(1, read, Some, |found, _| {
            working.set(true);
            found.len() == 1
        });
        assert_eq!(clear, Some(false));
        let mut once = std::iter::once(Vec::new());
        assert_eq!(check(1, || once.next(), Some, |_, _| true), None);
    }
}
