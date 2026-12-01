//! Named perf slots and per-thread CPU by name: what `cmux doctor` reads to say where the daemon's
//! time goes (`gauges.perfSlots` in `daemon status`).
//!
//! Leo, 2026-11-30: "on these measurements and such, we should be able to keep having opt in logs
//! and whatever and have good tools (hell even have cmux doctor or some shit) output useful logs and
//! timing measurements and be able to see where our frames and cpu/ram go", and the same day: "also
//! my computer is lagging lik shit". The lag lanes each chase one source; a slot here is where each
//! one's before and after shows, under a name fixed now so no lane changes the schema.
//!
//! A slot is a fixed id, a unit and a kind (a count, a sum or a max), bumped with one relaxed atomic
//! from any thread ([`Slot::add`], [`Slot::max`]). Values are cumulative since the daemon started;
//! a reader diffs two reads, as the app's `perf.counters` windows do. Per-thread CPU is read only
//! when `daemon status` asks: one `/proc` or `proc_pidinfo` pass, nothing in the background.

use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering};

/// How a slot's value adds up.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// Events: each bump adds one or more.
    Count,
    /// An amount (bytes, ms, files): each bump adds it.
    Sum,
    /// The largest value bumped since the start.
    Max,
}

impl Kind {
    fn name(self) -> &'static str {
        match self {
            Kind::Count => "count",
            Kind::Sum => "sum",
            Kind::Max => "max",
        }
    }
}

/// One named counter: its id, unit and kind are fixed; its value only grows.
pub struct Slot {
    pub id: &'static str,
    pub unit: &'static str,
    pub kind: Kind,
    value: AtomicU64,
}

impl Slot {
    pub const fn new(id: &'static str, unit: &'static str, kind: Kind) -> Self {
        Self { id, unit, kind, value: AtomicU64::new(0) }
    }

    /// Adds `n` (a count or a sum). One relaxed atomic; saturates instead of wrapping.
    pub fn add(&self, n: u64) {
        let _ = self
            .value
            .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |v| Some(v.saturating_add(n)));
    }

    /// Raises a max slot to `n`.
    pub fn max(&self, n: u64) {
        self.value.fetch_max(n, Ordering::Relaxed);
    }

    /// Adds the whole milliseconds since `started` (a sum slot in ms).
    pub fn add_ms_since(&self, started: std::time::Instant) {
        self.add(u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX));
    }

    pub fn get(&self) -> u64 {
        self.value.load(Ordering::Relaxed)
    }
}

/// The daemon's slots, one per lag source the lag-0530 lanes chase (2026-11-30). Ids are the
/// schema: add a slot, never rename one. The app keeps its own (`PerfSlots.swift`).
pub mod slot {
    use super::{Kind, Slot};

    // 1 (lag-acpmux-checkpoint): every `Hub::scan_kinds_off` (counted there), and the bytes an
    // agent host's adoption checkpoint scan reads (its lane fills them).
    pub static SCANS: Slot = Slot::new("daemon.scan_kinds.scans", "count", Kind::Count);
    pub static SCAN_MS: Slot = Slot::new("daemon.scan_kinds.ms", "ms", Kind::Sum);
    pub static ADOPTION_SCAN_BYTES: Slot =
        Slot::new("daemon.adoption_checkpoint.scan_bytes", "bytes", Kind::Sum);
    // 2 (lag-acpmux-pack): `transfer_history::pack_through`; its threads' CPU is in `threads`.
    pub static PACKS: Slot = Slot::new("daemon.transfer_history.packs", "count", Kind::Count);
    pub static PACK_BYTES: Slot =
        Slot::new("daemon.transfer_history.pack_bytes", "bytes", Kind::Sum);
    pub static PACK_MS: Slot = Slot::new("daemon.transfer_history.pack_ms", "ms", Kind::Sum);
    // 3 (lag-acpmux-peer-snapshots): `peer_snapshot::warm_round`.
    pub static WARM_ROUNDS: Slot =
        Slot::new("daemon.peer_snapshot.warm_rounds", "count", Kind::Count);
    pub static WARM_FILES: Slot = Slot::new("daemon.peer_snapshot.warm_files", "files", Kind::Sum);
    pub static WARM_BYTES: Slot = Slot::new("daemon.peer_snapshot.warm_bytes", "bytes", Kind::Sum);
    // 4 (lag-app-linetransport), daemon side: the app's sockets this daemon holds.
    pub static APP_SOCKETS: Slot = Slot::new("daemon.app_sockets.open_max", "sockets", Kind::Max);
    // 7 (lag-daemon-log-volume): daemon.log lines written, their bytes, and repeats suppressed.
    pub static LOG_LINES: Slot = Slot::new("daemon.log.lines", "lines", Kind::Count);
    pub static LOG_BYTES: Slot = Slot::new("daemon.log.bytes", "bytes", Kind::Sum);
    pub static LOG_SUPPRESSED: Slot = Slot::new("daemon.log.suppressed", "lines", Kind::Count);

    /// Every slot, in the order `daemon status` lists them.
    pub static ALL: [&Slot; 13] = [
        &SCANS,
        &SCAN_MS,
        &ADOPTION_SCAN_BYTES,
        &PACKS,
        &PACK_BYTES,
        &PACK_MS,
        &WARM_ROUNDS,
        &WARM_FILES,
        &WARM_BYTES,
        &APP_SOCKETS,
        &LOG_LINES,
        &LOG_BYTES,
        &LOG_SUPPRESSED,
    ];
}

