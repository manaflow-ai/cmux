//! Hookable gauge mark observer for `store/journal_store.rs` (`acpmux::gauges`).

use std::sync::OnceLock;

static MARK_HOOK: OnceLock<fn(&'static str)> = OnceLock::new();

pub fn register_mark_hook(mark: fn(&'static str)) {
    let _ = MARK_HOOK.set(mark);
}

pub struct Global;

pub fn global() -> Global {
    Global
}

impl Global {
    pub fn mark(&self, label: &'static str) {
        if let Some(f) = MARK_HOOK.get() {
            f(label);
        }
    }
}
