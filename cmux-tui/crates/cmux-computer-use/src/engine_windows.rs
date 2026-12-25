//! The engine's window and app lookups: the desktop's window list as
//! `list_windows` answers it, one window by id, and the app a window belongs
//! to. Moved out of `engine.rs` unchanged so that file stays under the
//! product source size cap.

use std::collections::HashMap;

use serde_json::{Value, json};

use super::{Engine, ToolOutput, set_key};
use crate::desktop::Window;
use crate::policy::{PolicyConfig, TargetApp};

impl Engine {
    /// The on-screen windows over `window_id`'s window, from any process,
    /// sorted ids (None when the window or the list cannot be read).
    pub(super) fn window_ids_over_target(&self, window_id: &str) -> Option<Vec<String>> {
        let w = self.window(window_id).ok()?;
        self.desktop.window_ids_over(&w.frame).ok()
    }

    /// Windows as list_windows answers them (`window_id`, `app_name`; a
    /// blocked app's title emptied and marked denied), those `keep` takes.
    pub(super) fn window_list(
        &self,
        config: &PolicyConfig,
        keep: impl Fn(&Window) -> bool,
    ) -> Result<Vec<Value>, ToolOutput> {
        let saved = self.sessions.saved();
        let names = self.app_names();
        Ok(self
            .windows()?
            .into_iter()
            .filter(|w| keep(w))
            .map(|w| {
                let t = self.target_of(&w, &names);
                let blocked = self.blocked(config, &saved, &t);
                let mut v = serde_json::to_value(&w).unwrap_or(Value::Null);
                set_key(&mut v, "window_id", json!(w.id));
                if let Some(o) = v.as_object_mut() {
                    o.remove("id");
                }
                set_key(&mut v, "app_name", json!(t.name));
                // Another agent session drives it: acting on it is refused.
                if let Some(label) = crate::leases::held_by_other(&w.id) {
                    set_key(&mut v, "leased_by", json!(label));
                }
                if let Some(r) = blocked {
                    set_key(&mut v, "title", json!(""));
                    set_key(&mut v, "denied", json!(true));
                    set_key(&mut v, "denied_reason", json!(r.code()));
                }
                v
            })
            .collect())
    }

    pub(super) fn windows(&self) -> Result<Vec<Window>, ToolOutput> {
        self.desktop.list_windows().map_err(|e| ToolOutput::desktop(&e))
    }

    pub(super) fn window(&self, id: &str) -> Result<Window, ToolOutput> {
        self.desktop.window(id).map_err(|e| ToolOutput::desktop(&e))?.ok_or_else(|| {
            ToolOutput::error(
                "target_not_found",
                format!("no window {id:?}; call list_windows for current ids"),
            )
        })
    }

    pub(super) fn app_names(&self) -> HashMap<String, String> {
        self.desktop
            .list_apps()
            .map(|apps| apps.into_iter().map(|a| (a.id.to_ascii_lowercase(), a.name)).collect())
            .unwrap_or_default()
    }

    /// The app of one window, named by the desktop's lookup for it alone.
    pub(super) fn app_of(&self, window: &Window) -> TargetApp {
        TargetApp {
            id: window.app_id.clone(),
            name: self.desktop.app_name(window).unwrap_or_else(|| window.app_id.clone()),
        }
    }

    pub(super) fn target_of(&self, window: &Window, names: &HashMap<String, String>) -> TargetApp {
        TargetApp {
            id: window.app_id.clone(),
            name: names
                .get(&window.app_id.to_ascii_lowercase())
                .cloned()
                .unwrap_or_else(|| window.app_id.clone()),
        }
    }
}