/// `slots` as JSON: `{id: {"unit", "kind", "value"}}`.
pub fn slots_json(slots: &[&Slot]) -> Value {
    let mut out = serde_json::Map::new();
    for slot in slots {
        out.insert(
            slot.id.into(),
            json!({"unit": slot.unit, "kind": slot.kind.name(), "value": slot.get()}),
        );
    }
    Value::Object(out)
}

/// One thread's CPU time since it started, by its name (threads without one: `"tid:N"`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ThreadCpu {
    pub name: String,
    pub cpu_ns: u64,
}

/// The threads' CPU summed by name, largest first: a tokio pool's workers share one name.
pub fn by_name(threads: Vec<ThreadCpu>) -> Vec<(String, u64, usize)> {
    let mut sums: std::collections::BTreeMap<String, (u64, usize)> = Default::default();
    for thread in threads {
        let entry = sums.entry(thread.name).or_default();
        entry.0 = entry.0.saturating_add(thread.cpu_ns);
        entry.1 += 1;
    }
    let mut rows: Vec<_> = sums.into_iter().map(|(name, (ns, n))| (name, ns, n)).collect();
    rows.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    rows
}

/// This process's threads now (empty where the platform has no reader).
#[cfg(target_os = "linux")]
pub fn threads() -> Vec<ThreadCpu> {
    // SAFETY: sysconf has no preconditions.
    let ticks = u64::try_from(unsafe { libc::sysconf(libc::_SC_CLK_TCK) })
        .ok()
        .filter(|t| *t > 0)
        .unwrap_or(100);
    let Ok(dir) = std::fs::read_dir("/proc/self/task") else { return Vec::new() };
    dir.flatten()
        .filter_map(|entry| {
            let stat = std::fs::read_to_string(entry.path().join("stat")).ok()?;
            let comm = std::fs::read_to_string(entry.path().join("comm")).unwrap_or_default();
            let cpu = linux_stat_cpu_ticks(&stat)?;
            let name = comm.trim();
            let name = if name.is_empty() {
                format!("tid:{}", entry.file_name().to_string_lossy())
            } else {
                name.to_string()
            };
            Some(ThreadCpu { name, cpu_ns: cpu.saturating_mul(1_000_000_000 / ticks) })
        })
        .collect()
}

/// utime + stime from a `/proc/.../stat` line (fields 14 and 15, after the `)` that ends comm).
pub fn linux_stat_cpu_ticks(stat: &str) -> Option<u64> {
    let rest = &stat[stat.rfind(')')? + 1..];
    let mut fields = rest.split_whitespace().skip(11);
    let utime: u64 = fields.next()?.parse().ok()?;
    let stime: u64 = fields.next()?.parse().ok()?;
    Some(utime.saturating_add(stime))
}

#[cfg(target_os = "macos")]
pub fn threads() -> Vec<ThreadCpu> {
    // `PROC_PIDLISTTHREADS` (sys/proc_info.h); libc has no constant for it.
    const PROC_PIDLISTTHREADS: libc::c_int = 6;
    let pid = std::process::id() as libc::c_int;
    let mut ids = vec![0u64; 512];
    let bytes =
        libc::c_int::try_from(ids.len() * std::mem::size_of::<u64>()).unwrap_or(libc::c_int::MAX);
    // SAFETY: the buffer is `bytes` long and lives across the call.
    let got =
        unsafe { libc::proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, ids.as_mut_ptr().cast(), bytes) };
    let Ok(got) = usize::try_from(got) else { return Vec::new() };
    ids.truncate(got / std::mem::size_of::<u64>());
    ids.into_iter()
        .filter_map(|id| {
            // SAFETY: proc_threadinfo is plain data; zeroed is a valid value.
            let mut info: libc::proc_threadinfo = unsafe { std::mem::zeroed() };
            let size = libc::c_int::try_from(std::mem::size_of::<libc::proc_threadinfo>()).ok()?;
            // SAFETY: `info` is `size` bytes and lives across the call.
            let n = unsafe {
                libc::proc_pidinfo(pid, libc::PROC_PIDTHREADINFO, id, (&raw mut info).cast(), size)
            };
            if n != size {
                return None;
            }
            let raw: Vec<u8> =
                info.pth_name.iter().take_while(|c| **c != 0).map(|c| *c as u8).collect();
            let name = String::from_utf8_lossy(&raw).into_owned();
            let name = if name.is_empty() { format!("tid:{id}") } else { name };
            Some(ThreadCpu {
                name,
                cpu_ns: info.pth_user_time.saturating_add(info.pth_system_time),
            })
        })
        .collect()
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub fn threads() -> Vec<ThreadCpu> {
    Vec::new()
}

/// `gauges.perfSlots` in `daemon status`: every slot and this process's CPU per thread name.
pub fn status() -> Value {
    let threads: Vec<Value> = by_name(threads())
        .into_iter()
        .map(|(name, ns, n)| json!({"name": name, "cpu_ms": ns / 1_000_000, "threads": n}))
        .collect();
    json!({"slots": slots_json(&slot::ALL), "threads": threads})
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "perf_slots_tests.rs"]
mod tests;
