//! Part of `Hub`; see `hub/mod.rs`. The Live opt-in (`presence.live`, RFD 0141) as the settings
//! file says it: the app's Live button and Settings write the key ("the daemon reads the same
//! key", `SidebarView+Live.swift`), and this loop follows it into [`super::presence::Presence::set_live`],
//! so a teammate's daemon sees this Mac's presence only while its owner turned Live on.
//!
//! Off by default: a missing file, a missing key, or anything but `true` is off. A file that does
//! not parse (half written, a typo) changes nothing: Live stays as it was until the file reads
//! again. Only a change of the setting is applied, so a client's own `_acpmux/live` call stands
//! until the person changes the setting, and an edit to another key leaves it alone.
//!
//! No timer: it waits on the settings watch (`settings_watch.rs`, the hub's `settings_changes`)
//! and reads the file only when it changed. It ends when the daemon shuts down.

use super::Hub;
use serde_json::Value;
use std::sync::Weak;

/// The settings key the app's Live button writes.
pub const LIVE_KEY: &str = "presence.live";

/// Live as a parsed settings document says it: only `true` is on.
pub fn live_from_doc(doc: &Value) -> bool {
    matches!(crate::user_settings::value(doc, LIVE_KEY), Some(Value::Bool(true)))
}

/// Live as the settings file says it now; `None` when the file does not read, so a half-written
/// file never turns Live off (or on).
pub fn live_from(settings: &crate::user_settings::Settings) -> Option<bool> {
    use crate::user_settings::Settings;
    match settings {
        Settings::Parsed(doc) => Some(live_from_doc(doc)),
        Settings::Missing => Some(false),
        Settings::Unreadable(_) => None,
    }
}

/// What to apply after a read: the setting's value when it differs from the last one applied.
fn next(last: Option<bool>, read: Option<bool>) -> Option<bool> {
    read.filter(|now| last != Some(*now))
}

impl Hub {
    /// Follows `presence.live` into the presence table until the daemon shuts down.
    pub async fn presence_live_loop(hub: Weak<Hub>) {
        let Some(mut settings) = hub.upgrade().map(|h| h.settings_changes.subscribe()) else {
            return;
        };
        let mut last: Option<bool> = None;
        loop {
            {
                let Some(h) = hub.upgrade() else { return };
                if h.shutting_down() {
                    return;
                }
            }
            // Marked seen before the read: a change after it ends the wait below at once.
            settings.borrow_and_update();
            let read = crate::heap_future::spawn_blocking(|| live_from(&crate::user_settings::read()))
                .await
                .ok()
                .flatten();
            if let Some(live) = next(last, read) {
                last = Some(live);
                let Some(h) = hub.upgrade() else { return };
                if h.presence.set_live(live) != live {
                    tracing::info!(
                        "presence: Live {} ({LIVE_KEY})",
                        if live { "on" } else { "off" }
                    );
                }
            }
            if settings.changed().await.is_err() {
                return;
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "presence_setting_tests.rs"]
mod tests;
