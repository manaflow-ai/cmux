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
//! - `desktop`: the platform trait. Every input is window-scoped and
//!   background-first: no app is activated, the real pointer never moves, and
//!   a route that cannot prove its target refuses instead of guessing.
//! - `leases`: one agent session per window: another session's acting
//!   call on a window one drives is refused.
//! - [`menus`]: whether a background call may open an app's menu, item
//!   matching, and the deny list inside menus.
//! - `alerts`: system alerts on an unattended machine (opt-in): their
//!   classes and the one decision of which button may put each off.
//! - `frame`: redaction of denied windows, downscale, change detection and
//!   PNG encoding, the same on every platform.
//! - `platform`: the macOS, Windows and Linux (X11, Wayland, headless)
//!   desktops, behind the `desktop` feature.

#[cfg(feature = "engine")]
pub mod activity;
#[cfg(feature = "engine")]
pub mod alerts;
#[cfg(unix)]
pub mod client;
#[cfg(feature = "engine")]
pub mod cursor;
#[cfg(feature = "engine")]
pub mod cursor_draw;
#[cfg(feature = "engine")]
pub mod desktop;
#[cfg(feature = "engine")]
pub mod displays;
#[cfg(feature = "engine")]
pub mod engine;
#[cfg(not(feature = "engine"))]
#[path = "engine_lean.rs"]
pub mod engine;
#[cfg(feature = "engine")]
pub mod frame;
#[cfg(feature = "engine")]
pub mod keys;
#[cfg(feature = "engine")]
pub mod leases;
pub(crate) mod limits;
pub mod locked;
pub mod menus;
#[cfg(feature = "engine")]
pub mod observe;
#[cfg(feature = "engine")]
pub mod outcome;
pub mod policy;
#[cfg(feature = "engine")]
pub mod preview;
#[cfg(feature = "engine")]
pub mod preview_poll;
#[cfg(feature = "engine")]
pub mod record;
#[cfg(feature = "engine")]
pub mod reread;
#[cfg(feature = "engine")]
pub mod session;
pub mod stop;
#[cfg(feature = "engine")]
pub mod takeover;
pub mod tools;
pub mod wire;

#[cfg(all(test, feature = "engine"))]
#[path = "multi_agent_tests.rs"]
mod multi_agent_tests;

// The pure Windows backend has no Win32 dependencies. Reuse its exact unit
// tests on non-Windows hosts without compiling the native backend.
#[cfg(all(test, feature = "engine", not(windows)))]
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

#[cfg(feature = "engine")]
pub use desktop::{Desktop, DesktopError};
#[cfg(feature = "engine")]
pub use engine::Engine;
pub use engine::{CallContext, Origin, ToolOutput};
pub use policy::{Mode, PolicyConfig};

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn engine_desktop_server_gate_codec_and_libc_deps() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in ["base64", "jpeg-encoder", "png", "libc"] {
            let needle = format!("\"dep:{dep}\"");
            assert!(manifest.contains(&needle), "Cargo.toml must gate {dep} via {needle}");
            let line = deps
                .lines()
                .find(|l| l.trim().starts_with(&format!("{dep} =")))
                .unwrap_or_else(|| panic!("Cargo.toml missing {dep}"));
            assert!(
                line.contains("optional = true"),
                "Cargo.toml {dep} must be optional = true so lean callers skip it: {line}"
            );
        }
    }
}
