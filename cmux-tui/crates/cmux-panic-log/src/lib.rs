//! The panic log of cmux's background processes.
//!
//! A detached daemon (the session owner, the acpmux daemon) has no stdio a
//! person sees, so the default panic message goes nowhere or into a log no
//! one reads: the acpmux sort panic of 2026-10-14 ended one request task and
//! left only two lines in `daemon.log`. [`install`] adds a panic hook that
//! appends one JSON line per panic to a file (message, location, thread,
//! backtrace, plus the caller's fields) and then runs the previous hook, so
//! a process that catches and recovers from a panic keeps doing so. The
//! cmux-next app reads new lines and sends them to Sentry under the user's
//! telemetry choice (`RustPanicForwarder`).
//!
//! Each line is a JSON object with these keys, plus every key in `fields`:
//! `message`, `location` (`file:line:col`), `thread`, `at_ms`, `test`
//! (true for a debug test panic, which the app never sends) and
//! `backtrace` (at most [`MAX_BACKTRACE_BYTES`]) and `recent`: the process's
//! newest flow hops before the panic, oldest first, at most [`RECENT_HOPS`]
//! (`cmux_flow_trace::dump_recent`: hop name, flow id, terminal id, thread id
//! and `ago_ms`, never content). A release bundle's
//! stripped `bin/cmux` names its frames through its side symbol map
//! ([`backtrace::force_capture`]).

pub mod backtrace;
pub mod symbol_map;

use std::io::Write;
use std::path::{Path, PathBuf};

/// Largest backtrace kept per line.
pub const MAX_BACKTRACE_BYTES: usize = 16 * 1024;
/// The log stops growing at this size; the app reads it from its own offset.
pub const MAX_LOG_BYTES: u64 = 1024 * 1024;

/// Most flow hops a line carries in `recent`.
pub const RECENT_HOPS: usize = 64;

/// Fields every line carries besides the panic itself (process, pid, version).
pub type Fields = serde_json::Map<String, serde_json::Value>;

/// Install a hook that appends each panic to `path`, then runs the previous
/// hook. `is_test_thread` marks lines from a debug test trigger (`"test": true`).
pub fn install(path: PathBuf, fields: Fields, is_test_thread: fn(&str) -> bool) {
    install_with_opener(move || open_append(&path), fields, is_test_thread);
}

/// Install the hook with a caller-owned secure opener. A daemon whose state
/// has an ownership/DACL policy can enforce it on the exact handle written by
/// the panic hook instead of validating a pathname separately.
pub fn install_with_opener(
    opener: impl Fn() -> std::io::Result<std::fs::File> + Send + Sync + 'static,
    fields: Fields,
    is_test_thread: fn(&str) -> bool,
) {
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let thread = std::thread::current().name().unwrap_or("unnamed").to_string();
        let message = info
            .payload()
            .downcast_ref::<&str>()
            .map(|text| (*text).to_string())
            .or_else(|| info.payload().downcast_ref::<String>().cloned())
            .unwrap_or_else(|| "non-text panic payload".to_string());
        let location = info.location().map(ToString::to_string).unwrap_or_default();
        let backtrace = backtrace::force_capture();
        let test = is_test_thread(&thread);
        let mut line = record(&fields, &message, &location, &thread, test, backtrace);
        if let serde_json::Value::Object(map) = &mut line {
            map.insert("recent".into(), recent_hops());
        }
        append_opened(&opener, &line);
        previous(info);
    }));
}

/// The newest flow hops of this process as a JSON array. The dump takes no lock
/// (a hop that panicked mid-write leaves one slot skipped, never a wait).
pub fn recent_hops() -> serde_json::Value {
    let mut events = [cmux_flow_trace::RecentEvent::EMPTY; RECENT_HOPS];
    let count = cmux_flow_trace::dump_recent(&mut events, None);
    if count == 0 {
        return serde_json::Value::Array(Vec::new());
    }
    let mut text = String::with_capacity(count.saturating_mul(96));
    let _ = cmux_flow_trace::write_json_array(&mut text, events.get(..count).unwrap_or_default());
    serde_json::from_str(&text).unwrap_or_else(|_| serde_json::Value::Array(Vec::new()))
}

/// One log line's JSON: `fields` plus the panic's own keys (which win).
pub fn record(
    fields: &Fields,
    message: &str,
    location: &str,
    thread: &str,
    test: bool,
    mut backtrace: String,
) -> serde_json::Value {
    if backtrace.len() > MAX_BACKTRACE_BYTES {
        let end = backtrace.floor_char_boundary(MAX_BACKTRACE_BYTES);
        backtrace.truncate(end);
        if backtrace.capacity() > MAX_BACKTRACE_BYTES.saturating_mul(2) {
            backtrace.shrink_to_fit();
        }
    }
    let at_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis())
        .unwrap_or_default();
    let mut line = fields.clone();
    line.insert("message".into(), message.into());
    line.insert("location".into(), location.into());
    line.insert("thread".into(), thread.into());
    line.insert("at_ms".into(), serde_json::json!(at_ms));
    line.insert("test".into(), test.into());
    line.insert("backtrace".into(), backtrace.into());
    serde_json::Value::Object(line)
}

/// Append `record` as one line, unless the log is full. Never panics.
pub fn append(path: &Path, record: &serde_json::Value) {
    append_opened(&|| open_append(path), record);
}

fn open_append(path: &Path) -> std::io::Result<std::fs::File> {
    let mut options = std::fs::OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // Backtraces and messages may hold paths: owner-only, never through a planted link.
        options.mode(0o600).custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        options.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let file = options.open(path)?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
        if file.metadata()?.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "panic log is a reparse point",
            ));
        }
    }
    Ok(file)
}

fn append_opened(opener: &impl Fn() -> std::io::Result<std::fs::File>, record: &serde_json::Value) {
    if let Ok(mut file) = opener() {
        if file.metadata().is_ok_and(|meta| meta.len() >= MAX_LOG_BYTES) {
            return;
        }
        // One write per line, so concurrent panics never interleave a line.
        if let Ok(mut bytes) = serde_json::to_vec(record) {
            bytes.push(b'\n');
            let _ = file.write_all(&bytes);
        }
    }
}

#[cfg(test)]
mod lib_perf_tests {
    use super::*;

    #[test]
    fn record_truncates_multibyte_backtrace_on_char_boundary_and_shrinks() {
        let mut bt = String::with_capacity(MAX_BACKTRACE_BYTES * 4);
        // 3-byte UTF-8 chars straddling MAX_BACKTRACE_BYTES
        for _ in 0..(MAX_BACKTRACE_BYTES) {
            bt.push('é');
        }
        let val = record(&Fields::new(), "boom", "a.rs:1:1", "worker", false, bt);
        let kept = val.get("backtrace").and_then(serde_json::Value::as_str).expect("bt");
        assert!(kept.len() <= MAX_BACKTRACE_BYTES);
        assert!(kept.len() >= MAX_BACKTRACE_BYTES - 2);
        assert!(kept.chars().all(|c| c == 'é'));
    }
}
