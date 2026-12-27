//! The plain words a person reads: a part's `detail` and a receipt's.
//!
//! No ids, no pids, no jargon; the part's name is its `label` (from
//! `register`), shown next to the detail by the UI, so the words here never
//! repeat it. Sizes are decimal (1 GB = 10^9 bytes), as the macOS Finder
//! counts.

use crate::{Kind, RepairAction};
use std::fmt::Write as _;

/// Why a part is not healthy, with the numbers its words need.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Cause {
    #[default]
    Healthy,
    PageSilent {
        ms: u64,
    },
    PageInput {
        ms: u64,
    },
    /// Silent together with other visible pages (a shared renderer or the Mac is busy).
    PagesStalled {
        ms: u64,
    },
    PageCrashed,
    /// Its document is loading: a navigation the host started (`navigationStarted`).
    PageLoading {
        ms: u64,
    },
    RendererUnresponsive {
        ms: u64,
    },
    RendererCrashed,
    AcpmuxDisconnected,
    AcpmuxSilent {
        ms: u64,
    },
    HostListenerMissing,
    HostLoadFailed,
    DaemonLoop {
        starts: usize,
        span_ms: u64,
    },
    DaemonRestoring {
        bytes: u64,
        /// The workspace data on disk (`size`), 0 when unknown: the percent's denominator.
        total: u64,
    },
    DaemonStalled {
        bytes: u64,
        ms: u64,
    },
    DaemonOversize {
        bytes: u64,
    },
    RosterSlow {
        ms: u64,
    },
    RosterStuck {
        ms: u64,
    },
}

