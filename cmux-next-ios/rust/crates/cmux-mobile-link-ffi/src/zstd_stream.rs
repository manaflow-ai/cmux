//! The phone's reader of `zstd-stream-v1` (cmux-mobile-link `zstd_stream.rs`): one decoder per
//! `acpmux` channel, fed every 0x01 envelope's zstd bytes in the order they arrive.
//! `AcpmuxConnection.swift` joins an envelope's frames and calls [`ZstdStreamDecoder::decode`].

use std::sync::{Mutex, PoisonError};

use cmux_mobile_link::zstd_stream::{MAX_TEXT, StreamDecoder};

use crate::CmuxMobileError;

/// One channel's decoder. It keeps the stream's context across messages, so a failure loses
/// it: every later call fails too and the channel must reopen.
#[derive(uniffi::Object)]
pub struct ZstdStreamDecoder {
    inner: Mutex<StreamDecoder>,
}

#[uniffi::export]
impl ZstdStreamDecoder {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self { inner: Mutex::new(StreamDecoder::new()) }
    }

    /// The text of one envelope: `body` is its zstd bytes (after the 9-byte header) and
    /// `text_len` the header's text length. Refused unless it decodes to exactly `text_len`
    /// bytes, at most 64 MiB (the joiner's `maxMessage`), within a 1 MiB window.
    pub fn decode(&self, body: Vec<u8>, text_len: u32) -> Result<Vec<u8>, CmuxMobileError> {
        let text_len = text_len as usize;
        if text_len > MAX_TEXT {
            return Err(CmuxMobileError::InvalidArgument {
                message: format!("zstd stream: {text_len} bytes"),
            });
        }
        let mut inner = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        inner
            .decode(&body, text_len)
            .map_err(|error| CmuxMobileError::InvalidArgument { message: error.to_string() })
    }
}

impl Default for ZstdStreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
#[path = "zstd_stream_tests.rs"]
mod tests;
