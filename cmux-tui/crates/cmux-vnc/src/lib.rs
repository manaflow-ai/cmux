//! An RFB (VNC) client for cmux: shows and drives a remote screen.
//!
//! It targets the servers a cmux Cloud VM or a person's machine runs:
//! macOS Screen Sharing (RFB 3.889, Apple DH or VNC password), Windows
//! (TightVNC, UltraVNC, RealVNC with VNC password) and Linux (TigerVNC
//! `Xvnc`, x11vnc; none, VNC password or VeNCrypt without TLS).
//!
//! - [`Session::start`] runs the handshake over a [`Transport`] (TCP or a
//!   proxy command), asks for RGBX pixels and the encodings in
//!   [`decode::encoding::advertised`], and requests the first frame.
//! - [`Session::next_event`] (one reader thread) decodes server messages
//!   into the RGBA [`Framebuffer`] and reports the damage.
//! - [`Input`] (any thread) sends keys ([`keysym`]), pointer, clipboard,
//!   SetDesktopSize resizes and closes the session.
//! - [`Backoff`] says when to reconnect.
//! - [`demo`]: the loopback demo server's side of the protocol.
//!
//! Every server-supplied size and length is bounded; a hostile server ends
//! the session with [`VncError::Protocol`], never a panic or an unbounded
//! allocation.

pub mod auth;
#[cfg(feature = "client")]
pub mod decode;
pub mod demo;
pub mod endpoint;
mod error;
#[cfg(feature = "client")]
pub mod framebuffer;
#[cfg(feature = "client")]
pub mod handshake;
pub mod json;
pub mod keysym;
#[cfg(feature = "client")]
pub mod message;
#[cfg(feature = "client")]
mod paste;
pub mod pixel;
mod pixel_simd;
pub mod reconnect;
pub mod rules;
#[cfg(feature = "client")]
mod session;
#[cfg(feature = "client")]
pub mod transport;
#[cfg(feature = "client")]
mod wire;

pub use auth::Credentials;
#[cfg(feature = "client")]
pub use decode::Cursor;
pub use endpoint::Endpoint;
pub use error::{Result, VncError};
#[cfg(feature = "client")]
pub use framebuffer::{Framebuffer, Rect};
pub use reconnect::Backoff;
#[cfg(feature = "client")]
pub use session::{Event, Input, Session, SessionOptions, Update};
#[cfg(feature = "client")]
pub use transport::{Closer, ProxyStderr, Transport};