/// Appends decimal digits of `n` directly to `out` without `fmt` overhead.
#[inline]
pub(crate) fn push_u64(out: &mut String, mut n: u64) {
    let mut buf = [0u8; 20];
    let mut i = buf.len();
    loop {
        i = i.saturating_sub(1);
        let digit = u8::try_from(n % 10).unwrap_or(0);
        if let Some(slot) = buf.get_mut(i) {
            *slot = b'0'.wrapping_add(digit);
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    if let Some(slice) = buf.get(i..)
        && let Ok(text) = std::str::from_utf8(slice)
    {
        out.push_str(text);
    }
}

/// Appends `bytes` with one decimal and no trailing `.0`: "12.4 GB", "59 GB".
pub(crate) fn write_human_bytes(out: &mut String, bytes: u64) {
    const UNITS: &[&str] = &["KB", "MB", "GB", "TB", "PB"];
    if bytes < 1_000 {
        push_u64(out, bytes);
        out.push_str(" bytes");
        return;
    }
    let mut value = bytes as f64 / 1_000.0;
    let mut unit: usize = 0;
    while value >= 999.95 && unit.saturating_add(1) < UNITS.len() {
        value /= 1_000.0;
        unit = unit.saturating_add(1);
    }
    let _ = write!(out, "{value:.1}");
    if out.ends_with(".0") {
        out.truncate(out.len().saturating_sub(2));
    }
    out.push(' ');
    out.push_str(UNITS.get(unit).copied().unwrap_or("PB"));
}

/// `bytes` with one decimal and no trailing `.0`: "12.4 GB", "59 GB".
pub fn human_bytes(bytes: u64) -> String {
    let mut out = String::with_capacity(16);
    write_human_bytes(&mut out, bytes);
    out
}

/// Whole units: "59 GB" (a size the user compares, not a counter).
fn write_whole_bytes(out: &mut String, bytes: u64) {
    let gb = (bytes as f64 / 1e9).round() as u64;
    if gb >= 1 {
        push_u64(out, gb);
        out.push_str(" GB");
    } else {
        write_human_bytes(out, bytes);
    }
}

/// Appends "12 s" or "6 min" directly to `out`.
#[inline]
pub(crate) fn write_duration(out: &mut String, ms: u64) {
    let secs = ms / 1_000;
    if secs < 120 {
        push_u64(out, secs);
        out.push_str(" s");
    } else {
        push_u64(out, secs.saturating_add(30) / 60);
        out.push_str(" min");
    }
}

/// "12 s", "6 min".
pub fn duration(ms: u64) -> String {
    let mut out = String::with_capacity(10);
    write_duration(&mut out, ms);
    out
}

/// Appends the cause sentence directly to `out`.
pub(crate) fn write_cause(out: &mut String, cause: Cause) {
    match cause {
        Cause::Healthy => {}
        Cause::PageSilent { ms } => {
            out.push_str("Not answering for ");
            write_duration(out, ms);
            out.push('.');
        }
        Cause::PageInput { ms } => {
            out.push_str("Has not handled your clicks or typing for ");
            write_duration(out, ms);
            out.push('.');
        }
        Cause::PagesStalled { ms } => {
            out.push_str("Not answering for ");
            write_duration(out, ms);
            out.push_str(
                ", along with other open pages: the Mac or their shared renderer is busy.",
            );
        }
        Cause::PageCrashed | Cause::RendererCrashed => out.push_str("Stopped unexpectedly."),
        Cause::PageLoading { ms } => {
            out.push_str("Loading for ");
            write_duration(out, ms);
            out.push('.');
        }
        Cause::RendererUnresponsive { ms } => {
            out.push_str("Not responding for ");
            write_duration(out, ms);
            out.push('.');
        }
        Cause::AcpmuxDisconnected => out.push_str("Agent sessions are disconnected."),
        Cause::AcpmuxSilent { ms } => {
            out.push_str("Agent sessions have not answered for ");
            write_duration(out, ms);
            out.push('.');
        }
        Cause::HostListenerMissing => {
            out.push_str("Pages cannot load: their server is not running.");
        }
        Cause::HostLoadFailed => out.push_str("Pages keep failing to load."),
        Cause::DaemonLoop { starts, span_ms } => {
            out.push_str("The session service restarted ");
            let _ = write!(out, "{starts}");
            out.push_str(" times in ");
            write_duration(out, span_ms);
            out.push_str(
                " without finishing startup. Holding restarts so the current one can finish \
                 restoring.",
            );
        }
        // Read over size only estimates how far a restore got (it rereads some pages and skips others),
        // so it says "about" and caps at 99: never done before ready.
        Cause::DaemonRestoring { bytes: 0, .. } => out.push_str("Restoring workspaces"),
        Cause::DaemonRestoring { bytes, total } if total > 0 => {
            out.push_str("Restoring workspaces, about ");
            push_u64(out, (bytes.saturating_mul(100) / total).min(99));
            out.push('%');
        }
        Cause::DaemonRestoring { bytes, .. } => {
            out.push_str("Restoring workspaces, ");
            write_human_bytes(out, bytes);
            out.push_str(" read");
        }
        Cause::DaemonStalled { bytes, ms } => {
            out.push_str("Restoring workspaces has made no progress for ");
            write_duration(out, ms);
            out.push_str(" (");
            write_human_bytes(out, bytes);
            out.push_str(" read). Waiting; a restore is never interrupted.");
        }
        Cause::DaemonOversize { bytes } => {
            out.push_str("Workspace data is ");
            write_whole_bytes(out, bytes);
            out.push_str("; startup will be slow");
        }
        Cause::RosterSlow { ms } => {
            out.push_str("Restoring workspaces is taking ");
            write_duration(out, ms);
            out.push('.');
        }
        Cause::RosterStuck { ms } => {
            out.push_str("Restoring workspaces has run for ");
            write_duration(out, ms);
            out.push_str(" without finishing.");
        }
    }
}

/// The cause alone, a full sentence.
pub fn cause(cause: Cause) -> String {
    if matches!(cause, Cause::Healthy) {
        return String::new();
    }
    let mut out = String::with_capacity(64);
    write_cause(&mut out, cause);
    out
}

/// What a repair does, in words.
fn doing(action: RepairAction) -> &'static str {
    match action {
        RepairAction::ProbePage => "Checking whether it still answers",
        RepairAction::ReloadPage => "Reloading it",
        RepairAction::RestartRenderer => "Restarting it",
        RepairAction::Reconnect => "Reconnecting",
        RepairAction::RestartConnection => "Restarting the connection",
        RepairAction::RestartPageHost => "Restarting the page server",
        RepairAction::HoldReplace => "Holding restarts",
        RepairAction::None => "Waiting",
    }
}

/// A page keeps its draft through every repair; say so.
fn kept(kind: Kind) -> &'static str {
    if kind == Kind::Page { "; your draft is kept" } else { "" }
}

