//! The backdrop catalog: the art set and its records (Swift `BackdropArt`, `BackdropArtEntry`,
//! `BackdropArt+Library`, `+Accent`), Shuffle's daily and timed picks (`BackdropArt+Daily`,
//! `BackdropRotation`), picture ids (`BackdropSelection`, `BackdropPin`), the picker's order
//! (`BackdropCatalog`, `BackdropCatalogStore`'s watch list), art downloads, your own pictures and
//! their import checks (`BackdropArtDownloads`, `BackdropUserImages`, `+Import`), macOS's own
//! wallpapers and aerials (`AppleWallpaper`, `AppleWallpapers`, `+ScreenSaver`) and the window's
//! and panes' backdrop plans (`WindowBackdrop`, `PaneBackdropPlan`, `PaneBackdropState`,
//! `TerminalBackgroundImage`). The app lists folders and reads files; these rules decide.
//!
//! Ops: `wallpaper.NAME`, the names [`call`] takes after `wallpaper`'s own.

use crate::ops::{OpError, OpResult};
use serde_json::Value;

pub mod apple;
pub mod art;
pub mod daily;
pub mod downloads;
pub mod selection;
pub mod user_images;
pub mod window;

/// Runs a catalog `wallpaper.NAME`: each part answers its own names.
pub fn call(name: &str, request: &Value) -> OpResult {
    let parts: [fn(&str, &Value) -> OpResult; 7] = [
        art::call,
        daily::call,
        selection::call,
        downloads::call,
        user_images::call,
        apple::call,
        window::call,
    ];
    for part in parts {
        match part(name, request) {
            Err(OpError::Unknown) => continue,
            answer => return answer,
        }
    }
    Err(OpError::Unknown)
}
