//! One zstd stream over an `acpmux` channel's messages from the Mac (`zstd-stream-v2`,
//! PROTOCOL.md "acpmux compression").
//!
//! A chat's history crosses the link as pages of its events, 256 KB to 4 MB of JSON each, and
//! a long chat is tens of megabytes. Most of it repeats what came megabytes earlier: the same
//! files read again, the same command output, the same tool calls. A per-message compressor
//! (the `deflate` envelope, cmux-mobile-host `link_deflate.rs`) sees none of that: 80 MB of a
//! real chat went as 17.7 MB. Here the channel has ONE zstd encoder for its life, with a 16 MiB
//! window and long-distance matching, flushed at the end of every message: the same chat goes
//! as 8.3 MB (`scripts/measure/acpmux-zstd-stream.py`).
//!
//! Every message from the Mac is one envelope:
//!
//! ```text
//! 0x01 | text length (u32 BE) | zstd length (u32 BE) | the flushed zstd bytes
//! ```
//!
//! The envelopes of a channel decode only in order, each after every earlier one. JSON never
//! starts with 0x01, nor does the `deflate` envelope (0x00).
//!
//! Choosing: the phone lists [`NAME`] in the channel's `args.compressions` and keeps
//! `args.compression = "deflate"`. A Mac that reads it sends every message as an envelope, so
//! the first byte of the channel answers which it chose: 0x01 is this stream, anything else
//! (text, a deflate envelope) is a Mac that does not know it, read as before ([`StreamReader`]).

use std::collections::VecDeque;
use zstd::zstd_safe::{self, CCtx, CParameter, DCtx, DParameter, InBuffer, OutBuffer, zstd_sys};

/// The `args.compressions` entry that asks for the stream, and the Mac host's capability.
pub const NAME: &str = "zstd-stream-v2";

/// The first byte of an envelope.
pub const MARKER: u8 = 0x01;

/// The envelope's header: marker, text length, zstd length.
pub const HEADER_BYTES: usize = 9;

/// The encoder's level: on a real 80 MB chat, 1 MiB pages, 8.3 MB at about 270 MB/s on an M-series
/// core (level 6 saves 10 % more at half the speed).
pub const LEVEL: i32 = 3;

/// The window, 16 MiB: what a chat repeats is megabytes back (2 MiB of window kept 12.3 MB of
/// the 80; 16 MiB 8.3 MB). The decoder refuses a stream that needs more, so a channel holds at
/// most this much on the phone.
pub const WINDOW_LOG: u32 = 24;

/// The longest message text a reader takes (acpmux's `WS_MAX_MESSAGE_BYTES`, the phone's
/// `MessageJoiner.maxMessage`).
pub const MAX_TEXT: usize = 64 << 20;

/// Whether a channel's `args.compressions` ask for the stream: a JSON array of names, or the
/// same names comma-separated (the phone's channel args are string to string).
pub fn asked(args: &serde_json::Value) -> bool {
    match args.get("compressions") {
        Some(serde_json::Value::Array(names)) => names.iter().any(|name| name.as_str() == Some(NAME)),
        Some(serde_json::Value::String(names)) => names.split(',').any(|name| name.trim() == NAME),
        _ => false,
    }
}

/// Why an envelope could not be made or read. Either way the stream is lost: nothing after it
/// can be read, and the channel must close.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum StreamError {
    #[error("zstd stream: {0}")]
    Zstd(&'static str),
    #[error("zstd stream: a text of {0} bytes is over the limit")]
    TooLong(usize),
    #[error("zstd stream: {got} bytes of zstd for a text of {text}")]
    BodyTooLong { got: usize, text: usize },
    #[error("zstd stream: decoded {got} bytes, the header says {want}")]
    Length { got: usize, want: usize },
    #[error("zstd stream: a message that is not an envelope")]
    NotAnEnvelope,
    #[error("zstd stream: an earlier envelope failed")]
    Lost,
}

fn zstd_error(code: usize) -> StreamError {
    StreamError::Zstd(zstd_safe::get_error_name(code))
}

/// The most zstd bytes an honest envelope of `text` bytes holds: zstd's bound for the text
/// plus a flush's block headers.
fn body_bound(text: usize) -> usize {
    zstd_safe::compress_bound(text) + 1024
}

/// The sender's side: one per channel, every message through it in the order sent.
pub struct StreamEncoder {
    cctx: Option<CCtx<'static>>,
}

