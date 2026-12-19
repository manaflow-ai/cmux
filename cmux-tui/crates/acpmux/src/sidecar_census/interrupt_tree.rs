//! Checking one streaming turn has to fit between two output chunks.
//! Asking ps for the full argv of every process on a loaded Mac can
//! exceed the entire interrupt budget. Ask the kernel for the harness
//! group and descendant lists only. Keep the usual identity checks.

use crate::agent_host::tree::Under;
use std::collections::BTreeMap;

// A full buffer never proves absence. A large tree can wait for a tool boundary.
const LIMIT: usize = 64;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct Process {
    parent: u32,
    group: u32,
    start: (u64, u64),
}

#[derive(Clone, Copy)]
enum Query {
    Group(u32),
    Children(u32),
}

fn snapshot(
    root: u32,
    own_group: u32,
    info: &impl Fn(u32) -> Option<Process>,
    list: &impl Fn(Query) -> Option<Vec<u32>>,
) -> Option<BTreeMap<u32, Process>> {
    let leader = info(root)?;
    let mut seen = BTreeMap::from([(root, leader)]);
    let mut pending = vec![Query::Children(root)];
    if leader.group > 1 && leader.group != own_group {
        // The harness can own a process reparented to init.
        pending.push(Query::Group(leader.group));
    }
    while let Some(query) = pending.pop() {
        let pids = list(query)?;
        if pids.len() > LIMIT || (matches!(query, Query::Group(_)) && !pids.contains(&root)) {
            return None;
        }
        for pid in pids {
            let process = info(pid)?;
            let matches = match query {
                Query::Group(group) => process.group == group,
                Query::Children(parent) => process.parent == parent && pid != root,
            };
            if !matches || pid <= 1 {
                return None;
            }
            if let Some(prior) = seen.insert(pid, process) {
                if prior != process {
                    return None;
                }
            } else {
                if seen.len() > LIMIT {
                    return None;
                }
                pending.push(Query::Children(pid));
            }
        }
    }
    Some(seen)
}

fn checked(
    root: u32,
    own_group: u32,
    info: impl Fn(u32) -> Option<Process>,
    list: impl Fn(Query) -> Option<Vec<u32>>,
    clear: impl FnOnce(&[Under]) -> bool,
) -> Option<bool> {
    let read = || snapshot(root, own_group, &info, &list);
    let before = read()?;
    let found: Vec<_> = before
        .iter()
        .filter(|(pid, _)| **pid != root)
        // The live check reads the real argv by pid. No ps fallback.
        .map(|(&pid, p)| Under { pid, ppid: p.parent, args: String::new() })
        .collect();
    // Never reuse a stale tree after resolving an MCP command or
    // inspecting a child. Include start times to catch PID reuse.
    Some(clear(&found) && before == read()?)
}

#[cfg(target_os = "macos")]
pub(super) fn check(root: u32, clear: impl FnOnce(&[Under]) -> bool) -> Option<bool> {
    // SAFETY: getpgrp takes no arguments and cannot fail.
    let own = u32::try_from(unsafe { libc::getpgrp() }).ok()?;
    checked(root, own, info, list, clear)
}

#[cfg(target_os = "macos")]
fn info(pid: u32) -> Option<Process> {
    let id = libc::c_int::try_from(pid).ok()?;
    let mut raw = std::mem::MaybeUninit::<libc::proc_bsdinfo>::zeroed();
    let bytes = libc::c_int::try_from(std::mem::size_of::<libc::proc_bsdinfo>()).ok()?;
    // SAFETY: PROC_PIDTBSDINFO writes at most bytes into the matching BSD record.
    let n = unsafe {
        libc::proc_pidinfo(id, libc::PROC_PIDTBSDINFO, 0, raw.as_mut_ptr().cast(), bytes)
    };
    if n != bytes {
        return None;
    }
    // SAFETY: the kernel filled the complete integer-only record.
    let b = unsafe { raw.assume_init() };
    (b.pbi_pid == pid && b.pbi_pgid > 0).then_some(Process {
        parent: b.pbi_ppid,
        group: b.pbi_pgid,
        start: (b.pbi_start_tvsec, b.pbi_start_tvusec),
    })
}

