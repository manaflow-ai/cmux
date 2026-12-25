use super::*;

impl VideoToolbox {
    /// Updates the expected frame rate and re-applies the per-frame byte budget
    /// (`DataRateLimits`) so dynamic 60 <-> 120 Hz negotiation keeps encoder rate
    /// control aligned with the stream cadence.
    pub fn set_fps(&mut self, fps: u32) {
        let fps = fps.max(1);
        if self.fps == fps {
            return;
        }
        self.fps = fps;
        // SAFETY: our live session; CFNumber is released after VTSessionSetProperty retains it.
        unsafe {
            let rate = number_f64(f64::from(fps));
            VTSessionSetProperty(self.session, kVTCompressionPropertyKey_ExpectedFrameRate(), rate);
            CFRelease(rate);
        }
        self.apply_bitrate(self.kbps);
    }

    /// The target frame rate currently configured on the VideoToolbox session.
    pub fn fps(&self) -> u32 {
        self.fps
    }
}

/// The per-frame byte budget at `kbps` and `fps`: (bytes, seconds) for DataRateLimits, one
/// frame interval's share of the rate. A frame within it leaves a paced sender in one frame
/// interval, so the send stage holds at most one frame at any rate (the encoder spends a
/// higher QP on a large change instead of a frame that queues for hundreds of ms).
pub(super) fn frame_budget(kbps: u32, fps: u32) -> (i32, f64) {
    let fps = fps.max(1);
    let bytes = u64::from(kbps.min(2_000_000)) * 1000 / 8 / u64::from(fps);
    (i32::try_from(bytes.max(1)).unwrap_or(i32::MAX), 1.0 / f64::from(fps))
}
