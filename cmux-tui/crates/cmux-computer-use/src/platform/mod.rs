//! The real desktops. [`open`] picks the one for this machine at run time
//! (on Linux: X11, a Wayland compositor through the portals or the wlroots
//! protocols, or a headless X server), so one build runs on every
//! distribution and display server.

use std::sync::Arc;

use crate::cursor::CursorSink;
use crate::desktop::Desktop;
use crate::engine::PersonActivity;

#[cfg(target_os = "linux")]
pub mod linux;
#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(windows)]
pub mod windows;

/// The desktop for this machine, or why there is none.
pub fn open() -> Result<Arc<dyn Desktop>, String> {
    #[cfg(target_os = "macos")]
    {
        Ok(Arc::new(macos::MacDesktop::new(None)))
    }
    #[cfg(windows)]
    {
        windows::WindowsDesktop::new().map(|d| Arc::new(d) as Arc<dyn Desktop>)
    }
    #[cfg(target_os = "linux")]
    {
        linux::open()
    }
    #[cfg(not(any(target_os = "macos", windows, target_os = "linux")))]
    {
        Err("cmux Computer Use supports macOS, Windows and Linux".into())
    }
}

/// The person's own mouse and keyboard use, for pause-on-takeover. On macOS
/// this is the Rust worker's (the Screen Sharing helper's); cmux Remote's
/// Swift worker supplies its own event tap through the C ABI instead.
pub fn person_activity() -> Arc<dyn PersonActivity> {
    #[cfg(windows)]
    {
        windows::person_activity()
    }
    #[cfg(target_os = "linux")]
    {
        linux::person_activity()
    }
    #[cfg(target_os = "macos")]
    {
        macos::person_activity()
    }
    #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
    {
        Arc::new(crate::engine::NoTakeover)
    }
}

/// The on-screen agent cursor (cmux blue). On macOS it is drawn while the
/// worker runs under [`macos::run_with_app`] (the Screen Sharing helper's);
/// cmux Remote's Swift worker draws its own.
pub fn cursor_overlay() -> Arc<dyn CursorSink> {
    #[cfg(windows)]
    {
        windows::cursor_overlay()
    }
    #[cfg(target_os = "linux")]
    {
        linux::cursor_overlay()
    }
    #[cfg(target_os = "macos")]
    {
        macos::cursor_overlay()
    }
    #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
    {
        Arc::new(crate::cursor::NoCursor)
    }
}

/// iPhone Use's iPhone Mirroring over `desktop` (its capture): a Mac's; None elsewhere.
pub fn iphone_mirroring(
    desktop: &Arc<dyn Desktop>,
) -> Option<Arc<dyn crate::iphone_mirroring::Backend>> {
    #[cfg(target_os = "macos")]
    {
        let mirroring: Arc<dyn crate::iphone_mirroring::Backend> =
            Arc::new(macos::MacMirroring::new(Arc::clone(desktop)));
        Some(mirroring)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = desktop;
        None
    }
}

/// iPhone Use's Bluetooth keyboard and pointer (a Mac's classic HID device); None elsewhere.
pub fn iphone_bluetooth() -> Option<Arc<dyn crate::iphone_bluetooth::Backend>> {
    #[cfg(target_os = "macos")]
    {
        Some(Arc::new(macos::iphone_bluetooth::MacBluetooth::new()))
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// iPhone Use's live screen of a wired iPhone (AVFoundation's screen capture devices); None
/// elsewhere.
pub fn iphone_capture() -> Option<Arc<dyn crate::iphone_capture::Backend>> {
    #[cfg(target_os = "macos")]
    {
        Some(Arc::new(macos::iphone_capture::MacCapture::new()))
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}
