//! Error codes of the holder's [`crate::wire::Kind::Error`] frames, also
//! `holder::error_code`: the holder answers them, a daemon's link reads them.

pub const UNKNOWN_KIND: u16 = 1;
pub const BAD_TOKEN: u16 = 2;
pub const NO_COMMON_VERSION: u16 = 3;
pub const UNKNOWN_CHAN: u16 = 4;
pub const BAD_PAYLOAD: u16 = 6;
pub const SPAWN_FAILED: u16 = 8;
pub const CHAN_IN_USE: u16 = 9;
/// Another daemon authenticated and took this link's place.
pub const SUPERSEDED: u16 = 10;
/// Out of descriptors on [`crate::wire::STREAM_FAULT`]: ends the link. Passing descriptors
/// costs none (the holder's `Terminal::descriptors`).
pub const NO_DESCRIPTORS: u16 = 11;
/// A SPAWN found no free PTY on the machine ([`crate::pty::is_no_free_pty`],
/// [`crate::pty::spawn_error`]). A daemon that does not know it reads it as [`SPAWN_FAILED`].
pub const PTY_EXHAUSTED: u16 = 12;
