//! Debug timing marks on the terminal create path (R81; zero-wait IX0).
//!
//! Off unless `CMUX_TUI_DEBUG_SPANS` names a file. A create starts a
//! [`Trace`] at the time its request arrived; code on the path calls
//! [`mark`] with a name, which records the time since arrival on the trace
//! installed on the current thread (and does nothing when no trace is
//! installed, as on every thread outside a create). The trace moves with
//! the create between threads ([`take`], [`install`]) and is appended to the
//! file as one JSON line when the reply is queued ([`finish`]):
//! `{"label":"new-tab","total_us":N,"marks":[["name",us],...]}`, with
//! `"terminal":"<hex>"` once the trace names its terminal ([`label_terminal`],
//! [`follow`]). The gap before a mark is the cost of the step the mark names.
//!
//! A create that [`follow`]s its terminal also owes it [`FOLLOW_MARKS`],
//! recorded once each by [`terminal_mark`] from the output paths, from the
//! same request arrival, as one line each labelled `<label>.follow`.

use std::borrow::Cow;
use std::cell::RefCell;
use std::io::Write;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::Instant;

/// Marks of one create, measured from the arrival of its request.
pub struct Trace {
    label: &'static str,
    start: Instant,
    marks: Vec<(Cow<'static, str>, u64)>,
    /// The terminal the trace is about (the caller-minted id of a create,
    /// the host's own id in a host process).
    terminal: Option<String>,
}

/// What a followed terminal owes after its create's trace: the first output
/// the daemon reads from its host, the first output with text a person sees
/// (a printable byte outside escape sequences: login(1)'s "Last login", or
/// the prompt), its first prompt mark (OSC 133;A), and the first output it
/// sends an attachment.
pub const FOLLOW_MARKS: [&str; 4] = [
    "host.first_output",
    "first_printable_output",
    "first_prompt_mark",
    "attach.first_output_sent",
];

const BIT_HOST_FIRST_OUTPUT: u8 = 1 << 0;
const BIT_FIRST_PRINTABLE: u8 = 1 << 1;
const BIT_FIRST_PROMPT_MARK: u8 = 1 << 2;
const BIT_ATTACH_FIRST_OUTPUT: u8 = 1 << 3;
const ALL_FOLLOW_BITS: u8 =
    BIT_HOST_FIRST_OUTPUT | BIT_FIRST_PRINTABLE | BIT_FIRST_PROMPT_MARK | BIT_ATTACH_FIRST_OUTPUT;

#[inline]
fn follow_bit(name: &str) -> u8 {
    match name {
        "host.first_output" => BIT_HOST_FIRST_OUTPUT,
        "first_printable_output" => BIT_FIRST_PRINTABLE,
        "first_prompt_mark" => BIT_FIRST_PROMPT_MARK,
        "attach.first_output_sent" => BIT_ATTACH_FIRST_OUTPUT,
        _ => 0,
    }
}

/// Followed terminals kept at most; a terminal that never prints is dropped
/// oldest first.
const FOLLOW_LIMIT: usize = 64;

/// How long a terminal stays followed: one never attached (a headless
/// create, a tab closed first) must not keep every output path checking.
const FOLLOW_WINDOW: std::time::Duration = std::time::Duration::from_secs(10);

/// A terminal still owed some of [`FOLLOW_MARKS`].
struct Followed {
    label: &'static str,
    terminal: String,
    start: Instant,
    left_bits: u8,
}

static FOLLOWED: Mutex<std::collections::VecDeque<Followed>> =
    Mutex::new(std::collections::VecDeque::new());

/// Some terminal is owed a mark: the only check output paths pay otherwise.
static FOLLOWING: AtomicBool = AtomicBool::new(false);

thread_local! {
    static CURRENT: RefCell<Option<Trace>> = const { RefCell::new(None) };
}

fn sink() -> Option<&'static Mutex<std::fs::File>> {
    static SINK: OnceLock<Option<Mutex<std::fs::File>>> = OnceLock::new();
    SINK.get_or_init(|| {
        let path = std::env::var_os("CMUX_TUI_DEBUG_SPANS").filter(|path| !path.is_empty())?;
        std::fs::OpenOptions::new().create(true).append(true).open(path).ok().map(Mutex::new)
    })
    .as_ref()
}

