//! How long each step of an owner's startup took (`startup-timings.jsonl`).
//!
//! A relaunch whose first answer took 10-17 s left no trace of where the
//! time went (2026-10-28). The owner times its startup as contiguous laps,
//! from the start of startup to the moment it can first answer, and appends
//! one JSON line per start to `startup-timings.jsonl` in its session
//! directory, keeping the latest [`KEPT_STARTS`] starts:
//!
//! ```json
//! {"pid":123,"at_ms":1793260000000,"total_ms":13210.4,
//!  "steps":[{"step":"socket.bind","ms":1.2},{"step":"registry.open","ms":2950.1}]}
//! ```
//!
//! Laps never overlap and are recorded in order, so their sum is at most the
//! total. Time a nested phase's own steps did not cover is named
//! `<phase>.other`. A step that names its parts keeps its own name for that
//! time: `mux.build` and `registry.migrations.rehome` are the rest of their
//! step, written after the entries that have the name as a prefix.
//!
//! The clock starts at the process's first statement, not at the owner's
//! first step: the process marks its own steps before it knows it is an
//! owner ([`process_mark`], `process.*` laps). A first start after a bump
//! spent 1.5 s of a 1.5 s start before the owner's clock (2026-11-09).

pub mod restore_progress;

use std::borrow::Cow;
use std::fs;
use std::io::Write;
use std::path::Path;
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The file each owner start appends its timings to, in the session directory.
pub const STARTUP_TIMINGS_FILE: &str = "startup-timings.jsonl";
/// Starts the file keeps; older lines are dropped.
pub const KEPT_STARTS: usize = 20;

