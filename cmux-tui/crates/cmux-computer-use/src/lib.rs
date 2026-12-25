//! cmux Computer Use: the engine agents reach through the cmux Remote
//! Computer Use worker, and the desktops it drives on macOS, Windows and
//! Linux (docs/computer-use/README.md).
//!
//! The split:
//!
//! - [`tools`]: the one tool catalog. acpmux serves it to agents even while
//!   the worker restarts, so `tools/list` never depends on the worker.
//! - [`policy`]: modes, the deny list and saved approvals. One decision
//!   function for every route (local agent, CLI, remote machine).
//! - [`engine`]: runs a call: policy, the person's takeover, the cursor, the
//!   desktop, then the frame pipeline. Calls carry a `call_id`, so a call the
//!   bridge retries after a reconnect never runs twice.
//! - [`desktop`]: the platform trait. Every input is window-scoped and
//!   background-first: no app is activated, the real pointer never moves, and
//!   a route that cannot prove its target refuses instead of guessing.
//! - [`leases`]: one agent session per window: another session's acting
//!   call on a window one drives is refused.
//! - [`menus`]: whether a background call may open an app's menu, item
//!   matching, and the deny list inside menus.
//! - [`alerts`]: system alerts on an unattended machine (opt-in): their
//!   classes and the one decision of which button may put each off.
//! - [`frame`]: redaction of denied windows, downscale, change detection and
//!   PNG encoding, the same on every platform.
//! - [`gesture`]: typing and dragging as single events, the person's Stop
//!   between any two, no button left down.
//! - [`platform`]: the macOS, Windows and Linux (X11, Wayland, headless)
//!   desktops, behind the `desktop` feature.

pub mod activity;
pub mod alerts;
#[cfg(unix)]
pub mod client;
pub mod cursor;
pub mod cursor_draw;
pub mod desktop;
pub mod displays;
pub mod engine;
pub mod frame;
pub mod gesture;
pub mod keys;
pub mod leases;
pub mod locked;
pub mod menus;
pub mod observe;
pub mod outcome;
pub mod policy;
pub mod preview;
pub mod preview_poll;
pub mod record;
pub mod reread;
pub mod session;
pub mod stop;
pub mod takeover;
pub mod tools;
pub mod wire;

#[cfg(test)]
#[path = "caret_gate_tests.rs"]
mod caret_gate_tests;
#[cfg(test)]
#[path = "multi_agent_tests.rs"]
mod multi_agent_tests;

// The pure Windows backend has no Win32 dependencies. Reuse its exact unit
// tests on non-Windows hosts without compiling the native backend.
#[cfg(all(test, not(windows)))]
#[path = "platform/windows/pure.rs"]
#[allow(dead_code)]
mod windows_pure;

#[cfg(feature = "desktop")]
pub mod platform;
#[cfg(feature = "server")]
pub mod replaced;
#[cfg(feature = "server")]
pub mod server;
#[cfg(feature = "server")]
pub mod worker;

pub use desktop::{Desktop, DesktopError};
pub use engine::{CallContext, Engine, Origin, ToolOutput};
pub use policy::{Mode, PolicyConfig};
