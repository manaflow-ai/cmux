//! `zstd-stream-v1` on the phone link: every acpmux message through one zstd stream kept for
//! the channel's life (cmux-mobile-link `zstd_stream.rs` has the envelope and the codec).
//!
//! Chat messages are almost all under `link_deflate`'s 16 KiB floor, so today they cross as
//! JSON text, 94–98 % of raw. One stream per channel keeps the last 1 MiB as context, and a
//! chat event mostly repeats what came before it (keys, session ids, paths): about 15 % of raw
//! on real acpmux session events, at about 3 µs a message.
//!
//! A phone that reads it opens `acpmux` with `args.compressions` listing `zstd-stream-v1`
//! (`"zstd-stream-v1,deflate"`; a JSON array of names reads the same) and still sends
//! `args.compression = "deflate"` for a host before this one, which reads only that.
//! A phone that sends no `compressions` gets deflate or text as before.
//!
//! The encoder lives on one dedicated blocking thread: messages are encoded in exactly the
//! order they are sent (each waits for its own envelope before the next is queued), and a
//! megabyte session list never blocks the runtime's workers.

use bytes::Bytes;
use cmux_mobile_link::zstd_stream::{self, StreamEncoder};
use serde_json::Value;
use tokio::sync::{mpsc, oneshot};

/// Whether the channel's `args.compressions` ask for the zstd stream: a JSON array of names,
/// or the same names comma-separated (the phone's link args are string to string).
pub fn asked(args: &Value) -> bool {
    match args.get("compressions") {
        Some(Value::Array(names)) => names.iter().any(|name| name.as_str() == Some(zstd_stream::NAME)),
        Some(Value::String(names)) => names.split(',').any(|name| name.trim() == zstd_stream::NAME),
        _ => false,
    }
}

type Job = (String, oneshot::Sender<Option<Bytes>>);

/// One channel's stream: a thread owning the encoder, fed one message at a time.
pub struct LinkZstd {
    jobs: mpsc::Sender<Job>,
}

impl LinkZstd {
    pub fn new() -> Self {
        let (jobs, mut queue) = mpsc::channel::<Job>(1);
        std::thread::Builder::new()
            .name("link-zstd".into())
            .spawn(move || {
                let mut encoder = StreamEncoder::new();
                while let Some((text, reply)) = queue.blocking_recv() {
                    let made = encoder.envelope(text.as_bytes()).ok().map(Bytes::from);
                    let lost = made.is_none();
                    let _ = reply.send(made);
                    if lost {
                        return;
                    }
                }
            })
            .ok();
        Self { jobs }
    }

    /// `text` as its envelope, the stream's next message. None when the stream is lost (the
    /// encoder failed or its thread is gone): the channel must end, since the phone's
    /// decoder cannot skip a message.
    pub async fn frame(&self, text: String) -> Option<Bytes> {
        let (reply, made) = oneshot::channel();
        self.jobs.send((text, reply)).await.ok()?;
        made.await.ok().flatten()
    }
}

impl Default for LinkZstd {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
#[path = "link_zstd_tests.rs"]
mod tests;
