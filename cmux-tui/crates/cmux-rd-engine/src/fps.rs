use crate::{EngineConfig, MAX_FRAMES_IN_FLIGHT, MediaEngine, PAGE_MIN_BPS};

impl EngineConfig {
    /// A page stream's limits (`cmux-remote-browser-host`): the defaults at
    /// the page's size, with a target floor as low as the slowest viewer's
    /// path ([`PAGE_MIN_BPS`]). Enables `input_frame_now` so viewer input
    /// ships its resulting frame immediately without waiting out the FPS gate.
    pub fn page(width: u32, height: u32, max_fps: u32, max_datagram: usize) -> Self {
        Self {
            width,
            height,
            max_fps,
            max_datagram,
            min_bps: PAGE_MIN_BPS,
            input_frame_now: true,
            ..Self::default()
        }
    }
}

/// Frames to cover the RTT plus one encoding (frame-space BDP), capped by the
/// viewer's reassembly queue with headroom for loss and reordering.
pub fn frames_in_flight_for(rtt_us: u64, max_fps: u32) -> u32 {
    let interval_us = 1_000_000 / u64::from(max_fps.max(1));
    let covering = rtt_us.div_ceil(interval_us.max(1));
    covering.saturating_add(1).min(u64::from(MAX_FRAMES_IN_FLIGHT)) as u32
}

impl MediaEngine {
    /// Current frame-rate cap applied to active and newly added streams.
    pub fn max_fps(&self) -> u32 {
        self.cfg.max_fps
    }

    /// Updates the frame-rate cap for every active and future stream (clamped to >= 1)
    /// and resizes the RTT-derived in-flight window when an RTT estimate is known.
    pub fn set_max_fps(&mut self, max_fps: u32) {
        let max_fps = max_fps.max(1);
        if self.cfg.max_fps == max_fps {
            return;
        }
        self.cfg.max_fps = max_fps;
        for state in self.streams.values_mut() {
            state.gate.set_max_fps(max_fps);
        }
        if let Some(floor_us) = self.path_rtt_us.or_else(|| self.ack_rtt_us()) {
            let window_rtt_us = floor_us.max(self.ack_rtt_high_us().unwrap_or(0));
            self.set_frames_in_flight(frames_in_flight_for(window_rtt_us, self.cfg.max_fps).max(2));
        }
    }
}
