//! The rules of the app's own crash reports (`~/Library/Logs/cmux-next/`):
//! the JSON object of a Chromium failure and of an app crash found at
//! launch, a report's file name, which reports the folder drops past its
//! limit, which log "Show Crash Logs" opens, the restart notice's cause line
//! and the Report button's crashed build. Pure: the app lists the folders,
//! reads the clock and writes the files. Was `CrashReportWriter.swift`'s,
//! `CrashLogOpener.swift`'s, `CrashRecoveryService.swift`'s and
//! `CrashIssueReport.swift`'s (cause, scrub) rules.

use std::fmt::Write as _;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// How many reports the folder keeps.
pub const RETAIN: usize = 100;
/// The restart notice's cause line is cut past this many characters.
pub const NOTICE_CAUSE_LIMIT: usize = 80;

#[inline]
fn push_safe(out: &mut String, text: &str) {
    if text.is_ascii() {
        out.reserve(text.len());
        for &b in text.as_bytes() {
            let keep = b.is_ascii_alphanumeric() || b == b'.' || b == b'-';
            out.push(if keep { b as char } else { '_' });
        }
    } else {
        out.reserve(text.len());
        for c in text.chars() {
            if c.is_alphabetic() || c.is_numeric() || c == '.' || c == '-' {
                out.push(c);
            } else {
                out.push('_');
            }
        }
    }
}

/// `text` with every character but a letter, a digit, `.` and `-` as `_` (a file name part).
pub fn safe(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    push_safe(&mut out, text);
    out
}

/// A local date's parts, as the app's calendar reads them.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Stamp {
    pub year: i32,
    pub month: u32,
    pub day: u32,
    pub hour: u32,
    pub minute: u32,
    pub second: u32,
    pub millis: u32,
}

#[inline]
fn push_stamp(out: &mut String, date: &Stamp) {
    if (0..=9999).contains(&date.year)
        && date.month <= 99
        && date.day <= 99
        && date.hour <= 99
        && date.minute <= 99
        && date.second <= 99
        && date.millis <= 999
    {
        #[allow(
            clippy::cast_sign_loss,
            clippy::cast_possible_truncation,
            reason = "bounds checked above: year in 0..=9999, fields in 0..=99/999"
        )]
        let y = date.year as u32;
        #[allow(clippy::cast_possible_truncation, reason = "each digit is in 0..=9")]
        let buf: [u8; 19] = [
            b'0' + ((y / 1000) % 10) as u8,
            b'0' + ((y / 100) % 10) as u8,
            b'0' + ((y / 10) % 10) as u8,
            b'0' + (y % 10) as u8,
            b'0' + ((date.month / 10) % 10) as u8,
            b'0' + (date.month % 10) as u8,
            b'0' + ((date.day / 10) % 10) as u8,
            b'0' + (date.day % 10) as u8,
            b'-',
            b'0' + ((date.hour / 10) % 10) as u8,
            b'0' + (date.hour % 10) as u8,
            b'0' + ((date.minute / 10) % 10) as u8,
            b'0' + (date.minute % 10) as u8,
            b'0' + ((date.second / 10) % 10) as u8,
            b'0' + (date.second % 10) as u8,
            b'-',
            b'0' + ((date.millis / 100) % 10) as u8,
            b'0' + ((date.millis / 10) % 10) as u8,
            b'0' + (date.millis % 10) as u8,
        ];
        if let Ok(s) = std::str::from_utf8(&buf) {
            out.push_str(s);
            return;
        }
    }
    let _ = write!(
        out,
        "{:04}{:02}{:02}-{:02}{:02}{:02}-{:03}",
        date.year, date.month, date.day, date.hour, date.minute, date.second, date.millis
    );
}

/// `YYYYMMDD-HHMMSS-mmm`.
pub fn stamp(date: &Stamp) -> String {
    let mut out = String::with_capacity(19);
    push_stamp(&mut out, date);
    out
}