#[cfg(target_os = "macos")]
fn list(query: Query) -> Option<Vec<u32>> {
    // <sys/proc_info.h>. proc_listpids returns bytes, including zero
    // for both an empty result and an error (errno set by libproc).
    const PROC_PGRP_ONLY: u32 = 2;
    const PROC_PPID_ONLY: u32 = 6;
    let (kind, id) = match query {
        Query::Group(group) => (PROC_PGRP_ONLY, group),
        Query::Children(pid) => (PROC_PPID_ONLY, pid),
    };
    let mut pids = [0 as libc::pid_t; LIMIT + 1];
    let bytes = libc::c_int::try_from(std::mem::size_of_val(&pids)).ok()?;
    // SAFETY: __error points to the calling thread's errno. The call
    // writes at most bytes into this pid buffer. No await or thread hop.
    let (n, error) = unsafe {
        let errno = libc::__error();
        let saved = *errno;
        *errno = 0;
        let n = libc::proc_listpids(kind, id, pids.as_mut_ptr().cast(), bytes);
        let error = *errno;
        *errno = saved;
        (n, error)
    };
    if error != 0 || n >= bytes {
        return None;
    }
    let n = usize::try_from(n).ok()?;
    let width = std::mem::size_of::<libc::pid_t>();
    if !n.is_multiple_of(width) {
        return None;
    }
    pids.get(..n / width)?.iter().map(|&pid| u32::try_from(pid).ok()).collect()
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    use std::cell::Cell;

    fn info(pid: u32) -> Option<Process> {
        let (parent, group) = match pid {
            10 => (2, 10),
            11 => (10, 10),
            12 => (1, 10),
            13 => (12, 13),
            14 => (11, 14),
            _ => return None,
        };
        Some(Process { parent, group, start: (u64::from(pid), 0) })
    }

    fn list(query: Query) -> Option<Vec<u32>> {
        Some(match query {
            Query::Group(10) => vec![10, 11, 12],
            Query::Group(_) => return None,
            Query::Children(10) => vec![11],
            Query::Children(11) => vec![14],
            Query::Children(12) => vec![13],
            Query::Children(_) => vec![],
        })
    }

    #[test]
    fn a_text_interrupt_checks_reparented_members_and_detached_descendants() {
        for (own, expected) in [(2, vec![11, 12, 13, 14]), (10, vec![11, 14])] {
            assert_eq!(
                checked(10, own, info, list, |found| {
                    let pids: Vec<_> = found.iter().map(|p| p.pid).collect();
                    assert_eq!(pids, expected);
                    !pids.contains(&14)
                }),
                Some(false)
            );
        }
        assert_eq!(checked(10, 2, info, list, |_| true), Some(true));
    }

    #[test]
    fn a_text_interrupt_refuses_a_partial_tree_or_an_unexpected_parent() {
        for missing in [None, Some(vec![11]), Some(vec![10, 13]), Some(vec![10; LIMIT + 1])] {
            let query = |q| match q {
                Query::Group(_) => missing.clone(),
                _ => list(q),
            };
            assert_eq!(checked(10, 2, info, query, |_| true), None);
        }
        for child in [None, Some(vec![10]), Some(vec![13]), Some(vec![55])] {
            let query = |q| match q {
                Query::Children(11) => child.clone(),
                _ => list(q),
            };
            assert_eq!(checked(10, 2, info, query, |_| true), None);
        }
    }

    #[test]
    fn a_text_interrupt_refuses_a_reused_pid_or_work_started_during_classification() {
        for changed in [10, 14, 0] {
            let classified = Cell::new(false);
            let read = |pid| {
                let mut proc = info(pid)?;
                if classified.get() && changed == pid {
                    proc.start.1 += 1;
                }
                Some(proc)
            };
            let query = |q| {
                if changed == 0 && !classified.get() && matches!(q, Query::Children(11)) {
                    Some(vec![])
                } else {
                    list(q)
                }
            };
            assert_eq!(
                checked(10, 2, read, query, |_| {
                    classified.set(true);
                    true
                }),
                Some(false)
            );
        }
    }
}
