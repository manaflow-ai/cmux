//! Key-press flow marks for `scripts/cmux-next/trace.py` (plans/cmux-next/trace.md, "Key-press flows").
//!
//! Off unless `CMUX_TRACE_FLOWS` names a directory. Each process that marks hops
//! calls [`init`] once at start (the daemon, the terminal host, the holder): it
//! reads the variable and, when it is set, opens `<dir>/flows-<pid>.jsonl`, makes
//! the ring and starts the writer thread. So no hop ever opens a file or starts a
//! thread on a request or PTY path.
//!
//! The hop path does no allocation, takes no lock and makes no system call:
//! - off: the flight recorder's write (below), then one load of a `OnceLock` (never
//!   initialised when [`init`] found no variable);
//! - on: a `clock_gettime_nsec_np` read of the clock (a commpage read on macOS,
//!   no kernel entry), the cached thread id (`pthread_threadid_np`, read once per
//!   thread), and a push into a fixed ring of plain records (atomic slots; the
//!   terminal id is copied as at most 32 bytes). A full ring drops the record and
//!   counts it (`{"dropped":N}` in the file).
//!
//! The writer thread drains the ring every [`DRAIN_INTERVAL`] while hops come in
//! (a deliberate timer: a diagnostic mode, never on in a normal run), or at once
//! when a hop finds the ring half full. After [`IDLE_BEFORE_SLEEP`] with nothing to
//! write it sleeps with no timer, and the next hop wakes it (one `unpark` per idle
//! spell: the only other wake a hop sends). Each record
//! is one JSON line: hop name, flow id or 0, terminal hex id, pid, thread id and
//! `CLOCK_UPTIME_RAW` in nanoseconds on macOS (the performance counter on Windows,
//! `CLOCK_MONOTONIC` elsewhere): the clock of the app's signposts, so no offset is guessed.
//!
//! A hop with a flow id carries the id the app minted for one key press (the
//! `send` request's `flow`). A hop with flow 0 is on a path no message carries
//! the id over (the PTY write in a terminal host, the echo read, the echo's way
//! back): trace.py places it in the press whose window on the same terminal
//! holds it.
//!
//! Every [`hop`] and [`hop_id`] also lands in the flight recorder, on or off: the newest
//! [`RECENT_EVENTS`] hops in a fixed in-memory ring that a panic or hang report reads with
//! [`dump_recent`] (see `flight.rs`). With marks off that is the hop's whole cost: a clock read and
//! a few atomic stores, still no allocation, lock or system call.
//!
//! std and libc only: the holder (`cmux-holder`) links it too.

mod flight;
pub use flight::{
    RECENT_EVENTS, RECENT_PER_SHARD, RECENT_SHARDS, RecentEvent, dump_recent, write_json_array,
};

use std::cell::UnsafeCell;
use std::io::Write;
use std::mem::MaybeUninit;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering, fence};
use std::sync::{Condvar, Mutex, OnceLock};
use std::time::Duration;

/// Records the ring holds before a hop is dropped (and counted). A power of two.
pub const RING_SLOTS: usize = 8192;
/// How often the writer drains the ring while tracing is on.
pub const DRAIN_INTERVAL: Duration = Duration::from_millis(50);
/// How long a writer with nothing to write keeps its timed drains before it sleeps until a hop wakes it.
const IDLE_BEFORE_SLEEP: Duration = Duration::from_secs(1);
/// A hop that finds this many records waiting wakes the writer at once.
const HIGH_WATER: usize = RING_SLOTS / 2;
/// The longest terminal id a record keeps (a 16-byte id in lowercase hex).
const TERMINAL_BYTES: usize = 32;
const TERMINAL_BYTES_U8: u8 = 32;
/// How many terminals with a recent traced key press [`hop_on_traced`] remembers.
const TRACED_SLOTS: usize = 16;
/// How long after a traced key press its terminal's busy-path hops are recorded.
const TRACED_WINDOW_NS: u64 = 10_000_000_000;

/// Returns `true` iff `b` is kept verbatim in JSON-safe hop names and terminal ids (`[0-9A-Za-z._-]`).
#[inline]
pub(crate) const fn is_json_safe_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')
}