/// A report's file name: `<bundle>-<name>-<stamp>.json`, each part made safe.
pub fn file_name(bundle: &str, name: &str, date: &Stamp) -> String {
    let mut out = String::with_capacity(bundle.len().saturating_add(name.len()).saturating_add(26));
    push_safe(&mut out, bundle);
    out.push('-');
    push_safe(&mut out, name);
    out.push('-');
    push_stamp(&mut out, date);
    out.push_str(".json");
    out
}

/// A file in a listed folder.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Listed {
    /// Its file name.
    pub name: String,
    /// Its modification time (ms since 1970); none: never, the oldest.
    #[serde(default)]
    pub modified_ms: Option<i64>,
    /// Whether it is a folder.
    #[serde(default)]
    pub folder: bool,
}

impl Listed {
    #[inline]
    fn modified(&self) -> i64 {
        self.modified_ms.unwrap_or(i64::MIN)
    }
}

#[inline]
fn has_json_ext(name: &str) -> bool {
    name.len() > 5 && name.ends_with(".json")
}

#[inline]
fn has_ips_ext(name: &str) -> bool {
    name.len() > 4 && name.ends_with(".ips")
}

/// The reports (`.json`) to delete after a write so `retain` stay: the oldest.
pub fn prune(files: &[Listed], retain: usize) -> Vec<String> {
    if files.len() <= retain {
        return Vec::new();
    }
    let mut reports: Vec<(i64, usize)> = Vec::with_capacity(files.len());
    for (idx, file) in files.iter().enumerate() {
        if has_json_ext(&file.name) {
            reports.push((file.modified(), idx));
        }
    }
    if reports.len() <= retain {
        return Vec::new();
    }
    let drop = reports.len().saturating_sub(retain);
    if drop < reports.len() / 2 {
        // O(N + drop log drop) partial selection with original-index tie-break,
        // matching `sort_by_key(modified)` stability identically.
        reports.select_nth_unstable(drop);
        reports.truncate(drop);
        reports.sort_unstable();
    } else {
        reports.sort_unstable();
        reports.truncate(drop);
    }
    let mut out = Vec::with_capacity(reports.len());
    for (_, idx) in reports {
        if let Some(file) = files.get(idx) {
            out.push(file.name.clone());
        }
    }
    out
}

/// Whether `name` is a macOS crash report (`<executable>-<date>.ips`) of `executable`.
#[inline]
fn is_system_log(name: &str, executable: &str) -> bool {
    has_ips_ext(name) && name.strip_prefix(executable).is_some_and(|rest| rest.starts_with('-'))
}

fn newest(files: &[Listed], keep: impl Fn(&Listed) -> bool) -> Option<&Listed> {
    files.iter().filter(|file| keep(file)).fold(None, |best: Option<&Listed>, file| match best {
        Some(best) if best.modified() >= file.modified() => Some(best),
        _ => Some(file),
    })
}

/// The newest macOS crash report of `executable` in `files` (DiagnosticReports) written at or after `after_ms`.
pub fn system_log(files: &[Listed], executable: &str, after_ms: i64) -> Option<String> {
    newest(files, |file| is_system_log(&file.name, executable) && file.modified() >= after_ms)
        .map(|file| file.name.clone())
}

/// What "Show Crash Logs" opens.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum LogTarget {
    /// The previous run's macOS report (a path the app gave).
    PreviousSystemLog,
    /// cmux's own report of the previous run (a path the app gave).
    PreviousReport,
    /// The newest macOS report of this executable, in the system logs folder.
    SystemLog { name: String },
    /// The newest cmux report, in the report folder.
    Report { name: String },
    /// No log yet: the report folder (Finder).
    Folder,
}

/// The previous run's macOS report, else cmux's own report of it, else
/// the newest macOS report of this executable, else the newest cmux
/// report, else the report folder.
pub fn log_target(
    previous_system_log: bool,
    previous_report: bool,
    system_logs: &[Listed],
    reports: &[Listed],
    executable: &str,
) -> LogTarget {
    if previous_system_log {
        return LogTarget::PreviousSystemLog;
    }
    if previous_report {
        return LogTarget::PreviousReport;
    }
    if let Some(file) = newest(system_logs, |file| is_system_log(&file.name, executable)) {
        return LogTarget::SystemLog { name: file.name.clone() };
    }
    if let Some(file) = newest(reports, |file| has_json_ext(&file.name)) {
        return LogTarget::Report { name: file.name.clone() };
    }
    LogTarget::Folder
}