/// Whether marks are recorded in this process.
pub(crate) fn enabled() -> bool {
    sink().is_some()
}

impl Trace {
    /// A trace for a request that arrived at `start`, or `None` when marks
    /// are off.
    pub fn start(label: &'static str, start: Instant) -> Option<Self> {
        enabled().then(|| Self { label, start, marks: Vec::new(), terminal: None })
    }
}

/// Make `trace` the current thread's trace.
pub fn install(trace: Option<Trace>) {
    if let Some(trace) = trace {
        CURRENT.with(|current| *current.borrow_mut() = Some(trace));
    }
}

/// Remove and return the current thread's trace.
pub fn take() -> Option<Trace> {
    if !enabled() {
        return None;
    }
    CURRENT.with(|current| current.borrow_mut().take())
}

/// Record `name` on the current thread's trace, if any.
pub fn mark(name: &'static str) {
    mark_with(|| Cow::Borrowed(name));
}

/// Record a computed name; `name` runs only when a trace is installed.
pub fn mark_with(name: impl FnOnce() -> Cow<'static, str>) {
    if !enabled() {
        return;
    }
    CURRENT.with(|current| {
        if let Ok(mut current) = current.try_borrow_mut()
            && let Some(trace) = current.as_mut()
        {
            let elapsed = u64::try_from(trace.start.elapsed().as_micros()).unwrap_or(u64::MAX);
            trace.marks.push((name(), elapsed));
        }
    });
}

/// Name the terminal of the current thread's trace, if any; `terminal` runs
/// only when a trace is installed.
pub fn label_terminal(terminal: impl FnOnce() -> String) {
    if !enabled() {
        return;
    }
    CURRENT.with(|current| {
        if let Ok(mut current) = current.try_borrow_mut()
            && let Some(trace) = current.as_mut()
        {
            trace.terminal = Some(terminal());
        }
    });
}

/// Name `terminal` on the current thread's trace and owe it
/// [`FOLLOW_MARKS`], measured from the same request arrival.
pub fn follow(terminal: &str) {
    if !enabled() {
        return;
    }
    let followed = CURRENT.with(|current| {
        let mut current = current.try_borrow_mut().ok()?;
        let trace = current.as_mut()?;
        trace.terminal = Some(terminal.to_owned());
        Some(Followed {
            label: trace.label,
            terminal: terminal.to_owned(),
            start: trace.start,
            left_bits: ALL_FOLLOW_BITS,
        })
    });
    let Some(followed) = followed else { return };
    let mut owed = FOLLOWED.lock().unwrap_or_else(PoisonError::into_inner);
    owed.retain(|entry| entry.terminal != followed.terminal);
    if owed.len() >= FOLLOW_LIMIT {
        owed.pop_front();
    }
    owed.push_back(followed);
    FOLLOWING.store(true, Ordering::Release);
}

/// Whether some terminal is owed a mark ([`follow`]).
pub fn following() -> bool {
    FOLLOWING.load(Ordering::Acquire)
}

/// Whether `terminal` is still owed `name`.
pub fn owes(terminal: &str, name: &'static str) -> bool {
    let bit = follow_bit(name);
    bit != 0
        && following()
        && FOLLOWED
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .any(|entry| entry.terminal == terminal && (entry.left_bits & bit) != 0)
}

