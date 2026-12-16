//! The screen stream's protocol and policy around the WebRTC link (ScreenStream.swift,
//! ScreenSession.swift): the data channel's messages, the quality's names, image paste, the
//! source state and the reconnect bounds. Both apps reach it through [`crate::json`]'s
//! `screen_stream_*` ops ([`ops::call`]); the viewer's demand, the cursor shapes and the
//! quality's encoding are this crate's [`crate::demand`], [`crate::cursor_shape`] and
//! [`crate::quality`], shared with the other `screen_*` ops.
//!
//! - [`wire`]: `ScreenInput` and `ScreenHostMessage`, decoded as Swift's `Codable` does.
//! - [`quality`]: preset names and titles, the pointer's fraction of a display and its pixel.
//! - [`paste`]: image paste chunks, and the host's assembler.
//! - [`source`]: the source state reports (live, locked, asleep).
//! - [`session`]: the reconnect bounds and the RFB encoding names.
//! - [`ops`]: the stateless rules as JSON ops.

pub mod ops;
pub mod paste;
pub mod quality;
pub mod session;
pub mod source;
pub mod wire;
