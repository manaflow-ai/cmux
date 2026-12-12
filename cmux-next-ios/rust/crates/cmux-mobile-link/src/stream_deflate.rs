//! One deflate stream over a channel's messages (`compression: "deflate-stream"`, PROTOCOL.md
//! "Terminal output on the link").
//!
//! A terminal's output crosses the link as the daemon's JSON lines, the PTY bytes in base64: 1.34
//! times the bytes the terminal wrote. The per-message envelope (cmux-mobile-host
//! `link_deflate.rs`) does not fit them: a message is one PTY read, a few hundred bytes to 4 KiB,
//! and each would be compressed with no memory of the one before. Here the channel has ONE
//! compressor for its whole life, flushed at the end of every message, so a screen redraw is
//! coded against the redraw before it (the same escape sequences, the same words): 2.7 to 5.7
//! times fewer bytes than the lines on real terminal output (`verify/terminal-latency.md`).
//!
//! Each message from the Mac is one or more frames:
//!
//! ```text
//! 0x01 | deflate length (u32 BE) | raw deflate (RFC 1951), ending in a sync flush
//! ```
//!
//! The frames of a channel are one deflate stream, in order; a frame ends on a byte boundary
//! (the sync flush), so everything written so far can be read at its end. JSON never starts
//! with 0x01, so a receiver that asked tells a Mac that frames from one that does not know the
//! argument and sends lines: at the start of a line, 0x01 opens a frame and any other byte
//! opens a line of text, read as it is up to its newline.

use bytes::Bytes;
use flate2::{Compress, Compression, Decompress, FlushCompress, FlushDecompress, Status};

/// The `args.compression` an opener sends to read frames.
pub const STREAM: &str = "deflate-stream";

/// The first byte of a frame (never the first byte of JSON text, and not
/// cmux-mobile-host `link_deflate::MARKER`).
pub const MARKER: u8 = 0x01;

const HEADER: usize = 5;

/// How a sync flush ends: an empty stored block.
const SYNC_TAIL: [u8; 4] = [0x00, 0x00, 0xFF, 0xFF];

/// The most bytes one frame codes: longer input is cut into frames of this size.
pub const FRAME_INPUT: usize = 256 << 10;

/// The longest frame a receiver takes (an honest one is at most [`FRAME_INPUT`] plus deflate's
/// stored-block overhead).
pub const FRAME_LIMIT: usize = 1 << 20;

/// The most bytes one frame may inflate to (an honest one holds at most [`FRAME_INPUT`]).
pub const FRAME_OUTPUT_LIMIT: usize = 4 << 20;

/// Whether a channel's `args` ask for frames.
pub fn asked(args: &serde_json::Value) -> bool {
    args.get("compression").and_then(serde_json::Value::as_str) == Some(STREAM)
}

/// The sender's side: one per channel.
pub struct StreamEncoder {
    deflate: Compress,
}

impl Default for StreamEncoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamEncoder {
    pub fn new() -> Self {
        // Deflate's fastest level: most of the ratio at a fraction of the time, as the
        // per-message envelope chose.
        Self { deflate: Compress::new(Compression::fast(), false) }
    }

    /// `message` as frames, in one buffer to send as one channel message. `None` when the
    /// compressor failed: the stream is then unusable and the channel should close.
    pub fn frames(&mut self, message: &[u8]) -> Option<Bytes> {
        let mut out = Vec::with_capacity(HEADER + message.len() / 3 + 64);
        for piece in message.chunks(FRAME_INPUT) {
            self.frame(piece, &mut out)?;
        }
        // Not the worst case's room kept for as long as the frames wait in a queue.
        if out.capacity() > out.len() * 2 + 1024 {
            out.shrink_to_fit();
        }
        Some(Bytes::from(out))
    }

