//! Resolve only a literal OpenCode or Pi OpenAI-compatible provider from the
//! user's global config. A provider with its own resolution rules stays
//! with its harness. Never combine an endpoint from one file with credentials
//! from another or read a project's configuration.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize, PartialEq, Eq)]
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
    /// Both the picker and the worker require the actual launcher to use
    /// this global profile. An explicit API pick bypasses extensions only.
    pub(super) fn admitted(
        port: &dyn crate::acpmux::AgentPort,
        work: &Path,
        harness: &str,
        direct: bool,
    ) -> Result<Option<PathBuf>, super::ModelError> {
        match harness {
            "pi" => return pi::admitted(port, &work.join("shared"), direct),
            "opencode" => {}
            _ => return Ok(None),
        }
        let Some((home, dir, data)) = directories() else {
            return Ok(None);
        };
        if !dir.join("opencode.json").is_file()
            || !global_only(work, &home, &data).unwrap_or(false)
            || (!direct && !plain_plugins(&dir, &home, work).unwrap_or(false))
            || !port
                .allows_opencode_compaction(&home, &dir, &data)
                .map_err(|_| {
                    super::ModelError::new("OpenCode compactor network error contacting acpmux")
                })?
        {
            return Ok(None);
        }
        Ok(Some(dir))
    }

    pub(super) fn from_profile(harness: &str, dir: &Path, model: &str) -> Option<Self> {
        match harness {
            "pi" => pi::read(dir, model),
            "opencode" => Self::read(dir, model),
            _ => None,
        }
    }

    pub(super) fn load(
        owner: &super::AcpmuxCompactor,
        model: &str,
        purpose: super::Purpose,
    ) -> Result<Option<Self>, super::ModelError> {
        // The review has its own live selection guard. A summary
        // fallback cannot override the independently selected model.
        if matches!(purpose, super::Purpose::Summary) && owner.model().as_deref() != Some(model) {
            return Ok(None);
        }
        let harness = &owner.spec.harness;
        let direct = model.strip_prefix("direct:");
        // Only a summary runs in work/shared. The review follows the
        // active turn's Pi profile even when summaries use another one.
        let dir = match purpose {
            super::Purpose::Summary => {
                Self::admitted(&*owner.port, &owner.spec.work, harness, direct.is_some())?
            }
            super::Purpose::PiReview if harness == "pi" => {
                pi::admitted(&*owner.port, &owner.spec.turn_session, direct.is_some())?
            }
            super::Purpose::PiReview => return Ok(None),
        };
        Ok(dir.and_then(|dir| Self::from_profile(harness, &dir, direct.unwrap_or(model))))
    }

    fn read(dir: &Path, model: &str) -> Option<Self> {
        Self::parse(&Self::config(dir)?, model)
    }

    fn config(dir: &Path) -> Option<Value> {
        if !dir.is_absolute()
            || dir.join("opencode.jsonc").try_exists().ok()?
            || dir.join("config.json").try_exists().ok()?
        {
            return None;
        }
        let file = std::fs::read(dir.join("opencode.json")).ok()?;
        serde_json::from_slice(&file).ok()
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
        options.checked()
    }

    fn checked(self) -> Option<Self> {
        let options = self;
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

fn directories() -> Option<(PathBuf, PathBuf, PathBuf)> {
    if [
        "OPENCODE_CONFIG",
        "OPENCODE_CONFIG_DIR",
        "OPENCODE_CONFIG_CONTENT",
        "OPENCODE_PROJECT_CONFIG",
        "OPENCODE_TEST_MANAGED_CONFIG_DIR",
        "OPENCODE_DB",
        "OPENCODE_AUTH_CONTENT",
    ]
    .iter()
    .any(|key| std::env::var_os(key).is_some())
    {
        return None;
    }
    let home = PathBuf::from(std::env::var_os("HOME")?);
    let root = |key: &str, default: &str| {
        std::env::var_os(key)
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(default))
            .join("opencode")
    };
    let config = root("XDG_CONFIG_HOME", ".config");
    let data = root("XDG_DATA_HOME", ".local/share");
    (home.is_absolute() && config.is_absolute() && data.is_absolute())
        .then_some((home, config, data))
}

// OpenCode merges project, organization and managed overrides after the
// global file. Check for their presence only. Do not resolve a provider
// from the work directory or transfer any of these settings to Chief.
fn global_only(work: &Path, home: &Path, data: &Path) -> Option<bool> {
    #[cfg(target_os = "macos")]
    let managed = {
        let prefs = Path::new("/Library/Managed Preferences");
        let plist = "ai.opencode.managed.plist";
        if prefs.join(plist).try_exists().ok()?
            || prefs
                .join(std::env::var_os("USER")?)
                .join(plist)
                .try_exists()
                .ok()?
        {
            return Some(false);
        }
        Path::new("/Library/Application Support/opencode")
    };
    #[cfg(not(target_os = "macos"))]
    let managed = Path::new("/etc/opencode");
    unmodified(&work.join("shared"), home, managed, data)
}

