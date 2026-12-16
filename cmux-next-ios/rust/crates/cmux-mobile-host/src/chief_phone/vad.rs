//! Speech detection on 20 ms telephone frames: an energy VAD with an adaptive noise floor, and
//! the barge-in detector (DESIGN section 4).
//!
//! A frame is speech when its RMS is well over the noise floor (and over an absolute minimum, so
//! a dead-quiet line does not make breathing speech). Speech starts after [`START_FRAMES`]
//! speech frames in a row and ends after [`END_FRAMES`] (600 ms) of quiet; the frames from the
//! first speech frame to the end are the segment the transcriber gets, plus a short pre-roll.

/// Speech starts after this many speech frames in a row (60 ms).
pub const START_FRAMES: u32 = 3;
/// Speech ends after this many quiet frames in a row (600 ms).
pub const END_FRAMES: u32 = 30;
/// Barge-in: this many speech frames in a row (200 ms) while the bridge speaks.
pub const BARGE_IN_FRAMES: u32 = 10;
/// A segment longer than this ends where it is (30 s).
pub const MAX_SEGMENT_FRAMES: usize = 1500;
/// Frames kept before the start (so the first syllable is not cut).
const PRE_ROLL_FRAMES: usize = 5;
/// The floor starts here and never goes below it.
const MIN_FLOOR: f64 = 60.0;
/// A speech frame is at least this loud, whatever the floor.
const MIN_SPEECH_RMS: f64 = 400.0;
/// Over the floor by this factor.
const OVER_FLOOR: f64 = 3.0;

/// Root mean square of one frame.
pub fn rms(frame: &[i16]) -> f64 {
    if frame.is_empty() {
        return 0.0;
    }
    let sum: f64 = frame.iter().map(|&s| f64::from(s) * f64::from(s)).sum();
    (sum / frame.len() as f64).sqrt()
}

/// What one frame did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VadEvent {
    /// Speech started with this frame.
    Started,
    /// Speech ended: the segment, PCM at 8 kHz.
    Ended(Vec<i16>),
}

#[derive(Debug, Clone)]
pub struct Vad {
    floor: f64,
    in_speech: bool,
    run: u32,
    quiet: u32,
    pre_roll: std::collections::VecDeque<Vec<i16>>,
    segment: Vec<i16>,
    segment_frames: usize,
}

impl Default for Vad {
    fn default() -> Self {
        Self {
            floor: MIN_FLOOR,
            in_speech: false,
            run: 0,
            quiet: 0,
            pre_roll: std::collections::VecDeque::new(),
            segment: Vec::new(),
            segment_frames: 0,
        }
    }
}

impl Vad {
    /// The noise floor now.
    pub fn floor(&self) -> f64 {
        self.floor
    }

    pub fn in_speech(&self) -> bool {
        self.in_speech
    }

    /// Whether a frame of this RMS counts as speech now.
    pub fn is_speech(&self, level: f64) -> bool {
        level >= MIN_SPEECH_RMS && level >= self.floor * OVER_FLOOR
    }

    /// Feeds one frame; returns whether it was speech and what it started or ended.
    pub fn feed(&mut self, frame: &[i16]) -> (bool, Option<VadEvent>) {
        let level = rms(frame);
        let speech = self.is_speech(level);
        if !speech && !self.in_speech {
            // The floor follows the quiet: quickly down, slowly up.
            let rate = if level < self.floor { 0.2 } else { 0.05 };
            self.floor = (self.floor + (level - self.floor) * rate).max(MIN_FLOOR);
        }
        if self.in_speech {
            self.segment.extend_from_slice(frame);
            self.segment_frames += 1;
            self.quiet = if speech { 0 } else { self.quiet + 1 };
            if self.quiet >= END_FRAMES || self.segment_frames >= MAX_SEGMENT_FRAMES {
                let by_quiet = self.quiet >= END_FRAMES;
                return (speech, Some(self.end(by_quiet)));
            }
            return (speech, None);
        }
        self.pre_roll.push_back(frame.to_vec());
        if self.pre_roll.len() > PRE_ROLL_FRAMES + START_FRAMES as usize {
            self.pre_roll.pop_front();
        }
        self.run = if speech { self.run + 1 } else { 0 };
        if self.run >= START_FRAMES {
            self.in_speech = true;
            self.quiet = 0;
            self.segment = self.pre_roll.drain(..).flatten().collect();
            self.segment_frames = self.segment.len() / super::media::FRAME_SAMPLES;
            return (speech, Some(VadEvent::Started));
        }
        (speech, None)
    }

