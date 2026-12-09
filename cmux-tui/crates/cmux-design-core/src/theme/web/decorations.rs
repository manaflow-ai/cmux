//! The theme's personality slots (ThemeDecorations.swift): `data-cmux-decoration-<slot>` on a
//! page's `<html>`, filled from the Debug toggles.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// `Slot.updatedCard` (ThemeDecorations.swift 21).
pub const UPDATED_CARD: &str = "updated-card";
/// `Slot.updatedCardPreview` (ThemeDecorations.swift 24).
pub const UPDATED_CARD_PREVIEW: &str = "updated-card-preview";
/// `Slot.updatedNotesLook` (ThemeDecorations.swift 27).
pub const UPDATED_NOTES_LOOK: &str = "updated-notes-look";
/// The doodle's name in [`UPDATED_CARD`] (ThemeDecorations.swift 40).
pub const DOODLE: &str = "doodle";
/// `UpdatedCardPreviewMode.shipped`.
pub const SHIPPED_PREVIEW: &str = "beside";
/// `UpdatedNotesLook.shipped`.
pub const SHIPPED_NOTES_LOOK: &str = "release";

/// The Debug toggles `ThemeDecorations.current` reads.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DecorationToggles {
    /// `ThemeDecorations.updateDoodle.value` (default off).
    #[serde(default)]
    pub update_doodle: bool,
    /// `UpdatedCardPreviewMode.tunable.value.rawValue`.
    #[serde(default = "shipped_preview")]
    pub preview: String,
    /// `UpdatedNotesLook.tunable.value.rawValue`.
    #[serde(default = "shipped_notes_look")]
    pub notes_look: String,
}

fn shipped_preview() -> String {
    SHIPPED_PREVIEW.to_string()
}

fn shipped_notes_look() -> String {
    SHIPPED_NOTES_LOOK.to_string()
}

impl Default for DecorationToggles {
    fn default() -> Self {
        DecorationToggles {
            update_doodle: false,
            preview: shipped_preview(),
            notes_look: shipped_notes_look(),
        }
    }
}

/// `ThemeDecorations.current.payload` (ThemeDecorations.swift 39-51): slot to decoration name;
/// the preview and notes looks only when not the shipped one, so a shipped page reads no
/// attribute.
pub fn payload(toggles: &DecorationToggles) -> BTreeMap<String, String> {
    let mut filled = BTreeMap::new();
    if toggles.update_doodle {
        filled.insert(UPDATED_CARD.to_string(), DOODLE.to_string());
    }
    if toggles.preview != SHIPPED_PREVIEW {
        filled.insert(UPDATED_CARD_PREVIEW.to_string(), toggles.preview.clone());
    }
    if toggles.notes_look != SHIPPED_NOTES_LOOK {
        filled.insert(UPDATED_NOTES_LOOK.to_string(), toggles.notes_look.clone());
    }
    filled
}