    fn frame(&mut self, piece: &[u8], out: &mut Vec<u8>) -> Option<()> {
        let start = out.len();
        out.push(MARKER);
        out.extend_from_slice(&[0; 4]);
        // Room for the worst case (bytes that do not compress go as stored blocks), so the
        // compressor writes the piece and its flush in one call. It must: a compressor that
        // runs out of room mid-piece hands the rest over on the next call WITHOUT flushing, and
        // the end of the message would wait inside it for the next message.
        out.reserve(piece.len() + piece.len() / 8 + 256);
        let mut rest = piece;
        loop {
            if out.capacity() - out.len() < 64 {
                out.reserve(rest.len() + rest.len() / 8 + 256);
            }
            let before = self.deflate.total_in();
            self.deflate.compress_vec(rest, out, FlushCompress::Sync).ok()?;
            let took = usize::try_from(self.deflate.total_in() - before).ok()?;
            rest = rest.get(took..)?;
            // Whole once every byte is taken and the output ends in the flush's empty stored
            // block, with room to spare (a full buffer may hide more).
            if rest.is_empty() && out.ends_with(&SYNC_TAIL) && out.len() < out.capacity() {
                break;
            }
        }
        let length = u32::try_from(out.len().checked_sub(start + HEADER)?).ok()?;
        out.get_mut(start + 1..start + HEADER)?.copy_from_slice(&length.to_be_bytes());
        Some(())
    }
}

/// Why a receiver gave a stream up.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum StreamError {
    #[error("a frame of {0} bytes is over the limit")]
    FrameTooLong(usize),
    #[error("a frame inflates past the limit")]
    OutputTooLong,
    #[error("the deflate stream is corrupt")]
    Corrupt,
}

/// The receiver's side: one per channel. Bytes go in as the link hands them over (any cut);
/// the sender's messages come out as one byte stream.
pub struct StreamDecoder {
    inflate: Decompress,
    /// Bytes of a frame (or its header) not whole yet.
    pending: Vec<u8>,
    /// Inside a line of text whose newline has not come.
    in_text: bool,
    failed: Option<StreamError>,
}

impl Default for StreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamDecoder {
    pub fn new() -> Self {
        Self { inflate: Decompress::new(false), pending: Vec::new(), in_text: false, failed: None }
    }

    /// Take `chunk`; what it completes is appended to `out`. After an error every call fails
    /// with it: the stream cannot be read past a bad frame.
    pub fn feed(&mut self, chunk: &[u8], out: &mut Vec<u8>) -> Result<(), StreamError> {
        if let Some(error) = self.failed {
            return Err(error);
        }
        let result = self.feed_inner(chunk, out);
        if let Err(error) = result {
            self.failed = Some(error);
        }
        result
    }

    fn feed_inner(&mut self, chunk: &[u8], out: &mut Vec<u8>) -> Result<(), StreamError> {
        let mut rest = chunk;
        loop {
            // A frame under way: its bytes collect in `pending`.
            if !self.pending.is_empty() {
                rest = self.fill_frame(rest, out)?;
                if !self.pending.is_empty() {
                    return Ok(());
                }
                continue;
            }
            let Some(&first) = rest.first() else { return Ok(()) };
            if !self.in_text && first == MARKER {
                self.pending.push(first);
                rest = rest.get(1..).unwrap_or_default();
                continue;
            }
            // Text, as it is, through its newline.
            match rest.iter().position(|&byte| byte == b'\n') {
                Some(newline) => {
                    let (line, after) = rest.split_at(newline + 1);
                    out.extend_from_slice(line);
                    self.in_text = false;
                    rest = after;
                }
                None => {
                    out.extend_from_slice(rest);
                    self.in_text = true;
                    return Ok(());
                }
            }
        }
    }

