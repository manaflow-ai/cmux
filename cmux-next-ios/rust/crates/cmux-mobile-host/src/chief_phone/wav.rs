//! 16-bit PCM WAV, mono: written for the transcriber, read from `say` and voicemails.

use anyhow::{Result, bail};

/// `samples` (mono, 16-bit) as a WAV file at `rate` Hz.
pub fn encode(samples: &[i16], rate: u32) -> Vec<u8> {
    let data_len = (samples.len() * 2) as u32;
    let mut out = Vec::with_capacity(44 + data_len as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data_len).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&1u16.to_le_bytes()); // mono
    out.extend_from_slice(&rate.to_le_bytes());
    out.extend_from_slice(&(rate * 2).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    for sample in samples {
        out.extend_from_slice(&sample.to_le_bytes());
    }
    out
}

/// A WAV file's samples (16-bit PCM; a stereo file keeps its first channel) and rate.
pub fn decode(bytes: &[u8]) -> Result<(Vec<i16>, u32)> {
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        bail!("not a WAV file");
    }
    let mut at = 12;
    let mut format: Option<(u16, u16, u32, u16)> = None;
    while at + 8 <= bytes.len() {
        let id = &bytes[at..at + 4];
        let len = u32::from_le_bytes([bytes[at + 4], bytes[at + 5], bytes[at + 6], bytes[at + 7]]) as usize;
        let body = at + 8;
        // `say` and some recorders write a data length of 0 or too large while streaming.
        let end = body.saturating_add(len).min(bytes.len());
        match id {
            b"fmt " if end - body >= 16 => {
                let b = &bytes[body..];
                format = Some((
                    u16::from_le_bytes([b[0], b[1]]),
                    u16::from_le_bytes([b[2], b[3]]),
                    u32::from_le_bytes([b[4], b[5], b[6], b[7]]),
                    u16::from_le_bytes([b[14], b[15]]),
                ));
            }
            b"data" => {
                let Some((kind, channels, rate, bits)) = format else { bail!("WAV data before its format") };
                if !matches!(kind, 1 | 0xFFFE) || bits != 16 || channels == 0 {
                    bail!("WAV is not 16-bit PCM (format {kind}, {bits} bits)");
                }
                let end = if len == 0 { bytes.len() } else { end };
                let step = usize::from(channels) * 2;
                let samples = bytes[body..end]
                    .chunks_exact(step)
                    .map(|frame| i16::from_le_bytes([frame[0], frame[1]]))
                    .collect();
                return Ok((samples, rate));
            }
            _ => {}
        }
        at = body + len + (len & 1);
    }
    bail!("WAV has no data")
}

#[cfg(test)]
mod tests {
    #[test]
    fn wav_round_trips() {
        let samples: Vec<i16> = (0..321).map(|i| (i * 37 - 5000) as i16).collect();
        let bytes = super::encode(&samples, 8000);
        assert_eq!(bytes.len(), 44 + 642);
        assert_eq!(super::decode(&bytes).unwrap(), (samples, 8000));
        assert!(super::decode(b"nope").is_err());
    }
}
