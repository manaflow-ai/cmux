//! Pi's custom model registry. Only resolve the global, static chat-completions
//! subset. Leave auth overrides, dynamic commands and model-specific routing to Pi.

use super::super::{AcpmuxCompactor, ModelError};
use super::{Path, PathBuf, Provider, Value, literal};

pub(super) fn load(owner: &AcpmuxCompactor, model: &str) -> Result<Option<Provider>, ModelError> {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return Ok(None);
    };
    if !home.is_absolute()
        || std::env::var_os("PI_CODING_AGENT_DIR").is_some()
        || owner.model().as_deref() != Some(model)
        || !owner
            .port
            .allows_pi_compaction(&home)
            .map_err(|_| ModelError::new("Pi compactor network error contacting acpmux"))?
    {
        return Ok(None);
    }
    Ok(read(&home.join(".pi/agent"), model))
}

pub(super) fn read(dir: &Path, model: &str) -> Option<Provider> {
    // Pi consults auth storage before the key in models.json. A direct
    // request must never silently switch the account.
    let auth = dir.join("auth.json");
    if auth.try_exists().ok()? {
        let auth: Value = serde_json::from_slice(&std::fs::read(auth).ok()?).ok()?;
        if auth.as_object()?.contains_key("morph-ultra") {
            return None;
        }
    }
    let file = std::fs::read(dir.join("models.json")).ok()?;
    parse(&serde_json::from_slice(&file).ok()?, model)
}

fn static_value(value: &str) -> bool {
    literal(value)
        && !value.starts_with('!')
        && !value
            .bytes()
            .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == b'_')
        && std::env::var_os(value).is_none()
}

fn parse(config: &Value, model: &str) -> Option<Provider> {
    let id = model.strip_prefix("morph-ultra/")?;
    let provider = &config["providers"]["morph-ultra"];
    if provider["api"] != "openai-completions"
        || provider.as_object()?.keys().any(|key| {
            !matches!(
                key.as_str(),
                "api" | "apiKey" | "baseUrl" | "headers" | "compat" | "models"
            )
        })
    {
        return None;
    }
    if let Some(compat) = provider.get("compat") {
        for (key, value) in compat.as_object()? {
            let supported = match key.as_str() {
                "supportsDeveloperRole"
                | "supportsStore"
                | "supportsReasoningEffort"
                | "supportsUsageInStreaming" => value.is_boolean(),
                "maxTokensField" => value == "max_tokens",
                "thinkingFormat" => value == "openai",
                _ => false,
            };
            if !supported {
                return None;
            }
        }
    }
    let mut matches = provider["models"]
        .as_array()?
        .iter()
        .filter(|m| m["id"] == id);
    let entry = matches.next()?.as_object()?;
    if matches.next().is_some()
        || entry.keys().any(|key| {
            !matches!(
                key.as_str(),
                "id" | "name"
                    | "reasoning"
                    | "input"
                    | "cost"
                    | "maxTokens"
                    | "contextWindow"
                    | "thinkingLevelMap"
            )
        })
    {
        return None;
    }
    let options = Provider {
        base: provider["baseUrl"].as_str()?.to_owned(),
        key: provider["apiKey"].as_str()?.to_owned(),
        headers: match provider.get("headers") {
            Some(headers) => serde_json::from_value(headers.clone()).ok()?,
            None => Default::default(),
        },
    };
    if !static_value(&options.key) || !options.headers.values().all(|value| static_value(value)) {
        return None;
    }
    options.checked()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const MODEL: &str = "morph-ultra/morph-kimik31";

    fn config() -> Value {
        json!({"providers": {"morph-ultra": {
            "api":"openai-completions", "apiKey":"test-only", "baseUrl":"https://example.invalid/v1",
            "headers":{"X-Purpose":"summary"}, "models":[{"id":"morph-kimik31","reasoning":true}],
            "compat":{"supportsStore":false, "maxTokensField":"max_tokens","thinkingFormat":"openai"}
        }}})
    }

    #[test]
    fn pi_does_not_pull_keys_from_auth_storage_or_resolve_commands() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("models.json"), config().to_string()).unwrap();
        assert!(read(dir.path(), MODEL).is_some());
        std::fs::write(
            dir.path().join("auth.json"),
            r#"{"morph-ultra":{"key":"other"}}"#,
        )
        .unwrap();
        assert!(read(dir.path(), MODEL).is_none());
        for (field, value) in [
            ("apiKey", json!("! secret-provider")),
            ("apiKey", json!("MY_API_KEY")),
            ("api", json!("openai-responses")),
            ("baseUrl", json!("http://example.invalid")),
            ("headers", json!({"X-Other":"!secret-provider"})),
            ("headers", json!({"Authorization":"other"})),
            ("compat", json!({"custom": true})),
            (
                "models",
                json!([{"id":"morph-kimik31","headers":{"X-Key":"private"}}]),
            ),
            ("models", json!([{"id":"other"}])),
        ] {
            let mut value_config = config();
            value_config["providers"]["morph-ultra"][field] = value;
            assert!(parse(&value_config, MODEL).is_none(), "{field}");
        }
    }
}
