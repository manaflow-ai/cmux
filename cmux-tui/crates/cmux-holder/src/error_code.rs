//! Error codes carried by [`crate::wire::Kind::Error`].

pub const UNKNOWN_KIND: u16 = 1;
pub const BAD_TOKEN: u16 = 2;
pub const NO_COMMON_VERSION: u16 = 3;
pub const UNKNOWN_CHAN: u16 = 4;
pub const BAD_PAYLOAD: u16 = 6;
pub const SPAWN_FAILED: u16 = 8;
pub const CHAN_IN_USE: u16 = 9;
/// Another daemon authenticated and took this link's place.
pub const SUPERSEDED: u16 = 10;
/// Out of descriptors on [`crate::wire::STREAM_FAULT`]: ends the link.
pub const NO_DESCRIPTORS: u16 = 11;
/// The system could not allocate a PTY (`ENXIO`, `ENOSPC`, `EMFILE`, `ENFILE`, or `EAGAIN` at table limit).
pub const PTY_EXHAUSTED: u16 = 12;