    /// Ends the speech; `by_quiet`: it ended on [`END_FRAMES`] of quiet, most of which is cut.
    fn end(&mut self, by_quiet: bool) -> VadEvent {
        self.in_speech = false;
        self.run = 0;
        self.quiet = 0;
        self.segment_frames = 0;
        let mut segment = std::mem::take(&mut self.segment);
        if by_quiet {
            let tail = (END_FRAMES as usize).saturating_sub(5) * super::media::FRAME_SAMPLES;
            segment.truncate(segment.len().saturating_sub(tail));
        }
        VadEvent::Ended(segment)
    }
}

/// Barge-in: the caller speaks for [`BARGE_IN_FRAMES`] frames in a row while the bridge speaks.
#[derive(Debug, Default, Clone)]
pub struct BargeIn {
    run: u32,
}

impl BargeIn {
    /// One frame; true once, on the frame that makes it a barge-in.
    pub fn feed(&mut self, speech: bool, speaking: bool) -> bool {
        if !speaking || !speech {
            self.run = 0;
            return false;
        }
        self.run += 1;
        self.run == BARGE_IN_FRAMES
    }

    pub fn reset(&mut self) {
        self.run = 0;
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::chief_phone::media::FRAME_SAMPLES;

    /// A frame of a 300 Hz tone at `amplitude`.
    pub(crate) fn tone(amplitude: f64) -> Vec<i16> {
        (0..FRAME_SAMPLES)
            .map(|i| (amplitude * (i as f64 * 2.0 * std::f64::consts::PI * 300.0 / 8000.0).sin()) as i16)
            .collect()
    }

    /// A frame of low noise.
    pub(crate) fn hiss() -> Vec<i16> {
        (0..FRAME_SAMPLES).map(|i| if i % 2 == 0 { 40 } else { -40 }).collect()
    }

    #[test]
    fn speech_starts_after_three_frames_and_ends_after_600_ms_of_quiet() {
        let mut vad = Vad::default();
        for _ in 0..50 {
            assert_eq!(vad.feed(&hiss()), (false, None));
        }
        assert!(vad.floor() < 100.0);
        // Two loud frames are not speech yet (a click, a cough).
        assert_eq!(vad.feed(&tone(6000.0)).1, None);
        assert_eq!(vad.feed(&tone(6000.0)).1, None);
        assert_eq!(vad.feed(&hiss()).1, None);
        for i in 0..3 {
            let (speech, event) = vad.feed(&tone(6000.0));
            assert!(speech);
            assert_eq!(event, (i == 2).then_some(VadEvent::Started));
        }
        for _ in 0..40 {
            assert_eq!(vad.feed(&tone(6000.0)).1, None);
        }
        // 29 quiet frames: still speaking (a pause between words).
        for _ in 0..29 {
            assert_eq!(vad.feed(&hiss()).1, None);
        }
        let Some(VadEvent::Ended(segment)) = vad.feed(&hiss()).1 else { panic!("no end") };
        // The 43 speech frames and some pre-roll, most of the trailing quiet cut.
        let frames = segment.len() / FRAME_SAMPLES;
        assert!((43..=55).contains(&frames), "{frames} frames");
        assert!(!vad.in_speech());
    }

    #[test]
    fn the_floor_adapts_to_a_noisy_line() {
        let mut vad = Vad::default();
        // A steady line hum at RMS ~700: after a while it is the floor, not speech.
        let hum = tone(1000.0);
        let mut started = false;
        for _ in 0..3 {
            started |= vad.feed(&hum).1 == Some(VadEvent::Started);
        }
        assert!(started, "a sudden loud line starts speech at first");
        let mut vad = Vad::default();
        for _ in 0..200 {
            // Below the speech minimum, the floor climbs toward it.
            vad.feed(&tone(500.0));
        }
        assert!(vad.floor() > 300.0, "floor {}", vad.floor());
        // Speech must now be three times over that floor.
        assert!(!vad.is_speech(rms(&tone(1200.0))));
        assert!(vad.is_speech(rms(&tone(8000.0))));
    }

    #[test]
    fn barge_in_needs_200_ms_of_speech_while_speaking() {
        let mut barge = BargeIn::default();
        for _ in 0..20 {
            assert!(!barge.feed(true, false), "not speaking: never");
        }
        for _ in 0..9 {
            assert!(!barge.feed(true, true));
        }
        assert!(!barge.feed(false, true), "a gap starts over");
        let fired: Vec<bool> = (0..12).map(|_| barge.feed(true, true)).collect();
        assert_eq!(fired.iter().filter(|f| **f).count(), 1);
        assert!(fired[9]);
    }
}
