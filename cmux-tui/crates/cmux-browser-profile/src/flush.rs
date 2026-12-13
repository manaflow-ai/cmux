//! When the app flushes the cookie store (`CefCookieManager::FlushStore`): a pure policy, so Swift only asks.
//! Chromium writes cookie changes to disk in batches (every 30 s or 512 changes); a quit, sleep or update
//! relaunch inside that window loses the batch, and a session that never quits cleanly keeps none.

/// An app event that may call for a flush.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FlushEvent {
    /// The app is quitting.
    Quit,
    /// The Mac is going to sleep.
    Sleep,
    /// The app relaunches into an update.
    UpdateRelaunch,
    /// The app stopped being the active app.
    AppResignActive,
    /// The app's periodic timer fired.
    Periodic,
}

/// The periodic flush's interval.
pub const PERIODIC_SECONDS: u64 = 5 * 60;
/// A resign-active flush is skipped this soon after the last flush (switching apps back and forth).
pub const RESIGN_ACTIVE_MIN_SECONDS: u64 = 30;

/// Whether to flush now, `seconds_since_last_flush` after the last one (u64::MAX: never flushed).
pub fn flush_due(event: FlushEvent, seconds_since_last_flush: u64) -> bool {
    match event {
        FlushEvent::Quit | FlushEvent::Sleep | FlushEvent::UpdateRelaunch => true,
        FlushEvent::AppResignActive => seconds_since_last_flush >= RESIGN_ACTIVE_MIN_SECONDS,
        FlushEvent::Periodic => seconds_since_last_flush >= PERIODIC_SECONDS,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn policy() {
        for e in [FlushEvent::Quit, FlushEvent::Sleep, FlushEvent::UpdateRelaunch] {
            assert!(flush_due(e, 0));
        }
        assert!(!flush_due(FlushEvent::Periodic, 299));
        assert!(flush_due(FlushEvent::Periodic, 300));
        assert!(!flush_due(FlushEvent::AppResignActive, 5));
        assert!(flush_due(FlushEvent::AppResignActive, u64::MAX));
    }
}
