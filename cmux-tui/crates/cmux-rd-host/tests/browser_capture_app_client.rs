//! The cmux app's own capture client against the real worker: compiles the CEF shim's
//! `capture_client.mm` (Packages/macOS/CmuxNext/CEFShim/src, the code the app runs) with a driver
//! that plays the app (tests/app_client/driver.mm), and runs it against this crate's
//! `cmux-rd __browser-capture`. tests/browser_capture.rs checks the worker's side of the protocol
//! with a Rust client; this checks the app's real client speaks it: hello and the frame port,
//! consent tokens the worker accepts, refusals, frames as IOSurfaces, stop, pages' location
//! sessions (the app's `location_sessions.mm`: one per site, for as long as a tab shows it) and
//! their positions, a page's camera frames and its microphone's quanta on the audio port (at
//! 44.1 kHz stereo), cameras and microphones allowed per site (the app's `site_allowances.mm`),
//! and the worker's exit when the app's channel closes.
//!
//! Run: `cargo test --features bench,browser-capture --test browser_capture_app_client` (macOS).

#![cfg(all(target_os = "macos", feature = "browser-capture", feature = "bench"))]

use std::path::PathBuf;
use std::process::Command;

fn repo() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

#[test]
fn the_apps_capture_client_drives_the_worker() {
    let shim = repo().join("Packages/macOS/CmuxNext/CEFShim/src");
    let driver = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/app_client/driver.mm");
    let out =
        std::env::temp_dir().join(format!("browser-capture-app-client-{}", std::process::id()));
    std::fs::create_dir_all(&out).unwrap();
    let binary = out.join("driver");
    let compiled = Command::new("xcrun")
        .args(["clang++", "-std=c++20", "-Wall", "-Werror", "-O1", "-I"])
        .arg(&shim)
        .arg(&driver)
        .arg(shim.join("capture_client.mm"))
        .arg(shim.join("location_sessions.mm"))
        .arg(shim.join("site_allowances.mm"))
        .args(["-framework", "IOSurface", "-framework", "CoreFoundation", "-o"])
        .arg(&binary)
        .output()
        .expect("xcrun clang++ runs");
    assert!(
        compiled.status.success(),
        "the app's capture client compiles:\n{}",
        String::from_utf8_lossy(&compiled.stderr)
    );
    let run =
        Command::new(&binary).arg(env!("CARGO_BIN_EXE_cmux-rd")).output().expect("the driver runs");
    let stdout = String::from_utf8_lossy(&run.stdout);
    let _ = std::fs::remove_dir_all(&out);
    assert!(
        run.status.success() && stdout.lines().any(|line| line == "PASS"),
        "the app's capture client and the worker:\n{stdout}\n{}",
        String::from_utf8_lossy(&run.stderr)
    );
}
