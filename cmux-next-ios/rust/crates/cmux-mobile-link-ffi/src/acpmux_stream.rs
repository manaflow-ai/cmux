//! The phone's reading of a channel's compressed stream, below Swift (cmux-mobile-link
//! `stream_deflate.rs` for a terminal's `daemon` channel, `stream_zstd.rs` for `acpmux`): Swift
//! gets the Mac's lines and messages whichever way the Mac sent them.

use std::sync::{Mutex, PoisonError};

use cmux_mobile_link::{stream_deflate, stream_zstd};

use crate::CmuxMobileError;

/// How a channel's data frames are read: as they came, one deflate stream of lines, or the
/// acpmux zstd stream of whole messages.
pub(crate) enum StreamRead {
    Plain,
    Deflate(stream_deflate::StreamDecoder),
    /// The reader: it keeps the frames and decodes one message per call, as `recv` takes them.
    Zstd(stream_zstd::StreamReader),
}

impl StreamRead {
    /// The reading a channel opened with `args` asked for.
    pub(crate) fn asked(args: &serde_json::Value) -> Self {
        if stream_deflate::asked(args) {
            Self::Deflate(stream_deflate::StreamDecoder::new())
        } else if stream_zstd::asked(args) {
            Self::Zstd(stream_zstd::StreamReader::new())
        } else {
            Self::Plain
        }
    }

    /// A message whose frames came before: the rest of a frame that completed several, decoded
    /// one at a time (a frame of envelopes never expands all at once).
    pub(crate) fn ready(&mut self) -> Result<Option<Vec<u8>>, String> {
        match self {
            Self::Zstd(reader) => reader.next_message().map_err(|error| error.to_string()),
            _ => Ok(None),
        }
    }

    /// One data frame in; what it completes out (None: nothing yet). An error ends the channel:
    /// nothing after a bad frame can be read.
    pub(crate) fn feed(&mut self, frame: &[u8]) -> Result<Option<Vec<u8>>, String> {
        match self {
            Self::Plain => Ok(Some(frame.to_vec())),
            Self::Deflate(decoder) => {
                let mut out = Vec::new();
                decoder.feed(frame, &mut out).map_err(|error| error.to_string())?;
                Ok((!out.is_empty()).then_some(out))
            }
            Self::Zstd(reader) => {
                reader.push(frame).map_err(|error| error.to_string())?;
                reader.next_message().map_err(|error| error.to_string())
            }
        }
    }
}

/// The phone's reader of an `acpmux` channel opened with `compressions` listing
/// `zstd-stream-v2`, as the channel's `recv` uses it: the link's data frames in, the Mac's
/// messages out, each whole (from a Mac that chose the stream) or each frame as it came (from
/// one that did not). Swift's transport tests feed it frames [`ZstdStreamEncoder`] made.
#[derive(uniffi::Object)]
pub struct ZstdStreamReader {
    inner: Mutex<stream_zstd::StreamReader>,
}

#[uniffi::export]
impl ZstdStreamReader {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self { inner: Mutex::new(stream_zstd::StreamReader::new()) }
    }

    /// The messages `frame` completes, in order. An error loses the stream: every later call
    /// fails too, and the channel must reopen.
    pub fn feed(&self, frame: Vec<u8>) -> Result<Vec<Vec<u8>>, CmuxMobileError> {
        let mut out = Vec::new();
        self.inner
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .feed(&frame, &mut out)
            .map_err(|error| CmuxMobileError::InvalidArgument { message: error.to_string() })?;
        Ok(out)
    }
}

impl Default for ZstdStreamReader {
    fn default() -> Self {
        Self::new()
    }
}

/// The Mac host's encoder of the acpmux zstd stream (cmux-mobile-link `StreamEncoder`, which
/// cmux-mobile-host's `acpmux_framing.rs` runs per channel), so the phone's Swift tests read
/// the bytes a Mac sends, not a copy of the format.
#[derive(uniffi::Object)]
pub struct ZstdStreamEncoder {
    inner: Mutex<stream_zstd::StreamEncoder>,
}

#[uniffi::export]
impl ZstdStreamEncoder {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self { inner: Mutex::new(stream_zstd::StreamEncoder::new()) }
    }

    /// `text` as the stream's next envelope, as the Mac sends it.
    pub fn envelope(&self, text: Vec<u8>) -> Result<Vec<u8>, CmuxMobileError> {
        self.inner
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .envelope(&text)
            .map_err(|error| CmuxMobileError::InvalidArgument { message: error.to_string() })
    }
}

impl Default for ZstdStreamEncoder {
    fn default() -> Self {
        Self::new()
    }
}