    /// Move bytes of the frame in `pending` from `rest`; inflate it once whole. Returns what
    /// of `rest` is left.
    fn fill_frame<'a>(&mut self, rest: &'a [u8], out: &mut Vec<u8>) -> Result<&'a [u8], StreamError> {
        let mut rest = rest;
        if self.pending.len() < HEADER {
            let take = (HEADER - self.pending.len()).min(rest.len());
            let (head, after) = rest.split_at(take);
            self.pending.extend_from_slice(head);
            rest = after;
            if self.pending.len() < HEADER {
                return Ok(rest);
            }
        }
        let length = self
            .pending
            .get(1..HEADER)
            .and_then(|bytes| <[u8; 4]>::try_from(bytes).ok())
            .map(u32::from_be_bytes)
            .and_then(|length| usize::try_from(length).ok())
            .ok_or(StreamError::Corrupt)?;
        if length > FRAME_LIMIT {
            return Err(StreamError::FrameTooLong(length));
        }
        let missing = (HEADER + length).saturating_sub(self.pending.len());
        let take = missing.min(rest.len());
        let (body, after) = rest.split_at(take);
        self.pending.extend_from_slice(body);
        if take < missing {
            return Ok(after);
        }
        let frame = std::mem::take(&mut self.pending);
        self.inflate_frame(frame.get(HEADER..).unwrap_or_default(), out)?;
        Ok(after)
    }

    fn inflate_frame(&mut self, frame: &[u8], out: &mut Vec<u8>) -> Result<(), StreamError> {
        let mut rest = frame;
        let mut produced = 0usize;
        loop {
            if out.capacity() - out.len() < 256 {
                out.reserve(rest.len().saturating_mul(3).max(1024));
            }
            let (before_in, before_out) = (self.inflate.total_in(), self.inflate.total_out());
            let status = self
                .inflate
                .decompress_vec(rest, out, FlushDecompress::Sync)
                .map_err(|_| StreamError::Corrupt)?;
            let took =
                usize::try_from(self.inflate.total_in() - before_in).map_err(|_| StreamError::Corrupt)?;
            let made =
                usize::try_from(self.inflate.total_out() - before_out).map_err(|_| StreamError::Corrupt)?;
            rest = rest.get(took..).ok_or(StreamError::Corrupt)?;
            produced = produced.saturating_add(made);
            if produced > FRAME_OUTPUT_LIMIT {
                return Err(StreamError::OutputTooLong);
            }
            // A sender never ends its stream: frames follow for the channel's life.
            if status == Status::StreamEnd {
                return Err(StreamError::Corrupt);
            }
            if made == 0 {
                // Room to write and nothing written: with the frame's bytes all taken it is
                // read whole; with bytes left the inflater will not take, it is not deflate.
                return if rest.is_empty() {
                    Ok(())
                } else if took == 0 {
                    Err(StreamError::Corrupt)
                } else {
                    continue;
                };
            }
            // Bytes came out: more may wait inside the inflater (a few bytes of input can
            // stand for kilobytes), so it is asked again even with no input left.
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(text: &str) -> Vec<u8> {
        let mut line = format!(r#"{{"event":"output","surface":12,"data":"{text}"}}"#).into_bytes();
        line.push(b'\n');
        line
    }

    /// Deterministic bytes that do not compress.
    fn noise(len: usize, mut state: u64) -> Vec<u8> {
        (0..len)
            .map(|_| {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                (state >> 24) as u8
            })
            .collect()
    }

    #[test]
    fn messages_come_out_as_they_went_in_whatever_the_cut() {
        let messages: Vec<Vec<u8>> = (0..200)
            .map(|index| match index % 4 {
                0 => line("G1szODs1OzI0Nm0="),
                1 => line(&"QUJDRA==".repeat(index * 7)),
                2 => noise(index * 31, index as u64 + 1),
                _ => line(""),
            })
            .collect();
        let expected: Vec<u8> = messages.concat();
        for cut in [1usize, 2, 3, 5, 7, 64, 4096, 16 * 1024, 1 << 20] {
            let mut encoder = StreamEncoder::new();
            let wire: Vec<u8> =
                messages.iter().flat_map(|message| encoder.frames(message).unwrap().to_vec()).collect();
            let mut decoder = StreamDecoder::new();
            let mut out = Vec::new();
            for chunk in wire.chunks(cut) {
                decoder.feed(chunk, &mut out).unwrap();
            }
            assert_eq!(out, expected, "cut {cut}");
        }
    }

    /// Random messages (terminal-like lines, noise, empty, long) cut at random places, 200
    /// streams: the receiver's bytes are the sender's, and every message is whole once its
    /// last byte arrived.
    #[test]
    fn random_streams_and_cuts_read_back_exactly() {
        let mut state = 0x2545_F491_4F6C_DD1D_u64;
        let mut next = move |below: usize| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            usize::try_from(state % below.max(1) as u64).unwrap()
        };
        for stream in 0..200 {
            let mut encoder = StreamEncoder::new();
            let mut decoder = StreamDecoder::new();
            let (mut sent, mut got, mut carry) = (Vec::new(), Vec::new(), Vec::new());
            for _ in 0..next(40) + 1 {
                let message = match next(5) {
                    0 => noise(next(3000), next(1 << 30) as u64 + 1),
                    1 => line(&"QUJD".repeat(next(2000))),
                    2 => Vec::new(),
                    3 => noise(next(2 * FRAME_INPUT), 7),
                    _ => line(&format!("G1szODs1OzI0Nm0{}", next(100_000))),
                };
                sent.extend_from_slice(&message);
                // The link hands over what it has: the frames, after what the last cut left.
                carry.extend_from_slice(&encoder.frames(&message).unwrap());
                while !carry.is_empty() {
                    let take = (next(20_000) + 1).min(carry.len());
                    decoder.feed(carry.get(..take).unwrap(), &mut got).unwrap();
                    carry.drain(..take);
                }
                assert_eq!(
                    got.len(),
                    sent.len(),
                    "stream {stream}: a message is whole once its frames arrived"
                );
            }
            assert_eq!(got, sent, "stream {stream}");
        }
    }

    /// Over a real link (16 KiB data frames, another channel sending beside it): the lines a
    /// Mac frames are the lines the phone reads.
    #[tokio::test]
    async fn frames_cross_a_link_beside_another_channel() {
        use crate::ChannelEvent;
        use crate::link::{Link, LinkConfig, Role};
        let (a, b) = tokio::io::duplex(64 * 1024);
        let phone = Link::new(a, Role::Phone, LinkConfig::default(), None);
        let mac = Link::new(b, Role::Mac, LinkConfig::default(), None);
        let messages: Vec<Vec<u8>> =
            (0..400usize)
                .map(|index| {
                    if index % 9 == 0 { noise(40_000, index as u64 + 1) } else { line(&"QUJD".repeat(index)) }
                })
                .collect();
        let expected = messages.concat();
        let serving = tokio::spawn(async move {
            while let Some(incoming) = mac.accept().await {
                let asked = asked(&incoming.args);
                let messages = messages.clone();
                tokio::spawn(async move {
                    let (sender, mut receiver) = incoming.channel.split();
                    let mut encoder = StreamEncoder::new();
                    for message in messages {
                        let frame =
                            if asked { encoder.frames(&message).unwrap() } else { Bytes::from(message) };
                        if sender.send(frame).await.is_err() {
                            return;
                        }
                    }
                    sender.close("eof", "").await;
                    while receiver.recv().await.is_some() {}
                });
            }
        });
        let mut other = phone.open("other", serde_json::json!({})).await.unwrap();
        let mut term = phone.open("term", serde_json::json!({"compression": STREAM})).await.unwrap();
        let reading_other = tokio::spawn(async move {
            let mut read = 0usize;
            while let Some(ChannelEvent::Data(bytes)) = other.recv().await {
                read += bytes.len();
            }
            read
        });
        let mut decoder = StreamDecoder::new();
        let (mut got, mut wire) = (Vec::new(), 0usize);
        while let Some(ChannelEvent::Data(bytes)) = term.recv().await {
            wire += bytes.len();
            decoder.feed(&bytes, &mut got).unwrap();
        }
        assert_eq!(got, expected);
        assert!(wire < expected.len(), "{wire} of {}", expected.len());
        assert_eq!(reading_other.await.unwrap(), expected.len(), "the channel that did not ask got text");
        serving.abort();
    }

    #[test]
    fn each_message_is_readable_when_its_own_frames_arrive() {
        let mut encoder = StreamEncoder::new();
        let mut decoder = StreamDecoder::new();
        for index in 0..300 {
            let message = line(&"a".repeat(index % 50));
            let wire = encoder.frames(&message).unwrap();
            let mut out = Vec::new();
            decoder.feed(&wire, &mut out).unwrap();
            assert_eq!(out, message, "message {index} waits for nothing after it");
        }
    }

    #[test]
    fn a_long_message_is_cut_into_frames_and_read_back() {
        let message = noise(3 * FRAME_INPUT + 17, 9);
        let mut encoder = StreamEncoder::new();
        let wire = encoder.frames(&message).unwrap();
        let mut decoder = StreamDecoder::new();
        let mut out = Vec::new();
        for chunk in wire.chunks(16 * 1024) {
            decoder.feed(chunk, &mut out).unwrap();
        }
        assert_eq!(out, message);
    }

    #[test]
    fn a_repeated_redraw_costs_a_fraction_of_its_lines() {
        let redraw: Vec<u8> = (0..45)
            .flat_map(|row| {
                line(&format!("G1t7cm93fTsxSBtbMzg7NTsyNDZtICAgIGxldCB2YWx1ZSA9IHt9OxtbMG0bW0s{row}"))
            })
            .collect();
        let mut encoder = StreamEncoder::new();
        let first = encoder.frames(&redraw).unwrap().len();
        let second = encoder.frames(&redraw).unwrap().len();
        assert!(first * 3 < redraw.len(), "first redraw: {first} of {}", redraw.len());
        assert!(second * 20 < redraw.len(), "the same redraw again: {second} of {}", redraw.len());
    }

    #[test]
    fn a_keystroke_echo_is_smaller_than_its_line() {
        let mut encoder = StreamEncoder::new();
        encoder.frames(&line("YQ==")).unwrap();
        let echo = line("Yg==");
        assert!(encoder.frames(&echo).unwrap().len() < echo.len());
    }

    #[test]
    fn text_from_a_sender_that_does_not_frame_passes_through() {
        let mut decoder = StreamDecoder::new();
        let mut out = Vec::new();
        let text = [line("YQ=="), line("Yg==")].concat();
        for chunk in text.chunks(5) {
            decoder.feed(chunk, &mut out).unwrap();
        }
        assert_eq!(out, text);
    }

    #[test]
    fn text_and_frames_may_alternate_at_line_starts() {
        let mut encoder = StreamEncoder::new();
        let mut decoder = StreamDecoder::new();
        let mut out = Vec::new();
        let (a, b, c) = (line("YQ=="), line("Yg=="), line("Yw=="));
        decoder.feed(&encoder.frames(&a).unwrap(), &mut out).unwrap();
        decoder.feed(&b, &mut out).unwrap();
        decoder.feed(&encoder.frames(&c).unwrap(), &mut out).unwrap();
        assert_eq!(out, [a, b, c].concat());
    }

    #[test]
    fn a_frame_over_the_limit_is_refused_before_it_is_buffered() {
        let mut decoder = StreamDecoder::new();
        let mut header = vec![MARKER];
        header.extend_from_slice(&u32::try_from(FRAME_LIMIT + 1).unwrap().to_be_bytes());
        let mut out = Vec::new();
        assert_eq!(decoder.feed(&header, &mut out), Err(StreamError::FrameTooLong(FRAME_LIMIT + 1)));
        assert_eq!(decoder.feed(b"{}\n", &mut out), Err(StreamError::FrameTooLong(FRAME_LIMIT + 1)));
    }

    #[test]
    fn a_frame_that_inflates_past_the_limit_is_refused() {
        // 64 MiB of zeros deflates to about 64 KiB: one frame within the length limit.
        let mut deflate = Compress::new(Compression::best(), false);
        let zeros = vec![0u8; 64 << 20];
        let mut body = Vec::with_capacity(1 << 20);
        deflate.compress_vec(&zeros, &mut body, FlushCompress::Sync).unwrap();
        assert!(body.len() < FRAME_LIMIT);
        let mut wire = vec![MARKER];
        wire.extend_from_slice(&u32::try_from(body.len()).unwrap().to_be_bytes());
        wire.extend_from_slice(&body);
        let mut decoder = StreamDecoder::new();
        let mut out = Vec::new();
        assert_eq!(decoder.feed(&wire, &mut out), Err(StreamError::OutputTooLong));
        assert!(out.len() <= FRAME_OUTPUT_LIMIT + (16 << 20), "stopped near the limit: {}", out.len());
    }

    #[test]
    fn garbage_in_a_frame_is_an_error_not_output() {
        let mut wire = vec![MARKER];
        let body = noise(400, 3);
        wire.extend_from_slice(&u32::try_from(body.len()).unwrap().to_be_bytes());
        wire.extend_from_slice(&body);
        let mut decoder = StreamDecoder::new();
        let mut out = Vec::new();
        // Noise is an invalid deflate stream almost surely; if a prefix happens to parse, the
        // decoder must still not claim it read a sender's message.
        let result = decoder.feed(&wire, &mut out);
        assert!(result.is_err() || out != body);
    }
}