/// The process's steps before the owner's clock: each the step that ended at
/// its instant. The first is the process's start.
static PROCESS_MARKS: Mutex<Vec<(&'static str, Instant)>> = Mutex::new(Vec::new());

/// Marks the end of the process's `step` now (`process.start` first, at
/// the first statement of main). [`StartupTimings::from_process_start`]
/// turns the marks into laps.
pub fn process_mark(step: &'static str) {
    PROCESS_MARKS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .push((step, Instant::now()));
}

/// The named, ordered laps of one startup.
#[derive(Debug, Clone)]
pub struct StartupTimings {
    started: Instant,
    mark: Instant,
    steps: Vec<Step>,
}

/// One lap: its name, how long it took and, for a lap over table rows, how
/// many rows it changed. 2 laps of the output store have no table: the count
/// of its scan (`mux.build.output_store.snapshot_scan`) is the snapshot
/// headers that it read, and the count of its parked trim
/// (`mux.build.output_store.parked_trim`) is the rewrites of a snapshot file
/// that the pass ran. An entry of [`StartupTimings::record_count`] is a count
/// with no lap: its time is 0.
#[derive(Debug, Clone)]
struct Step {
    name: Cow<'static, str>,
    took: Duration,
    rows: Option<u64>,
}

impl Default for StartupTimings {
    fn default() -> Self {
        Self::start()
    }
}

impl StartupTimings {
    /// Starts the clock now.
    pub fn start() -> Self {
        let now = Instant::now();
        Self { started: now, mark: now, steps: Vec::new() }
    }

    /// Starts the clock at the process's first mark, with the time between
    /// marks as laps and the time since the last one as `rest`. Without
    /// marks, the clock starts now.
    pub fn from_process_start(rest: &'static str) -> Self {
        let marks = std::mem::take(
            &mut *PROCESS_MARKS.lock().unwrap_or_else(std::sync::PoisonError::into_inner),
        );
        let Some((_, started)) = marks.first().copied() else { return Self::start() };
        let mut timings = Self { started, mark: started, steps: Vec::with_capacity(marks.len()) };
        for (step, at) in marks.into_iter().skip(1) {
            let took = at.saturating_duration_since(timings.mark);
            timings.steps.push(Step { name: Cow::Borrowed(step), took, rows: None });
            timings.mark = at;
        }
        timings.lap(rest);
        timings
    }

    /// Records the time since the previous lap (or the start) as `step`.
    pub fn lap(&mut self, step: &'static str) {
        let now = Instant::now();
        let took = now.saturating_duration_since(self.mark);
        self.steps.push(Step { name: Cow::Borrowed(step), took, rows: None });
        self.mark = now;
    }

    /// Records a step timed by its caller, named at run time, with the rows
    /// it changed (a table's share of a migration). It does not move the
    /// lap mark: a phase collects these on its own clock and the caller
    /// [`absorb`](Self::absorb)s it, which names the rest of the phase.
    pub fn record_rows(&mut self, step: String, took: Duration, rows: u64) {
        self.steps.push(Step { name: Cow::Owned(step), took, rows: Some(rows) });
    }

    /// Records a step timed by its caller, with no count. As
    /// [`record_rows`](Self::record_rows), it does not move the lap mark.
    pub fn record(&mut self, step: &'static str, took: Duration) {
        self.steps.push(Step { name: Cow::Borrowed(step), took, rows: None });
    }

    /// Records a count with no time of its own, before the lap that grows
    /// with it (the entries of a directory that a scan lists, the terminals
    /// that a pass goes over). Its entry has 0 ms and the count as `rows`; it
    /// does not move the lap mark.
    pub fn record_count(&mut self, step: &'static str, count: u64) {
        self.steps.push(Step {
            name: Cow::Borrowed(step),
            took: Duration::ZERO,
            rows: Some(count),
        });
    }

    /// Takes `inner`'s laps, which ran since this clock's previous lap, and
    /// names the rest of that time `other` (the phase's untimed work).
    pub fn absorb(&mut self, inner: StartupTimings, other: &'static str) {
        let now = Instant::now();
        let span = now.saturating_duration_since(self.mark);
        let covered: Duration = inner.steps.iter().map(|step| step.took).sum();
        self.steps.extend(inner.steps);
        self.steps.push(Step {
            name: Cow::Borrowed(other),
            took: span.saturating_sub(covered),
            rows: None,
        });
        self.mark = now;
    }

    /// The laps so far, in order.
    pub fn steps(&self) -> Vec<(&str, Duration)> {
        self.steps.iter().map(|step| (step.name.as_ref(), step.took)).collect()
    }

    /// From the start of the clock to now.
    pub fn total(&self) -> Duration {
        self.started.elapsed()
    }

    /// One JSON line: the process, when, the total and each lap.
    pub fn to_line(&self, pid: u32, at_ms: u64) -> serde_json::Value {
        let ms_value = |took: Duration| {
            let rounded = (took.as_secs_f64() * 10_000.0).round() / 10.0;
            serde_json::Number::from_f64(rounded)
                .map_or(serde_json::Value::Null, serde_json::Value::Number)
        };
        let mut steps = Vec::with_capacity(self.steps.len());
        for step in &self.steps {
            let mut obj = serde_json::Map::with_capacity(if step.rows.is_some() { 3 } else { 2 });
            obj.insert("step".to_owned(), serde_json::Value::String(step.name.as_ref().to_owned()));
            obj.insert("ms".to_owned(), ms_value(step.took));
            if let Some(rows) = step.rows {
                obj.insert("rows".to_owned(), serde_json::Value::from(rows));
            }
            steps.push(serde_json::Value::Object(obj));
        }
        let mut root = serde_json::Map::with_capacity(4);
        root.insert("pid".to_owned(), serde_json::Value::from(pid));
        root.insert("at_ms".to_owned(), serde_json::Value::from(at_ms));
        root.insert("total_ms".to_owned(), ms_value(self.total()));
        root.insert("steps".to_owned(), serde_json::Value::Array(steps));
        serde_json::Value::Object(root)
    }

    fn write_slowest_into(&self, count: usize, out: &mut String) {
        if count == 0 || self.steps.is_empty() {
            return;
        }
        let k = count.min(self.steps.len());
        if k <= 8 {
            // Stable top-k selection in a single O(N) pass with zero heap allocation.
            let mut top: [(Duration, usize); 8] = [(Duration::ZERO, usize::MAX); 8];
            let mut filled = 0usize;
            for (idx, step) in self.steps.iter().enumerate() {
                let candidate = (step.took, idx);
                let mut pos = filled;
                while pos > 0 {
                    let prev = top
                        .get(pos.saturating_sub(1))
                        .copied()
                        .unwrap_or((Duration::ZERO, usize::MAX));
                    // Higher duration comes first; equal durations keep original order (lower idx).
                    if candidate.0 > prev.0 || (candidate.0 == prev.0 && candidate.1 < prev.1) {
                        if pos < k
                            && let Some(dst) = top.get_mut(pos)
                        {
                            *dst = prev;
                        }
                        pos = pos.saturating_sub(1);
                    } else {
                        break;
                    }
                }
                if pos < k {
                    if let Some(dst) = top.get_mut(pos) {
                        *dst = candidate;
                    }
                    if filled < k {
                        filled = filled.saturating_add(1);
                    }
                }
            }
            for (i, (_, idx)) in top.into_iter().take(filled).enumerate() {
                if let Some(step) = self.steps.get(idx) {
                    if i > 0 {
                        out.push_str(", ");
                    }
                    out.push_str(step.name.as_ref());
                    out.push(' ');
                    push_u128(out, step.took.as_millis());
                    out.push_str(" ms");
                }
            }
            return;
        }
        let mut order: Vec<(Duration, usize)> =
            self.steps.iter().enumerate().map(|(idx, step)| (step.took, idx)).collect();
        let cmp = |a: &(Duration, usize), b: &(Duration, usize)| {
            b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1))
        };
        if k < order.len() {
            order.select_nth_unstable_by(k.saturating_sub(1), cmp);
            order.truncate(k);
        }
        order.sort_unstable_by(cmp);
        for (i, (_, idx)) in order.into_iter().enumerate() {
            if let Some(step) = self.steps.get(idx) {
                if i > 0 {
                    out.push_str(", ");
                }
                out.push_str(step.name.as_ref());
                out.push(' ');
                push_u128(out, step.took.as_millis());
                out.push_str(" ms");
            }
        }
    }

    /// A one-line summary for the log: the total and the slowest laps.
    pub fn summary(&self) -> String {
        let mut out = String::with_capacity(128);
        out.push_str("startup ");
        push_u128(&mut out, self.total().as_millis());
        out.push_str(" ms to the first answer; slowest: ");
        self.write_slowest_into(3, &mut out);
        out
    }

    /// The `count` slowest laps, slowest first: `step N ms, ...`.
    pub fn slowest(&self, count: usize) -> String {
        if count == 0 || self.steps.is_empty() {
            return String::new();
        }
        let mut out = String::with_capacity(count.min(self.steps.len()).saturating_mul(32));
        self.write_slowest_into(count, &mut out);
        out
    }
}

