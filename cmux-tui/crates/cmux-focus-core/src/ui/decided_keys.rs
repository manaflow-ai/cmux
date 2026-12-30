//! The key-downs the dispatcher decided (Swift `DecidedKeyEvents`), so the
//! window hook, Chromium's pre-key hook and the menu gate run nothing for
//! them. The app matches an event by identity (weak) itself; this keeps the
//! signatures (timestamp, key code, modifiers, characters), so a copy of the
//! same key that Chromium hands back is recognized too. An event with a zero
//! timestamp (AppKit's synthesized key bindings) matches by identity only.

use serde::{Deserialize, Serialize};

use super::page_first_key::DEVICE_INDEPENDENT;

/// Signatures kept at most: older ones are dropped first.
pub const LIMIT: usize = 16;

/// What a copy of an event keeps.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct KeySignature {
    /// `NSEvent.timestamp` (seconds).
    pub timestamp: f64,
    pub key_code: u16,
    /// `modifierFlags.rawValue`; only its device-independent bits count.
    pub modifiers: u64,
    /// `charactersIgnoringModifiers`.
    pub characters: Option<String>,
}

impl KeySignature {
    fn masked(&self) -> Self {
        Self { modifiers: self.modifiers & DEVICE_INDEPENDENT, ..self.clone() }
    }
}

/// The recent signatures. A value the app keeps and sends back.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DecidedKeys {
    recent: Vec<KeySignature>,
}

impl DecidedKeys {
    /// Records a decided key (nothing for a zero timestamp).
    pub fn add(&mut self, key: &KeySignature) {
        if key.timestamp == 0.0 {
            return;
        }
        self.recent.push(key.masked());
        if self.recent.len() > LIMIT {
            let extra = self.recent.len().saturating_sub(LIMIT);
            self.recent.drain(..extra);
        }
    }

    /// Whether a key with this signature was decided (never for a zero
    /// timestamp: the app's identity match answers those).
    pub fn contains(&self, key: &KeySignature) -> bool {
        if key.timestamp == 0.0 {
            return false;
        }
        let masked_mods = key.modifiers & DEVICE_INDEPENDENT;
        self.recent.iter().any(|entry| {
            entry.timestamp == key.timestamp
                && entry.key_code == key.key_code
                && entry.modifiers == masked_mods
                && entry.characters == key.characters
        })
    }

    pub fn len(&self) -> usize {
        self.recent.len()
    }

    pub fn is_empty(&self) -> bool {
        self.recent.is_empty()
    }
}

#[cfg(test)]
#[path = "decided_keys_tests.rs"]
mod tests;