/// Record `name` for `terminal` the first time, if it is followed.
pub fn terminal_mark(terminal: &str, name: &'static str) {
    let bit = follow_bit(name);
    if bit == 0 || !following() {
        return;
    }
    let (label, elapsed) = {
        let mut owed = FOLLOWED.lock().unwrap_or_else(PoisonError::into_inner);
        owed.retain(|entry| entry.start.elapsed() < FOLLOW_WINDOW);
        if owed.is_empty() {
            FOLLOWING.store(false, Ordering::Release);
        }
        let Some(index) = owed
            .iter()
            .position(|entry| entry.terminal == terminal && (entry.left_bits & bit) != 0)
        else {
            return;
        };
        let Some(entry) = owed.get_mut(index) else {
            return;
        };
        entry.left_bits &= !bit;
        let found =
            (entry.label, u64::try_from(entry.start.elapsed().as_micros()).unwrap_or(u64::MAX));
        if entry.left_bits == 0 {
            owed.remove(index);
        }
        if owed.is_empty() {
            FOLLOWING.store(false, Ordering::Release);
        }
        found
    };
    write_follow_line(label, terminal, name, elapsed);
}

/// OSC 133;A, the shell's prompt start (`ShellMark::PromptStart`).
const PROMPT_START: &[u8] = b"\x1b]133;A";

/// The first output, first printable output and first prompt mark of
/// `terminal`, when its create follows it: called with each chunk of
/// output the daemon reads for it, from its terminal host or from the
/// holder. A mark split across two chunks is missed.
pub fn output_marks(terminal: &str, output: &[u8]) {
    if !following() {
        return;
    }
    // Check which output bits are owed in a single lock acquisition.
    let owed_bits = {
        let mut owed = FOLLOWED.lock().unwrap_or_else(PoisonError::into_inner);
        owed.retain(|entry| entry.start.elapsed() < FOLLOW_WINDOW);
        if owed.is_empty() {
            FOLLOWING.store(false, Ordering::Release);
            return;
        }
        owed.iter().find(|entry| entry.terminal == terminal).map_or(0, |entry| entry.left_bits)
            & (BIT_HOST_FIRST_OUTPUT | BIT_FIRST_PRINTABLE | BIT_FIRST_PROMPT_MARK)
    };
    if owed_bits == 0 {
        return;
    }
    let mut fired = owed_bits & BIT_HOST_FIRST_OUTPUT;
    if (owed_bits & BIT_FIRST_PRINTABLE) != 0 && has_printable_text(output) {
        fired |= BIT_FIRST_PRINTABLE;
    }
    if (owed_bits & BIT_FIRST_PROMPT_MARK) != 0
        && output.windows(PROMPT_START.len()).any(|window| window == PROMPT_START)
    {
        fired |= BIT_FIRST_PROMPT_MARK;
    }
    if fired == 0 {
        return;
    }
    let claimed = {
        let mut owed = FOLLOWED.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(index) = owed.iter().position(|entry| entry.terminal == terminal) else {
            return;
        };
        let Some(entry) = owed.get_mut(index) else {
            return;
        };
        let actual = entry.left_bits & fired;
        if actual == 0 {
            return;
        }
        entry.left_bits &= !actual;
        let result = (
            entry.label,
            u64::try_from(entry.start.elapsed().as_micros()).unwrap_or(u64::MAX),
            actual,
        );
        if entry.left_bits == 0 {
            owed.remove(index);
        }
        if owed.is_empty() {
            FOLLOWING.store(false, Ordering::Release);
        }
        result
    };
    let (label, elapsed, actual) = claimed;
    if (actual & BIT_HOST_FIRST_OUTPUT) != 0 {
        write_follow_line(label, terminal, "host.first_output", elapsed);
    }
    if (actual & BIT_FIRST_PRINTABLE) != 0 {
        write_follow_line(label, terminal, "first_printable_output", elapsed);
    }
    if (actual & BIT_FIRST_PROMPT_MARK) != 0 {
        write_follow_line(label, terminal, "first_prompt_mark", elapsed);
    }
}