fn push_u128(out: &mut String, mut n: u128) {
    let mut buf = [0u8; 39];
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(n % 10).unwrap_or(0));
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    if let Ok(s) = std::str::from_utf8(buf.get(pos..).unwrap_or_default()) {
        out.push_str(s);
    }
}

/// Formats `.<STARTUP_TIMINGS_FILE>.<pid>` on the stack to avoid a temporary `String` allocation
/// when creating the atomic staging path.
fn staged_timings_path(session_dir: &Path) -> std::path::PathBuf {
    const PREFIX: &[u8] = b".startup-timings.jsonl.";
    let mut buf = [0u8; 40];
    let mut len = PREFIX.len();
    if let Some(dst) = buf.get_mut(..len) {
        dst.copy_from_slice(PREFIX);
    }
    let mut pid_buf = [0u8; 10];
    let mut pid = std::process::id();
    let mut pos = pid_buf.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = pid_buf.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(pid % 10).unwrap_or(0));
        }
        pid /= 10;
        if pid == 0 {
            break;
        }
    }
    let digits = pid_buf.get(pos..).unwrap_or_default();
    if let Some(dst) = buf.get_mut(len..len.saturating_add(digits.len())) {
        dst.copy_from_slice(digits);
        len = len.saturating_add(digits.len());
    }
    let name =
        std::str::from_utf8(buf.get(..len).unwrap_or_default()).unwrap_or(STARTUP_TIMINGS_FILE);
    session_dir.join(name)
}

/// Milliseconds since the Unix epoch now.
pub fn unix_now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|now| u64::try_from(now.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or_default()
}

/// Appends `line` to the session's timings file, keeping the latest
/// [`KEPT_STARTS`] lines. Written to a temporary file and renamed, so a
/// reader never sees half a line.
pub fn append_startup_timings(session_dir: &Path, line: &serde_json::Value) -> std::io::Result<()> {
    let path = session_dir.join(STARTUP_TIMINGS_FILE);
    let previous = fs::read_to_string(&path).unwrap_or_default();
    let keep_prev = KEPT_STARTS.saturating_sub(1);
    let mut kept_rev: [&str; KEPT_STARTS] = [""; KEPT_STARTS];
    let mut kept_count = 0usize;
    let mut prev_bytes = 0usize;
    for prev_line in previous.lines().rev().filter(|l| !l.trim().is_empty()).take(keep_prev) {
        if let Some(slot) = kept_rev.get_mut(kept_count) {
            *slot = prev_line;
            kept_count = kept_count.saturating_add(1);
            prev_bytes = prev_bytes.saturating_add(prev_line.len()).saturating_add(1);
        }
    }
    let mut buf = Vec::with_capacity(prev_bytes.saturating_add(256));
    for prev_line in kept_rev.into_iter().take(kept_count).rev() {
        buf.extend_from_slice(prev_line.as_bytes());
        buf.push(b'\n');
    }
    if KEPT_STARTS > 0 {
        let _ = serde_json::to_writer(&mut buf, line);
        buf.push(b'\n');
    }
    let staged = staged_timings_path(session_dir);
    {
        let mut file = fs::File::create(&staged)?;
        file.write_all(&buf)?;
    }
    fs::rename(&staged, &path).inspect_err(|_| {
        let _ = fs::remove_file(&staged);
    })
}

