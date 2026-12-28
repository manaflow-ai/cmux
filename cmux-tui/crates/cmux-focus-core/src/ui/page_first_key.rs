//! The key-downs browser pages get first, each with what cmux runs if its
//! page reports it unhandled (Swift `PageFirstKeyOffer`).
//!
//! A bounded queue in offer order: a second key offered before the page
//! reported the first no longer replaces it. Chromium reports keys in the
//! order it got them, so a report releases its key and every older one. A
//! report from another tab than the one the key was offered to runs nothing.
//! A key matches by identity (the app's id for the `NSEvent`), else by
//! timestamp, key code and modifiers, because Chromium may hand back a copy.
//! The held action stays in the app, by the id it gives here.

use serde::{Deserialize, Serialize};
use std::collections::VecDeque;

/// Keys held at most: older ones are dropped first.
pub const LIMIT: usize = 16;
/// `NSEvent.ModifierFlags.deviceIndependentFlagsMask`.
pub const DEVICE_INDEPENDENT: u64 = 0xFFFF_0000;

/// What a copy of an event keeps.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Signature {
    /// `NSEvent.timestamp` (seconds).
    pub timestamp: f64,
    pub key_code: u16,
    /// `modifierFlags.rawValue`; only its device-independent bits count.
    pub modifiers: u64,
}

impl Signature {
    fn masked(self) -> Self {
        Self { modifiers: self.modifiers & DEVICE_INDEPENDENT, ..self }
    }
}

/// A key-down as the app names it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct OfferedKey {
    /// The app's id for the `NSEvent` object.
    pub event: u64,
    pub signature: Signature,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Entry {
    event: u64,
    signature: Signature,
    held: u64,
    tab: u64,
}

impl Entry {
    fn matches(&self, other: &OfferedKey) -> bool {
        self.event == other.event
            || (other.signature.timestamp != 0.0 && self.signature == other.signature.masked())
    }
}

/// The queue. A value the app keeps and sends back.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PageFirstKeyOffer {
    entries: VecDeque<Entry>,
}

impl PageFirstKeyOffer {
    /// Keys held now.
    pub fn count(&self) -> usize {
        self.entries.len()
    }

    /// The held action ids still in the queue, oldest first (the app frees
    /// the rest).
    pub fn held(&self) -> Vec<u64> {
        self.entries.iter().map(|entry| entry.held).collect()
    }

    /// Holds `held` for `key`, offered to `tab`, after the keys held already.
    pub fn offer(&mut self, key: OfferedKey, held: u64, tab: u64) {
        while self.entries.len() >= LIMIT {
            self.entries.pop_front();
        }
        self.entries.push_back(Entry {
            event: key.event,
            signature: key.signature.masked(),
            held,
            tab,
        });
    }

    /// The held action when `key` is a held key reported by `tab`, the tab it
    /// was offered to. The key and every older one are released.
    pub fn take(&mut self, key: OfferedKey, tab: u64) -> Option<u64> {
        let index = self.entries.iter().position(|entry| entry.matches(&key))?;
        let entry = *self.entries.get(index)?;
        self.entries.drain(..=index);
        (entry.tab == tab).then_some(entry.held)
    }

    /// The held action when `event` is the very key-down that was offered,
    /// sent back by its page (WebKit's report). Releases it and every older key.
    pub fn take_resent(&mut self, event: u64) -> Option<u64> {
        let index = self.entries.iter().position(|entry| entry.event == event)?;
        let held = self.entries.get(index)?.held;
        self.entries.drain(..=index);
        Some(held)
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }
}

#[cfg(test)]
#[path = "page_first_key_tests.rs"]
mod tests;