/// The build a report is written by.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Writer {
    pub bundle_id: String,
    pub version: String,
}

/// `CFBundleShortVersionString` and `CFBundleVersion` joined by a space, `unknown` when neither is set.
pub fn version(short: Option<&str>, build: Option<&str>) -> String {
    match (short, build) {
        (Some(s), Some(b)) => {
            let mut out = String::with_capacity(s.len().saturating_add(b.len()).saturating_add(1));
            out.push_str(s);
            out.push(' ');
            out.push_str(b);
            out
        }
        (Some(s), None) if !s.is_empty() => s.to_owned(),
        (None, Some(b)) if !b.is_empty() => b.to_owned(),
        _ => "unknown".to_owned(),
    }
}

/// A Chromium helper or renderer failure (`BrowserCrashRecord`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Chromium {
    /// ISO 8601 with milliseconds (the app's formatter).
    pub date: String,
    pub process_type: String,
    pub reason: String,
    pub source: String,
    #[serde(default)]
    pub sub_type: Option<String>,
    #[serde(default)]
    pub pid: Option<i64>,
    #[serde(default)]
    pub code: Option<i64>,
    #[serde(default)]
    pub code_text: Option<String>,
    #[serde(default)]
    pub tab: Option<String>,
}

/// A Chromium failure's report object, and its file name part.
pub fn chromium_report(record: &Chromium, writer: &Writer) -> (Value, String) {
    let mut object = Map::with_capacity(12);
    object.insert("kind".to_owned(), Value::String("chromium".to_owned()));
    object.insert("date".to_owned(), Value::String(record.date.clone()));
    object.insert("process_type".to_owned(), Value::String(record.process_type.clone()));
    object.insert("reason".to_owned(), Value::String(record.reason.clone()));
    object.insert("source".to_owned(), Value::String(record.source.clone()));
    object.insert("bundle_id".to_owned(), Value::String(writer.bundle_id.clone()));
    object.insert("version".to_owned(), Value::String(writer.version.clone()));
    if let Some(sub_type) = &record.sub_type {
        object.insert("sub_type".to_owned(), Value::String(sub_type.clone()));
    }
    if let Some(pid) = record.pid {
        object.insert("pid".to_owned(), Value::from(pid));
    }
    if let Some(code) = record.code {
        object.insert("code".to_owned(), Value::from(code));
    }
    if let Some(code_text) = &record.code_text {
        object.insert("code_text".to_owned(), Value::String(code_text.clone()));
    }
    if let Some(tab) = &record.tab {
        object.insert("tab".to_owned(), Value::String(tab.clone()));
    }
    let mut part = String::with_capacity(9usize.saturating_add(record.process_type.len()));
    part.push_str("chromium-");
    part.push_str(&record.process_type);
    (Value::Object(object), part)
}

/// An uncaught exception the previous run recorded.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Exception {
    pub name: String,
    #[serde(default)]
    pub reason: Option<String>,
    #[serde(default)]
    pub frames: Vec<String>,
}

/// The previous run, as an app crash report reads it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppCrash {
    /// ISO 8601 times of its launch and of this launch finding it.
    pub launched: String,
    pub found: String,
    pub pid: i64,
    /// It was itself a restart.
    pub recovery: bool,
    pub survived: bool,
    #[serde(default)]
    pub signal: Option<i32>,
    /// The signal's name (`BrowserProcessExit`'s code text), if it has one.
    #[serde(default)]
    pub signal_name: Option<String>,
    #[serde(default)]
    pub exception: Option<Exception>,
    /// How many browser pages this launch holds back.
    #[serde(default)]
    pub pages_held: usize,
    /// macOS's report of it, when found.
    #[serde(default)]
    pub system_report: Option<String>,
}

