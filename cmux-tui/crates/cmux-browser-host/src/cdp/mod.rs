//! Chromium over CDP behind the driver protocol.
//!
//! [`CdpDriver`] maps driver protocol methods to CDP. It runs on any
//! [`CdpConnection`]: [`pipe::HeadlessChromium`] for headless Chromium, and
//! (step c) the provider relay for in-app CEF tabs.

mod browser_pages;
mod capture;
mod choosers;
pub mod clipboard;
mod closed_roots;
mod connection;
mod cookies;
pub(crate) mod cors;
mod dispatch;
mod downloads;
mod drag;
mod driver;
mod evaluate;
mod fetch;
mod fetch_runs;
mod incognito_backups;
mod input;
pub mod keys;
mod navigation;
mod network;
mod overrides;
mod pdf;
#[cfg(unix)]
pub mod pipe;
mod requests;
mod state;

pub use connection::{CdpConnection, CdpEvent, CdpEventHandler, CdpWire, protocol_error};
pub use driver::CdpDriver;
pub use state::{AGENT_WORLD, HOST_WORLD, TabOverrides};
