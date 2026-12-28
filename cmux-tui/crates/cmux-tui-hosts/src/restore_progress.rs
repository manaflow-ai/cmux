//! Session restore progress is shared with the startup-timing recorder. The daemon owns its fault-injection hook.

pub use cmux_startup_timings::restore_progress::{
    RestorePhase, RestoreProgress, advance, enter,
};

/// Test hook (fault injection, debug builds): `CMUX_TUI_TEST_RESTORE_DELAY_MS`
/// makes the agent roster step this much slower, advancing every 50 ms as a
/// long journal fold does, so a test can ask the owner while it restores.
pub fn test_delay() {
    #[cfg(debug_assertions)] // dev-nightly: artificial restore delay hook is test/debug-only
    if let Some(ms) =
        std::env::var("CMUX_TUI_TEST_RESTORE_DELAY_MS").ok().and_then(|ms| ms.parse::<u64>().ok())
    {
        use std::time::Duration;

        const STEP: Duration = Duration::from_millis(50);
        let steps = ms.div_ceil(50);
        for done in 0..steps {
            advance(done, Some(steps));
            std::thread::sleep(STEP);
        }
        advance(steps, Some(steps));
    }
}
