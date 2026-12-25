//! Model, route, and short-name helpers for non-forking sub-sessions (`hub/subsessions.rs`).

use super::{Hub, MAX_SHORT_NAME, SessionMeta};

/// A short name from the request or the prompt: lowercase words joined by
/// dashes, at most [`MAX_SHORT_NAME`] characters.
pub(super) fn short_name_of(requested: Option<&str>, prompt: &str) -> String {
    let source = requested.filter(|n| !n.trim().is_empty()).unwrap_or(prompt);
    let mut out = String::new();
    for word in source.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()) {
        let word = word.to_lowercase();
        let next = if out.is_empty() { word } else { format!("{out}-{word}") };
        if next.chars().count() > MAX_SHORT_NAME {
            if out.is_empty() {
                out = next.chars().take(MAX_SHORT_NAME).collect();
            }
            break;
        }
        out = next;
        if requested.is_none() && out.split('-').count() >= 4 {
            break;
        }
    }
    if out.is_empty() { "task".to_owned() } else { out }
}

/// Model a non-forking sub-session starts on: the requested model, else the parent's current
/// model when the child stays on the parent's harness (so non-forking harnesses like Gemini and
/// Antigravity do not silently drop back to a different default model).
pub(super) fn inherited_subsession_model(
    parent: &SessionMeta,
    requested_harness: Option<&str>,
    requested_model: Option<&str>,
) -> Option<String> {
    if let Some(model) = requested_model {
        return Some(model.to_owned());
    }
    let same_harness =
        requested_harness.is_none() || requested_harness == Some(parent.harness.as_str());
    if !same_harness {
        return None;
    }
    super::super::model_options::current_model(parent)
}

impl Hub {
    /// Route binding a non-forking sub-session inherits from `parent`: its bound route when the
    /// child stays on a harness family that route serves (matching `hub/fork.rs` `copy_chat_binding`
    /// so Gemini and Antigravity helpers keep their parent's account/route instead of falling back).
    pub(super) async fn inherited_subsession_route(
        &self,
        parent: &SessionMeta,
        child_harness: &str,
    ) -> Option<String> {
        let cfg = self.config.read().await;
        let child_family =
            cfg.family(child_harness).unwrap_or_else(|| crate::config::name_agent(child_harness));
        let (dir, state) = crate::routes::places(&cfg);
        let route_id = crate::routes::bindings(&state).chats.get(&parent.id)?.clone();
        let found = crate::routes::find_chat_route(dir.as_deref(), &state, &parent.id, &route_id)
            .or_else(|_| crate::routes::find(dir.as_deref(), &route_id))
            .ok()?;
        found.serves(&child_family).then_some(route_id)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::inherited_subsession_model;
    use crate::store::SessionMeta;
    use serde_json::json;

    #[test]
    fn non_forking_subsession_inherits_parent_model_only_for_same_harness() {
        let parent: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": "parent-agy",
            "name": "parent-agy",
            "harness": "antigravity",
            "cwd": "/tmp",
            "status": "ready",
            "createdAt": 1,
            "updatedAt": 1,
            "models": {"currentModelId": "gemini-4-neon", "availableModels": []}
        }))
        .unwrap();

        assert_eq!(
            inherited_subsession_model(&parent, None, None).as_deref(),
            Some("gemini-4-neon")
        );
        assert_eq!(
            inherited_subsession_model(&parent, Some("antigravity"), None).as_deref(),
            Some("gemini-4-neon")
        );
        assert_eq!(
            inherited_subsession_model(&parent, None, Some("gemini-4-hydrogen")).as_deref(),
            Some("gemini-4-hydrogen")
        );
        assert_eq!(inherited_subsession_model(&parent, Some("claude"), None), None);
    }
}
