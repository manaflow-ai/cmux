//! Linux CPU accounting, priorities and held process membership.
use super::HarnessState;

pub(super) fn set_background(_pid: u32, _on: bool) -> bool {
    false
}

pub(super) fn tree_pids(_pid: u32, _max: usize) -> Vec<u32> {
    Vec::new()
}

pub(super) fn is_background(_pid: u32) -> Option<bool> {
    None
}

/// The harness's process group at [`crate::qos::AGENT_NICE`] ([`super::lower_group`]), and
/// the session it runs in (its agent host's, which leads one: `agent_host/link.rs`) at the same
/// nice. Where the scheduler groups processes by session (autogroup, a process outside a CPU
/// cgroup), a session's share against the rest of the machine is its group's nice, not its
/// processes', so the group is lowered too. Never the daemon's own session (a harness it
/// started directly).
pub(super) fn to_agent_tier(pid: u32) -> bool {
    let lowered = super::lower_group(pid);
    let Ok(target) = libc::pid_t::try_from(pid) else { return lowered };
    // SAFETY: getsid reads; a pid that is gone answers -1.
    let (theirs, ours) = unsafe { (libc::getsid(target), libc::getsid(0)) };
    if lowered && theirs > 0 && theirs != ours {
        lower_autogroup(pid);
    }
    lowered
}

/// `/proc/<pid>/autogroup` at [`crate::qos::AGENT_NICE`], when the kernel has it and it is
/// lower: absent without `CONFIG_SCHED_AUTOGROUP`, and a no-op for a process in a CPU cgroup.
/// The kernel takes an unprivileged change at most every 100 ms across the machine (`EAGAIN`):
/// a start that lands in another's 100 ms keeps its group's nice, and its harness's own.
fn lower_autogroup(pid: u32) {
    let path = format!("/proc/{pid}/autogroup");
    // "/autogroup-123 nice 0"
    let now = std::fs::read_to_string(&path).ok().and_then(|text| {
        text.split_whitespace().last().and_then(|nice| nice.parse::<libc::c_int>().ok())
    });
    if now.is_none_or(|nice| nice >= crate::qos::AGENT_NICE) {
        return;
    }
    if let Err(e) = std::fs::write(&path, crate::qos::AGENT_NICE.to_string()) {
        tracing::debug!(pid, "lowering {path}: {e}");
    }
}

/// The one process record's fields after the parenthesized command name.
/// The command may contain spaces, so split only after its final `)`.
pub(super) fn stat(pid: u32) -> Option<Vec<String>> {
    let raw = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let (_, fields) = raw.rsplit_once(')')?;
    Some(fields.split_whitespace().map(str::to_owned).collect())
}

/// `/proc/<pid>/stat` fields 14 and 15 (`utime` and `stime`) become indexes
/// 11 and 12 after the leading pid and command name have been removed.
fn ticks(pid: u32) -> Option<u64> {
    let fields = stat(pid)?;
    let user = fields.get(11)?.parse::<u64>().ok()?;
    let system = fields.get(12)?.parse::<u64>().ok()?;
    Some(user.saturating_add(system))
}

pub(super) fn cpu_ticks(pid: u32) -> Option<u64> {
    ticks(pid)
}

/// The kernel's clock ticks per second (`USER_HZ`), for `/proc` CPU times.
fn clock_ticks() -> u64 {
    // SAFETY: sysconf reads a constant.
    let hz = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
    u64::try_from(hz).ok().filter(|hz| *hz > 0).unwrap_or(100)
}

/// The processes `pid` started, from each of its threads' `children` file (no process
/// listing). Empty where the kernel lacks `CONFIG_PROC_CHILDREN`.
fn child_lists(pid: u32) -> std::io::Result<impl Iterator<Item = std::io::Result<String>>> {
    let tasks = std::fs::read_dir(format!("/proc/{pid}/task"))?;
    Ok(tasks.map(|task| std::fs::read_to_string(task?.path().join("children"))))
}

fn children(pid: u32) -> Vec<u32> {
    let mut kids = Vec::new();
    for text in child_lists(pid).into_iter().flatten().flatten() {
        kids.extend(text.split_whitespace().filter_map(|k| k.parse::<u32>().ok()));
    }
    kids
}

pub(super) fn held_children(pid: u32) -> Option<Vec<u32>> {
    let mut kids = Vec::new();
    let mut saw_task = false;
    for (i, text) in child_lists(pid).ok()?.enumerate() {
        if i >= super::CLASS_TREE_MAX {
            return None;
        }
        saw_task = true;
        for word in text.ok()?.split_whitespace() {
            if kids.len() == 64 {
                return None;
            }
            kids.push(word.parse::<u32>().ok()?);
        }
    }
    saw_task.then_some(kids)
}

