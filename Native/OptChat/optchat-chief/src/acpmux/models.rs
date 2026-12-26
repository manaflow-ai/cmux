//! One acpmux catalog per settings report. Reading another local harness's
//! models reuses the same answer, even when the two pickers differ.

use serde_json::Value;

/// The daemon may also supply a peer's rows when the conversation is on one.
/// The summary menu separately filters for this host's prepared harnesses.
#[derive(Default)]
pub struct ModelCatalog(pub(super) Value);

impl ModelCatalog {
    fn entry(&self, harness: &str) -> Option<&Value> {
        self.0["harnesses"]
            .as_array()?
            .iter()
            .find(|h| h["harness"] == harness)
    }

    pub(crate) fn models(&self, harness: &str) -> &[Value] {
        self.entry(harness)
            .and_then(|h| h["models"].as_array())
            .map(Vec::as_slice)
            .unwrap_or_default()
    }

    /// acpmux can list bundled models before the user's account answers.
    /// Only a live or ACP menu supplies topModels (hub/models_view.rs).
    pub(crate) fn bundled_only(&self, harness: &str) -> bool {
        self.entry(harness).is_some_and(|h| {
            matches!(h["kind"].as_str(), Some("acp" | "claude-stdio"))
                && h["catalog"]["modelSource"] == "catalog"
                && !h["topModels"].is_array()
                && !h["probeError"].is_string()
        })
    }

    /// A probe failure can accompany an older cached list. Keep the
    /// host's loading, sign-in and retry states intact in all three cases.
    pub(crate) fn allows_profile_models(&self, harness: &str) -> bool {
        self.entry(harness).is_some_and(|row| {
            row["allowProfileModels"] == true
                && row["topModels"]
                    .as_array()
                    .is_some_and(|ids| !ids.is_empty())
                && !row["probeError"].is_string()
                && row["probeChecking"] != true
        })
    }

    pub(crate) fn default_model(&self, harness: &str) -> Option<String> {
        self.entry(harness)?["catalog"]["defaultModel"]
            .as_str()
            .filter(|id| !id.is_empty())
            .map(str::to_owned)
    }

    /// Whether the catalog lists `model` for `harness` with reasoning effort
    /// levels: `Some(true)` when `efforts` is non-empty, `Some(false)` when
    /// the model is listed with none, `None` when the model (or harness) is
    /// not listed at all. A `default` (or aliased) row resolves through its
    /// `resolvedModel` to the model it actually runs: the row itself carries
    /// no effort levels even when that model supports them.
    pub(crate) fn takes_effort(&self, harness: &str, model: &str) -> Option<bool> {
        let names = |row: &&Value, name: &str| {
            row["id"].as_str() == Some(name)
                || row["aliases"]
                    .as_array()
                    .is_some_and(|aliases| aliases.iter().any(|a| a.as_str() == Some(name)))
        };
        let rows = self.models(harness);
        let row = rows.iter().find(|row| names(row, model)).or_else(|| {
            rows.iter()
                .find(|row| row["resolvedModel"].as_str() == Some(model))
        })?;
        let target = row["resolvedModel"]
            .as_str()
            .filter(|resolved| row["id"].as_str() != Some(*resolved));
        let row = match target {
            Some(resolved) => rows.iter().find(|row| names(row, resolved))?,
            None => row,
        };
        Some(
            row.get("efforts")
                .and_then(Value::as_array)
                .is_some_and(|efforts| !efforts.is_empty()),
        )
    }

    /// Fields for the conversation's model and effort controls.
    pub(crate) fn offered(&self, harness: &str) -> Vec<Value> {
        self.models(harness)
            .iter()
            .filter_map(|m| {
                let id = m["id"].as_str()?;
                let name = m["name"].as_str().unwrap_or(id);
                let mut offered = serde_json::json!({"id": id, "name": name});
                // The picker's metadata (family sections, alias dedupe, the
                // efforts and fast tier a model takes); prices and curation
                // flags stay acpmux's.
                for key in PICKER_FIELDS {
                    if let Some(value) = m.get(*key).filter(|v| !v.is_null()) {
                        offered[*key] = value.clone();
                    }
                }
                Some(offered)
            })
            .collect()
    }
}

#[test]
fn profile_menu_needs_an_account_list_without_a_probe_failure() {
    use serde_json::json;
    let live = json!({"harness":"opencode","allowProfileModels":true,"topModels":["cloud/one"]});
    let visible =
        |row: Value| ModelCatalog(json!({"harnesses":[row]})).allows_profile_models("opencode");
    assert!(visible(live.clone()));
    assert!(!visible(
        json!({"harness":"opencode","topModels":["cloud/one"]})
    ));
    let mut disabled = live.clone();
    disabled["allowProfileModels"] = json!(false);
    assert!(!visible(disabled));
    assert!(!visible(json!({"harness":"pi", "topModels":["cloud/one"]})));
    assert!(!visible(json!({"harness":"opencode", "topModels":[]})));
    assert!(!visible(
        json!({"harness":"opencode", "models":[{"id":"cached"}]})
    ));
    let mut failed = live.clone();
    failed["probeError"] = json!("Sign in again");
    assert!(!visible(failed));
    let mut retry = live;
    retry["probeChecking"] = json!(true);
    assert!(!visible(retry));
}

#[test]
fn takes_effort_follows_resolved_model_and_aliases() {
    let catalog = ModelCatalog(serde_json::json!({"harnesses": [{
        "harness": "claude",
        "models": [
            {"id": "default", "resolvedModel": "claude-opus-5-5"},
            {"id": "claude-opus-5-5", "aliases": ["opus"], "efforts": ["low", "medium"]},
            {"id": "claude-haiku-4-5"}
        ]
    }]}));
    assert_eq!(catalog.takes_effort("claude", "default"), Some(true));
    assert_eq!(catalog.takes_effort("claude", "opus"), Some(true));
    assert_eq!(
        catalog.takes_effort("claude", "claude-opus-5-5"),
        Some(true)
    );
    assert_eq!(
        catalog.takes_effort("claude", "claude-haiku-4-5"),
        Some(false)
    );
    assert_eq!(catalog.takes_effort("claude", "missing"), None);
    assert_eq!(catalog.takes_effort("opencode", "default"), None);
}

/// The catalog fields of an `_acpmux/models` entry the Chief's model picker
/// reads (Home's Chief card: family sections, alias dedupe, per-model efforts,
/// the fast tier, context variants).
const PICKER_FIELDS: &[&str] = &[
    "family",
    "provider",
    "shortName",
    "efforts",
    "defaultEffort",
    "fast",
    "aliases",
    "resolvedModel",
    "contextWindow",
    "releaseDate",
    "description",
];

/// Send only a known speed option. Codex may still be paging model/list:
/// request priority in that gap, never a guessed boolean or a higher tier.
pub(super) fn fast_pick(session: &Value) -> (&str, &str) {
    let row = session["configOptions"].as_array().and_then(|rows| {
        rows.iter().find(|row| {
            matches!(
                row["id"].as_str(),
                Some("fast-mode" | "service_tier" | "fast" | "fast_mode")
            )
        })
    });
    let Some(row) = row else {
        return (super::FAST_MODE_OPTION, "priority");
    };
    let options = row["options"]
        .as_array()
        .or_else(|| row["values"].as_array());
    let value = ["priority", "fast", "on", "true", "enabled"]
        .into_iter()
        .find(|value| options.is_some_and(|rows| rows.iter().any(|row| row["value"] == *value)))
        .unwrap_or("priority");
    (row["id"].as_str().unwrap_or(super::FAST_MODE_OPTION), value)
}
