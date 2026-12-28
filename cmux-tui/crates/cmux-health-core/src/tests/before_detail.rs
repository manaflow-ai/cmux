//! Exact BEFORE implementation of `detail` formatters (parity oracle).

use crate::detail::Cause;
use crate::{Kind, RepairAction};

pub fn human_bytes(bytes: u64) -> String {
    const UNITS: &[&str] = &["KB", "MB", "GB", "TB", "PB"];
    if bytes < 1_000 {
        return format!("{bytes} bytes");
    }
    let mut value = bytes as f64 / 1_000.0;
    let mut unit = 0;
    while value >= 999.95 && unit + 1 < UNITS.len() {
        value /= 1_000.0;
        unit += 1;
    }
    let text = format!("{value:.1}");
    let text = text.strip_suffix(".0").unwrap_or(&text);
    format!("{text} {}", UNITS.get(unit).copied().unwrap_or("PB"))
}

fn whole_bytes(bytes: u64) -> String {
    let gb = (bytes as f64 / 1e9).round() as u64;
    if gb >= 1 { format!("{gb} GB") } else { human_bytes(bytes) }
}

pub fn duration(ms: u64) -> String {
    let secs = ms / 1_000;
    if secs < 120 { format!("{secs} s") } else { format!("{} min", (secs + 30) / 60) }
}

pub fn cause(cause: Cause) -> String {
    match cause {
        Cause::Healthy => String::new(),
        Cause::PageSilent { ms } => format!("Not answering for {}.", duration(ms)),
        Cause::PageInput { ms } => {
            format!("Has not handled your clicks or typing for {}.", duration(ms))
        }
        Cause::PagesStalled { ms } => format!(
            "Not answering for {}, along with other open pages: the Mac or their shared \
             renderer is busy.",
            duration(ms)
        ),
        Cause::PageCrashed | Cause::RendererCrashed => "Stopped unexpectedly.".into(),
        Cause::PageLoading { ms } => format!("Loading for {}.", duration(ms)),
        Cause::RendererUnresponsive { ms } => format!("Not responding for {}.", duration(ms)),
        Cause::AcpmuxDisconnected => "Agent sessions are disconnected.".into(),
        Cause::AcpmuxSilent { ms } => {
            format!("Agent sessions have not answered for {}.", duration(ms))
        }
        Cause::HostListenerMissing => "Pages cannot load: their server is not running.".into(),
        Cause::HostLoadFailed => "Pages keep failing to load.".into(),
        Cause::DaemonLoop { starts, span_ms } => format!(
            "The session service restarted {starts} times in {} without finishing startup. \
             Holding restarts so the current one can finish restoring.",
            duration(span_ms)
        ),
        Cause::DaemonRestoring { bytes: 0, .. } => "Restoring workspaces".into(),
        Cause::DaemonRestoring { bytes, total } if total > 0 => {
            format!("Restoring workspaces, about {}%", (bytes.saturating_mul(100) / total).min(99))
        }
        Cause::DaemonRestoring { bytes, .. } => {
            format!("Restoring workspaces, {} read", human_bytes(bytes))
        }
        Cause::DaemonStalled { bytes, ms } => format!(
            "Restoring workspaces has made no progress for {} ({} read). Waiting; a restore \
             is never interrupted.",
            duration(ms),
            human_bytes(bytes)
        ),
        Cause::DaemonOversize { bytes } => {
            format!("Workspace data is {}; startup will be slow", whole_bytes(bytes))
        }
        Cause::RosterSlow { ms } => format!("Restoring workspaces is taking {}.", duration(ms)),
        Cause::RosterStuck { ms } => {
            format!("Restoring workspaces has run for {} without finishing.", duration(ms))
        }
    }
}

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

fn kept(kind: Kind) -> &'static str {
    if kind == Kind::Page { "; your draft is kept" } else { "" }
}

pub fn repairing(kind: Kind, why: Cause, action: RepairAction, attempt: u32, max: u32) -> String {
    if action == RepairAction::ProbePage {
        return format!("{} {}.", cause(why), doing(action));
    }
    format!("{} {} (attempt {attempt} of {max}){}.", cause(why), doing(action), kept(kind))
}

pub fn busy(why: Cause, hung_ms: u64) -> String {
    format!("{} Busy; reloads it after {} with no progress.", cause(why), duration(hung_ms))
}

pub fn failed(kind: Kind, why: Cause, max: u32) -> String {
    format!(
        "{} Tried {max} repairs without luck; it tries again by itself within {}, or click \
         to try now{}.",
        cause(why),
        duration(crate::policy::REPAIR_WINDOW_MS),
        kept(kind)
    )
}

pub fn receipt_started(kind: Kind, action: RepairAction, attempt: u32, max: u32) -> String {
    if action == RepairAction::HoldReplace {
        return "Asked the launcher to let the current session service finish starting.".into();
    }
    format!("{} (attempt {attempt} of {max}){}.", doing(action), kept(kind))
}

pub fn receipt_gave_up(max: u32) -> String {
    let minutes = crate::policy::REPAIR_WINDOW_MS / 60_000;
    format!("Stopped after {max} repairs; cmux starts over by itself within {minutes} minutes.")
}