/// `pid` and every process under it, `(pid, parent)`, at most 256 (a harness never has
/// more; a runaway tree is not walked whole).
fn tree(root: u32) -> Vec<(u32, u32)> {
    let mut out = vec![(root, 0)];
    let mut i = 0;
    while i < out.len() && out.len() < 256 {
        let (pid, _) = out[i];
        for kid in children(pid) {
            if !out.iter().any(|(p, _)| *p == kid) {
                out.push((kid, pid));
            }
        }
        i += 1;
    }
    out
}

pub(super) fn own_tree(root: u32) -> Vec<u32> {
    tree(root).into_iter().map(|(pid, _)| pid).collect()
}

/// How many of `pid`'s threads were on a CPU or ready for one (`R`) when read.
fn running_threads(pid: u32) -> i32 {
    let Ok(tasks) = std::fs::read_dir(format!("/proc/{pid}/task")) else { return 0 };
    let mut running = 0;
    for task in tasks.flatten() {
        let Ok(raw) = std::fs::read_to_string(task.path().join("stat")) else { continue };
        if raw.rsplit_once(')').and_then(|(_, f)| f.split_whitespace().next()) == Some("R") {
            running += 1;
        }
    }
    running
}

fn comm(pid: u32) -> String {
    std::fs::read_to_string(format!("/proc/{pid}/comm"))
        .map(|s| s.trim_end().to_owned())
        .unwrap_or_default()
}

/// One process's record: CPU ticks, threads, major faults (pages read in), priority, start
/// time in ticks since boot.
struct Record {
    ticks: u64,
    threads: i32,
    majflt: u64,
    priority: i32,
    started: u64,
}

/// `/proc/<pid>/stat` after the command name: index 9 `majflt` (field 12), 11 and 12
/// `utime`/`stime`, 15 `priority`, 17 `num_threads`, 19 `starttime`.
fn record(pid: u32) -> Option<Record> {
    let f = stat(pid)?;
    let num = |i: usize| f.get(i).and_then(|v| v.parse::<u64>().ok());
    Some(Record {
        ticks: num(11)?.saturating_add(num(12)?),
        majflt: num(9).unwrap_or(0),
        priority: f.get(15).and_then(|v| v.parse::<i32>().ok()).unwrap_or(20),
        threads: i32::try_from(num(17).unwrap_or(1)).unwrap_or(i32::MAX),
        started: num(19).unwrap_or(0),
    })
}

/// The state of `pid` and the processes under it, from `/proc` (no-hangs, 2026-11-24: Linux
/// read none, so a start that waited on its harness (`StartWatch`) never ended there however
/// long the harness sat idle).
pub(super) fn state(pid: u32) -> Option<HarnessState> {
    let root = record(pid)?;
    let hz = clock_ticks();
    let to_ms = |ticks: u64| ticks.saturating_mul(1000) / hz;
    let (mut ticks, mut threads, mut running, mut pageins, mut processes) =
        (0u64, 0i32, 0i32, 0u64, 0i32);
    let mut first: Option<(u64, u32, Record)> = None;
    for (p, parent) in tree(pid) {
        let Some(r) = record(p) else { continue };
        ticks = ticks.saturating_add(r.ticks);
        threads = threads.saturating_add(r.threads);
        running = running.saturating_add(running_threads(p));
        pageins = pageins.saturating_add(r.majflt);
        processes += 1;
        if parent == pid && first.as_ref().is_none_or(|(at, k, _)| (r.started, p) < (*at, *k)) {
            first = Some((r.started, p, r));
        }
    }
    let uptime = std::fs::read_to_string("/proc/uptime")
        .ok()
        .and_then(|s| s.split_whitespace().next().and_then(|v| v.parse::<f64>().ok()))
        .unwrap_or(0.0) as u64;
    let first_child = first.map(|(_, kid, r)| super::ChildSeen {
        pid: kid,
        name: comm(kid),
        cpu_ms: to_ms(r.ticks),
        pageins: r.majflt,
    });
    Some(HarnessState {
        pid,
        priority: root.priority,
        // Linux has no background class acpmux sets (`set_background`).
        background: false,
        ran_secs: uptime.saturating_sub(root.started / hz),
        cpu_ms: to_ms(ticks),
        threads,
        threads_running: running,
        processes,
        pageins,
        name: comm(pid),
        first_child,
    })
}