fn unmodified(cwd: &Path, home: &Path, managed: &Path, data: &Path) -> Option<bool> {
    let has_config = |dir: &Path| -> Option<bool> {
        Some(
            dir.join("opencode.json").try_exists().ok()?
                || dir.join("opencode.jsonc").try_exists().ok()?,
        )
    };
    if has_config(managed)? || has_config(&home.join(".opencode"))? {
        return Some(false);
    }
    for dir in cwd.ancestors() {
        if has_config(dir)? || has_config(&dir.join(".opencode"))? {
            return Some(false);
        }
    }
    // A signed-in organization may supply its own remote provider map.
    // Only ask whether one is active, without reading account credentials.
    let db = data.join("opencode.db");
    if !db.try_exists().ok()? {
        return Some(true);
    }
    let conn =
        rusqlite::Connection::open_with_flags(db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
            .ok()?;
    conn.busy_timeout(std::time::Duration::ZERO).ok()?;
    conn.query_row(
        "SELECT NOT EXISTS(SELECT 1 FROM account_state WHERE active_org_id IS NOT NULL)",
        [],
        |row| row.get(0),
    )
    .ok()
}

// An explicit API pick names opencode.json itself. A normal OpenCode
// route must honor plugins, which can change authentication at runtime.
fn plain_plugins(dir: &Path, home: &Path, work: &Path) -> Option<bool> {
    let file = std::fs::read(dir.join("opencode.json")).ok()?;
    let config: Value = serde_json::from_slice(&file).ok()?;
    for name in ["plugin", "plugins"] {
        if let Some(list) = config.get(name)
            && !list.as_array()?.is_empty()
        {
            return Some(false);
        }
        let cwd = work.join("shared");
        let roots = [dir.to_owned(), home.join(".opencode")]
            .into_iter()
            .chain(cwd.ancestors().map(|p| p.join(".opencode")));
        for root in roots {
            let path = root.join(name);
            if path.try_exists().ok()? && std::fs::read_dir(path).ok()?.next().is_some() {
                return Some(false);
            }
        }
    }
    Some(true)
}

fn literal(s: &str) -> bool {
    !s.is_empty() && !s.contains(['{', '}', '$']) && !s.chars().any(char::is_control)
}

/// A turn uses its own project directory and the real OpenCode launcher,
/// even when the summary worker is pinned elsewhere. Only the display name
/// and allowlisted model ID leave this module.
pub(crate) fn opencode_turn_models(
    port: &dyn crate::acpmux::AgentPort,
    session: &Path,
) -> Vec<(&'static str, String)> {
    let Ok(Some(dir)) = Provider::admitted(port, session, "opencode", true) else {
        return Vec::new();
    };
    turn_models(&dir)
}

fn turn_models(dir: &Path) -> Vec<(&'static str, String)> {
    let Some(config) = Provider::config(dir) else {
        return Vec::new();
    };
    super::MORPH_MODELS
        .into_iter()
        .filter_map(|(model, fallback, _)| {
            Provider::parse(&config, model)?;
            let id = model.strip_prefix("morph-ultra/")?;
            let name = config["provider"]["morph-ultra"]["models"][id]["name"]
                .as_str()
                .map(str::trim)
                .filter(|s| s.len() <= 128 && literal(s))
                .unwrap_or(fallback);
            Some((model, name.to_owned()))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const MODEL: &str = "morph-ultra/morph-dsv41flash";

    #[test]
    fn review_account_includes_endpoint_key_and_routing_headers() {
        let account = |url: &str, key: &str, team: &str| Provider {
            base: url.into(),
            key: key.into(),
            headers: BTreeMap::from([("x-team".into(), team.into())]),
        };
        let first = account("one", "a", "blue");
        assert!(first == account("one", "a", "blue"));
        assert!(first != account("two", "a", "blue"));
        assert!(first != account("one", "b", "blue"));
        assert!(first != account("one", "a", "green"));
    }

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
        assert_eq!(turn_models(dir.path()), [(MODEL, "Flash".to_owned())]);
        assert!(Provider::read(dir.path(), "morph-ultra/morph-kimik31").is_none());
        assert!(Provider::read(dir.path(), "other/morph-dsv41flash").is_none());
        std::fs::write(dir.path().join("opencode.jsonc"), "{}").unwrap();
        assert!(Provider::read(dir.path(), MODEL).is_none());
        assert!(turn_models(dir.path()).is_empty());
    }

    #[test]
    fn ordinary_routes_honor_project_plugins_without_a_config_file() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        std::fs::write(dir.join("opencode.json"), config().to_string()).unwrap();
        let check = || plain_plugins(dir, dir, &dir.join("work"));
        assert_eq!(check(), Some(true));
        for path in [
            "work/shared/.opencode/plugins/account.js",
            "work/.opencode/plugin/token.ts",
            ".opencode/plugins/account.js",
        ] {
            let file = dir.join(path);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(&file, "").unwrap();
            assert_eq!(check(), Some(false));
            std::fs::remove_file(file).unwrap();
        }
    }

    #[test]
    fn project_managed_or_organization_config_stays_with_opencode() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let check = || unmodified(&dir.join("work/shared"), dir, &dir.join("managed"), dir);
        assert_eq!(check(), Some(true));
        for path in [
            "work/opencode.json",
            ".opencode/opencode.jsonc",
            "managed/opencode.json",
        ] {
            let file = dir.join(path);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(&file, "{}").unwrap();
            assert_eq!(check(), Some(false));
            std::fs::remove_file(file).unwrap();
        }
        let db = rusqlite::Connection::open(dir.join("opencode.db")).unwrap();
        assert_eq!(check(), None);
        db.execute("CREATE TABLE account_state(active_org_id TEXT)", [])
            .unwrap();
        assert_eq!(check(), Some(true));
        // Even a valid unchanged profile can be unavailable to one read.
        // Keep it ineligible until a fresh check can see the account.
        db.execute_batch("BEGIN EXCLUSIVE").unwrap();
        assert_eq!(check(), None);
        db.execute_batch("ROLLBACK").unwrap();
        assert_eq!(check(), Some(true));
        db.execute("INSERT INTO account_state VALUES ('org')", [])
            .unwrap();
        assert_eq!(check(), Some(false));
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

mod pi;
