//! Alternate-screen seeding and full-screen output chunk handoff for `TerminalPredictionEngine`.

use super::{FullScreenEcho, OutputSignal, TerminalPredictionEngine};
use std::time::Duration;

impl TerminalPredictionEngine {
    /// Seeds whether a full-screen application already owns the screen (the
    /// host reads the terminal's mode before the first keystroke). Ignored once
    /// a switch was seen in output, which may be newer than the read.
    pub fn seed_alternate_screen(&mut self, is_active: bool) {
        if !self.has_observed_alternate_screen_switch {
            if is_active != self.is_alternate_screen {
                self.entries.clear();
                self.end_run();
                self.prompt_candidate = None;
                self.full_screen = FullScreenEcho::new();
            }
            self.is_alternate_screen = is_active;
            // The scanner's cursor saves are per screen; this is the screen.
            self.scanner.seed_screen(is_active);
        }
    }

    /// Output inside a full-screen application: the cursor model settles each
    /// predicted cell. The main scanner still reads it all for the mode
    /// switches and concealment, with nothing of its own in flight.
    pub(super) fn observed_full_screen_output(&mut self, bytes: &[u8], now: Duration) -> bool {
        let expired = self.expire_full_screen(now);
        let drew = !self.full_screen.glyphs().is_empty();
        let scanner_before = self.scanner.clone();
        let skim = self.scanner.skim(bytes);
        if skim.alternate_screen.is_some() {
            // Check whether this chunk left the alternate screen mid-chunk; if so,
            // feed only the prefix to the full-screen model and hand the remaining
            // primary-screen bytes to `observed_output` so chunk boundaries stay invariant.
            let mut probe = scanner_before;
            let mut exit_at = None;
            for (index, &byte) in bytes.iter().enumerate() {
                if matches!(probe.next(byte), Some(OutputSignal::AlternateScreen(false))) {
                    exit_at = Some(index + 1);
                    break;
                }
            }
            if let Some(split) = exit_at {
                self.scanner = probe;
                let (alt_part, primary_tail) = bytes.split_at(split);
                let reconciled = self.full_screen.observe(alt_part, now);
                for sample in &reconciled.confirmed {
                    self.record_echo_latency(*sample);
                }
                if reconciled.mismatched && reconciled.withdrew_displayed {
                    self.count_misprediction(now);
                }
                self.is_alternate_screen = false;
                self.has_observed_alternate_screen_switch = true;
                self.full_screen.withdraw_all();
                self.withdraw_all(false, now, false);
                let tail_changed = if primary_tail.is_empty() {
                    false
                } else {
                    self.observed_output(primary_tail, now)
                };
                return expired || drew || reconciled.withdrew_displayed || tail_changed;
            }
        }
        let reconciled = self.full_screen.observe(bytes, now);
        for sample in &reconciled.confirmed {
            self.record_echo_latency(*sample);
        }
        if reconciled.mismatched && reconciled.withdrew_displayed {
            self.count_misprediction(now);
        }
        if let Some(entered) = skim.alternate_screen {
            self.is_alternate_screen = entered;
            self.has_observed_alternate_screen_switch = true;
        }
        if skim.touched_the_screen {
            self.end_run();
            if self.untracked_echo_deadline.is_some_and(|deadline| now >= deadline) {
                self.close_untracked_window();
            }
        }
        expired || drew || reconciled.withdrew_displayed || !self.full_screen.glyphs().is_empty()
    }
}
