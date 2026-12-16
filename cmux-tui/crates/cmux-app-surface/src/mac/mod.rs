//! macOS transport: mach messages through a bootstrap service, IOSurfaces passed as ports.

pub mod client;
pub mod host;
pub mod port;
pub mod surface;
pub mod sys;

pub use client::{BeginError, Client, Target};
pub use host::{Host, HostEvent};
pub use surface::Surface;
pub use sys::now_ns;

#[cfg(test)]
#[path = "handoff_tests.rs"]
mod handoff_tests;
