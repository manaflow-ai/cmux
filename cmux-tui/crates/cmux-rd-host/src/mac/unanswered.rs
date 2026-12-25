//! The error a ScreenCaptureKit request with no answer ends with.

use std::time::Duration;

/// Why ScreenCaptureKit gave no answer. With Screen Recording granted the grant is not the
/// reason: this user's replayd, which answers for ScreenCaptureKit, is stuck (a Mac on
/// 2026-12-16: in CoreMediaIO for 2 h, every host leg 0 frames under a hint to check the grant).
pub(super) fn reason(timeout: Duration) -> String {
    // Never prompts.
    text(timeout, crate::permissions::screen_recording_granted().ok())
}

fn text(timeout: Duration, granted: Option<bool>) -> String {
    let secs = timeout.as_secs();
    match granted {
        Some(true) => format!(
            "screen capture did not answer within {secs} s with Screen Recording granted: \
             this user's replayd is stuck (`sample replayd`; a reboot clears it)"
        ),
        Some(false) => {
            format!(
                "screen capture did not answer within {secs} s: Screen Recording is not granted"
            )
        }
        None => {
            format!("screen capture did not answer within {secs} s (is Screen Recording allowed?)")
        }
    }
}

#[cfg(test)]
#[path = "unanswered_tests.rs"]
mod tests;