/// An app crash's report object.
pub fn app_report(crash: &AppCrash, writer: &Writer) -> Value {
    let mut object = Map::with_capacity(15);
    object.insert("kind".to_owned(), Value::String("app".to_owned()));
    object.insert("launched".to_owned(), Value::String(crash.launched.clone()));
    object.insert("found".to_owned(), Value::String(crash.found.clone()));
    object.insert("pid".to_owned(), Value::from(crash.pid));
    object.insert("was_restart".to_owned(), Value::Bool(crash.recovery));
    object.insert("lived_past_quick_window".to_owned(), Value::Bool(crash.survived));
    object.insert("bundle_id".to_owned(), Value::String(writer.bundle_id.clone()));
    object.insert("version".to_owned(), Value::String(writer.version.clone()));
    object.insert("browser_pages_held".to_owned(), Value::from(crash.pages_held));
    if let Some(signal) = crash.signal {
        object.insert("signal".to_owned(), Value::from(signal));
        let name = crash.signal_name.clone().unwrap_or_else(|| signal.to_string());
        object.insert("signal_name".to_owned(), Value::String(name));
    }
    if let Some(exception) = &crash.exception {
        object.insert("exception_name".to_owned(), Value::String(exception.name.clone()));
        if let Some(reason) = &exception.reason {
            object.insert("exception_reason".to_owned(), Value::String(reason.clone()));
        }
        object.insert(
            "exception_frames".to_owned(),
            Value::Array(exception.frames.iter().map(|f| Value::String(f.clone())).collect()),
        );
    }
    if let Some(system_report) = &crash.system_report {
        object.insert("system_report".to_owned(), Value::String(system_report.clone()));
    }
    Value::Object(object)
}

/// `text` with the home folder path as `~`.
pub fn scrub(text: &str, home: &str) -> String {
    if home.is_empty() { text.to_owned() } else { text.replace(home, "~") }
}

/// A crash's one-line cause: the exception summary (scrubbed), else the
/// signal's name, else `signal N`; none without either.
pub fn cause(
    exception_summary: Option<&str>,
    signal: Option<i32>,
    signal_name: Option<&str>,
    home: &str,
) -> Option<String> {
    if let Some(summary) = exception_summary {
        return Some(scrub(summary, home));
    }
    let signal = signal?;
    Some(signal_name.map(str::to_owned).unwrap_or_else(|| format!("signal {signal}")))
}

/// The restart notice's cause, cut to 79 characters and `…` past 80.
pub fn notice_cause(cause: &str) -> String {
    if cause.len() <= NOTICE_CAUSE_LIMIT {
        return cause.to_owned();
    }
    let mut indices = cause.char_indices();
    let Some((cut_at, _)) = indices.nth(NOTICE_CAUSE_LIMIT.saturating_sub(1)) else {
        return cause.to_owned();
    };
    // `cut_at` is the byte start of the 80th char (0-based index 79), so `prefix` has 79 chars;
    // truncate only when an 81st char exists (`chars().count() > 80`).
    if indices.next().is_none() {
        return cause.to_owned();
    }
    let prefix = cause.get(..cut_at).unwrap_or(cause);
    let mut out = String::with_capacity(prefix.len().saturating_add(3));
    out.push_str(prefix);
    out.push('…');
    out
}

/// The crashed build the Report button names.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct CrashedBuild {
    pub version: String,
    pub commit: Option<String>,
}

/// The crashed build, not this one (an update may have installed since):
/// the marker's version, else macOS's report's, else this build's; the
/// marker's commit, else this build's commit only when the version is this
/// build's.
pub fn crashed_build(
    marker_version: Option<&str>,
    marker_commit: Option<&str>,
    system_version: Option<&str>,
    running_version: &str,
    running_commit: Option<&str>,
) -> CrashedBuild {
    let version = marker_version.or(system_version).unwrap_or(running_version).to_owned();
    let commit = match marker_commit {
        Some(commit) => Some(commit.to_owned()),
        None if version == running_version => running_commit.map(str::to_owned),
        None => None,
    };
    CrashedBuild { version, commit }
}

#[cfg(test)]
#[path = "crash_report_tests.rs"]
mod tests;