/// Whether `output` has a printable byte outside escape sequences (CSI, OSC,
/// DCS/SOS/PM/APC strings, and escapes with intermediates such as `ESC ( B`).
/// Printable is ASCII graphic or a UTF-8 lead byte; C1 controls are not. A
/// sequence split across two chunks may be misread; this only times a debug
/// mark.
fn has_printable_text(output: &[u8]) -> bool {
    let mut i = 0usize;
    while let Some(&byte) = output.get(i) {
        i = i.saturating_add(1);
        match byte {
            0x1b => match output.get(i).copied() {
                Some(b'[') => {
                    i = i.saturating_add(1);
                    while let Some(&b) = output.get(i) {
                        i = i.saturating_add(1);
                        if (0x40..=0x7e).contains(&b) {
                            break;
                        }
                    }
                }
                Some(b']' | b'P' | b'X' | b'^' | b'_') => {
                    i = i.saturating_add(1);
                    while let Some(&b) = output.get(i) {
                        i = i.saturating_add(1);
                        if b == 0x07 {
                            break;
                        }
                        if b == 0x1b && output.get(i) == Some(&b'\\') {
                            i = i.saturating_add(1);
                            break;
                        }
                    }
                }
                // Intermediates, then one final byte.
                Some(0x20..=0x2f) => {
                    i = i.saturating_add(1);
                    while let Some(&b) = output.get(i) {
                        i = i.saturating_add(1);
                        if !(0x20..=0x2f).contains(&b) {
                            break;
                        }
                    }
                }
                Some(_) => i = i.saturating_add(1),
                None => {}
            },
            0x21..=0x7e | 0xc2..=0xf4 => return true,
            _ => {}
        }
    }
    false
}

/// Append `trace` to the marks file.
pub fn finish(trace: Option<Trace>) {
    let Some(trace) = trace else { return };
    let total_us = u64::try_from(trace.start.elapsed().as_micros()).unwrap_or(u64::MAX);
    let mut buf = Vec::with_capacity(96usize.saturating_add(trace.marks.len().saturating_mul(32)));
    buf.extend_from_slice(b"{\"label\":");
    let _ = serde_json::to_writer(&mut buf, trace.label);
    buf.extend_from_slice(b",\"marks\":[");
    for (i, (name, elapsed)) in trace.marks.iter().enumerate() {
        if i > 0 {
            buf.push(b',');
        }
        buf.push(b'[');
        let _ = serde_json::to_writer(&mut buf, name.as_ref());
        let _ = write!(buf, ",{elapsed}]");
    }
    buf.push(b']');
    if let Some(terminal) = &trace.terminal {
        buf.extend_from_slice(b",\"terminal\":");
        let _ = serde_json::to_writer(&mut buf, terminal);
    }
    let _ = writeln!(buf, ",\"total_us\":{total_us}}}");
    write_raw(&buf);
}

fn write_follow_line(label: &str, terminal: &str, name: &str, elapsed: u64) {
    let mut buf = Vec::with_capacity(
        96usize
            .saturating_add(label.len())
            .saturating_add(terminal.len())
            .saturating_add(name.len()),
    );
    buf.extend_from_slice(b"{\"label\":\"");
    // label is a static ASCII trace label; escape safely via serde_json if needed.
    if label.bytes().all(|b| b >= 0x20 && b != b'"' && b != b'\\') {
        buf.extend_from_slice(label.as_bytes());
        buf.extend_from_slice(b".follow\"");
    } else {
        buf.truncate(b"{\"label\":".len());
        let full = format!("{label}.follow");
        let _ = serde_json::to_writer(&mut buf, &full);
    }
    buf.extend_from_slice(b",\"marks\":[[");
    let _ = serde_json::to_writer(&mut buf, name);
    let _ = write!(buf, ",{elapsed}]],\"terminal\":");
    let _ = serde_json::to_writer(&mut buf, terminal);
    let _ = writeln!(buf, ",\"total_us\":{elapsed}}}");
    write_raw(&buf);
}

fn write_raw(bytes: &[u8]) {
    let Some(sink) = sink() else { return };
    if let Ok(mut file) = sink.lock() {
        let _ = file.write_all(bytes);
    }
}

/// Mark the start of every commit on a registry connection: the gap after
/// `sqlite.commit` is the commit's write and sync.
#[cfg(feature = "rusqlite")]
pub fn traced(connection: rusqlite::Connection) -> rusqlite::Connection {
    if enabled() {
        let _ = connection.commit_hook(Some(|| {
            mark("sqlite.commit");
            false
        }));
    }
    connection
}
