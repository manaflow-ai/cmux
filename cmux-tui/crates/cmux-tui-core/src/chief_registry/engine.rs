//! The profile editor and Undo both apply a partial engine update.
use super::{Engine, Map, Value};

/// Match the host's startup route when an edit names or clears its
/// default. Named Chiefs inherit MUX_HARNESS from the brains config.
pub(crate) fn turn_harness_changed(before: Option<&str>, after: Option<&str>) -> bool {
    match (before, after) {
        (None, None) => false,
        (Some(a), Some(b)) => a != b,
        (Some(h), None) | (None, Some(h)) => {
            let configured = crate::chief_brains::configured_turn_harness();
            h != configured.as_deref().map(str::trim).filter(|s| !s.is_empty()).unwrap_or("claude")
        }
    }
}

impl Engine {
    pub(crate) fn apply(&mut self, fields: &Map<String, Value>) {
        let choice = |v: &Value| {
            v.as_str()
                .map(str::trim)
                .filter(|v| !v.is_empty() && *v != "default")
                .map(str::to_owned)
        };
        if let Some(value) = fields.get("harness") {
            let next = choice(value);
            if turn_harness_changed(self.harness.as_deref(), next.as_deref()) {
                self.model = None;
                self.effort = None;
            }
            self.harness = next;
        }
        if let Some(value) = fields.get("model") {
            self.model = choice(value);
        }
        if let Some(value) = fields.get("effort") {
            self.effort = choice(value);
        }
    }

    pub(super) fn restore_fields(&self, target: &Self, fields: &mut Map<String, Value>) {
        // A switch clears omitted choices. Include the target's choices
        // even when the two revisions happen to name the same model.
        for (key, current, prior) in [
            ("harness", &self.harness, &target.harness),
            ("model", &self.model, &target.model),
            ("effort", &self.effort, &target.effort),
        ] {
            if current != prior || (self.harness != target.harness && prior.is_some()) {
                fields.insert(key.into(), Value::String(prior.clone().unwrap_or_default()));
            }
        }
    }
}
