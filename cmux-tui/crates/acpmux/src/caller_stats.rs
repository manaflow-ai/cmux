//! Who asks this daemon for what: every request, by its caller and method, counted with its bytes
//! and its reply's bytes over the last ten minutes, for `_acpmux/callers` and
//! `acpmux daemon stats`.
//!
//! A caller is the client name its `initialize` gave (`clientInfo.name`), the connection's origin,
//! the unix socket peer's pid (none for a WebSocket) and the acpmux session it named at its first
//! `initialize` (proven or not). So a client that asks too often is named well enough to find its
//! process: on 2026-11-21 one client read `listReplies` about 650 times a minute, and only an RPC
//! read named it; a client that reconnects again and again shows as many `initialize` requests.
//!
//! Constant memory: at most [`ENTRIES`] (caller, method) pairs, each a ring of [`SLOTS`] buckets of
//! [`BUCKET_SECS`]; a new pair past the cap takes the place of the one seen longest ago (counted
//! in `evicted`). No timer: a bucket is reused when its slot comes round again.

use cmux_tui_util::sort::SliceSortErased as _;
use std::collections::HashMap;
use std::hash::BuildHasherDefault;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use rustc_hash::FxHasher;
use serde_json::{Map, Value, json};

/// The entry map hashes on every request, so it takes the fast non-keyed hasher (perf book,
/// "Hashing"); its keys are the daemon's own, never an attacker's flood of distinct keys, as the
/// map is capped at [`ENTRIES`].
type Entries = HashMap<(Caller, String), Entry, BuildHasherDefault<FxHasher>>;

/// At most this many (caller, method) pairs remembered.
pub const ENTRIES: usize = 512;
/// Seconds per bucket.
pub const BUCKET_SECS: u64 = 10;
/// Buckets per pair: ten minutes.
pub const SLOTS: usize = 60;
/// The longest window a read may ask for.
pub const MAX_WINDOW_SECS: u64 = BUCKET_SECS * SLOTS as u64;
/// Methods listed under each caller.
const METHODS_PER_CALLER: usize = 5;
/// Callers and methods listed when the read names no `top`.
const DEFAULT_TOP: usize = 20;

/// Who sent a request.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Caller {
    /// `clientInfo.name` of its `initialize`, `""` before one.
    pub client: String,
    /// `local`, `web`, `app` or `peer`.
    pub origin: &'static str,
    /// The unix socket peer's pid, read at accept.
    pub pid: Option<u32>,
    /// The acpmux session it named at its first `initialize`.
    pub session: Option<String>,
    /// Whether that session was proven by its token.
    pub proven: bool,
    /// The machine a peer link's `initialize` named itself ([`PEER_MACHINE_FIELD`]): without it
    /// every peer's requests were one `acpmux-peer` row, so a hot daemon's busiest peer (46
    /// requests a minute, 24 MB of replies in 10 min on fs-agent-lane-28, 11-29) had no name.
    pub host: Option<String>,
}

/// `_meta.acpmux` field of a peer link's `initialize`: the machine name it declares.
pub const PEER_MACHINE_FIELD: &str = "machine";

/// The most bytes of a declared machine name kept.
const PEER_MACHINE_MAX: usize = 64;

/// The machine name an `initialize` declares, if it is a short plain name.
pub fn peer_machine(params: &Value) -> Option<String> {
    let name = params.pointer("/_meta/acpmux")?.get(PEER_MACHINE_FIELD)?.as_str()?;
    let plain = !name.is_empty()
        && name.len() <= PEER_MACHINE_MAX
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'));
    plain.then(|| name.to_owned())
}

#[derive(Default, Clone, Copy)]
struct Bucket {
    /// The absolute bucket index (`secs / BUCKET_SECS`) these counts are of.
    slot: u64,
    requests: u32,
    request_bytes: u32,
    reply_bytes: u32,
    /// Microseconds the handler's future spent inside `poll` (on a worker, `block_in_place`
    /// included), summed.
    busy_us: u64,
    /// Microseconds from handler start to its end (waits included), summed.
    wall_us: u64,
    /// The longest single handler wall time in this bucket, microseconds.
    max_us: u64,
    /// Of `busy_us`, the microseconds the polling thread was on a CPU (Linux, [`HandlerTime`]):
    /// the rest of a poll the thread waited, on the run queue or in a lock or I/O.
    cpu_us: u64,
    /// Of `busy_us`, the microseconds the polling thread was runnable but waited for a CPU
    /// (Linux schedstat): the preempted share. The rest off a CPU slept in a lock or sync I/O.
    queued_us: u64,
    /// Times a poll gave up its CPU of its own (a lock, a sync read or write) (Linux).
    blocked: u64,
}

