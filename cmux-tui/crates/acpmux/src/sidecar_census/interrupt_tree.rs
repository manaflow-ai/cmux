//! Recheck the host's live census before issuing a conditional text interrupt.
//! Unlike an idle census it may race a tool that is just starting.

use crate::agent_host::tree::Under;
use std::collections::BTreeMap;

// A large tree can wait for a tool boundary.
const LIMIT: usize = 64;

/// A detached group can still be a descendant. A reparented group
/// member outside this traversal cannot be an admitted server. Its
/// presence alone vetoes the interrupt.
#[cfg(any(target_os = "macos", target_os = "linux"))]
pub(super) fn members(root: u32) -> Option<Vec<Under>> {
    let found = descendants(root, crate::cpu_class::held_children)?;
    #[cfg(target_os = "macos")]
    if !covers_group(root, &found, &crate::cpu_class::held_group(root)?) {
        return None;
    }
    #[cfg(target_os = "linux")]
    if !crate::agent_host::host::owns_only(root) {
        return None;
    }
    Some(found)
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub(super) fn members(_: u32) -> Option<Vec<Under>> {
    None
}

#[cfg(any(target_os = "macos", target_os = "linux", all(test, acpmux_tests_rest)))]
fn descendants(root: u32, children: impl Fn(u32) -> Option<Vec<u32>>) -> Option<Vec<Under>> {
    let mut todo = vec![root];
    let mut seen = std::collections::BTreeSet::from([root]);
    let mut found = Vec::new();
    while let Some(ppid) = todo.pop() {
        for pid in children(ppid)? {
            if pid <= 1 || !seen.insert(pid) || seen.len() > LIMIT {
                return None;
            }
            todo.push(pid);
            found.push(Under { pid, ppid, args: String::new() });
        }
    }
    found.sort_by_key(|p| p.pid);
    Some(found)
}

#[cfg(any(target_os = "macos", all(test, acpmux_tests_rest)))]
fn covers_group(root: u32, found: &[Under], group: &[u32]) -> bool {
    group.contains(&root)
        && group.iter().all(|id| *id == root || found.iter().any(|p| p.pid == *id))
}

/// Include start times and exact identities in the comparison. A child can
/// exec a different command without changing pid or parent. Classify exactly
/// the identities that are rechecked, with no fallback to truncated ps output.
pub(super) fn check<T: Eq>(
    root: u32,
    mut read: impl FnMut() -> Option<Vec<Under>>,
    identity: impl Fn(u32) -> Option<T>,
    clear: impl FnOnce(&[Under], &BTreeMap<u32, T>) -> bool,
) -> Option<bool> {
    let root_identity = identity(root)?;
    let members = read()?;
    if members.len() >= LIMIT {
        return None;
    }
    let mut known = BTreeMap::from([(root, root_identity)]);
    for p in &members {
        if p.pid <= 1 || p.pid == p.ppid || known.insert(p.pid, identity(p.pid)?).is_some() {
            return None;
        }
    }
    if !clear(&members, &known) {
        return Some(false);
    }
    for (&pid, old) in &known {
        if &identity(pid)? != old {
            return Some(false);
        }
    }
    // Check membership last. An otherwise unchanged server can fork
    // while the previous identities and permissions are being verified.
    Some(members == read()?)
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    use crate::agent_host::tree::under_in;
    use std::cell::Cell;

    const TABLE: &str = "10 2 10 S\n11 10 10 S\n12 1 10 S\n13 12 13 R\n14 11 14 R\n";

    #[test]
    fn a_text_interrupt_refuses_an_unaccounted_group_or_incomplete_child_list()
    -> Result<(), &'static str> {
        let children = |p| {
            Some(match p {
                10 => vec![11],
                11 => vec![14],
                _ => Vec::new(),
            })
        };
        let found = descendants(10, children).ok_or("valid nested tree was rejected")?;
        assert_eq!(found.iter().map(|p| (p.pid, p.ppid)).collect::<Vec<_>>(), [(11, 10), (14, 11)]);
        assert!(covers_group(10, &found, &[10, 11]));
        assert!(!covers_group(10, &found, &[11]));
        assert!(!covers_group(10, &found, &[10, 11, 12]));
        for missing in [None, Some(vec![10]), Some(vec![11]), Some((101..201).collect())] {
            assert!(
                descendants(10, |p| if p == 11 { missing.clone() } else { children(p) }).is_none()
            );
        }
        Ok(())
    }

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
    fn a_text_interrupt_sees_a_silent_fork_during_the_final_identity_check() {
        let reads = Cell::new(0);
        let identity = |pid| {
            if pid == 11 {
                reads.set(reads.get() + 1);
            }
            Some(pid)
        };
        let members = || {
            let mut found = under_in(TABLE, 10, 2)?;
            if reads.get() < 2 {
                found.retain(|p| p.pid != 14);
            }
            Some(found)
        };
        assert_eq!(check(10, members, identity, |_, _| true), Some(false));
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
