//! The carrier's media-stream frames (plans/cmux-next/chief-phone-call-DESIGN.md section 3.3),
//! G.711 μ-law, 20 ms framing and a real-time pacer.
//!
//! In (carrier → room → Mac): `connected`, `start {streamSid, mediaFormat}`, `media {payload}`
//! (base64 μ-law, 8 kHz, 20 ms), `dtmf`, `mark`, `stop`. Out (Mac → room → carrier): `media`,
//! `mark`, `clear`, and the Mac-only `{"event":"hangup"}` on which the room ends the call.

use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::{Value, json};

/// Telephone audio: 8 kHz mono.
pub const SAMPLE_RATE: u32 = 8000;
/// One frame: 20 ms.
pub const FRAME: Duration = Duration::from_millis(20);
/// Samples (and μ-law bytes) in one frame.
pub const FRAME_SAMPLES: usize = 160;
/// μ-law silence.
pub const ULAW_SILENCE: u8 = 0xFF;

/// One frame from the carrier, as the bridge reads it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InFrame {
    Connected,
    /// The stream started; `stream_sid` names it in every frame the bridge sends back.
    Start {
        stream_sid: Option<String>,
    },
    /// μ-law bytes.
    Media(Vec<u8>),
    Dtmf(String),
    /// The carrier played up to this mark.
    Mark(String),
    Stop,
    /// A frame this build does not read (another event, bad JSON).
    Other,
}

/// Reads one text frame. Never fails: what it does not know is [`InFrame::Other`].
pub fn parse(text: &str) -> InFrame {
    let Ok(value) = serde_json::from_str::<Value>(text) else { return InFrame::Other };
    let text_at = |pointer: &str| value.pointer(pointer).and_then(Value::as_str).map(str::to_owned);
    match value.get("event").and_then(Value::as_str) {
        Some("connected") => InFrame::Connected,
        Some("start") => {
            InFrame::Start { stream_sid: text_at("/start/streamSid").or_else(|| text_at("/streamSid")) }
        }
        Some("media") => {
            // Only the caller's side: a carrier that sends both tracks marks ours `outbound`.
            if text_at("/media/track").is_some_and(|track| track == "outbound") {
                return InFrame::Other;
            }
            match text_at("/media/payload").and_then(|payload| BASE64.decode(payload).ok()) {
                Some(bytes) => InFrame::Media(bytes),
                None => InFrame::Other,
            }
        }
        Some("dtmf") => InFrame::Dtmf(text_at("/dtmf/digit").unwrap_or_default()),
        Some("mark") => InFrame::Mark(text_at("/mark/name").unwrap_or_default()),
        Some("stop") => InFrame::Stop,
        _ => InFrame::Other,
    }
}

fn with_sid(mut frame: Value, stream_sid: Option<&str>) -> String {
    if let Some(sid) = stream_sid {
        frame["streamSid"] = Value::String(sid.to_owned());
    }
    frame.to_string()
}

/// `media`: one frame of μ-law audio for the caller.
pub fn media(stream_sid: Option<&str>, ulaw: &[u8]) -> String {
    with_sid(json!({"event": "media", "media": {"payload": BASE64.encode(ulaw)}}), stream_sid)
}

/// `mark`: the carrier echoes it once it played everything before it.
pub fn mark(stream_sid: Option<&str>, name: &str) -> String {
    with_sid(json!({"event": "mark", "mark": {"name": name}}), stream_sid)
}

/// `clear`: the carrier drops the audio it still holds (barge-in).
pub fn clear(stream_sid: Option<&str>) -> String {
    with_sid(json!({"event": "clear"}), stream_sid)
}

/// The Mac-only frame on which the room ends the call.
pub fn hangup() -> String {
    json!({"event": "hangup"}).to_string()
}

/// G.711 μ-law byte → linear PCM16.
pub fn ulaw_decode(byte: u8) -> i16 {
    let u = !byte;
    let sign = u & 0x80;
    let exponent = (u >> 4) & 0x07;
    let mantissa = i32::from(u & 0x0F);
    let magnitude = (((mantissa << 3) + 0x84) << exponent) - 0x84;
    // At most 32124: always fits.
    let magnitude = magnitude as i16;
    if sign != 0 { -magnitude } else { magnitude }
}

