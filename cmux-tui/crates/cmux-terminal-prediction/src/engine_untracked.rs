//! Untracked-echo window and timing heuristics for `TerminalPredictionEngine`.

use super::{Keystroke, OutputSignal, TerminalPredictionEngine, UntrackedOutput};
use std::time::Duration;

impl TerminalPredictionEngine {
    pub(super) fn extend_untracked_deadline(&mut self, now: Duration) {
        let deadline = now.saturating_add(self.untracked_echo_settle());
        self.untracked_echo_deadline =
            Some(self.untracked_echo_deadline.map_or(deadline, |d| d.max(deadline)));
    }

    /// How long a keystroke may go unechoed before what was drawn for it is
    /// taken down: the configured floor, or three round trips on a slower link.
    pub(super) fn speculative_lifetime(&self) -> Duration {
        match self.smoothed_echo_latency {
            None => self.configuration.speculative_lifetime,
            Some(latency) => self.configuration.speculative_lifetime.max(latency.saturating_mul(3)),
        }
    }

    /// Whose output this is, inside the untracked window. Output other than
    /// the character the oldest key tracked since expects is an older key's
    /// echo. The expected character is that key's echo only when it comes at
    /// least half a measured round trip after the key, no untracked key had
    /// the same byte, and no output whose extent is unknown may still be
    /// printing; otherwise it is ambiguous.
    pub(super) fn classify_untracked_output(
        &self,
        signal: OutputSignal,
        now: Duration,
    ) -> UntrackedOutput {
        let OutputSignal::Printable(byte) = signal else {
            return UntrackedOutput::Older;
        };
        let Some((_, entry)) = self.first_speculative_entry() else {
            return UntrackedOutput::Older;
        };
        if entry.keystroke != Keystroke::Glyph(byte) {
            return UntrackedOutput::Older;
        }
        // Half the smoothed round trip is typical, not a floor: the link can
        // speed up, so a matching byte that comes sooner may still be this
        // key's echo, and taking it for an older one would leave every later
        // echo matched to the wrong key.
        let half_rtt = self
            .smoothed_echo_latency
            .and_then(|latency| latency.checked_div(2))
            .unwrap_or(Duration::ZERO);
        let earliest = entry.typed_at.saturating_add(half_rtt);
        let opaque = now < earliest || self.opaque_echo_until.is_some_and(|until| now < until);
        let settle = self.untracked_echo_settle();
        let same_byte_in_flight = self
            .untracked_bytes
            .iter()
            .any(|&(untracked, sent_at)| untracked == byte && now < sent_at.saturating_add(settle));
        if opaque || same_byte_in_flight {
            return UntrackedOutput::Ambiguous;
        }
        UntrackedOutput::Tracked
    }

    /// Keeps at most the last 64 untracked keys: each is dropped once its echo
    /// can no longer be on its way.
    pub(super) fn note_untracked_byte(&mut self, byte: u8, now: Duration) {
        self.push_untracked_byte(byte, now, now);
    }

    pub(super) fn push_untracked_byte(&mut self, byte: u8, sent_at: Duration, now: Duration) {
        let settle = self.untracked_echo_settle();
        self.untracked_bytes.retain(|&(_, sent)| now < sent.saturating_add(settle));
        if self.untracked_bytes.len() >= 64 {
            self.untracked_bytes.pop_front();
        }
        self.untracked_bytes.push_back((byte, sent_at));
    }

    /// A key whose effect is not modelled was sent or answered now.
    pub(super) fn mark_opaque_echo(&mut self, now: Duration) {
        let until = now.saturating_add(self.untracked_echo_settle());
        self.opaque_echo_until =
            Some(self.opaque_echo_until.map_or(until, |known| known.max(until)));
        self.keep_window_open_while_opaque();
    }

    /// Closing the window ends opacity too, so an open window lasts at least
    /// until the opaque output it covers has settled.
    pub(super) fn keep_window_open_while_opaque(&mut self) {
        if let (Some(deadline), Some(until)) =
            (self.untracked_echo_deadline, self.opaque_echo_until)
        {
            self.untracked_echo_deadline = Some(deadline.max(until));
        }
    }

    pub(super) fn close_untracked_window(&mut self) {
        self.untracked_echo_deadline = None;
        self.untracked_bytes.clear();
        self.opaque_echo_until = None;
    }

    /// How soon after an untracked key another one may reach the remote in the
    /// same read, so that a line editor answers both as one change.
    pub(super) fn coalescing_gap(&self) -> Duration {
        let jitter = self
            .smoothed_echo_latency
            .and_then(|latency| latency.checked_div(8))
            .unwrap_or(Duration::ZERO);
        Duration::from_millis(60).saturating_add(jitter)
    }

    /// How long after a withdrawal output may still belong to keystrokes the
    /// engine dropped: twice the round trip, plus jitter.
    pub(super) fn untracked_echo_settle(&self) -> Duration {
        match self.smoothed_echo_latency {
            None => Duration::from_millis(500),
            Some(latency) => latency.saturating_mul(2).saturating_add(Duration::from_millis(50)),
        }
    }
}
