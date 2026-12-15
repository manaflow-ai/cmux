//! App pane surface handoff (app pane option 3: render into memory cmux hands the app).
//!
//! For apps that cooperate (our Doom build, a small SDK, later our own artifacts), cmux makes
//! the GPU surfaces, the app draws into them directly, and cmux shows them in an app pane with
//! no copy and no capture. The protocol is four messages ([`proto`]): surface handoff, resize
//! (a new surface generation), frame ready, and input back.
//!
//! - The app links this crate's C ABI (`include/cmux_app_surface.h`, `cmux_app_surface_*`).
//! - cmux (the pane) uses [`mac::Host`] from Rust, or `cmux_app_surface_host_*` from Swift/ObjC.

pub mod proto;

#[cfg(target_os = "macos")]
pub mod mac;

#[cfg(target_os = "macos")]
pub mod ffi;