/// Linear PCM16 → G.711 μ-law byte.
pub fn ulaw_encode(sample: i16) -> u8 {
    const BIAS: i32 = 0x84;
    const CLIP: i32 = 32635;
    let mut pcm = i32::from(sample);
    let sign = if pcm < 0 {
        pcm = -pcm;
        0x80
    } else {
        0
    };
    let pcm = pcm.min(CLIP) + BIAS;
    let mut exponent = 7;
    let mut mask = 0x4000;
    while pcm & mask == 0 && exponent > 0 {
        exponent -= 1;
        mask >>= 1;
    }
    let mantissa = (pcm >> (exponent + 3)) & 0x0F;
    !((sign | (exponent << 4) | mantissa) as u8)
}

pub fn decode(ulaw: &[u8]) -> Vec<i16> {
    ulaw.iter().copied().map(ulaw_decode).collect()
}

pub fn encode(pcm: &[i16]) -> Vec<u8> {
    pcm.iter().copied().map(ulaw_encode).collect()
}

/// `pcm` as 20 ms μ-law frames, the last one padded with silence.
pub fn frames(pcm: &[i16]) -> Vec<Vec<u8>> {
    pcm.chunks(FRAME_SAMPLES)
        .map(|chunk| {
            let mut frame = encode(chunk);
            frame.resize(FRAME_SAMPLES, ULAW_SILENCE);
            frame
        })
        .collect()
}

/// Sends frames in real time: frame `n` (after the first `lead`) leaves at `start + (n - lead) ×
/// 20 ms`, so the carrier holds at most `lead` frames ahead of the caller's ear and a `clear`
/// drops little. A pacer that fell behind (a slow synthesis) starts over from now, never bursts.
#[derive(Debug)]
pub struct Pacer {
    start: Option<tokio::time::Instant>,
    sent: u32,
    lead: u32,
}

impl Pacer {
    pub fn new(lead: u32) -> Self {
        Self { start: None, sent: 0, lead }
    }

    /// Waits until the next frame may leave.
    pub async fn next(&mut self) {
        let now = tokio::time::Instant::now();
        let start = *self.start.get_or_insert(now);
        let due = start + FRAME * self.sent.saturating_sub(self.lead);
        if due + FRAME * 2 < now {
            // Behind by more than two frames: a gap in what we had to say. Start over.
            self.start = Some(now);
            self.sent = 0;
        } else {
            tokio::time::sleep_until(due).await;
        }
        self.sent += 1;
    }

    /// When the carrier will have played everything sent so far.
    pub fn drained_at(&self) -> tokio::time::Instant {
        let start = self.start.unwrap_or_else(tokio::time::Instant::now);
        start + FRAME * self.sent
    }
}