impl Default for StreamEncoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamEncoder {
    pub fn new() -> Self {
        let mut cctx = CCtx::create();
        let ok = [
            CParameter::CompressionLevel(LEVEL),
            CParameter::WindowLog(WINDOW_LOG),
            CParameter::EnableLongDistanceMatching(true),
            CParameter::ChecksumFlag(false),
            CParameter::ContentSizeFlag(false),
        ]
        .into_iter()
        .all(|parameter| cctx.set_parameter(parameter).is_ok());
        Self { cctx: ok.then_some(cctx) }
    }

    /// `text` as one envelope, written and flushed. An error loses the stream (every later call
    /// fails too): the channel must end.
    pub fn envelope(&mut self, text: &[u8]) -> Result<Vec<u8>, StreamError> {
        let result = self.write(text);
        if result.is_err() {
            self.cctx = None;
        }
        result
    }

    fn write(&mut self, text: &[u8]) -> Result<Vec<u8>, StreamError> {
        let cctx = self.cctx.as_mut().ok_or(StreamError::Lost)?;
        if text.len() > MAX_TEXT {
            return Err(StreamError::TooLong(text.len()));
        }
        let text_len = u32::try_from(text.len()).map_err(|_| StreamError::TooLong(text.len()))?;
        let mut out = Vec::with_capacity(HEADER_BYTES + 256 + text.len() / 4);
        out.push(MARKER);
        out.extend_from_slice(&text_len.to_be_bytes());
        out.extend_from_slice(&[0; 4]);
        let mut input = InBuffer::around(text);
        loop {
            if out.capacity() - out.len() < 256 {
                out.reserve(out.capacity().max(4096));
            }
            let pos = out.len();
            let mut output = OutBuffer::around_pos(&mut out, pos);
            let left = cctx
                .compress_stream2(&mut output, &mut input, zstd_sys::ZSTD_EndDirective::ZSTD_e_flush)
                .map_err(zstd_error)?;
            // Whole once every byte is taken and nothing waits inside the encoder: the message
            // can be read at its envelope's end.
            if left == 0 && input.pos() == text.len() {
                break;
            }
        }
        let zstd_len =
            u32::try_from(out.len() - HEADER_BYTES).map_err(|_| StreamError::TooLong(out.len()))?;
        out[5..HEADER_BYTES].copy_from_slice(&zstd_len.to_be_bytes());
        // Not the reserve kept for as long as the envelope waits in a queue.
        if out.capacity() > out.len() * 2 + 4096 {
            out.shrink_to_fit();
        }
        Ok(out)
    }
}

/// An envelope's header: its text length and zstd length, once its nine bytes are in.
pub fn header(bytes: &[u8]) -> Option<(usize, usize)> {
    let head = bytes.get(..HEADER_BYTES)?;
    if head[0] != MARKER {
        return None;
    }
    let at = |i: usize| u32::from_be_bytes([head[i], head[i + 1], head[i + 2], head[i + 3]]) as usize;
    Some((at(1), at(5)))
}

/// The receiver's codec: every envelope's zstd bytes, in the order received.
pub struct StreamDecoder {
    dctx: Option<DCtx<'static>>,
}

impl Default for StreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamDecoder {
    pub fn new() -> Self {
        let mut dctx = DCtx::create();
        let ok = dctx.set_parameter(DParameter::WindowLogMax(WINDOW_LOG)).is_ok();
        Self { dctx: ok.then_some(dctx) }
    }

    /// The text of `body`, an envelope's zstd bytes: exactly `text_len` bytes, at most
    /// [`MAX_TEXT`]. An error loses the stream: every later call fails.
    pub fn decode(&mut self, body: &[u8], text_len: usize) -> Result<Vec<u8>, StreamError> {
        let result = self.read(body, text_len);
        if result.is_err() {
            self.dctx = None;
        }
        result
    }

    fn read(&mut self, body: &[u8], text_len: usize) -> Result<Vec<u8>, StreamError> {
        let dctx = self.dctx.as_mut().ok_or(StreamError::Lost)?;
        if text_len > MAX_TEXT {
            return Err(StreamError::TooLong(text_len));
        }
        if body.len() > body_bound(text_len) {
            return Err(StreamError::BodyTooLong { got: body.len(), text: text_len });
        }
        // One byte of room past the length: a body that decodes longer is refused.
        let mut out = Vec::with_capacity(text_len + 1);
        let mut input = InBuffer::around(body);
        loop {
            let before = (input.pos(), out.len());
            let mut output = OutBuffer::around_pos(&mut out, before.1);
            dctx.decompress_stream(&mut output, &mut input).map_err(zstd_error)?;
            if out.len() > text_len {
                return Err(StreamError::Length { got: out.len(), want: text_len });
            }
            // Done once every byte is in and the decoder had room left (it holds nothing back).
            if input.pos() == body.len() && out.len() < out.capacity() {
                break;
            }
            if (input.pos(), out.len()) == before {
                return Err(StreamError::Zstd("no progress"));
            }
        }
        if out.len() != text_len {
            return Err(StreamError::Length { got: out.len(), want: text_len });
        }
        Ok(out)
    }
}