struct Entry {
    ring: Box<[Bucket; SLOTS]>,
    last_secs: u64,
    total_requests: u64,
}

impl Entry {
    fn new() -> Self {
        Self { ring: Box::new([Bucket::default(); SLOTS]), last_secs: 0, total_requests: 0 }
    }

    /// The bucket of `secs`, cleared if it last held an older slot.
    #[allow(
        clippy::indexing_slicing,
        reason = "slot % SLOTS is always below SLOTS, the ring's length"
    )]
    fn bucket(&mut self, secs: u64) -> &mut Bucket {
        let slot = secs / BUCKET_SECS;
        let bucket = &mut self.ring[(slot % SLOTS as u64) as usize];
        if bucket.slot != slot {
            *bucket = Bucket { slot, ..Bucket::default() };
        }
        bucket
    }

    /// Sums over the buckets of the last `window` seconds before `now`.
    fn sum(&self, now: u64, window: u64) -> Sum {
        let current = now / BUCKET_SECS;
        let span = window.div_ceil(BUCKET_SECS).clamp(1, SLOTS as u64);
        let oldest = (current + 1).saturating_sub(span);
        let mut sum = Sum::default();
        for b in self.ring.iter().filter(|b| b.slot >= oldest && b.slot <= current) {
            sum.requests += u64::from(b.requests);
            sum.request_bytes += u64::from(b.request_bytes);
            sum.reply_bytes += u64::from(b.reply_bytes);
            sum.busy_us += b.busy_us;
            sum.wall_us += b.wall_us;
            sum.max_us = sum.max_us.max(b.max_us);
            sum.cpu_us += b.cpu_us;
            sum.queued_us += b.queued_us;
            sum.blocked += b.blocked;
        }
        sum
    }
}

#[derive(Default, Clone, Copy)]
struct Sum {
    requests: u64,
    request_bytes: u64,
    reply_bytes: u64,
    busy_us: u64,
    wall_us: u64,
    max_us: u64,
    cpu_us: u64,
    queued_us: u64,
    blocked: u64,
}

impl Sum {
    fn add(&mut self, other: Sum) {
        self.requests += other.requests;
        self.request_bytes += other.request_bytes;
        self.reply_bytes += other.reply_bytes;
        self.busy_us += other.busy_us;
        self.wall_us += other.wall_us;
        self.max_us = self.max_us.max(other.max_us);
        self.cpu_us += other.cpu_us;
        self.queued_us += other.queued_us;
        self.blocked += other.blocked;
    }

    fn json(self, window: u64) -> Map<String, Value> {
        let mut row = Map::new();
        row.insert("requests".into(), json!(self.requests));
        row.insert("requestBytes".into(), json!(self.request_bytes));
        row.insert("replyBytes".into(), json!(self.reply_bytes));
        row.insert("busyMs".into(), json!(ms(self.busy_us)));
        row.insert("wallMs".into(), json!(ms(self.wall_us)));
        row.insert("maxMs".into(), json!(ms(self.max_us)));
        // Where a slow handler's polls went (RFD 0124 R3, R6): on a CPU (`cpuMs`), runnable
        // on the run queue (`runQueueMs`: preempted, a starved host), or asleep inside the poll
        // (`sleptMs`, over `blockedWaits` sleeps: a held lock or sync I/O on a worker).
        if THREAD_USAGE {
            let slept = self.busy_us.saturating_sub(self.cpu_us).saturating_sub(self.queued_us);
            row.insert("cpuMs".into(), json!(ms(self.cpu_us)));
            row.insert("runQueueMs".into(), json!(ms(self.queued_us)));
            row.insert("sleptMs".into(), json!(ms(slept)));
            row.insert("blockedWaits".into(), json!(self.blocked));
        }
        row.insert(
            "perMinute".into(),
            json!((self.requests as f64 * 60.0 / window.max(1) as f64 * 10.0).round() / 10.0),
        );
        row
    }
}

#[derive(Default)]
struct State {
    entries: Entries,
    evicted: u64,
}

/// The counts; [`global`] is this daemon's.
pub struct CallerStats {
    state: Mutex<Option<State>>,
}

impl CallerStats {
    pub const fn new() -> Self {
        Self { state: Mutex::new(None) }
    }

    fn with<R>(&self, f: impl FnOnce(&mut State) -> R) -> R {
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        f(state.get_or_insert_with(State::default))
    }