/// Writes the repairing message directly into `out`.
pub(crate) fn write_repairing(
    out: &mut String,
    kind: Kind,
    why: Cause,
    action: RepairAction,
    attempt: u32,
    max: u32,
) {
    write_cause(out, why);
    out.push(' ');
    out.push_str(doing(action));
    if action == RepairAction::ProbePage {
        out.push('.');
        return;
    }
    out.push_str(" (attempt ");
    push_u64(out, u64::from(attempt));
    out.push_str(" of ");
    push_u64(out, u64::from(max));
    out.push(')');
    out.push_str(kept(kind));
    out.push('.');
}

/// A part a repair is out for: "Not answering for 12 s. Reloading it
/// (attempt 1 of 3); your draft is kept."
pub fn repairing(kind: Kind, why: Cause, action: RepairAction, attempt: u32, max: u32) -> String {
    let mut out = String::with_capacity(96);
    write_repairing(&mut out, kind, why, action, attempt, max);
    out
}

/// Writes the busy message directly into `out`.
pub(crate) fn write_busy(out: &mut String, why: Cause, hung_ms: u64) {
    write_cause(out, why);
    out.push_str(" Busy; reloads it after ");
    write_duration(out, hung_ms);
    out.push_str(" with no progress.");
}

/// A visible page whose probe went unanswered while its process lives: "Not answering for 14 s.
/// Busy; reloads it after 60 s with no progress."
pub fn busy(why: Cause, hung_ms: u64) -> String {
    let mut out = String::with_capacity(96);
    write_busy(&mut out, why, hung_ms);
    out
}

/// Writes the failed message directly into `out`.
pub(crate) fn write_failed(out: &mut String, kind: Kind, why: Cause, max: u32) {
    write_cause(out, why);
    out.push_str(" Tried ");
    push_u64(out, u64::from(max));
    out.push_str(" repairs without luck; it tries again by itself within ");
    write_duration(out, crate::policy::REPAIR_WINDOW_MS);
    out.push_str(", or click to try now");
    out.push_str(kept(kind));
    out.push('.');
}

/// A part whose repairs ran out.
pub fn failed(kind: Kind, why: Cause, max: u32) -> String {
    let mut out = String::with_capacity(144);
    write_failed(&mut out, kind, why, max);
    out
}

/// The receipt of an attempt sent to the host.
pub fn receipt_started(kind: Kind, action: RepairAction, attempt: u32, max: u32) -> String {
    if action == RepairAction::HoldReplace {
        return "Asked the launcher to let the current session service finish starting.".into();
    }
    let mut out = String::with_capacity(64);
    out.push_str(doing(action));
    out.push_str(" (attempt ");
    push_u64(&mut out, u64::from(attempt));
    out.push_str(" of ");
    push_u64(&mut out, u64::from(max));
    out.push(')');
    out.push_str(kept(kind));
    out.push('.');
    out
}

/// The receipt of the host's result.
pub fn receipt_result(ok: bool) -> String {
    if ok {
        "Done; waiting for it to answer again.".into()
    } else {
        "That repair did not work; trying the next one.".into()
    }
}

/// The receipt of a part whose signal came back after repairs.
pub fn receipt_recovered(kind: Kind) -> String {
    match kind {
        Kind::Page | Kind::Renderer => "Answering again.".into(),
        Kind::Acpmux => "Agent sessions answer again.".into(),
        Kind::PageHost => "Pages load again.".into(),
        Kind::SessionDaemon | Kind::Roster => "Working again.".into(),
    }
}

/// The receipt of a part that gave up. It is not a dead end: once the oldest
/// repair leaves the window (`policy::REPAIR_WINDOW_MS`), the part starts over
/// from the first step by itself, so the words say that instead of asking the
/// person to try again.
pub fn receipt_gave_up(max: u32) -> String {
    let minutes = crate::policy::REPAIR_WINDOW_MS / 60_000;
    let mut out = String::with_capacity(88);
    out.push_str("Stopped after ");
    push_u64(&mut out, u64::from(max));
    out.push_str(" repairs; cmux starts over by itself within ");
    push_u64(&mut out, minutes);
    out.push_str(" minutes.");
    out
}