/// The phone's reader of a channel that asked for the stream: the link's data frames in, the
/// Mac's messages out, whichever way the Mac sent them.
///
/// The first byte decides: 0x01 is a Mac that chose the stream, and from then on every message
/// is an envelope, cut by the link into frames anywhere; each comes out whole, as one message.
/// Anything else is a Mac before it (text, or `deflate` envelopes), whose frames come out as
/// they came, for the reader above to join as before.
#[derive(Default)]
pub struct StreamReader {
    /// None until the first byte; then whether the Mac chose the stream.
    chose: Option<bool>,
    decoder: Option<StreamDecoder>,
    /// An envelope's bytes not whole yet, and whole envelopes not decoded yet.
    pending: Vec<u8>,
    /// Where the next envelope in `pending` starts.
    at: usize,
    /// Frames of a Mac that did not choose the stream, not handed over yet.
    passed: VecDeque<Vec<u8>>,
    failed: Option<StreamError>,
}

impl StreamReader {
    pub fn new() -> Self {
        Self::default()
    }

    /// Whether the Mac chose the stream: None before its first byte.
    pub fn chose_stream(&self) -> Option<bool> {
        self.chose
    }

    /// Take one data frame; [`next_message`](Self::next_message) then hands over what it completes. Nothing is
    /// decoded here: a frame of envelopes that each expand to [`MAX_TEXT`] costs the phone one
    /// message at a time, as its reader takes them, never the frame's whole expansion at once.
    /// After an error every call fails with it.
    pub fn push(&mut self, frame: &[u8]) -> Result<(), StreamError> {
        if let Some(error) = &self.failed {
            return Err(error.clone());
        }
        let Some(&first) = frame.first() else { return Ok(()) };
        let chose = *self.chose.get_or_insert(first == MARKER);
        if !chose {
            self.passed.push_back(frame.to_vec());
            return Ok(());
        }
        if self.at > 0 && self.at == self.pending.len() {
            self.pending.clear();
            self.at = 0;
        }
        self.pending.extend_from_slice(frame);
        Ok(())
    }

    /// The next whole message (None: none until more frames come), decoding one envelope at
    /// most. An error loses the stream: every later call fails with it.
    pub fn next_message(&mut self) -> Result<Option<Vec<u8>>, StreamError> {
        if let Some(error) = &self.failed {
            return Err(error.clone());
        }
        if let Some(frame) = self.passed.pop_front() {
            return Ok(Some(frame));
        }
        let result = self.next_envelope();
        if let Err(error) = &result {
            self.failed = Some(error.clone());
            self.pending = Vec::new();
            self.at = 0;
            self.decoder = None;
        }
        result
    }

    fn next_envelope(&mut self) -> Result<Option<Vec<u8>>, StreamError> {
        let head = &self.pending[self.at..];
        if head.is_empty() {
            return Ok(None);
        }
        if head[0] != MARKER {
            return Err(StreamError::NotAnEnvelope);
        }
        let Some((text_len, zstd_len)) = header(head) else { return Ok(None) };
        if text_len > MAX_TEXT {
            return Err(StreamError::TooLong(text_len));
        }
        if zstd_len > body_bound(text_len) {
            return Err(StreamError::BodyTooLong { got: zstd_len, text: text_len });
        }
        let Some(body) = head.get(HEADER_BYTES..HEADER_BYTES + zstd_len) else {
            // The rest of this envelope comes in later frames: room for it once, not a
            // doubling per frame, after dropping what was read.
            let missing = HEADER_BYTES + zstd_len - head.len();
            self.pending.drain(..self.at);
            self.at = 0;
            self.pending.reserve(missing);
            return Ok(None);
        };
        let decoder = self.decoder.get_or_insert_with(StreamDecoder::new);
        let message = decoder.decode(body, text_len)?;
        self.at += HEADER_BYTES + zstd_len;
        if self.at == self.pending.len() {
            self.pending = Vec::new();
            self.at = 0;
        }
        Ok(Some(message))
    }