    /// `caller` sent a request for `method` of `bytes` (its line) at `secs` since the daemon began.
    pub fn observe_request_at(&self, caller: &Caller, method: &str, bytes: usize, secs: u64) {
        self.with(|state| {
            let entry = entry(state, caller, method);
            entry.last_secs = secs;
            entry.total_requests += 1;
            let bucket = entry.bucket(secs);
            bucket.requests = bucket.requests.saturating_add(1);
            bucket.request_bytes = bucket.request_bytes.saturating_add(clamp(bytes));
        });
    }

    /// The reply to `caller`'s `method` request was `bytes` (its line), at `secs`.
    pub fn observe_reply_at(&self, caller: &Caller, method: &str, bytes: usize, secs: u64) {
        self.with(|state| {
            let entry = entry(state, caller, method);
            entry.last_secs = secs;
            let bucket = entry.bucket(secs);
            bucket.reply_bytes = bucket.reply_bytes.saturating_add(clamp(bytes));
        });
    }

    /// `caller`'s `method` handler ran `busy` inside polls and `wall` start to end, at `secs`.
    pub fn observe_handler_at(
        &self,
        caller: &Caller,
        method: &str,
        busy: Duration,
        wall: Duration,
        secs: u64,
    ) {
        let time = HandlerTime::default();
        time.busy_us.store(micros(busy), std::sync::atomic::Ordering::Relaxed);
        self.observe_time_at(caller, method, &time, wall, secs);
    }

    /// `caller`'s `method` handler spent `time` inside polls and `wall` start to end, at `secs`.
    pub fn observe_time_at(
        &self,
        caller: &Caller,
        method: &str,
        time: &HandlerTime,
        wall: Duration,
        secs: u64,
    ) {
        let load = |a: &std::sync::atomic::AtomicU64| a.load(std::sync::atomic::Ordering::Relaxed);
        self.with(|state| {
            let entry = entry(state, caller, method);
            entry.last_secs = secs;
            let bucket = entry.bucket(secs);
            let wall = micros(wall);
            bucket.busy_us = bucket.busy_us.saturating_add(load(&time.busy_us));
            bucket.cpu_us = bucket.cpu_us.saturating_add(load(&time.cpu_us));
            bucket.queued_us = bucket.queued_us.saturating_add(load(&time.queued_us));
            bucket.blocked = bucket.blocked.saturating_add(load(&time.blocked));
            bucket.wall_us = bucket.wall_us.saturating_add(wall);
            bucket.max_us = bucket.max_us.max(wall);
        });
    }

    /// [`Self::observe_time_at`] now.
    pub fn observe_handler(
        &self,
        caller: &Caller,
        method: &str,
        time: &HandlerTime,
        wall: Duration,
    ) {
        self.observe_time_at(caller, method, time, wall, now_secs());
    }

    /// [`Self::observe_request_at`] now.
    pub fn observe_request(&self, caller: &Caller, method: &str, bytes: usize) {
        self.observe_request_at(caller, method, bytes, now_secs());
    }

    /// [`Self::observe_reply_at`] now.
    pub fn observe_reply(&self, caller: &Caller, method: &str, bytes: usize) {
        self.observe_reply_at(caller, method, bytes, now_secs());
    }

    /// The `_acpmux/callers` answer at `now`: over the last `since` seconds (at most
    /// [`MAX_WINDOW_SECS`]), the `top` callers by requests, each with its busiest methods, and the
    /// `top` methods with how many callers sent them.
    pub fn report_at(&self, now: u64, since: u64, top: usize) -> Value {
        self.report_sorted_at(now, since, top, false)
    }

