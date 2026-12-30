//! What a later event teaches [`Hidden`]: the ids it names.

use serde_json::Value;

use super::{Hidden, key_family};

impl Hidden {
    /// Learn every id a hidden event names: its target fields, and inside
    /// its `entity` every `id` too (the workspace's, its screens', panes'
    /// and groups').
    pub(super) fn learn(&mut self, value: &Value, entity: bool) {
        let Value::Object(object) = value else {
            if let Value::Array(values) = value {
                values.iter().for_each(|value| self.learn(value, entity));
            }
            return;
        };
        for (key, value) in object {
            // A workspace's `group` is its sidebar group, shared with
            // normal workspaces: never learned (tab and screen groups are,
            // by their `id`).
            let family = key_family(key);
            let target =
                (family.is_some() && family != Some("group")) || (entity && key.as_str() == "id");
            if target {
                self.learn_ids(key, value);
            }
            // A hidden live group's saved record stays hidden.
            if matches!(key.as_str(), "saved_id" | "saved")
                && let Value::String(saved) = value
            {
                crate::state::store::note_incognito_saved(saved);
                self.saved.insert(saved.clone());
            }
            if matches!(value, Value::Object(_) | Value::Array(_)) {
                self.learn(value, entity || key == "entity");
            }
        }
    }

    fn learn_ids(&mut self, key: &str, value: &Value) {
        match value {
            Value::Number(number) => {
                if let Some(number) = number.as_u64() {
                    if key_family(key) == Some("split") {
                        self.splits.insert(number);
                    } else {
                        self.numbers.insert(number);
                    }
                }
            }
            Value::String(text) => {
                self.names.insert(text.clone());
            }
            Value::Array(values) => values.iter().for_each(|value| self.learn_ids(key, value)),
            _ => {}
        }
    }
}
