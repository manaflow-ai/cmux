//! Host-side mining and spam detector. It reports and never kills or pauses anything.
//!
//! Every [`SAMPLE`] the host reads each running machine's Firecracker CPU time from `/proc` and
//! its slot's abuse counters ([`net::read_counters`]: new connections to the mail ports and to
//! common mining-pool ports). A machine is flagged:
//!
//! - `mining`: CPU at or over [`Thresholds::cpu_busy`] of its vCPUs for
//!   [`Thresholds::busy_samples`] samples in a row, and at least one pool-port connection
//!   since its limits were applied;
//! - `smtp_burst`: [`Thresholds::smtp_per_sample`] or more mail-port connection attempts in one
//!   sample (blocked or not).
//!
//! Flags are served on `GET /v1/abuse`, written to `<root>/abuse.json`, and logged once when they
//! appear, so a fleet health source can raise a NOW row for each. An operator decides what to do.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Mutex, Weak};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::host::{Host, RunState};
use crate::net::{self, AbuseCounters};

/// Time between samples.
pub const SAMPLE: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Thresholds {
    /// Share of the machine's vCPUs (0..1) a sample must reach to count as busy.
    pub cpu_busy: f64,
    /// Busy samples in a row before a pool-port machine is flagged (10 one-minute samples).
    pub busy_samples: u32,
    /// Mail-port connection attempts in one sample that flag a burst.
    pub smtp_per_sample: u64,
}

impl Default for Thresholds {
    fn default() -> Self {
        Self { cpu_busy: 0.9, busy_samples: 10, smtp_per_sample: 20 }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    Mining,
    SmtpBurst,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Flag {
    pub machine: String,
    pub kind: Kind,
    /// When the flag first appeared, ms since the Unix epoch.
    pub since_ms: u64,
    /// What tripped it, for the operator.
    pub detail: String,
}

/// One machine's reading in a sample.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Reading {
    pub slot: u16,
    pub vcpus: u8,
    /// Firecracker user plus system CPU time, in clock ticks.
    pub cpu_ticks: u64,
    pub counters: AbuseCounters,
}

#[derive(Debug, Default)]
struct Track {
    slot: u16,
    cpu_ticks: u64,
    counters: AbuseCounters,
    busy_run: u32,
}

/// The detector's state between samples; pure, so tests drive it with made-up readings.
#[derive(Debug, Default)]
pub struct Detector {
    pub thresholds: Thresholds,
    tracks: HashMap<String, Track>,
    flags: BTreeMap<(String, Kind), Flag>,
}

impl Detector {
    pub fn new(thresholds: Thresholds) -> Self {
        Self { thresholds, ..Self::default() }
    }

    /// Take one sample of every running machine; `ticks_per_sec` is the kernel's clock tick
    /// rate and `elapsed` the time since the previous sample. Returns flags that are new.
    pub fn sample(
        &mut self,
        readings: &HashMap<String, Reading>,
        ticks_per_sec: u64,
        elapsed: Duration,
        now_ms: u64,
    ) -> Vec<Flag> {
        let t = self.thresholds;
        self.tracks.retain(|id, _| readings.contains_key(id));
        self.flags.retain(|(id, _), _| readings.contains_key(id));
        let mut new = Vec::new();
        for (id, r) in readings {
            let Some(prev) = self.tracks.get_mut(id).filter(|p| p.slot == r.slot) else {
                // First sight (or a new slot): a baseline only.
                self.tracks.insert(
                    id.clone(),
                    Track {
                        slot: r.slot,
                        cpu_ticks: r.cpu_ticks,
                        counters: r.counters,
                        busy_run: 0,
                    },
                );
                continue;
            };
            // Counters reset when a slot's limits are rebuilt, and the CPU when Firecracker
            // restarts (a resume from disk): a drop in either starts that delta from zero.
            let delta = |now: u64, before: u64| if now >= before { now - before } else { now };
            let cpu = delta(r.cpu_ticks, prev.cpu_ticks) as f64;
            let capacity = ticks_per_sec as f64 * elapsed.as_secs_f64() * f64::from(r.vcpus.max(1));
            let share = if capacity > 0.0 { cpu / capacity } else { 0.0 };
            prev.busy_run = if share >= t.cpu_busy { prev.busy_run + 1 } else { 0 };
            let smtp = delta(r.counters.smtp, prev.counters.smtp);
            prev.cpu_ticks = r.cpu_ticks;
            prev.counters = r.counters;
            if prev.busy_run == 0 {
                self.flags.remove(&(id.clone(), Kind::Mining));
            }
            let mut raise = |kind: Kind, detail: String| {
                if let std::collections::btree_map::Entry::Vacant(e) =
                    self.flags.entry((id.clone(), kind))
                {
                    let f = Flag { machine: id.clone(), kind, since_ms: now_ms, detail };
                    new.push(f.clone());
                    e.insert(f);
                }
            };
            if prev.busy_run >= t.busy_samples && r.counters.pool > 0 {
                raise(
                    Kind::Mining,
                    format!(
                        "CPU at {:.0}% of {} vCPUs for {} samples; {} pool-port connections",
                        share * 100.0,
                        r.vcpus,
                        prev.busy_run,
                        r.counters.pool
                    ),
                );
            }
            if smtp >= t.smtp_per_sample {
                raise(
                    Kind::SmtpBurst,
                    format!("{smtp} mail-port connection attempts in one sample"),
                );
            }
        }
        new
    }