    /// [`Self::report_at`] with callers and methods by handler busy time when `by_busy`.
    pub fn report_sorted_at(&self, now: u64, since: u64, top: usize, by_busy: bool) -> Value {
        let window = since.clamp(1, MAX_WINDOW_SECS);
        let top = top.max(1);
        self.with(|state| {
            let mut callers: HashMap<&Caller, (Sum, Vec<(&str, Sum)>)> = HashMap::new();
            let mut methods: HashMap<&str, (Sum, usize)> = HashMap::new();
            for ((caller, method), entry) in &state.entries {
                let sum = entry.sum(now, window);
                if sum.requests == 0 && sum.reply_bytes == 0 && sum.busy_us == 0 {
                    continue;
                }
                let row = callers.entry(caller).or_default();
                row.0.add(sum);
                row.1.push((method.as_str(), sum));
                let m = methods.entry(method.as_str()).or_default();
                m.0.add(sum);
                m.1 += 1;
            }
            let mut callers: Vec<_> = callers.into_iter().collect();
            callers.sort_by_erased(|a, b| {
                let key = |s: &Sum| (if by_busy { s.busy_us } else { s.requests }, s.reply_bytes);
                (key(&b.1.0), a.0).cmp(&(key(&a.1.0), b.0))
            });
            let caller_count = callers.len();
            let callers: Vec<Value> = callers
                .into_iter()
                .take(top)
                .map(|(caller, (sum, mut by_method))| {
                    by_method.sort_by_erased(|a, b| {
                        let key = |s: &Sum| if by_busy { s.busy_us } else { s.requests };
                        (key(&b.1), a.0).cmp(&(key(&a.1), b.0))
                    });
                    let mut row = sum.json(window);
                    row.insert("client".into(), json!(caller.client));
                    row.insert("origin".into(), json!(caller.origin));
                    row.insert("pid".into(), json!(caller.pid));
                    row.insert("session".into(), json!(caller.session));
                    row.insert("sessionProven".into(), json!(caller.proven));
                    row.insert("host".into(), json!(caller.host));
                    row.insert(
                        "methods".into(),
                        by_method
                            .into_iter()
                            .take(METHODS_PER_CALLER)
                            .map(|(method, sum)| {
                                let mut m = sum.json(window);
                                m.insert("method".into(), json!(method));
                                Value::Object(m)
                            })
                            .collect::<Vec<Value>>()
                            .into(),
                    );
                    Value::Object(row)
                })
                .collect();
            let mut methods: Vec<_> = methods.into_iter().collect();
            methods.sort_by_erased(|a, b| {
                let key = |s: &Sum| if by_busy { s.busy_us } else { s.requests };
                (key(&b.1.0), a.0).cmp(&(key(&a.1.0), b.0))
            });
            let method_count = methods.len();
            let methods: Vec<Value> = methods
                .into_iter()
                .take(top)
                .map(|(method, (sum, n))| {
                    let mut row = sum.json(window);
                    row.insert("method".into(), json!(method));
                    row.insert("callers".into(), json!(n));
                    Value::Object(row)
                })
                .collect();
            json!({
                "windowSecs": window,
                "maxWindowSecs": MAX_WINDOW_SECS,
                "bucketSecs": BUCKET_SECS,
                "uptimeSecs": now,
                "entries": state.entries.len(),
                "maxEntries": ENTRIES,
                "evicted": state.evicted,
                "callerCount": caller_count,
                "methodCount": method_count,
                "callers": callers,
                "methods": methods,
            })
        })
    }

    /// The `_acpmux/callers` answer for `params` (`{sinceSecs?, top?}`).
    pub fn report(&self, params: &Value) -> Value {
        let since = params.get("sinceSecs").and_then(Value::as_u64).unwrap_or(60);
        let top = params
            .get("top")
            .and_then(Value::as_u64)
            .map_or(DEFAULT_TOP, |n| usize::try_from(n).unwrap_or(usize::MAX));
        let by_busy = params.get("by").and_then(Value::as_str) == Some("busy");
        let mut v = self.report_sorted_at(now_secs(), since, top, by_busy);
        if let Some(obj) = v.as_object_mut() {
            obj.insert("runtime".to_owned(), runtime_json());
        }
        v
    }
}

impl Default for CallerStats {
    fn default() -> Self {
        Self::new()
    }
}

fn micros(d: Duration) -> u64 {
    u64::try_from(d.as_micros()).unwrap_or(u64::MAX)
}

/// Microseconds as milliseconds, to a tenth.
fn ms(us: u64) -> f64 {
    (us as f64 / 100.0).round() / 10.0
}

/// tokio's stable runtime metrics of the runtime this runs on: the saturation of the whole
/// daemon, background tasks included, which no request row shows.
fn runtime_json() -> Value {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return Value::Null;
    };
    let m = handle.metrics();
    let busy: Duration = (0..m.num_workers()).map(|w| m.worker_total_busy_duration(w)).sum();
    json!({
        "workers": m.num_workers(),
        "aliveTasks": m.num_alive_tasks(),
        "globalQueueDepth": m.global_queue_depth(),
        "workerBusyMs": u64::try_from(busy.as_millis()).unwrap_or(u64::MAX),
    })
}

/// Whether [`thread_usage`] reads this thread's CPU time, run-queue wait and sleeps (Linux's
/// schedstat and `RUSAGE_THREAD`); elsewhere a handler's polls count wall time only.
pub const THREAD_USAGE: bool = cfg!(target_os = "linux");