enum PrefilterResult {
    NoMatch,
    MaybeMatch,
}

#[inline]
fn is_json_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | b'\n')
}

fn skip_ws(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        if is_json_ws(b) {
            i = i.saturating_add(1);
        } else {
            break;
        }
    }
    i
}

/// Skips a JSON string starting at the opening `"` and returns the index right after the closing `"`.
fn skip_json_string(bytes: &[u8], mut i: usize) -> Option<usize> {
    if bytes.get(i) != Some(&b'"') {
        return None;
    }
    i = i.saturating_add(1);
    while let Some(&b) = bytes.get(i) {
        match b {
            b'\\' => {
                i = i.saturating_add(2);
            }
            b'"' => return Some(i.saturating_add(1)),
            _ => i = i.saturating_add(1),
        }
    }
    None
}

/// Skips any JSON value starting at `i` and returns the index immediately after it.
fn skip_json_value(bytes: &[u8], mut i: usize) -> Option<usize> {
    match bytes.get(i)? {
        b'"' => skip_json_string(bytes, i),
        b'{' | b'[' => {
            let mut depth = 0usize;
            while let Some(&b) = bytes.get(i) {
                match b {
                    b'"' => i = skip_json_string(bytes, i)?,
                    b'{' | b'[' => {
                        depth = depth.checked_add(1)?;
                        i = i.saturating_add(1);
                    }
                    b'}' | b']' => {
                        depth = depth.checked_sub(1)?;
                        i = i.saturating_add(1);
                        if depth == 0 {
                            return Some(i);
                        }
                    }
                    _ => i = i.saturating_add(1),
                }
            }
            None
        }
        _ => {
            while let Some(&b) = bytes.get(i) {
                if matches!(b, b',' | b'}' | b']') || is_json_ws(b) {
                    return Some(i);
                }
                i = i.saturating_add(1);
            }
            Some(i)
        }
    }
}

/// Parses a top-level JSON integer field value without allocation; returns `(parsed_u64, next_idx)`.
fn parse_u64_value(bytes: &[u8], i: usize) -> Option<(Option<u64>, usize)> {
    let first = *bytes.get(i)?;
    if !first.is_ascii_digit() {
        return skip_json_value(bytes, i).map(|next| (None, next));
    }
    let mut idx = i;
    let mut acc = 0u64;
    let mut overflow = false;
    while let Some(&b) = bytes.get(idx) {
        if b.is_ascii_digit() {
            let digit = u64::from(b.saturating_sub(b'0'));
            match acc.checked_mul(10).and_then(|v| v.checked_add(digit)) {
                Some(v) => acc = v,
                None => overflow = true,
            }
            idx = idx.saturating_add(1);
        } else {
            break;
        }
    }
    // If followed by `.`, `e`, or `E`, it is a float (not a u64); skip the rest of the number.
    if let Some(&b) = bytes.get(idx)
        && !matches!(b, b',' | b'}' | b']')
        && !is_json_ws(b)
    {
        return skip_json_value(bytes, i).map(|next| (None, next));
    }
    let val = if overflow { None } else { Some(acc) };
    Some((val, idx))
}

