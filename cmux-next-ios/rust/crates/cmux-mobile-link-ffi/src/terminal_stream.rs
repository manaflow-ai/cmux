//! When a phone's terminal page keeps its Mac output stream open.
//!
//! Leo, 2026-11-14: "surely we don't need to stream the f***ing thing". A
//! terminal page nobody looks at receives nothing: past a short grace its
//! attach channel closes (the phone keeps its Ghostty grid and last frame as
//! the cache), and shown again it attaches once, which replays the Mac's
//! screen as it is now. Output with nobody watching costs the phone 0 bytes.
//!
//! The decision is this module's; Swift (`TerminalStreamGate`,
//! CmuxMobileTerminal) feeds it the page's states and times and applies the
//! answer to the session (`TerminalSession.setStreaming`).
//!
//! - On screen, taking input, in the foreground app: stream.
//! - Off screen (another tab, the workspace grid or list, mid-swipe) in the
//!   foreground: stream for [`OFF_SCREEN_GRACE_MS`], then stop. A quick tab
//!   flip, a peek at the grid or a swipe across tabs comes back inside it and
//!   finds the page live, with no attach and no replay.
//! - On screen when the app left the foreground (another app, the lock
//!   screen): stream for [`BACKGROUND_GRACE_MS`] (45 s), so an app switch
//!   or a lock and unlock inside it changes nothing.
//! - Off screen and in the background: the off-screen grace, counted from
//!   when the page left the screen (the background never lengthens it).

/// How long a page off screen in the foreground keeps streaming. The size
/// claim is released after 1 s; 3 s keeps a tab flip, a peek at the grid
/// and a swipe across tabs (each well under 2 s) live, and costs at most 3 s
/// of a hidden page's output.
pub const OFF_SCREEN_GRACE_MS: u64 = 3_000;

/// How long a page on screen keeps streaming after the app left the
/// foreground: the Mac's size lease (`size-lease-v1`), which the page's size
/// claim keeps for as long.
pub const BACKGROUND_GRACE_MS: u64 = 45_000;

/// A terminal page's states. Times are milliseconds since the state began,
/// on one monotonic clock Swift picks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalStreamFacts {
    /// The page is on screen, settled and taking input.
    pub page_shown: bool,
    /// The app is in the foreground.
    pub app_active: bool,
    /// Since the page left the screen (`None` while it is shown).
    pub off_screen_ms: Option<u64>,
    /// Since the app left the foreground (`None` while it is active).
    pub background_ms: Option<u64>,
}

/// What the session does now, and when to ask again.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalStreamPlan {
    /// Keep (or open) the output stream; false: close it, keep the cache.
    pub stream: bool,
    /// Ask again this many milliseconds from now, with no new state
    /// (`None`: nothing changes until a state does).
    pub recheck_in_ms: Option<u64>,
}

fn after_grace(elapsed: Option<u64>, grace: u64) -> TerminalStreamPlan {
    let elapsed = elapsed.unwrap_or(0);
    if elapsed >= grace {
        TerminalStreamPlan { stream: false, recheck_in_ms: None }
    } else {
        TerminalStreamPlan { stream: true, recheck_in_ms: Some(grace - elapsed) }
    }
}

/// Whether the page's output stream stays open now (see the module docs).
#[uniffi::export]
pub fn terminal_stream_plan(facts: TerminalStreamFacts) -> TerminalStreamPlan {
    if !facts.page_shown {
        return after_grace(facts.off_screen_ms, OFF_SCREEN_GRACE_MS);
    }
    if !facts.app_active {
        return after_grace(facts.background_ms, BACKGROUND_GRACE_MS);
    }
    TerminalStreamPlan { stream: true, recheck_in_ms: None }
}

#[cfg(test)]
#[path = "terminal_stream_tests.rs"]
mod tests;