/// A handler's time inside its polls: wall, on a CPU, waiting for one, and the times it slept.
/// The duress bigchat leg's slow `ls` was all off-CPU inside polls; this says whether a
/// starved host preempted it (run queue) or it slept on a lock or sync I/O.
#[derive(Default)]
pub struct HandlerTime {
    pub busy_us: std::sync::atomic::AtomicU64,
    pub cpu_us: std::sync::atomic::AtomicU64,
    pub queued_us: std::sync::atomic::AtomicU64,
    pub blocked: std::sync::atomic::AtomicU64,
}

/// One thread's counters so far: CPU and run-queue microseconds, voluntary switches.
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct ThreadUsage {
    pub cpu_us: u64,
    pub queued_us: u64,
    pub switches: u64,
}

/// `/proc/<tid>/schedstat`'s line: nanoseconds on a CPU, nanoseconds runnable and waiting, then
/// time slices. `None` when it does not read.
pub fn parse_schedstat(line: &str) -> Option<(u64, u64)> {
    let mut f = line.split_ascii_whitespace().map(str::parse::<u64>);
    Some((f.next()?.ok()? / 1000, f.next()?.ok()? / 1000))
}

/// This thread's [`ThreadUsage`]; zeros where [`THREAD_USAGE`] is false or a read fails.
/// schedstat is kept open per thread and read with one `pread` (procfs, no disk).
pub fn thread_usage() -> ThreadUsage {
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::fs::FileExt;
        thread_local! {
            static SCHEDSTAT: Option<std::fs::File> =
                std::fs::File::open("/proc/thread-self/schedstat").ok();
        }
        let mut out = ThreadUsage::default();
        SCHEDSTAT.with(|file| {
            let mut buf = [0u8; 96];
            if let Some(n) = file.as_ref().and_then(|f| f.read_at(&mut buf, 0).ok())
                && let Some((cpu, queued)) =
                    buf.get(..n).and_then(|b| std::str::from_utf8(b).ok()).and_then(parse_schedstat)
            {
                out.cpu_us = cpu;
                out.queued_us = queued;
            }
        });
        // SAFETY: an all-zero rusage is valid, and getrusage writes only into it.
        let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
        // SAFETY: `usage` is a live, writable rusage for the call.
        if unsafe { libc::getrusage(libc::RUSAGE_THREAD, &mut usage) } == 0 {
            out.switches = u64::try_from(usage.ru_nvcsw).unwrap_or(0);
        }
        return out;
    }
    #[allow(unreachable_code)]
    ThreadUsage::default()
}

/// Polls `fut`, adding each poll's wall time, CPU time, run-queue wait and sleeps to `time`.
pub async fn polled<F: std::future::Future>(fut: F, time: &HandlerTime) -> F::Output {
    let mut fut = std::pin::pin!(fut);
    std::future::poll_fn(|cx| {
        let from = Instant::now();
        let usage = THREAD_USAGE.then(thread_usage);
        let out = fut.as_mut().poll(cx);
        let relaxed = std::sync::atomic::Ordering::Relaxed;
        time.busy_us.fetch_add(micros(from.elapsed()), relaxed);
        if let Some(was) = usage {
            let now = thread_usage();
            time.cpu_us.fetch_add(now.cpu_us.saturating_sub(was.cpu_us), relaxed);
            time.queued_us.fetch_add(now.queued_us.saturating_sub(was.queued_us), relaxed);
            time.blocked.fetch_add(now.switches.saturating_sub(was.switches), relaxed);
        }
        out
    })
    .await
}

fn clamp(bytes: usize) -> u32 {
    u32::try_from(bytes).unwrap_or(u32::MAX)
}

/// The entry of (`caller`, `method`), made if new; past [`ENTRIES`] it replaces the pair seen
/// longest ago.
fn entry<'a>(state: &'a mut State, caller: &Caller, method: &str) -> &'a mut Entry {
    // A lookup by a borrowed pair would need a key type of its own; one clone per request is the
    // cost of the plain map.
    let key = (caller.clone(), method.to_owned());
    if !state.entries.contains_key(&key) && state.entries.len() >= ENTRIES {
        let oldest = state.entries.iter().min_by_key(|(_, e)| e.last_secs).map(|(k, _)| k.clone());
        if let Some(oldest) = oldest {
            state.entries.remove(&oldest);
            state.evicted += 1;
        }
    }
    state.entries.entry(key).or_insert_with(Entry::new)
}

/// Seconds since this daemon first counted.
fn now_secs() -> u64 {
    static START: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_secs()
}

static GLOBAL: CallerStats = CallerStats::new();

/// This daemon's counts.
pub fn global() -> &'static CallerStats {
    &GLOBAL
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "caller_stats_tests.rs"]
mod tests;