/// `samples` at `from` Hz as `to` Hz, by linear interpolation (telephone speech: enough).
pub fn resample(samples: &[i16], from: u32, to: u32) -> Vec<i16> {
    if from == to || samples.is_empty() || from == 0 || to == 0 {
        return samples.to_vec();
    }
    let out_len = (samples.len() as u64 * u64::from(to) / u64::from(from)) as usize;
    let last = samples.len() - 1;
    (0..out_len)
        .map(|i| {
            let position = i as f64 * f64::from(from) / f64::from(to);
            let index = position.floor() as usize;
            let fraction = position - index as f64;
            let a = f64::from(samples[index.min(last)]);
            let b = f64::from(samples[(index + 1).min(last)]);
            (a + (b - a) * fraction).round() as i16
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ulaw_round_trips_every_code_and_keeps_samples_close() {
        for code in 0..=255u8 {
            // 0x7F is μ-law's negative zero: it decodes to 0, which encodes as 0xFF.
            if code == 0x7F {
                assert_eq!(ulaw_encode(ulaw_decode(code)), 0xFF);
                continue;
            }
            assert_eq!(ulaw_encode(ulaw_decode(code)), code, "code {code:#x}");
        }
        for sample in (-32768i32..=32767).step_by(7) {
            let sample = sample as i16;
            let back = i32::from(ulaw_decode(ulaw_encode(sample)));
            let error = (back - i32::from(sample)).abs();
            // μ-law's step grows with the magnitude: about 1/16 of it, at most 1024.
            let bound = (i32::from(sample).abs() / 16).max(8) + 4;
            assert!(error <= bound.min(1100), "{sample} -> {back}");
        }
        assert_eq!(ulaw_decode(ULAW_SILENCE), 0);
        assert_eq!(ulaw_encode(0), ULAW_SILENCE);
    }

    #[test]
    fn frames_are_20_ms_and_padded_with_silence() {
        let pcm = vec![1000i16; 400];
        let frames = frames(&pcm);
        assert_eq!(frames.len(), 3);
        assert!(frames.iter().all(|f| f.len() == FRAME_SAMPLES));
        assert_eq!(frames[2][80..], [ULAW_SILENCE; 80]);
    }

    #[test]
    fn carrier_frames_parse_and_ours_serialize() {
        assert_eq!(parse(r#"{"event":"connected","protocol":"Call","version":"1.0.0"}"#), InFrame::Connected);
        assert_eq!(
            parse(
                r#"{"event":"start","start":{"streamSid":"MZ1","mediaFormat":{"encoding":"audio/x-mulaw"}},"streamSid":"MZ1"}"#
            ),
            InFrame::Start { stream_sid: Some("MZ1".into()) }
        );
        assert_eq!(
            parse(r#"{"event":"start","streamSid":"MZ2"}"#),
            InFrame::Start { stream_sid: Some("MZ2".into()) }
        );
        let payload = BASE64.encode([0xFFu8, 0x7F, 0x00]);
        assert_eq!(
            parse(&format!(
                r#"{{"event":"media","streamSid":"MZ1","media":{{"track":"inbound","payload":"{payload}"}}}}"#
            )),
            InFrame::Media(vec![0xFF, 0x7F, 0x00])
        );
        assert_eq!(parse(r#"{"event":"dtmf","dtmf":{"digit":"5"}}"#), InFrame::Dtmf("5".into()));
        assert_eq!(parse(r#"{"event":"mark","mark":{"name":"s1"}}"#), InFrame::Mark("s1".into()));
        assert_eq!(parse(r#"{"event":"stop"}"#), InFrame::Stop);
        assert_eq!(parse(r#"{"event":"something-new"}"#), InFrame::Other);
        assert_eq!(parse("not json"), InFrame::Other);

        let out: Value = serde_json::from_str(&media(Some("MZ1"), &[0xFF])).unwrap();
        assert_eq!(out, json!({"event":"media","streamSid":"MZ1","media":{"payload":"/w=="}}));
        let out: Value = serde_json::from_str(&clear(Some("MZ1"))).unwrap();
        assert_eq!(out, json!({"event":"clear","streamSid":"MZ1"}));
        let out: Value = serde_json::from_str(&mark(None, "s3")).unwrap();
        assert_eq!(out, json!({"event":"mark","mark":{"name":"s3"}}));
        assert_eq!(hangup(), r#"{"event":"hangup"}"#);
    }

    #[tokio::test(start_paused = true)]
    async fn the_pacer_sends_in_real_time_after_its_lead() {
        let mut pacer = Pacer::new(2);
        let start = tokio::time::Instant::now();
        for _ in 0..12 {
            pacer.next().await;
        }
        // 12 frames with 2 sent at once: the 12th leaves 9 frames (180 ms) in.
        assert_eq!(start.elapsed(), FRAME * 9);
        assert_eq!(pacer.drained_at(), start + FRAME * 12);
    }

    #[test]
    fn resampling_keeps_the_length_ratio() {
        let pcm: Vec<i16> = (0..160).map(|i| (i * 100) as i16).collect();
        let up = resample(&pcm, 8000, 16000);
        assert_eq!(up.len(), 320);
        assert_eq!(up[0], 0);
        assert_eq!(up[2], 100);
        assert_eq!(up[1], 50);
        assert_eq!(resample(&pcm, 8000, 8000), pcm);
    }
}
