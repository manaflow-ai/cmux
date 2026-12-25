//! How the `acpmux` channel's messages to the phone are framed: the phone's ask, this host's
//! answer.
//!
//! - `args.compressions` listing `zstd-stream-v2` (cmux-mobile-link `stream_zstd.rs`): every
//!   message, any size, through the channel's one zstd stream (16 MiB window), as a 0x01
//!   envelope. The first byte the phone reads is the answer: 0x01 says this host chose it.
//! - else `args.compression = "deflate"` (`link_deflate.rs`): a 0x00 envelope per message of
//!   1 KiB or more, text below, as before this host.
//! - else text.
//!
//! A phone asks both (`compressions` and `compression`), so a host before this one, which
//! reads only `compression`, still sends it deflate.

use bytes::Bytes;
use cmux_mobile_link::stream_zstd::{self, StreamEncoder};
use serde_json::Value;

/// Past this, a message is compressed on a blocking thread (megabytes take milliseconds).
const BLOCKING_BYTES: usize = 256 << 10;

/// One channel's framing.
pub enum AcpmuxFraming {
    /// `link_deflate`: envelopes for long messages when `true`, text otherwise.
    Deflate(bool),
    /// The channel's zstd stream. `None` while a large message is being compressed on a
    /// blocking thread, and for good once the encoder failed.
    Stream(Option<StreamEncoder>),
}

impl AcpmuxFraming {
    /// The framing a channel opened with `args` asked for.
    pub fn asked(args: &Value) -> Self {
        if stream_zstd::asked(args) {
            Self::Stream(Some(StreamEncoder::new()))
        } else {
            Self::Deflate(crate::link_deflate::asked(args))
        }
    }

    pub fn is_stream(&self) -> bool {
        matches!(self, Self::Stream(_))
    }

    /// `message`, which went unframed before the stream (this host's own replies, a binary
    /// passthrough): as it is, unless the channel is the stream, which carries everything.
    pub async fn raw(&mut self, message: Bytes) -> Option<Bytes> {
        if let Self::Deflate(_) = self {
            return Some(message);
        }
        self.frame(message).await
    }

    /// `message` as the link message to send. `None`: the stream is lost (the encoder failed),
    /// the phone could not read anything after it, so the channel must end.
    pub async fn frame(&mut self, message: Bytes) -> Option<Bytes> {
        let slot = match self {
            Self::Deflate(on) => {
                // `link_deflate` frames text; anything else (a binary passthrough) goes as it is.
                return Some(match std::str::from_utf8(&message) {
                    Ok(text) if *on => crate::link_deflate::frame(true, text).await,
                    _ => message,
                });
            }
            Self::Stream(slot) => slot,
        };
        let mut encoder = slot.take()?;
        if message.len() < BLOCKING_BYTES {
            let made = encoder.envelope(&message).ok().map(Bytes::from);
            if made.is_some() {
                *slot = Some(encoder);
            }
            return made;
        }
        // The encoder goes with the message and comes back: the next message waits for it, so
        // the stream keeps the order the messages were sent in.
        let done = tokio::task::spawn_blocking(move || {
            let made = encoder.envelope(&message).ok().map(Bytes::from);
            (encoder, made)
        })
        .await
        .ok();
        let (encoder, made) = done?;
        if made.is_some() {
            *slot = Some(encoder);
        }
        made
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cmux_mobile_link::stream_zstd::{MARKER, StreamReader};

    /// A page of a chat's events, as `_acpmux/sessions` answers one.
    fn page(id: usize, events: std::ops::Range<usize>) -> String {
        let events: Vec<Value> = events
            .map(|i| {
                // An id per event that does not compress, as tool call ids and hashes do not.
                let mut state = i as u64 + 0x9E37_79B9;
                let token: String = (0..4)
                    .map(|_| {
                        state ^= state << 13;
                        state ^= state >> 7;
                        state ^= state << 17;
                        format!("{state:016x}")
                    })
                    .collect();
                serde_json::json!({"seq": i, "token": token, "kind": "tool_call_update", "msg": {"status": "completed",
                    "content": [{"type": "text", "text": (0..30).map(|line| format!("{line:>4}\tlet step_{} = read(\"src/link.rs\");\n", (line * 7 + i) % 53)).collect::<String>()}]}})
            })
            .collect();
        serde_json::json!({"jsonrpc": "2.0", "id": id, "result": {"events": events}}).to_string()
    }

    #[tokio::test]
    async fn a_phone_that_asks_gets_every_message_in_the_stream() {
        let args = serde_json::json!({"compression": "deflate", "compressions": "zstd-stream-v2,deflate"});
        let mut framing = AcpmuxFraming::asked(&args);
        assert!(framing.is_stream());
        // Small and large (the blocking thread), text and a binary passthrough, in order.
        let messages: Vec<Bytes> = vec![
            Bytes::from_static(br#"{"jsonrpc":"2.0","id":1,"result":{}}"#),
            Bytes::from(page(2, 0..2000)),
            Bytes::from_static(&[0xFF, 0x00, 0x7F]),
            Bytes::from(page(3, 0..2000)),
        ];
        let raw = [false, false, true, false];
        let mut reader = StreamReader::new();
        let mut got = Vec::new();
        let mut wire = Vec::new();
        for (message, raw) in messages.iter().zip(raw) {
            let framed =
                if raw { framing.raw(message.clone()).await } else { framing.frame(message.clone()).await };
            let framed = framed.expect("framed");
            assert_eq!(framed[0], MARKER);
            wire.push(framed.len());
            reader.feed(&framed, &mut got).unwrap();
        }
        assert_eq!(got, messages.iter().map(|m| m.to_vec()).collect::<Vec<_>>());
        // The second page repeats the first (another id), and the stream remembers it: the repeat
        // costs a fraction of what the first cost.
        assert!(wire[3] * 4 < wire[1], "{wire:?}");
    }

    /// The phone before the stream (only `compression`), and one that asks nothing, get what
    /// they got before this host.
    #[tokio::test]
    async fn older_phones_get_deflate_or_text_as_before() {
        let large = page(1, 0..200);
        let small = r#"{"jsonrpc":"2.0","id":1,"result":{}}"#;
        let mut deflate = AcpmuxFraming::asked(&serde_json::json!({"compression": "deflate"}));
        assert!(!deflate.is_stream());
        let framed = deflate.frame(Bytes::from(large.clone())).await.unwrap();
        assert_eq!(framed, crate::link_deflate::frame(true, &large).await);
        assert_eq!(framed[0], crate::link_deflate::MARKER);
        assert_eq!(&deflate.frame(Bytes::from_static(small.as_bytes())).await.unwrap()[..], small.as_bytes());
        // This host's own replies went unframed, and still do.
        assert_eq!(&deflate.raw(Bytes::from(large.clone())).await.unwrap()[..], large.as_bytes());
        // The 1 MiB stream of 2026-11-24 is not this one: such a phone gets deflate.
        let v1 = serde_json::json!({"compression": "deflate", "compressions": "zstd-stream-v1,deflate"});
        assert!(!AcpmuxFraming::asked(&v1).is_stream());
        let mut text = AcpmuxFraming::asked(&serde_json::json!({}));
        assert_eq!(&text.frame(Bytes::from(large.clone())).await.unwrap()[..], large.as_bytes());
    }
}