    /// [`push`](Self::push), then every message the frame completes appended to `out`. This
    /// decodes the whole frame at once: for tests and the Swift tests' reader only. The phone's
    /// channels use `push` and `next_message`, one message at a time.
    pub fn feed(&mut self, frame: &[u8], out: &mut Vec<Vec<u8>>) -> Result<(), StreamError> {
        self.push(frame)?;
        while let Some(message) = self.next_message()? {
            out.push(message);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A chat event as acpmux pages them, with the parts a long chat repeats (paths, a file's
    /// lines, command output).
    fn event(i: usize) -> String {
        let file = ["src/link.rs", "src/services.rs", "Sources/App/ChatView.swift"][i % 3];
        serde_json::json!({"seq": i, "kind": "tool_call_update", "msg": {
            "toolCallId": format!("toolu_{:024x}", i * 7919), "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text":
                (0..40).map(|line| format!("{line:>5}\tfn step_{}() {{ /* {file} */ }}\n", (line * 31 + i) % 97)).collect::<String>()}}]}})
        .to_string()
    }

    fn page(id: usize, events: std::ops::Range<usize>) -> String {
        let events: Vec<serde_json::Value> =
            events.map(|i| serde_json::from_str(&event(i)).unwrap()).collect();
        serde_json::json!({"jsonrpc": "2.0", "id": id, "result": {"events": events}}).to_string()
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
    fn messages_of_every_size_decode_in_order() {
        let mut encoder = StreamEncoder::new();
        let mut decoder = StreamDecoder::new();
        let messages: Vec<Vec<u8>> = vec![
            page(1, 0..400).into_bytes(),
            b"{}".to_vec(),
            Vec::new(),
            event(3).into_bytes(),
            noise(300_000, 9),
            page(2, 0..400).into_bytes(),
        ];
        for message in &messages {
            let envelope = encoder.envelope(message).unwrap();
            let (text_len, zstd_len) = header(&envelope).unwrap();
            assert_eq!((text_len, zstd_len + HEADER_BYTES), (message.len(), envelope.len()));
            assert_eq!(&decoder.decode(&envelope[HEADER_BYTES..], text_len).unwrap(), message);
        }
    }

    /// What the long window is for: a page that repeats one sent a few megabytes earlier costs
    /// almost nothing, where a 2 MiB window (zstd's default at this level) has forgotten it.
    #[test]
    fn a_page_repeated_megabytes_later_is_nearly_free() {
        let first = page(1, 0..300);
        let between: Vec<Vec<u8>> = (0..6).map(|i| noise(1 << 20, i + 1)).collect();
        let mut encoder = StreamEncoder::new();
        encoder.envelope(first.as_bytes()).unwrap();
        for filler in &between {
            encoder.envelope(filler).unwrap();
        }
        let again = encoder.envelope(first.as_bytes()).unwrap();
        assert!(again.len() * 50 < first.len(), "{} of {}", again.len(), first.len());
    }

    #[test]
    fn a_wrong_length_is_refused_and_the_stream_is_lost() {
        let mut encoder = StreamEncoder::new();
        let text = event(1);
        let envelope = encoder.envelope(text.as_bytes()).unwrap();
        let body = &envelope[HEADER_BYTES..];
        let mut decoder = StreamDecoder::new();
        assert!(matches!(decoder.decode(body, text.len() - 1), Err(StreamError::Length { .. })));
        assert_eq!(decoder.decode(body, text.len()), Err(StreamError::Lost));
        assert!(matches!(StreamDecoder::new().decode(body, text.len() + 1), Err(StreamError::Length { .. })));
        assert!(matches!(StreamDecoder::new().decode(body, MAX_TEXT + 1), Err(StreamError::TooLong(_))));
    }

    /// The phone holds at most a 16 MiB window: a stream that asks for more is refused.
    #[test]
    fn a_window_over_sixteen_mib_is_refused() {
        let mut cctx = CCtx::create();
        cctx.set_parameter(CParameter::WindowLog(WINDOW_LOG + 1)).unwrap();
        let text = event(1);
        let mut out = Vec::with_capacity(1 << 16);
        let mut input = InBuffer::around(text.as_bytes());
        let mut output = OutBuffer::around(&mut out);
        while cctx
            .compress_stream2(&mut output, &mut input, zstd_sys::ZSTD_EndDirective::ZSTD_e_flush)
            .unwrap()
            > 0
        {}
        assert!(matches!(StreamDecoder::new().decode(&out, text.len()), Err(StreamError::Zstd(_))));
    }

    #[test]
    fn garbage_is_refused() {
        let garbage = noise(300, 3);
        assert!(StreamDecoder::new().decode(&garbage, 1000).is_err());
        assert!(StreamDecoder::new().decode(&[], 10).is_err());
        // A body far longer than its text could ever need, before it is decoded.
        assert!(matches!(
            StreamDecoder::new().decode(&noise(10_000, 4), 10),
            Err(StreamError::BodyTooLong { .. })
        ));
    }

    #[test]
    fn asked_only_by_a_compressions_list_naming_it() {
        assert!(asked(
            &serde_json::json!({"compression": "deflate", "compressions": "zstd-stream-v2,deflate"})
        ));
        assert!(asked(&serde_json::json!({"compressions": ["zstd-stream-v2", "deflate"]})));
        assert!(asked(&serde_json::json!({"compressions": " zstd-stream-v2 "})));
        // An older phone: only `compression`, or the 1 MiB stream of 2026-11-24.
        assert!(!asked(&serde_json::json!({"compression": "deflate"})));
        assert!(!asked(&serde_json::json!({"compressions": "zstd-stream-v1,deflate"})));
        assert!(!asked(&serde_json::json!({"compressions": 2})));
        assert!(!asked(&serde_json::Value::Null));
    }

    /// A frame packed with envelopes that each expand a lot is kept as bytes when it comes in,
    /// and decoded one message per `next_message`, in order: the phone never holds the frame's whole
    /// expansion at once (review of 2026-12-19: one 256 KiB frame of 64 MiB messages was
    /// several GiB decoded in one call).
    #[test]
    fn a_frame_of_envelopes_is_decoded_one_message_per_call() {
        let mut encoder = StreamEncoder::new();
        let texts: Vec<Vec<u8>> = (0..5u8).map(|n| vec![b'a' + n; 4 << 20]).collect();
        let frame: Vec<u8> = texts.iter().flat_map(|text| encoder.envelope(text).unwrap()).collect();
        assert!(frame.len() < 64 << 10, "five 4 MiB messages fit one small frame: {}", frame.len());
        let mut reader = StreamReader::new();
        reader.push(&frame).unwrap();
        assert_eq!(reader.chose_stream(), Some(true));
        for text in &texts {
            let message = reader.next_message().unwrap().expect("the next envelope is whole");
            assert_eq!(&message, text);
        }
        assert_eq!(reader.next_message().unwrap(), None);
        // A frame after it starts a fresh buffer and still reads.
        reader.push(&encoder.envelope(b"{}").unwrap()).unwrap();
        assert_eq!(reader.next_message().unwrap().as_deref(), Some(&b"{}"[..]));
        assert_eq!(reader.next_message().unwrap(), None);
    }

    /// The link cuts a message into frames of at most this much (`DATA_CHUNK`).
    const CUT: usize = 16 << 10;

    fn frames_of(message: &[u8], cut: usize) -> Vec<Vec<u8>> {
        if message.is_empty() {
            return vec![Vec::new()];
        }
        message.chunks(cut).map(<[u8]>::to_vec).collect()
    }

    #[test]
    fn a_reader_gives_each_message_whole_whatever_the_cut() {
        let messages: Vec<Vec<u8>> = (0..30)
            .map(|i| match i % 5 {
                0 => page(i, i * 10..i * 10 + 200).into_bytes(),
                1 => noise(i * 997, i as u64 + 1),
                2 => b"{}".to_vec(),
                _ => event(i).into_bytes(),
            })
            .collect();
        for cut in [1usize, 2, 8, 9, 10, 777, CUT, 1 << 20] {
            let mut encoder = StreamEncoder::new();
            let mut reader = StreamReader::new();
            let mut got = Vec::new();
            for message in &messages {
                let before = got.len();
                for frame in frames_of(&encoder.envelope(message).unwrap(), cut) {
                    reader.feed(&frame, &mut got).unwrap();
                }
                assert_eq!(got.len(), before + 1, "cut {cut}: a message is whole once its last frame came");
            }
            assert_eq!(got, messages, "cut {cut}");
            assert_eq!(reader.chose_stream(), Some(true));
        }
    }

    /// A Mac before the stream ignores `compressions`: its text and deflate envelopes come out
    /// as the link handed them over, frame by frame, for the phone's joiner to read as before.
    #[test]
    fn a_mac_that_did_not_choose_the_stream_is_read_as_before() {
        let deflated = {
            use flate2::{Compression, write::DeflateEncoder};
            use std::io::Write as _;
            let text = page(1, 0..50);
            let mut encoder = DeflateEncoder::new(Vec::new(), Compression::fast());
            encoder.write_all(text.as_bytes()).unwrap();
            let body = encoder.finish().unwrap();
            let mut envelope = vec![0x00];
            envelope.extend_from_slice(&(text.len() as u32).to_be_bytes());
            envelope.extend_from_slice(&(body.len() as u32).to_be_bytes());
            envelope.extend_from_slice(&body);
            envelope
        };
        let text = page(2, 0..300).into_bytes();
        let mut reader = StreamReader::new();
        let mut got = Vec::new();
        let frames: Vec<Vec<u8>> =
            [frames_of(&deflated, CUT), frames_of(&text, CUT), vec![br#"{"a":1}"#.to_vec()]].concat();
        for frame in &frames {
            reader.feed(frame, &mut got).unwrap();
        }
        assert_eq!(got, frames);
        assert_eq!(reader.chose_stream(), Some(false));
    }

    #[test]
    fn a_reader_refuses_a_text_between_envelopes_and_stays_failed() {
        let mut encoder = StreamEncoder::new();
        let mut reader = StreamReader::new();
        let mut got = Vec::new();
        reader.feed(&encoder.envelope(b"{\"a\":1}").unwrap(), &mut got).unwrap();
        assert_eq!(reader.feed(br#"{"b":2}"#, &mut got), Err(StreamError::NotAnEnvelope));
        let next = encoder.envelope(b"{\"c\":3}").unwrap();
        assert_eq!(reader.feed(&next, &mut got), Err(StreamError::NotAnEnvelope));
        assert_eq!(got, vec![b"{\"a\":1}".to_vec()]);
        // A header that claims more than a phone takes is refused before its body arrives.
        let mut huge = vec![MARKER];
        huge.extend_from_slice(&u32::MAX.to_be_bytes());
        huge.extend_from_slice(&16u32.to_be_bytes());
        assert_eq!(StreamReader::new().feed(&huge, &mut got), Err(StreamError::TooLong(u32::MAX as usize)));
    }

    /// Over a real link (16 KiB data frames, another channel beside it): a Mac that frames its
    /// messages as the stream, and the phone's reader, give the phone the Mac's messages.
    #[tokio::test]
    async fn envelopes_cross_a_link_beside_another_channel() {
        use crate::ChannelEvent;
        use crate::link::{Link, LinkConfig, Role};
        let (a, b) = tokio::io::duplex(64 * 1024);
        let phone = Link::new(a, Role::Phone, LinkConfig::default(), None);
        let mac = Link::new(b, Role::Mac, LinkConfig::default(), None);
        let messages: Vec<Vec<u8>> = (0..60usize)
            .map(|i| if i % 7 == 0 { page(i, 0..300 + i).into_bytes() } else { event(i).into_bytes() })
            .collect();
        let expected = messages.clone();
        tokio::spawn(async move {
            while let Some(incoming) = mac.accept().await {
                let chose = asked(&incoming.args);
                let messages = messages.clone();
                tokio::spawn(async move {
                    let (sender, mut receiver) = incoming.channel.split();
                    let mut encoder = StreamEncoder::new();
                    for message in messages {
                        let frame = if chose { encoder.envelope(&message).unwrap() } else { message };
                        if sender.send(frame.into()).await.is_err() {
                            return;
                        }
                    }
                    sender.close("eof", "").await;
                    while receiver.recv().await.is_some() {}
                });
            }
        });
        let mut other = phone.open("other", serde_json::json!({})).await.unwrap();
        let mut chat = phone
            .open("acpmux", serde_json::json!({"compression": "deflate", "compressions": NAME}))
            .await
            .unwrap();
        let reading_other = tokio::spawn(async move {
            let mut read = 0usize;
            while let Some(ChannelEvent::Data(bytes)) = other.recv().await {
                read += bytes.len();
            }
            read
        });
        let mut reader = StreamReader::new();
        let (mut got, mut wire) = (Vec::new(), 0usize);
        while let Some(ChannelEvent::Data(bytes)) = chat.recv().await {
            wire += bytes.len();
            reader.feed(&bytes, &mut got).unwrap();
        }
        assert_eq!(got, expected);
        let raw: usize = expected.iter().map(Vec::len).sum();
        assert!(wire * 5 < raw, "{wire} bytes on the link for {raw}");
        assert!(reading_other.await.unwrap() > 0);
    }
}