    /// Every flag that holds now, oldest first.
    pub fn flags(&self) -> Vec<Flag> {
        let mut v: Vec<_> = self.flags.values().cloned().collect();
        v.sort_by(|a, b| (a.since_ms, &a.machine).cmp(&(b.since_ms, &b.machine)));
        v
    }
}

/// The flags that hold now, as of the last sample (one detector per daemon).
static FLAGS: Mutex<Vec<Flag>> = Mutex::new(Vec::new());

/// Abuse flags that hold now; reported only, nothing is stopped.
pub fn current_flags() -> Vec<Flag> {
    FLAGS.lock().unwrap_or_else(|p| p.into_inner()).clone()
}

/// The detector loop: one sample every [`SAMPLE`] until the host is gone.
pub(crate) async fn run(host: Weak<Host>) {
    let mut detector = Detector::default();
    let mut tick = tokio::time::interval(SAMPLE);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut last = Instant::now();
    loop {
        tick.tick().await;
        let Some(host) = host.upgrade() else { return };
        let elapsed = last.elapsed();
        last = Instant::now();
        sample_host(&host, &mut detector, elapsed).await;
    }
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// CPU of every running machine plus its slot's abuse counters. New flags are logged; all flags
/// that hold are written to `<root>/abuse.json`.
async fn sample_host(host: &Host, detector: &mut Detector, elapsed: Duration) {
    let counters = match net::read_counters().await {
        Ok(c) => c,
        Err(e) => {
            eprintln!("cmux-vmd: abuse counters unreadable: {e:#}");
            return;
        }
    };
    let readings: HashMap<String, Reading> = host
        .list()
        .into_iter()
        .filter(|m| m.state == RunState::Running && m.pid != 0)
        .filter_map(|m| {
            let cpu_ticks = proc_cpu_ticks(m.pid)?;
            let counters = counters.get(&m.slot).copied().unwrap_or_default();
            Some((m.id, Reading { slot: m.slot, vcpus: m.vcpus, cpu_ticks, counters }))
        })
        .collect();
    let now = now_ms();
    for f in detector.sample(&readings, TICKS_PER_SEC, elapsed, now) {
        eprintln!("cmux-vmd: abuse flag {:?} on {}: {}", f.kind, f.machine, f.detail);
    }
    let flags = detector.flags();
    *FLAGS.lock().unwrap_or_else(|p| p.into_inner()) = flags.clone();
    let root = &host.config().root;
    let (path, tmp) = (root.join("abuse.json"), root.join("abuse.json.tmp"));
    let write = async {
        let body = json!({"updated_unix_ms": now, "flags": flags});
        tokio::fs::write(&tmp, serde_json::to_vec_pretty(&body)?).await?;
        tokio::fs::rename(&tmp, &path).await?;
        anyhow::Ok(())
    };
    if let Err(e) = write.await {
        eprintln!("cmux-vmd: writing {} failed: {e:#}", path.display());
    }
}

/// User plus system CPU time of `pid`, in clock ticks, from `/proc/<pid>/stat`. Only ever called
/// with a Firecracker pid this daemon started and holds (`MachineMeta::pid`), never to find or
/// identify a process.
pub fn proc_cpu_ticks(pid: u32) -> Option<u64> {
    parse_stat(&std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?)
}

fn parse_stat(stat: &str) -> Option<u64> {
    // The command name (field 2) may hold spaces and parentheses: split after its last ')'.
    let (_, rest) = stat.rsplit_once(')')?;
    let fields: Vec<&str> = rest.split_whitespace().collect();
    // utime and stime are fields 14 and 15; `rest` starts at field 3.
    let utime: u64 = fields.get(11)?.parse().ok()?;
    let stime: u64 = fields.get(12)?.parse().ok()?;
    utime.checked_add(stime)
}

/// The kernel's clock tick rate (USER_HZ), 100 on every Linux build cmux-vmd runs on.
pub const TICKS_PER_SEC: u64 = 100;

#[cfg(test)]
mod tests {
    use super::*;

    fn reading(slot: u16, vcpus: u8, cpu_ticks: u64, smtp: u64, pool: u64) -> Reading {
        Reading { slot, vcpus, cpu_ticks, counters: AbuseCounters { smtp, pool } }
    }

    fn one(id: &str, r: Reading) -> HashMap<String, Reading> {
        HashMap::from([(id.to_owned(), r)])
    }

    const MIN: Duration = Duration::from_secs(60);

    #[test]
    fn busy_with_pool_port_flags_mining_once() {
        let mut d = Detector::new(Thresholds { busy_samples: 3, ..Thresholds::default() });
        // 2 vCPUs fully busy for a minute is 2 * 100 * 60 ticks.
        let per_min = 2 * 100 * 60;
        assert!(d.sample(&one("m", reading(1, 2, 0, 0, 1)), 100, MIN, 0).is_empty());
        let mut raised = Vec::new();
        for i in 1..=5 {
            raised.extend(d.sample(&one("m", reading(1, 2, per_min * i, 0, 1)), 100, MIN, i));
        }
        assert_eq!(raised.len(), 1, "{raised:?}");
        assert_eq!(raised[0].kind, Kind::Mining);
        assert_eq!(raised[0].since_ms, 3);
        assert_eq!(d.flags().len(), 1);
        // CPU falls back: the mining flag clears.
        d.sample(&one("m", reading(1, 2, per_min * 5 + 10, 0, 1)), 100, MIN, 6);
        assert!(d.flags().is_empty());
    }

    #[test]
    fn busy_without_pool_port_is_not_mining() {
        let mut d = Detector::new(Thresholds { busy_samples: 2, ..Thresholds::default() });
        let per_min = 100 * 60;
        for i in 0..6 {
            assert!(d.sample(&one("m", reading(1, 1, per_min * i, 0, 0)), 100, MIN, i).is_empty());
        }
    }

    #[test]
    fn smtp_burst_flags_and_counter_reset_is_not_a_burst() {
        let mut d = Detector::new(Thresholds::default());
        d.sample(&one("m", reading(1, 1, 0, 5, 0)), 100, MIN, 0);
        assert!(d.sample(&one("m", reading(1, 1, 0, 10, 0)), 100, MIN, 1).is_empty());
        // A rebuilt slot resets its counters: 3 is a small delta, not a wrap to a huge one.
        assert!(d.sample(&one("m", reading(1, 1, 0, 3, 0)), 100, MIN, 2).is_empty());
        let f = d.sample(&one("m", reading(1, 1, 0, 40, 0)), 100, MIN, 3);
        assert_eq!(f.len(), 1);
        assert_eq!(f[0].kind, Kind::SmtpBurst);
        assert!(f[0].detail.contains("37"), "{}", f[0].detail);
    }

    #[test]
    fn gone_machine_drops_its_flags() {
        let mut d = Detector::new(Thresholds::default());
        d.sample(&one("m", reading(1, 1, 0, 0, 0)), 100, MIN, 0);
        d.sample(&one("m", reading(1, 1, 0, 100, 0)), 100, MIN, 1);
        assert_eq!(d.flags().len(), 1);
        d.sample(&HashMap::new(), 100, MIN, 2);
        assert!(d.flags().is_empty());
    }

    #[test]
    fn stat_parses_past_a_name_with_spaces() {
        let stat = "4242 (fire cracker) S 1 4242 4242 0 -1 4194560 100 0 0 0 1234 56 0 0 20 0 3 0";
        assert_eq!(parse_stat(stat), Some(1290));
        assert_eq!(parse_stat("garbage"), None);
    }
}
