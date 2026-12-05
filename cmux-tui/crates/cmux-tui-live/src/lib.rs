//! The cmux-tui daemon as a dylib, for `cmux live start --rust` on macOS
//! (scripts/cmux-next/rust-live.py, `CMUX_RUST_LIVE_THIN`).
//!
//! macOS scans a new executable on its first exec, at about 5 ms per MB:
//! 2.6-2.9 s for the 527 MB debug cmux-tui, paid on every live swap
//! (dev-loop-ceiling daemon_restart, DLC-FIRST-EXEC). The scan can't overlap
//! the build, because cargo writes the binary only when the link finishes. So
//! the live build ships the program here, and the launcher (crates/cmux-tui-live-launcher)
//! that loads it stays the same small file from build to build.
//! macOS only: elsewhere this crate is empty.
#![cfg(target_os = "macos")]

// The daemon's `identify` reply, the file rust-live's edit lands in, compiled
// here as the cmux-tui binary compiles it (cmux-tui-core
// server/identify_reply.rs).
#[path = "../../cmux-tui/src/bin/cmux-tui/identify.rs"]
mod identify;

/// What the cmux-tui binary's `main` does (src/bin/cmux-tui.rs), called by
/// the launcher. Returns the exit code; a panic out of the program returns
/// 101, the code a panicking Rust `main` exits with.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_tui_live_main() -> i32 {
    cmux_tui::build_identity::install(build_identity(), cmux_build_identity::BUILD_TIME);
    cmux_tui_core::server::install_identify(identify::identify);
    match std::panic::catch_unwind(cmux_tui::main) {
        Ok(code) => (0..=u8::MAX)
            .find(|value| std::process::ExitCode::from(*value) == code)
            .map_or(1, i32::from),
        Err(_) => 101,
    }
}

/// rust-live's per-build identity, as the cmux-tui binary reads it
/// (cmux-build-identity build.rs, `CMUX_TUI_BUILD_IDENTITY_LIVE_HEAD`).
fn build_identity() -> &'static str {
    match option_env!("CMUX_TUI_BUILD_IDENTITY_LIVE") {
        Some(live) if !live.is_empty() => live,
        _ => cmux_build_identity::BUILD_IDENTITY,
    }
}