/// Formats `value` in base-10 into the tail of `buf` and returns the formatted UTF-8 slice.
#[inline]
pub(crate) fn fmt_u64_stack(mut value: u64, buf: &mut [u8; 20]) -> &str {
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        let digit = u8::try_from(value % 10).unwrap_or(0).wrapping_add(b'0');
        if let Some(slot) = buf.get_mut(pos) {
            *slot = digit;
        }
        value /= 10;
        if value == 0 {
            break;
        }
    }
    let slice = buf.get(pos..).unwrap_or(b"0");
    std::str::from_utf8(slice).unwrap_or("0")
}

/// Appends JSON-safe bytes from `text` (`[0-9A-Za-z._-]`) to `out` without allocating.
#[inline]
fn push_json_safe_bytes(out: &mut Vec<u8>, text: &str) {
    let bytes = text.as_bytes();
    if bytes.iter().all(|&b| is_json_safe_byte(b)) {
        out.extend_from_slice(bytes);
        return;
    }
    for &b in bytes {
        if is_json_safe_byte(b) {
            out.push(b);
        }
    }
}

/// Appends one JSONL trace record directly into `out`, clearing `out` first.
fn format_record_line(out: &mut Vec<u8>, record: &Record, pid_mid: &[u8]) {
    let mut num = [0u8; 20];
    out.clear();
    out.extend_from_slice(br#"{"hop":""#);
    push_json_safe_bytes(out, record.name);
    out.extend_from_slice(br#"","flow":"#);
    out.extend_from_slice(fmt_u64_stack(record.flow, &mut num).as_bytes());
    out.extend_from_slice(br#","terminal":""#);
    let terminal = record.terminal.get(..usize::from(record.terminal_len)).unwrap_or_default();
    push_json_safe_bytes(out, std::str::from_utf8(terminal).unwrap_or(""));
    out.extend_from_slice(pid_mid);
    out.extend_from_slice(fmt_u64_stack(record.tid, &mut num).as_bytes());
    out.extend_from_slice(br#","t_ns":"#);
    out.extend_from_slice(fmt_u64_stack(record.t_ns, &mut num).as_bytes());
    out.extend_from_slice(b"}\n");
}

/// A terminal with a recent traced key press: the hash of its id and when its window ends (0: empty).
struct TracedSlot {
    terminal: AtomicU64,
    until_ns: AtomicU64,
}

/// The terminals a key press was traced on lately ([`hop`] with a flow id and a terminal). A daemon with a thousand
/// busy terminals filled the ring with their output hops and dropped key-press records (3.8 M dropped in one typing
/// run, STATUS 10927); [`hop_on_traced`] records a busy path's hop only for these terminals. Lock-free: a racing
/// update can at worst keep or lose one terminal's window early, which costs records, never correctness.
static TRACED: [TracedSlot; TRACED_SLOTS] =
    [const { TracedSlot { terminal: AtomicU64::new(0), until_ns: AtomicU64::new(0) } };
        TRACED_SLOTS];
static NEXT_TRACED: AtomicUsize = AtomicUsize::new(0);

#[derive(Clone, Copy)]
struct Record {
    name: &'static str,
    flow: u64,
    terminal: [u8; TERMINAL_BYTES],
    terminal_len: u8,
    tid: u64,
    t_ns: u64,
}

struct Slot {
    sequence: AtomicUsize,
    record: UnsafeCell<MaybeUninit<Record>>,
}

/// A bounded multi-producer, single-consumer ring (Vyukov's bounded queue): a
/// producer claims a slot by moving `tail` with a compare-and-swap, writes the
/// record, then publishes it by its slot's sequence; the writer thread reads
/// slots in order by `head`.
struct Ring {
    slots: Box<[Slot]>,
    tail: AtomicUsize,
    head: AtomicUsize,
}

// SAFETY: a slot's record is written only by the producer that claimed it (the
// compare-and-swap on `tail` hands each position to one producer) before it
// publishes the slot's sequence with Release, and read only by the one writer
// thread after it sees that sequence with Acquire.
unsafe impl Sync for Ring {}

impl Ring {
    fn new() -> Self {
        let slots = (0..RING_SLOTS)
            .map(|index| Slot {
                sequence: AtomicUsize::new(index),
                record: UnsafeCell::new(MaybeUninit::uninit()),
            })
            .collect();
        Ring { slots, tail: AtomicUsize::new(0), head: AtomicUsize::new(0) }
    }

    /// Pushes `record`; false when the ring is full.
    fn push(&self, record: Record) -> bool {
        let mut position = self.tail.load(Ordering::Relaxed);
        loop {
            let Some(slot) = self.slots.get(position & (RING_SLOTS - 1)) else { return false };
            let sequence = slot.sequence.load(Ordering::Acquire);
            let difference = sequence.wrapping_sub(position) as isize;
            if difference == 0 {
                let next = position.wrapping_add(1);
                match self.tail.compare_exchange_weak(
                    position,
                    next,
                    Ordering::Relaxed,
                    Ordering::Relaxed,
                ) {
                    Ok(_) => {
                        // SAFETY: this producer owns the slot until it publishes it below.
                        unsafe { (*slot.record.get()).write(record) };
                        slot.sequence.store(next, Ordering::Release);
                        return true;
                    }
                    Err(current) => position = current,
                }
            } else if difference < 0 {
                return false;
            } else {
                position = self.tail.load(Ordering::Relaxed);
            }
        }
    }

    /// Pops the oldest published record (the writer thread only).
    fn pop(&self) -> Option<Record> {
        let position = self.head.load(Ordering::Relaxed);
        let slot = self.slots.get(position & (RING_SLOTS - 1))?;
        let next = position.wrapping_add(1);
        if slot.sequence.load(Ordering::Acquire) != next {
            return None;
        }
        // SAFETY: the producer published this slot (its sequence is position + 1).
        let record = unsafe { (*slot.record.get()).assume_init_read() };
        slot.sequence.store(position.wrapping_add(RING_SLOTS), Ordering::Release);
        self.head.store(next, Ordering::Relaxed);
        Some(record)
    }

    fn waiting(&self) -> usize {
        self.tail.load(Ordering::Relaxed).saturating_sub(self.head.load(Ordering::Relaxed))
    }
}

/// What the hops and the writer thread share.
struct Shared {
    ring: Ring,
    dropped: AtomicU64,
    /// A hop asked the writer to drain early (cleared by the writer).
    nudged: AtomicBool,
    /// The writer sleeps with no timer (idle); the next hop clears it and wakes the writer.
    asleep: AtomicBool,
    /// Records written so far, for [`flush`] (records pushed: `ring.tail`).
    written: Mutex<usize>,
    written_changed: Condvar,
    /// Passes of the writer loop so far (the tests count the writer's wakeups with it).
    drains: AtomicU64,
}

struct Sink {
    shared: std::sync::Arc<Shared>,
    writer: std::thread::Thread,
}

static SINK: OnceLock<Option<Sink>> = OnceLock::new();

/// Starts flow marks in this process when `CMUX_TRACE_FLOWS` names a directory:
/// the file, the ring and the writer thread. Call it once at process start,
/// before any request or PTY work; later calls do nothing. Returns whether
/// marks are on.
pub fn init() -> bool {
    SINK.get_or_init(|| {
        let dir = std::env::var_os("CMUX_TRACE_FLOWS").filter(|dir| !dir.is_empty())?;
        let path = std::path::Path::new(&dir).join(format!("flows-{}.jsonl", std::process::id()));
        let file = std::fs::OpenOptions::new().create(true).append(true).open(path).ok()?;
        let shared = std::sync::Arc::new(Shared {
            ring: Ring::new(),
            dropped: AtomicU64::new(0),
            nudged: AtomicBool::new(false),
            asleep: AtomicBool::new(false),
            written: Mutex::new(0),
            written_changed: Condvar::new(),
            drains: AtomicU64::new(0),
        });
        let drained = shared.clone();
        let writer = std::thread::Builder::new()
            .name("flow-trace".into())
            .spawn(move || write_records(file, &drained))
            .ok()?;
        Some(Sink { shared, writer: writer.thread().clone() })
    })
    .is_some()
}

fn sink() -> Option<&'static Sink> {
    SINK.get().and_then(Option::as_ref)
}

/// The writer thread: drains the ring every [`DRAIN_INTERVAL`] (or when nudged),
/// one JSON line per record, one flush per drain. A drain that pops nothing parks
/// (a slot a preempted producer claimed but has not published yet counts in
/// `waiting()` with nothing to pop: looping on it spun a core), and after
/// [`IDLE_BEFORE_SLEEP`] of empty drains it parks with no timer until a hop wakes it.
fn write_records(file: std::fs::File, sink: &Shared) {
    let mut out = std::io::BufWriter::new(file);
    let mut reported = 0;
    let pid_mid = format!("\",\"pid\":{},\"tid\":", std::process::id());
    let pid_mid = pid_mid.as_bytes();
    let mut line = Vec::with_capacity(192);
    let mut idle_since = std::time::Instant::now();
    loop {
        let mut count = 0usize;
        while let Some(record) = sink.ring.pop() {
            format_record_line(&mut line, &record, pid_mid);
            let _ = out.write_all(&line);
            count = count.saturating_add(1);
        }
        let dropped = sink.dropped.load(Ordering::Relaxed);
        if dropped != reported {
            let mut num = [0u8; 20];
            line.clear();
            line.extend_from_slice(br#"{"dropped":"#);
            line.extend_from_slice(fmt_u64_stack(dropped, &mut num).as_bytes());
            line.extend_from_slice(b"}\n");
            let _ = out.write_all(&line);
            reported = dropped;
        }
        let _ = out.flush();
        if count > 0 {
            let mut written =
                sink.written.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            *written = written.saturating_add(count);
            sink.written_changed.notify_all();
        }
        sink.drains.fetch_add(1, Ordering::Relaxed);
        sink.nudged.store(false, Ordering::Relaxed);
        if count > 0 {
            idle_since = std::time::Instant::now();
            if sink.ring.waiting() > 0 {
                continue; // more came in while this drain wrote
            }
        }
        if count == 0 && sink.ring.waiting() == 0 && idle_since.elapsed() >= IDLE_BEFORE_SLEEP {
            sink.asleep.store(true, Ordering::Relaxed);
            // Pairs with the fence in `push`: either that hop sees `asleep` and unparks, or this check sees its
            // record (`tail`), so no hop is left unwritten while the writer sleeps.
            fence(Ordering::SeqCst);
            if sink.ring.waiting() == 0 {
                std::thread::park();
            }
            sink.asleep.store(false, Ordering::Relaxed);
            idle_since = std::time::Instant::now();
        } else {
            std::thread::park_timeout(DRAIN_INTERVAL);
        }
    }
}

/// Hop names and hex ids only ever hold `[0-9a-z._-]`; anything else is
/// dropped rather than escaped, so a line is always valid JSON.
#[cfg(test)]
fn json_safe(text: &str) -> String {
    let mut out = Vec::with_capacity(text.len());
    push_json_safe_bytes(&mut out, text);
    String::from_utf8(out).unwrap_or_default()
}

/// Whether flow marks are recorded in this process (after [`init`]).
pub fn enabled() -> bool {
    sink().is_some()
}

/// Records hop `name` of flow `flow` (0: a hop no message carries the id to) on
/// the terminal whose lowercase hex id is `terminal` (at most 32 bytes are kept).
/// No allocation, lock or system call (see the module doc). A hop with a flow id
/// and a terminal opens that terminal's window for [`hop_on_traced`].
pub fn hop(name: &'static str, flow: u64, terminal: &str) {
    let now = now_ns();
    let bytes = terminal.as_bytes();
    let tid = flight::record(
        name,
        flow,
        bytes.get(..bytes.len().min(TERMINAL_BYTES)).unwrap_or_default(),
        now,
    );
    let Some(sink) = sink() else { return };
    if flow != 0 && !terminal.is_empty() {
        note_traced(terminal_key(terminal), now);
    }
    record_hop(sink, name, flow, terminal, tid, now);
}

/// [`hop`] (flow 0) for a busy path that every terminal takes (each output transition, each attach broadcast): it
/// records only for a terminal that had a traced key press in the last 10 s, so many busy terminals cannot fill the
/// ring and drop the key presses' records. Off: one load, as [`hop`].
pub fn hop_on_traced(name: &'static str, terminal: &str) {
    let Some(sink) = sink() else { return };
    if terminal.is_empty() {
        return;
    }
    let key = terminal_key(terminal);
    // The clock is read only for a slot that holds this terminal: most busy terminals have none.
    let mut now = None;
    let traced = TRACED.iter().any(|slot| {
        slot.terminal.load(Ordering::Relaxed) == key
            && slot.until_ns.load(Ordering::Relaxed) > *now.get_or_insert_with(now_ns)
    });
    if traced {
        record_hop(sink, name, 0, terminal, flight::cached_thread_id(), now.unwrap_or_else(now_ns));
    }
}

/// Opens (or extends) the window of the terminal whose id hashes to `key`.
fn note_traced(key: u64, now: u64) {
    let until = now.saturating_add(TRACED_WINDOW_NS);
    if let Some(slot) = TRACED.iter().find(|slot| slot.terminal.load(Ordering::Relaxed) == key) {
        slot.until_ns.store(until, Ordering::Relaxed);
        return;
    }
    let index = NEXT_TRACED.fetch_add(1, Ordering::Relaxed) % TRACED_SLOTS;
    if let Some(slot) = TRACED.get(index) {
        slot.until_ns.store(0, Ordering::Relaxed);
        slot.terminal.store(key, Ordering::Relaxed);
        slot.until_ns.store(until, Ordering::Relaxed);
    }
}

/// FNV-1a of a terminal id, never 0 (an empty slot).
fn terminal_key(terminal: &str) -> u64 {
    terminal.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
        (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3)
    }) | 1
}

fn record_hop(sink: &Sink, name: &'static str, flow: u64, terminal: &str, tid: u64, t_ns: u64) {
    let bytes = terminal.as_bytes();
    let len = bytes.len().min(TERMINAL_BYTES);
    let mut record = Record {
        name,
        flow,
        terminal: [0; TERMINAL_BYTES],
        terminal_len: u8::try_from(len).unwrap_or(TERMINAL_BYTES_U8),
        tid,
        t_ns,
    };
    if let (Some(into), Some(from)) = (record.terminal.get_mut(..len), bytes.get(..len)) {
        into.copy_from_slice(from);
    }
    push(sink, record);
}

/// [`hop`] for a terminal named by its 16 raw id bytes (the holder, the terminal
/// host): hex-encoded into the record, no allocation.
pub fn hop_id(name: &'static str, flow: u64, terminal: &[u8; 16]) {
    let t_ns = now_ns();
    let mut hex = [0u8; TERMINAL_BYTES];
    for (pair, &byte) in hex.chunks_exact_mut(2).zip(terminal) {
        if let [high, low] = pair {
            *high = hex_digit(byte >> 4);
            *low = hex_digit(byte & 0x0f);
        }
    }
    let tid = flight::record(name, flow, &hex, t_ns);
    let Some(sink) = sink() else { return };
    push(sink, Record { name, flow, terminal: hex, terminal_len: TERMINAL_BYTES_U8, tid, t_ns });
}

/// The lowercase hex digit of the low four bits of `nibble`.
#[inline]
const fn hex_digit(nibble: u8) -> u8 {
    let d = nibble & 0x0f;
    if d < 10 { b'0'.wrapping_add(d) } else { b'a'.wrapping_add(d.wrapping_sub(10)) }
}

fn push(sink: &Sink, record: Record) {
    let shared = &sink.shared;
    if !shared.ring.push(record) {
        shared.dropped.fetch_add(1, Ordering::Relaxed);
        return;
    }
    // Pairs with the writer's fence before it sleeps (see `write_records`).
    fence(Ordering::SeqCst);
    // The first hop after an idle spell wakes the sleeping writer (one swap clears it: one unpark per spell).
    if shared.asleep.load(Ordering::Relaxed) && shared.asleep.swap(false, Ordering::Relaxed) {
        sink.writer.unpark();
        return;
    }
    // The other wake a hop may send: the ring is half full before the next timed drain.
    if shared.ring.waiting() >= HIGH_WATER && !shared.nudged.swap(true, Ordering::Relaxed) {
        sink.writer.unpark();
    }
}

/// Waits until every hop recorded before the call is in the file (tests, and a
/// process that ends on purpose). Returns false when marks are off. Never call
/// it on a request path: it waits for the writer.
pub fn flush() -> bool {
    let Some(sink) = sink() else { return false };
    let shared = &sink.shared;
    let target = shared.ring.tail.load(Ordering::Acquire);
    sink.writer.unpark();
    let mut written = shared.written.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    // A dropped record never took a ring position, so `tail` counts only pushed ones.
    while *written < target {
        let (next, _) = shared
            .written_changed
            .wait_timeout(written, DRAIN_INTERVAL)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        written = next;
        sink.writer.unpark();
    }
    true
}

/// Lowercase hex of a terminal's 16-byte id (the daemon's `TerminalId::to_hex`).
pub fn hex(id: &[u8]) -> String {
    let mut out = Vec::with_capacity(id.len().saturating_mul(2));
    for &byte in id {
        out.push(hex_digit(byte >> 4));
        out.push(hex_digit(byte & 0x0f));
    }
    String::from_utf8(out).unwrap_or_default()
}

#[cfg(target_os = "macos")]
fn now_ns() -> u64 {
    // Declared here as in cmux-tui-platform (process_resources.rs): one clock id, no libc version question.
    const CLOCK_UPTIME_RAW: u32 = 8;
    unsafe extern "C" {
        fn clock_gettime_nsec_np(clock: u32) -> u64;
    }
    // SAFETY: CLOCK_UPTIME_RAW is a valid clock id; the call has no other
    // preconditions and returns 0 on failure.
    unsafe { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
}

#[cfg(not(any(target_os = "macos", windows)))]
fn now_ns() -> u64 {
    let mut now = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `now` is a valid out pointer for the call.
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut now) };
    (now.tv_sec as u64).saturating_mul(1_000_000_000).saturating_add(now.tv_nsec as u64)
}

/// The performance counter in nanoseconds, with no allocation or lock. On most current Windows
/// machines (an invariant TSC) both reads come from user-mode shared data with no kernel entry;
/// with an HPET or PM-timer counter Windows enters the kernel, as close to the rule as the platform
/// allows. Declared here as on macOS, so the crate stays std and libc only.
#[cfg(windows)]
fn now_ns() -> u64 {
    unsafe extern "system" {
        fn QueryPerformanceCounter(count: *mut i64) -> i32;
        fn QueryPerformanceFrequency(frequency: *mut i64) -> i32;
    }
    let (mut count, mut frequency) = (0i64, 0i64);
    // SAFETY: both are valid out pointers; the calls have no other preconditions and cannot
    // fail on Windows XP and later.
    unsafe {
        QueryPerformanceCounter(&mut count);
        QueryPerformanceFrequency(&mut frequency);
    }
    if frequency <= 0 {
        return 0;
    }
    let ns =
        u128::from(count.unsigned_abs()) * 1_000_000_000 / u128::from(frequency.unsigned_abs());
    u64::try_from(ns).unwrap_or(u64::MAX)
}

/// The system-wide id of the calling thread (the id Instruments and
/// `log stream` show).
#[cfg(target_os = "macos")]
fn thread_id() -> u64 {
    let mut id = 0u64;
    // SAFETY: a null thread means the calling thread; `id` is a valid out pointer.
    unsafe { libc::pthread_threadid_np(0, &mut id) };
    id
}

#[cfg(target_os = "linux")]
fn thread_id() -> u64 {
    // SAFETY: gettid has no preconditions.
    unsafe { libc::gettid() as u64 }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn thread_id() -> u64 {
    0
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