/// Zero-allocation prefilter checking whether a JSONL line could be a top-level JSON object with
/// `pid == want_pid` and `at_ms == want_at_ms`. Conservatively returns `MaybeMatch` on escaped keys
/// or unexpected syntax so callers fall back to `serde_json::from_str`.
fn prefilter_pid_at_ms(line: &str, want_pid: u64, want_at_ms: u64) -> PrefilterResult {
    let bytes = line.as_bytes();
    let mut i = skip_ws(bytes, 0);
    if bytes.get(i) != Some(&b'{') {
        return PrefilterResult::NoMatch;
    }
    i = i.saturating_add(1);
    let mut seen_pid: Option<u64> = None;
    let mut seen_at_ms: Option<u64> = None;
    loop {
        i = skip_ws(bytes, i);
        match bytes.get(i) {
            Some(&b'}') => break,
            Some(&b',') => {
                i = skip_ws(bytes, i.saturating_add(1));
            }
            _ => {}
        }
        if bytes.get(i) != Some(&b'"') {
            return PrefilterResult::MaybeMatch;
        }
        let key_start = i.saturating_add(1);
        let mut k = key_start;
        while let Some(&b) = bytes.get(k) {
            match b {
                b'\\' => return PrefilterResult::MaybeMatch,
                b'"' => break,
                _ => k = k.saturating_add(1),
            }
        }
        if bytes.get(k) != Some(&b'"') {
            return PrefilterResult::MaybeMatch;
        }
        let key = bytes.get(key_start..k).unwrap_or_default();
        i = skip_ws(bytes, k.saturating_add(1));
        if bytes.get(i) != Some(&b':') {
            return PrefilterResult::MaybeMatch;
        }
        i = skip_ws(bytes, i.saturating_add(1));
        if key == b"pid" {
            let Some((val, next)) = parse_u64_value(bytes, i) else {
                return PrefilterResult::MaybeMatch;
            };
            seen_pid = val;
            i = next;
        } else if key == b"at_ms" {
            let Some((val, next)) = parse_u64_value(bytes, i) else {
                return PrefilterResult::MaybeMatch;
            };
            seen_at_ms = val;
            i = next;
        } else {
            let Some(next) = skip_json_value(bytes, i) else {
                return PrefilterResult::MaybeMatch;
            };
            i = next;
        }
    }
    if seen_pid == Some(want_pid) && seen_at_ms == Some(want_at_ms) {
        PrefilterResult::MaybeMatch
    } else {
        PrefilterResult::NoMatch
    }
}

/// Puts `laps` on the line of the start `pid` at `at_ms` as the list `after_ready`: the laps
/// of work that ended after that start could first answer. The line's other fields do not
/// change. `false` when the file has no such line (it left the latest [`KEPT_STARTS`]). The
/// caller serializes this with [`append_startup_timings`] for its own process.
pub fn add_after_ready(
    session_dir: &Path,
    pid: u32,
    at_ms: u64,
    laps: &serde_json::Value,
) -> std::io::Result<bool> {
    let path = session_dir.join(STARTUP_TIMINGS_FILE);
    let previous = fs::read_to_string(&path).unwrap_or_default();
    let want_pid = u64::from(pid);
    let mut match_index: Option<usize> = None;
    let mut updated_value: Option<serde_json::Value> = None;
    let mut non_empty_lines: Vec<&str> = Vec::with_capacity(KEPT_STARTS);
    for line in previous.lines().filter(|line| !line.trim().is_empty()) {
        let idx = non_empty_lines.len();
        non_empty_lines.push(line);
        if match_index.is_some() {
            continue;
        }
        if matches!(prefilter_pid_at_ms(line, want_pid, at_ms), PrefilterResult::NoMatch) {
            continue;
        }
        let Ok(mut value) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        let number = |key: &str| value.get(key).and_then(serde_json::Value::as_u64);
        if number("pid") != Some(want_pid) || number("at_ms") != Some(at_ms) {
            continue;
        }
        let Some(fields) = value.as_object_mut() else {
            continue;
        };
        fields.insert("after_ready".into(), laps.clone());
        match_index = Some(idx);
        updated_value = Some(value);
    }
    let (Some(target_idx), Some(replacement)) = (match_index, updated_value) else {
        return Ok(false);
    };
    let mut buf = Vec::with_capacity(previous.len().saturating_add(256));
    for (idx, line) in non_empty_lines.into_iter().enumerate() {
        if idx == target_idx {
            let _ = serde_json::to_writer(&mut buf, &replacement);
        } else {
            buf.extend_from_slice(line.as_bytes());
        }
        buf.push(b'\n');
    }
    let staged = staged_timings_path(session_dir);
    {
        let mut file = fs::File::create(&staged)?;
        file.write_all(&buf)?;
    }
    fs::rename(&staged, &path).inspect_err(|_| {
        let _ = fs::remove_file(&staged);
    })?;
    Ok(true)
}

#[cfg(test)]
#[path = "startup_timings_tests.rs"]
mod tests;
