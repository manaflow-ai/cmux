//! Resolve only a literal OpenCode OpenAI-compatible provider from the
//! user's global config. A provider with its own resolution rules stays
//! with OpenCode. Never combine an endpoint from one file with credentials
//! from another or read a project's configuration.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Provider {
    #[serde(rename = "baseURL")]
    base: String,
    #[serde(rename = "apiKey")]
    key: String,
    #[serde(default)]
    headers: BTreeMap<String, String>,
}

impl Provider {
    pub(super) fn load(model: &str) -> Option<Self> {
        if [
            "OPENCODE_CONFIG",
            "OPENCODE_CONFIG_DIR",
            "OPENCODE_CONFIG_CONTENT",
        ]
        .iter()
        .any(|key| std::env::var_os(key).is_some())
        {
            return None;
        }
        let dir = std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|p| PathBuf::from(p).join(".config")))?;
        Self::read(&dir.join("opencode"), model)
    }

    fn read(dir: &Path, model: &str) -> Option<Self> {
        if !dir.is_absolute()
            || dir.join("opencode.jsonc").try_exists().ok()?
            || dir.join("config.json").try_exists().ok()?
        {
            return None;
        }
        let file = std::fs::read(dir.join("opencode.json")).ok()?;
        let config: Value = serde_json::from_slice(&file).ok()?;
        Self::parse(&config, model)
    }

    fn parse(config: &Value, model: &str) -> Option<Self> {
        let id = model.strip_prefix("morph-ultra/")?;
        let provider = &config["provider"]["morph-ultra"];
        if !config["disabled_providers"].is_null()
            || !config["enabled_providers"].is_null()
            || provider["npm"] != "@ai-sdk/openai-compatible"
            || provider
                .as_object()?
                .keys()
                .any(|k| !matches!(k.as_str(), "npm" | "name" | "models" | "options"))
        {
            return None;
        }
        // Model metadata is fine. A remapped id, custom headers, options
        // or a different SDK need OpenCode's own request construction.
        let entry = provider["models"][id].as_object()?;
        if entry.keys().any(|key| {
            !matches!(
                key.as_str(),
                "name"
                    | "attachment"
                    | "cost"
                    | "interleaved"
                    | "limit"
                    | "modalities"
                    | "reasoning"
                    | "temperature"
                    | "tool_call"
            )
        }) {
            return None;
        }
        let options: Self = serde_json::from_value(provider["options"].clone()).ok()?;
        let url = url::Url::parse(&options.base).ok()?;
        if !literal(&options.base)
            || url.scheme() != "https"
            || url.host_str().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || !literal(&options.key)
            || !options.key.bytes().all(|b| b.is_ascii_graphic())
            || !options.headers.iter().all(|(k, v)| {
                k.to_ascii_lowercase().starts_with("x-")
                    && k.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                    && literal(v)
            })
        {
            return None;
        }
        Some(options)
    }

    pub(super) fn request(&self, agent: &ureq::Agent) -> ureq::Request {
        let url = format!("{}/chat/completions", self.base.trim_end_matches('/'));
        let mut request = agent
            .post(&url)
            .set("Authorization", &format!("Bearer {}", self.key));
        for (name, value) in &self.headers {
            request = request.set(name, value);
        }
        request
    }
}

fn literal(s: &str) -> bool {
    !s.is_empty() && !s.contains(['{', '}', '$']) && !s.chars().any(char::is_control)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const MODEL: &str = "morph-ultra/morph-dsv41flash";

    fn config() -> Value {
        json!({"provider": {"morph-ultra": {
            "npm": "@ai-sdk/openai-compatible",
            "models": {"morph-dsv41flash": {"name": "Flash", "reasoning": true}},
            "options": {
                "apiKey": "test-credential",
                "baseURL": "https://example.org/v1/",
                "headers": {"X-Purpose": "compaction"}
            }
        }}})
    }

    #[test]
    fn only_an_unambiguous_static_global_config_is_eligible() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("opencode.json"), config().to_string()).unwrap();
        assert!(Provider::read(dir.path(), MODEL).is_some());
        assert!(Provider::read(dir.path(), "morph-ultra/morph-kimik31").is_none());
        assert!(Provider::read(dir.path(), "other/morph-dsv41flash").is_none());
        std::fs::write(dir.path().join("opencode.jsonc"), "{}").unwrap();
        assert!(Provider::read(dir.path(), MODEL).is_none());
    }

    #[test]
    fn never_guess_at_credentials_routing_or_headers() {
        for (path, value) in [
            ("disabled_providers", json!(["morph-ultra"])),
            ("provider/morph-ultra/options/apiKey", json!("{env:KEY}")),
            (
                "provider/morph-ultra/options/baseURL",
                json!("http://example.org"),
            ),
            (
                "provider/morph-ultra/options/baseURL",
                json!("https://example.org/?token=x"),
            ),
            (
                "provider/morph-ultra/options/headers",
                json!({"Host": "example.org"}),
            ),
            (
                "provider/morph-ultra/options/headers",
                json!({"X-Purpose": "test\r\nBad: value"}),
            ),
            (
                "provider/morph-ultra/models/morph-dsv41flash/id",
                json!("other"),
            ),
            ("provider/morph-ultra/npm", json!("custom")),
        ] {
            let mut c = config();
            let mut current = &mut c;
            for key in path.split('/') {
                current = &mut current[key];
            }
            *current = value;
            assert!(Provider::parse(&c, MODEL).is_none(), "{path}");
        }
    }
}
