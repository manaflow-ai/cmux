//! The viewer's own freeze and recovery counts for one display stream.
//!
//! The probes that read screen-share reliability need a free, granted Mac pair, and
//! they read 0 % for reasons that are not the share (the 2026-11-28 research note).
//! This meter counts what a person saw instead, from the receiver itself, the way
//! WebRTC's `freezeCount` and `totalFreezesDuration` do
//! (https://www.w3.org/TR/webrtc-stats/#dom-rtcinboundrtpstreamstats-freezecount).
//!
//! A freeze is a gap between two frames handed to the decoder that is longer than
//! `max(3 * avg, avg + 150 ms)`, where `avg` is the recent average gap between shown
//! frames (the W3C rule), and during which the stream was impaired: a frame was
//! lost, the receiver asked for recovery, or the link went away. That last condition
//! is the one change from the W3C rule. A screen share sends nothing while the
//! screen is still, and a still screen is not a freeze.
//!
//! Every time is the caller's monotonic microseconds, so tests drive it with a fake
//! clock.

/// W3C: a gap is a freeze past `avg + FREEZE_SLACK_US` (and `3 * avg`).
pub const FREEZE_SLACK_US: u64 = 150_000;
/// The average gap assumed before any is measured (30 fps).
pub const DEFAULT_FRAME_INTERVAL_US: u64 = 33_333;
/// Gaps longer than this are idle screen, not motion: they do not move the average.
pub const MAX_AVERAGED_INTERVAL_US: u64 = 1_000_000;

/// The meter's counts, read by [`crate::Receiver::freeze_stats`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct FreezeStats {
    /// Freezes so far (W3C `freezeCount`).
    pub freeze_count: u64,
    /// Their total length (W3C `totalFreezesDuration`), in microseconds.
    pub frozen_us: u64,
    /// The longest one.
    pub longest_freeze_us: u64,
    /// Frames handed to the decoder.
    pub frames_shown: u64,
    /// Keyframes among them (a recovery or a scene start costs one).
    pub keyframes_shown: u64,
    /// From the first datagram to the first frame shown; 0 until one is shown.
    pub first_frame_us: u64,
    /// Outages the link came back from (the first datagram after one).
    pub resumes: u64,
    /// From the last resume's first datagram to the next frame shown; 0 if none yet.
    pub last_resume_to_frame_us: u64,
    /// The longest resume-to-frame time.
    pub max_resume_to_frame_us: u64,
    /// From the first datagram to the last update: the session time the counts cover.
    pub observed_us: u64,
}

impl FreezeStats {
    /// Frozen milliseconds per minute of session, the number a dashboard reads.
    pub fn frozen_ms_per_minute(&self) -> f64 {
        if self.observed_us == 0 {
            return 0.0;
        }
        (self.frozen_us as f64 / 1000.0) / (self.observed_us as f64 / 60_000_000.0)
    }

    /// Keyframes shown per minute of session.
    pub fn keyframes_per_minute(&self) -> f64 {
        if self.observed_us == 0 {
            return 0.0;
        }
        self.keyframes_shown as f64 / (self.observed_us as f64 / 60_000_000.0)
    }
}

/// One stream's freeze meter.
#[derive(Debug, Clone, Default)]
pub struct FreezeMeter {
    stats: FreezeStats,
    first_datagram_us: Option<u64>,
    last_shown_us: Option<u64>,
    /// Smoothed gap between shown frames (EWMA, 1/8), once one is measured.
    avg_interval_us: Option<u64>,
    /// Something went wrong since the last shown frame.
    impaired: bool,
    /// A resume whose first frame is not shown yet: when its first datagram came.
    resume_at_us: Option<u64>,
}

impl FreezeMeter {
    pub fn new() -> Self {
        Self::default()
    }

    /// A datagram of this stream's link arrived. `was_away`: the link was in an
    /// outage until this datagram.
    pub fn note_datagram(&mut self, now_us: u64, was_away: bool) {
        self.first_datagram_us.get_or_insert(now_us);
        if was_away {
            self.stats.resumes += 1;
            self.impaired = true;
            self.resume_at_us = Some(now_us);
        }
        self.observe(now_us);
    }

    /// A frame was lost, the receiver now needs recovery, or the link is away.
    pub fn note_impaired(&mut self) {
        self.impaired = true;
    }

    /// The freeze threshold for the current average gap.
    pub fn threshold_us(&self) -> u64 {
        let avg = self.avg_interval_us.unwrap_or(DEFAULT_FRAME_INTERVAL_US);
        avg.saturating_mul(3).max(avg.saturating_add(FREEZE_SLACK_US))
    }

    /// A frame was put on the ready queue (it will be decoded and shown).
    /// `stays_impaired`: the receiver still needs recovery after it.
    pub fn note_shown(&mut self, now_us: u64, keyframe: bool, stays_impaired: bool) {
        self.first_datagram_us.get_or_insert(now_us);
        self.stats.frames_shown += 1;
        if keyframe {
            self.stats.keyframes_shown += 1;
        }
        if self.stats.first_frame_us == 0 && self.stats.frames_shown == 1 {
            self.stats.first_frame_us =
                now_us.saturating_sub(self.first_datagram_us.unwrap_or(now_us)).max(1);
        }
        if let Some(at) = self.resume_at_us.take() {
            let took = now_us.saturating_sub(at);
            self.stats.last_resume_to_frame_us = took.max(1);
            self.stats.max_resume_to_frame_us = self.stats.max_resume_to_frame_us.max(took);
        }
        if let Some(last) = self.last_shown_us {
            let gap = now_us.saturating_sub(last);
            if gap > self.threshold_us() && self.impaired {
                self.stats.freeze_count += 1;
                self.stats.frozen_us += gap;
                self.stats.longest_freeze_us = self.stats.longest_freeze_us.max(gap);
            } else if gap <= MAX_AVERAGED_INTERVAL_US {
                // A freeze's gap is not a frame interval: it never moves the average.
                self.avg_interval_us = Some(match self.avg_interval_us {
                    None => gap,
                    Some(avg) => (avg * 7 + gap) / 8,
                });
            }
        }
        self.last_shown_us = Some(now_us);
        self.impaired = stays_impaired;
        self.observe(now_us);
    }

    /// Time passed with nothing new (the receiver's tick).
    pub fn observe(&mut self, now_us: u64) {
        if let Some(first) = self.first_datagram_us {
            self.stats.observed_us = self.stats.observed_us.max(now_us.saturating_sub(first));
        }
    }

    /// The counts so far. A freeze still going on (impaired, no frame shown past the
    /// threshold) is not in them until its frame is shown, as in W3C.
    pub fn stats(&self) -> FreezeStats {
        self.stats
    }
}
