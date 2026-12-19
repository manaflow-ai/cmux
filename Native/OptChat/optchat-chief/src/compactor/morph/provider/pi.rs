//! Pi's custom model registry. Only resolve the global, static chat-completions
//! subset. Leave auth overrides, dynamic commands and model-specific routing to Pi.

use super::super::ModelError;
use super::{Path, PathBuf, Provider, Value, literal};

pub(super) fn admitted(
    port: &dyn crate::acpmux::AgentPort,
    cwd: &Path,
    direct: bool,
) -> Result<Option<PathBuf>, ModelError> {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return Ok(None);
    };
    if !home.is_absolute()
        || !home.join(".pi/agent/models.json").is_file()
        || std::env::var_os("PI_CODING_AGENT_DIR").is_some()
        || !port
            .allows_pi_compaction(&home)
            .map_err(|_| ModelError::new("Pi compactor network error contacting acpmux"))?
    {
        return Ok(None);
    }
    // Check the selected project and global extensions after the
    // daemon RPC, just before we read the account for this request.
    if !direct && !plain_project(&home, cwd).unwrap_or(false) {
        return Ok(None);
    }
    Ok(Some(home.join(".pi/agent")))
}

// A stock pi executable can still load extensions that call registerProvider.
// Unless the user explicitly selected models.json, leave resolution to Pi.
fn plain_project(home: &Path, cwd: &Path) -> Option<bool> {
    if !cwd.is_absolute() {
        return None;
    }
    // Pi runs in the physical directory even when a Chief home is
    // a symlink. Check both paths. A summary slot may not exist yet,
    // so resolve its nearest existing ancestor. A dangling link or
    // any other lookup error cannot prove a stock account.
    let mut existing = cwd;
    loop {
        match std::fs::symlink_metadata(existing) {
            Ok(_) => break,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => existing = existing.parent()?,
            Err(_) => return None,
        }
    }
    let resolved = existing.canonicalize().ok()?;
    let projects = cwd
        .ancestors()
        .chain(resolved.ancestors().filter(|path| !cwd.starts_with(path)));
    for dir in std::iter::once(home.join(".pi/agent")).chain(projects.map(|p| p.join(".pi"))) {
        let extensions = dir.join("extensions");
        if extensions.try_exists().ok()? && std::fs::read_dir(extensions).ok()?.next().is_some() {
            return Some(false);
        }
        let file = dir.join("settings.json");
        if file.try_exists().ok()? {
            let config: Value = serde_json::from_slice(&std::fs::read(file).ok()?).ok()?;
            for key in ["packages", "extensions"] {
                if let Some(value) = config.as_object()?.get(key)
                    && !value.as_array()?.is_empty()
                {
                    return Some(false);
                }
            }
        }
    }
    Some(true)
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

    #[test]
    fn implicit_summary_transport_respects_provider_extensions() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let work = root.join("project");
        assert_eq!(plain_project(root, &work.join("shared")), Some(true));
        let agent = root.join(".pi/agent");
        std::fs::create_dir_all(agent.join("extensions")).unwrap();
        let entry = agent.join("extensions/account.ts");
        std::fs::write(&entry, "pi.registerProvider('morph-ultra', {})").unwrap();
        assert_eq!(plain_project(root, &work.join("shared")), Some(false));
        std::fs::remove_file(entry).unwrap();
        std::fs::write(agent.join("settings.json"), r#"{"packages":["work"]}"#).unwrap();
        assert_eq!(plain_project(root, &work.join("shared")), Some(false));
        std::fs::remove_file(agent.join("settings.json")).unwrap();
        std::fs::create_dir_all(work.join(".pi")).unwrap();
        std::fs::write(
            work.join(".pi/settings.json"),
            r#"{"extensions":["./work"]}"#,
        )
        .unwrap();
        assert_eq!(plain_project(root, &work.join("shared")), Some(false));
    }

    #[cfg(unix)]
    #[test]
    fn a_linked_chief_checks_both_project_ancestor_chains() {
        use std::os::unix::fs::symlink;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let actual = root.join("work/chiefs/one");
        let link = root.join("home/chief");
        std::fs::create_dir_all(actual.join("session")).unwrap();
        std::fs::create_dir_all(root.join("home")).unwrap();
        symlink(&actual, &link).unwrap();
        let cwd = link.join("session");
        let slots = link.join("summary/shared");
        assert_eq!(plain_project(root, &cwd), Some(true));
        assert_eq!(plain_project(root, &slots), Some(true));
        for parent in ["work", "home"] {
            let ext = root.join(parent).join(".pi/extensions");
            std::fs::create_dir_all(&ext).unwrap();
            let file = ext.join("account.ts");
            std::fs::write(&file, "pi.registerProvider('morph-ultra', {})").unwrap();
            assert_eq!(plain_project(root, &cwd), Some(false), "{parent}");
            assert_eq!(plain_project(root, &slots), Some(false), "{parent}");
            std::fs::remove_file(file).unwrap();
        }
        let missing = root.join("home/unresolved");
        symlink(root.join("missing"), &missing).unwrap();
        assert_ne!(plain_project(root, &missing.join("session")), Some(true));
    }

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
