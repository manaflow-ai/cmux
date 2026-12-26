//! Your own model endpoint as a harness (u2586): the profile `add` writes for
//! `anthropic-endpoint` and `openai-endpoint`, the URL and secret checks,
//! the Keychain write, the spawn env, and the doctor's real hello turn
//! against a local fake endpoint.

use super::*;
use crate::cli::harness::{DoctorOptions, DoctorReport, Step, StepStatus, doctor};
use crate::config::profiles::{self, ProfileMeta, ProfileSources};
use crate::config::{Config, HarnessKind, HarnessProfile, ProfileSource};
use crate::harness_admin::{self as admin, AddParams, AdminError};
use crate::harness_secret::StoreCommand;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

fn fake_claude_script() -> &'static str {
    crate::manifest_path("/tests/fake_endpoint_claude.py")
}
const GOOD_KEY: &str = "sk-byo-good-7f3a9c2e1b";
const BAD_KEY: &str = "sk-byo-bad-4d8e6f0a2c";

#[test]
fn byo_endpoint_builders_match_the_profile_environment() {
    let models = vec!["big".to_owned(), "small".to_owned()];
    let base_url = "https://models.example/v1";
    for kind in [Kind::Anthropic, Kind::OpenAi] {
        let endpoint = Endpoint {
            cloud_enabled: None,
            preset: None,
            id: "builder",
            name: "Provider",
            kind,
            base_url,
            models: &models,
            keychain_item: Some("builder/item"),
            cmux_helper: None,
        };
        let text = profile_text(&endpoint);
        let profile: toml::Value = toml::from_str(&text).unwrap();
        let expected = match kind {
            Kind::Anthropic => claude_env(base_url, &models),
            Kind::OpenAi => opencode_env(endpoint.name, base_url, &models, true),
        };
        for (name, value) in expected {
            assert_eq!(profile["env"][name].as_str(), Some(value.as_str()));
        }
        assert_eq!(profile["env"][kind.secret_key()]["keychain"].as_str(), endpoint.keychain_item);
    }
}

fn scratch(name: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let dir = std::env::temp_dir().join(format!("acpmux-byo-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::canonicalize(&dir).unwrap()
}

fn sources(root: &Path) -> ProfileSources {
    ProfileSources { user_dir: Some(root.join("harnesses")), ..ProfileSources::none() }
}

fn params(example: &str, id: &str, url: &str, model: &str, item: Option<&str>) -> AddParams {
    AddParams {
        id: Some(id.into()),
        example: Some(example.into()),
        base_url: Some(url.into()),
        models: vec![model.into()],
        keychain_item: item.map(str::to_owned),
        ..Default::default()
    }
}

fn add(p: &AddParams, sources: &ProfileSources) -> Result<admin::Added, AdminError> {
    admin::add(p, sources, None, &|_| None)
}

fn load(path: &Path, id: &str) -> (HarnessProfile, ProfileMeta) {
    let text = std::fs::read_to_string(path).unwrap();
    match profiles::parse_profile_toml(&text, path, Some(id), ProfileSource::UserFile) {
        Ok((_, profile, meta, warnings)) => {
            assert!(warnings.is_empty(), "{warnings:?}\n{text}");
            (profile, meta)
        }
        Err(errors) => panic!("{errors:?}\n{text}"),
    }
}

/// The account of a profile's own generation item (`<id>/<KEY>.<generation>`) its env names.
fn own_account(profile: &HarnessProfile, id: &str, key: &str) -> String {
    let value = &profile.env[key];
    let account = value
        .strip_prefix("${keychain:cmux-harness/")
        .and_then(|rest| rest.strip_suffix('}'))
        .unwrap_or_else(|| panic!("{key} names no item of cmux's own: {value}"));
    let generation = account
        .strip_prefix(&format!("{id}/{key}."))
        .unwrap_or_else(|| panic!("not {id}'s own generation item: {account}"));
    assert!(!generation.is_empty() && generation.chars().all(|c| c.is_ascii_hexdigit()));
    account.to_owned()
}

fn config(id: &str, profile: HarnessProfile, meta: ProfileMeta) -> Config {
    let mut cfg = Config::default();
    cfg.harnesses.insert(id.into(), profile);
    cfg.profile_meta.insert(id.into(), meta);
    cfg
}

#[test]
fn saved_endpoint_edit_preserves_profile_settings_and_needs_the_original_id() {
    let root = scratch("preserve-profile");
    let sources = sources(&root);
    let mut request = params(
        "openai-endpoint",
        "existing--endpoint",
        "https://models.example/v1",
        "first",
        Some("provider-key"),
    );
    request.cloud_enabled = Some(false);
    let created = add(&request, &sources).unwrap();
    let original = std::fs::read_to_string(&created.path)
        .unwrap()
        .replace("icon = \"opencode\"", "icon = \"star\"")
        .replace("args = [\"acp\"]", "args = [\"acp\", \"--quiet\"]")
        + "EXTRA_SETTING = \"saved\"\n";
    assert!(original.contains("cloud_enabled = false"));
    std::fs::write(&created.path, &original).unwrap();

    request.display_name = Some("Updated endpoint".into());
    request.keychain_item = None;
    request.replace = true;
    request.edit_endpoint = Some(profiles::content_revision(&original));
    request.cloud_enabled = Some(true);
    let edited = add(&request, &sources).unwrap();
    assert_eq!(edited.id, "existing--endpoint");
    let updated = std::fs::read_to_string(&created.path).unwrap();
    assert!(updated.contains("name = \"Updated endpoint\""));
    assert!(updated.contains("icon = \"star\""));
    assert!(updated.contains("args = [\"acp\", \"--quiet\"]"));
    assert!(updated.contains("EXTRA_SETTING = \"saved\""));
    assert!(updated.contains("provider-key"));
    assert!(!updated.contains("cloud_enabled"));
    assert_eq!(profiles::load(&sources).profiles["existing--endpoint"].1.cloud_enabled, None);
    assert!(updated.contains("https://models.example/v1"));
    request.display_name = Some("Stale title".into());
    assert!(add(&request, &sources).is_err());
    assert_eq!(std::fs::read_to_string(&created.path).unwrap(), updated);
    std::fs::remove_file(&created.path).unwrap();
    assert!(add(&request, &sources).is_err());
    assert!(!created.path.exists());
    std::fs::remove_dir_all(&root).unwrap();
}

#[test]
fn byo_endpoint_anthropic_profile_runs_claude_with_a_keychain_token() {
    let root = scratch("anthropic");
    let src = sources(&root);
    let mut p = params(
        "anthropic-endpoint",
        "acme-claude",
        "https://llm.example.com/anthropic/",
        "acme-large",
        Some("acme/anthropic"),
    );
    p.display_name = Some("Acme Large".into());
    let added = add(&p, &src).unwrap();
    assert_eq!(added.path, root.join("harnesses").join("acme-claude.toml"));
    assert!(added.diagnostics.is_empty(), "{:?}", added.diagnostics);
    let reply = serde_json::to_value(&added).unwrap();
    assert_eq!(reply["secret"]["key"], "ANTHROPIC_AUTH_TOKEN", "{reply}");
    assert_eq!(reply["secret"]["keychainItem"], "acme/anthropic", "{reply}");

    let (profile, meta) = load(&added.path, "acme-claude");
    assert_eq!(profile.kind, HarnessKind::ClaudeStdio);
    assert_eq!(profile.argv, vec!["claude".to_owned()]);
    assert_eq!(profile.model.as_deref(), Some("acme-large"));
    assert_eq!(meta.display_name.as_deref(), Some("Acme Large"));
    let env = &profile.env;
    assert_eq!(env["ANTHROPIC_BASE_URL"], "https://llm.example.com/anthropic");
    assert_eq!(env["ANTHROPIC_AUTH_TOKEN"], "${keychain:acme/anthropic}");
    for key in ["ANTHROPIC_MODEL", "ANTHROPIC_SMALL_FAST_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL"] {
        assert_eq!(env[key], "acme-large", "{key}");
    }
    assert_eq!(Kind::of_env(env), Some(Kind::Anthropic));

    // Without keychainItem or a key: no key reference (nothing that would fail to resolve); the
    // reply names the item a key would go to.
    let added =
        add(&params("anthropic-endpoint", "dflt", "https://llm.example.com", "m1", None), &src)
            .unwrap();
    let (profile, _) = load(&added.path, "dflt");
    assert!(!profile.env.contains_key("ANTHROPIC_AUTH_TOKEN"), "{:?}", profile.env);
    let item = crate::harness_secret_ref::reference("dflt", "ANTHROPIC_AUTH_TOKEN");
    let reply = serde_json::to_value(&added).unwrap();
    assert_eq!(reply["secret"]["keychainItem"], json!(item), "{reply}");
}

#[test]
fn byo_endpoint_openai_profile_configures_opencode_with_a_keychain_key() {
    let root = scratch("openai");
    let src = sources(&root);
    let seen = std::sync::Mutex::new(Vec::<(Vec<String>, String)>::new());
    let store = |c: &StoreCommand| -> anyhow::Result<()> {
        seen.lock().unwrap().push((c.argv.clone(), c.stdin.to_string()));
        Ok(())
    };
    let added = admin::add_endpoint_keyed(
        &params("openai-endpoint", "acme-oai", "https://api.example.com/v1/", "org/model-7b", None),
        &src,
        &admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE },
    )
    .unwrap();
    // The key went to the store command's stdin for this profile's own item, never the file.
    {
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        assert!(seen[0].0.iter().all(|a| !a.contains(GOOD_KEY)), "the value is in argv");
        assert!(seen[0].1.contains(GOOD_KEY));
        let named = stored_account(&seen[0].0, &seen[0].1);
        assert!(
            named.as_deref().is_some_and(|a| a.contains("acme-oai/CMUX_BYO_API_KEY")),
            "{named:?}"
        );
    }
    assert!(!std::fs::read_to_string(&added.path).unwrap().contains(GOOD_KEY));
    assert!(added.diagnostics.is_empty(), "{:?}", added.diagnostics);
    let reply = serde_json::to_value(&added).unwrap();
    assert_eq!(reply["secret"]["key"], OPENAI_KEY_ENV, "{reply}");

    let (profile, _) = load(&added.path, "acme-oai");
    assert_eq!(profile.kind, HarnessKind::Acp);
    assert_eq!(profile.argv, vec!["opencode".to_owned(), "acp".to_owned()]);
    assert_eq!(profile.model.as_deref(), Some("byo/org/model-7b"));
    let account = own_account(&profile, "acme-oai", OPENAI_KEY_ENV);
    let stored = {
        let seen = seen.lock().unwrap();
        stored_account(&seen[0].0, &seen[0].1)
    };
    assert_eq!(stored, Some(account.clone()), "stored in another item than it names");
    assert_eq!(reply["secret"]["keychainItem"], json!(format!("cmux-harness/{account}")));
    assert_eq!(Kind::of_env(&profile.env), Some(Kind::OpenAi));
    let config: Value = serde_json::from_str(&profile.env["OPENCODE_CONFIG_CONTENT"]).unwrap();
    let provider = &config["provider"]["byo"];
    assert_eq!(provider["npm"], "@ai-sdk/openai-compatible", "{config}");
    assert_eq!(provider["options"]["baseURL"], "https://api.example.com/v1", "{config}");
    assert_eq!(provider["options"]["apiKey"], format!("{{env:{OPENAI_KEY_ENV}}}"), "{config}");
    assert!(provider["models"]["org/model-7b"].is_object(), "{config}");
    assert_eq!(config["model"], "byo/org/model-7b", "{config}");
}

#[test]
fn byo_endpoint_add_checks_the_url_and_refuses_a_literal_key() {
    let root = scratch("checks");
    let src = sources(&root);
    let try_url = |url: &str| add(&params("anthropic-endpoint", "u", url, "m", None), &src);
    for ok in [
        "https://llm.example.com",
        "http://localhost:8080/v1",
        "http://127.0.0.1:9/x",
        "http://[::1]:8080",
    ] {
        let mut p = params("anthropic-endpoint", "u", ok, "m", None);
        p.replace = true;
        add(&p, &src).unwrap_or_else(|e| panic!("{ok}: {e}"));
    }
    std::fs::remove_file(root.join("harnesses").join("u.toml")).unwrap();
    for bad in [
        "http://llm.example.com",
        "ftp://llm.example.com",
        "llm.example.com",
        "https://",
        "https://llm.example.com/v1#frag",
        "https://llm.example.com/${HOME}",
    ] {
        match try_url(bad) {
            Err(AdminError::Invalid(m)) => assert!(!m.is_empty()),
            other => panic!("{bad}: {other:?}"),
        }
    }
    // A key in the URL is a literal key.
    for secret in
        ["https://me:hunter2pass@llm.example.com", "https://llm.example.com/v1?api_key=abc123"]
    {
        match try_url(secret) {
            Err(e @ AdminError::SecretInline(_)) => {
                assert_eq!(e.reason(), Some("harness.secret_inline"));
                assert!(!e.message().contains("hunter2pass") && !e.message().contains("abc123"));
            }
            other => panic!("{secret}: {other:?}"),
        }
    }
    // A key where the Keychain item name goes.
    let p = params("anthropic-endpoint", "u", "https://x.example.com", "m", Some(GOOD_KEY));
    match add(&p, &src) {
        Err(e @ AdminError::SecretInline(_)) => assert!(!e.message().contains(GOOD_KEY)),
        other => panic!("{other:?}"),
    }
    // The key itself, as a parameter.
    for name in ["key", "apiKey", "token", "value"] {
        let params = json!({"example": "openai-endpoint", "id": "u", "baseUrl": "https://x.example.com",
            "model": "m", name: GOOD_KEY});
        match AddParams::from_json(&params) {
            Err(e @ AdminError::SecretInline(_)) => assert!(!e.message().contains(GOOD_KEY)),
            other => panic!("{name}: {other:?}"),
        }
    }
    // Model and base URL are required; they go only with an endpoint example.
    let mut p = params("openai-endpoint", "u", "https://x.example.com", "m", None);
    p.models.clear();
    assert!(matches!(add(&p, &src), Err(AdminError::Invalid(_))));
    let mut p = params("openai-endpoint", "u", "https://x.example.com", "m", None);
    p.base_url = None;
    assert!(matches!(add(&p, &src), Err(AdminError::Invalid(_))));
    for model in ["two words", "{file:/etc/passwd}", "a\"b"] {
        let p = params("openai-endpoint", "u", "https://x.example.com", model, None);
        assert!(matches!(add(&p, &src), Err(AdminError::Invalid(_))), "{model}");
    }
    let p = params("codex", "u", "https://x.example.com", "m", None);
    assert!(matches!(add(&p, &src), Err(AdminError::Invalid(_))));
    // Nothing was written by a refused add.
    assert!(!root.join("harnesses").join("u.toml").exists());
}

#[test]
fn byo_endpoint_classify_names_the_fix() {
    let cases = [
        (
            r#"API Error: 401 {"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#,
            Problem::Key,
        ),
        ("Incorrect API key provided: sk-...", Problem::Key),
        ("AI_APICallError: Unauthorized", Problem::Key),
        (
            r#"API Error: 404 {"type":"error","error":{"type":"not_found_error","message":"model: acme-huge"}}"#,
            Problem::Model,
        ),
        ("The model `gpt-9` does not exist or you do not have access to it.", Problem::Model),
        (
            "API Error: Connection error. (<urlopen error [Errno 61] Connection refused>)",
            Problem::BaseUrl,
        ),
        ("getaddrinfo ENOTFOUND llm.example.invalid", Problem::BaseUrl),
        ("API Error: 404 Not Found", Problem::BaseUrl),
        (
            r#"API Error: 400 {"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low to access the API."}}"#,
            Problem::Credit,
        ),
        (
            r#"429 {"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota"}}"#,
            Problem::Credit,
        ),
        ("billing_hard_limit_reached", Problem::Credit),
        ("402 Payment Required: Insufficient credits", Problem::Credit),
        // A plain rate limit is not out of credit.
        ("429 Too Many Requests: rate limit reached", Problem::Other),
        ("listening on port 4011", Problem::Other),
        ("something odd happened", Problem::Other),
    ];
    for (text, want) in cases {
        assert_eq!(classify(text), want, "{text}");
    }
    let key = fix(Problem::Key, Kind::Anthropic, "acme");
    assert!(key.contains("check the key"), "{key}");
    assert!(key.contains("ANTHROPIC_AUTH_TOKEN") && key.contains("--key --force"), "{key}");
    let key = fix(Problem::Key, Kind::OpenAi, "acme");
    assert!(key.contains(OPENAI_KEY_ENV) && !key.contains("secret set"), "{key}");
    assert!(fix(Problem::BaseUrl, Kind::Anthropic, "acme").contains("check the base URL"));
    assert!(fix(Problem::Model, Kind::OpenAi, "acme").contains("no longer offered"));
    let credit = fix(Problem::Credit, Kind::OpenAi, "acme");
    assert!(
        credit.contains("out of credit") && credit.contains("cmux harness doctor acme"),
        "{credit}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn byo_endpoint_spawn_drops_inherited_provider_env() {
    let root = scratch("spawn");
    let added = add(
        &params("anthropic-endpoint", "spawn", "https://llm.example.com", "m1", None),
        &sources(&root),
    )
    .unwrap();
    let (mut profile, _) = load(&added.path, "spawn");
    // A resolved value stands in for the Keychain item (no Keychain in tests).
    profile.env.insert("ANTHROPIC_AUTH_TOKEN".into(), "resolved-token".into());
    let cmd = crate::agent::harness_command(
        "spawn",
        &profile,
        &root,
        Some(("claude".into(), vec!["-p".into(), "hi".into()])),
        None,
    )
    .unwrap();
    let envs: Vec<(String, Option<String>)> = cmd
        .as_std()
        .get_envs()
        .map(|(k, v)| {
            (k.to_string_lossy().into_owned(), v.map(|v| v.to_string_lossy().into_owned()))
        })
        .collect();
    let get = |key: &str| envs.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone());
    for key in [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_CUSTOM_HEADERS",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "CLAUDE_CODE_USE_BEDROCK",
        "CLAUDE_CODE_USE_VERTEX",
    ] {
        assert_eq!(get(key), Some(None), "{key} must be removed: {envs:?}");
    }
    assert_eq!(get("ANTHROPIC_BASE_URL"), Some(Some("https://llm.example.com".into())));
    assert_eq!(get("ANTHROPIC_AUTH_TOKEN"), Some(Some("resolved-token".into())));
    assert!(!matches!(get(OWN_ENDPOINT_KEY), Some(Some(_))), "the marker reached the harness");
}

#[test]
fn byo_endpoint_secret_set_stores_through_stdin_and_never_echoes() {
    let root = scratch("secret");
    let src = sources(&root);
    let added = add(
        &params("anthropic-endpoint", "sec", "https://llm.example.com", "m1", Some("old/item")),
        &src,
    )
    .unwrap();
    // The person's own edits to the endpoint profile (a note, an env line): `secret set` must
    // never rewrite them away.
    let edited = format!(
        "# my own note\n{}",
        std::fs::read_to_string(&added.path)
            .unwrap()
            .replace("[env]\n", "[env]\nEXTRA = \"kept\"\n")
    );
    std::fs::write(&added.path, &edited).unwrap();
    let (profile, meta) = load(&added.path, "sec");
    let mut cfg = config("sec", profile, meta);
    let seen = std::sync::Mutex::new(Vec::<(Vec<String>, String)>::new());
    let store = |c: &StoreCommand| -> anyhow::Result<()> {
        seen.lock().unwrap().push((c.argv.clone(), c.stdin.to_string()));
        Ok(())
    };
    // An endpoint's key comes only with its add: `secret set` refuses it, for any env name,
    // stores nothing and leaves the file as it was.
    for key in ["ANTHROPIC_AUTH_TOKEN", OPENAI_KEY_ENV, "OTHER_KEY"] {
        let e = admin::secret_set("sec", key, GOOD_KEY, &cfg, &store).unwrap_err();
        assert!(e.message().contains("endpoint harness") && e.message().contains("--key"), "{e}");
        assert!(!e.message().contains(GOOD_KEY), "{e}");
    }
    assert!(seen.lock().unwrap().is_empty());
    assert_eq!(std::fs::read_to_string(&added.path).unwrap(), edited);

    // Any other harness of the user folder: stored through stdin, and the profile points at it.
    let plain = root.join("harnesses").join("plain.toml");
    std::fs::write(&plain, "schema = 1\nid = \"plain\"\ncommand = \"plain-agent\"\n").unwrap();
    let (profile, meta) = load(&plain, "plain");
    cfg.harnesses.insert("plain".into(), profile);
    cfg.profile_meta.insert("plain".into(), meta);
    let done = admin::secret_set("plain", "ACME_API_KEY", GOOD_KEY, &cfg, &store).unwrap();
    let reply = serde_json::to_value(&done).unwrap();
    assert!(!reply.to_string().contains(GOOD_KEY), "{reply}");
    assert_eq!(reply["profile"], "written", "{reply}");
    let item = crate::harness_secret_ref::reference("plain", "ACME_API_KEY");
    assert_eq!(reply["keychainItem"], json!(item), "{reply}");
    {
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        assert!(seen[0].0.iter().all(|a| !a.contains(GOOD_KEY)), "the value is in argv");
        assert!(seen[0].1.contains(GOOD_KEY), "the value goes on stdin");
    }
    assert!(!std::fs::read_to_string(&plain).unwrap().contains(GOOD_KEY));
    // No such harness (the app's add brings its key itself): nothing is stored.
    assert!(admin::secret_set("new-one", "API_KEY", GOOD_KEY, &cfg, &store).is_err());
    // Not an id: nothing is stored.
    let e = admin::secret_set("Not An Id", "API_KEY", GOOD_KEY, &cfg, &store).unwrap_err();
    assert!(matches!(e, AdminError::Invalid(_)), "{e}");
    assert_eq!(seen.lock().unwrap().len(), 1);
    // A failing store names no value.
    let failing = |_: &StoreCommand| -> anyhow::Result<()> { anyhow::bail!("security failed") };
    let e = admin::secret_set("plain", "ACME_API_KEY", GOOD_KEY, &cfg, &failing).unwrap_err();
    assert!(!e.message().contains(GOOD_KEY), "{e}");
}

#[test]
fn byo_endpoint_several_models_fill_the_picker_and_claude_codes_slots() {
    let root = scratch("models");
    let src = sources(&root);
    // One string with commas (what the app's add sends) and a repeated entry.
    let mut p = params("anthropic-endpoint", "gw", "https://gw.example.com", "big, mid", None);
    p.models.push("small".into());
    p.models.push("mid".into());
    let added = add(&p, &src).unwrap();
    assert!(added.diagnostics.is_empty(), "{:?}", added.diagnostics);
    let (profile, _) = load(&added.path, "gw");
    let ids: Vec<&str> = profile.models.iter().map(|m| m.id()).collect();
    assert_eq!(ids, ["big", "mid", "small"]);
    assert_eq!(profile.model.as_deref(), Some("big"));
    let env = &profile.env;
    assert_eq!(env["ANTHROPIC_MODEL"], "big");
    assert_eq!(env["ANTHROPIC_DEFAULT_OPUS_MODEL"], "big");
    assert_eq!(env["ANTHROPIC_DEFAULT_SONNET_MODEL"], "mid");
    assert_eq!(env["ANTHROPIC_DEFAULT_HAIKU_MODEL"], "small");
    assert_eq!(env["ANTHROPIC_SMALL_FAST_MODEL"], "small");

    // Two models: Haiku takes Sonnet's; one model fills every slot.
    let two = ["a".to_owned(), "b".to_owned()];
    let slots = claude_slots(&two);
    assert_eq!(slots.map(|(_, m)| m), ["a", "b", "b", "b"]);
    let one = ["only".to_owned()];
    let slots = claude_slots(&one);
    assert_eq!(slots.map(|(_, m)| m), ["only"; 4]);

    // OpenCode: every model in provider.byo.models and the picker, the first the default.
    let p =
        params("openai-endpoint", "oc", "http://127.0.0.1:11434/v1", "qwen3,org/coder-7b", None);
    let added = add(&p, &src).unwrap();
    let (profile, _) = load(&added.path, "oc");
    let ids: Vec<&str> = profile.models.iter().map(|m| m.id()).collect();
    assert_eq!(ids, ["byo/qwen3", "byo/org/coder-7b"]);
    assert_eq!(profile.model.as_deref(), Some("byo/qwen3"));
    let config: Value = serde_json::from_str(&profile.env["OPENCODE_CONFIG_CONTENT"]).unwrap();
    let listed = config["provider"]["byo"]["models"].as_object().unwrap();
    let mut keys: Vec<&String> = listed.keys().collect();
    keys.sort();
    assert_eq!(keys, ["org/coder-7b", "qwen3"], "{config}");
    assert_eq!(config["model"], "byo/qwen3", "{config}");

    // A bad id anywhere in the list refuses the add; `*` is filled in before add, never written.
    for list in ["good,two words", "a,{env:HOME}"] {
        let p = params("openai-endpoint", "bad", "https://x.example.com", list, None);
        assert!(matches!(add(&p, &src), Err(AdminError::Invalid(_))), "{list}");
    }
    let p = params("openai-endpoint", "bad", "https://x.example.com", "*", None);
    assert!(matches!(add(&p, &src), Err(AdminError::Invalid(_))));
    assert!(!root.join("harnesses").join("bad.toml").exists());
    let many: Vec<String> = (0..=MAX_MODELS).map(|i| format!("m{i}")).collect();
    assert!(check_models(&many).is_err());
    assert_eq!(check_models(&[" a , *,a ".to_owned()]).unwrap(), ["a", "*"]);
}

#[test]
fn byo_endpoint_add_never_writes_over_a_profile_without_replace() {
    let root = scratch("again");
    let src = sources(&root);
    let mut p = params("openai-endpoint", "again", "https://x.example.com/v1", "m1", None);
    add(&p, &src).unwrap();
    // Another add of the same id (another preset whose name made the same id) is refused and
    // the first profile stays; only an add that asks to replace it writes it again.
    let other = params("openai-endpoint", "again", "https://other.example.com/v1", "m9", None);
    match add(&other, &src) {
        Err(e @ AdminError::Exists(_)) => assert_eq!(e.reason(), Some("harness.exists")),
        r => panic!("{r:?}"),
    }
    let path = root.join("harnesses").join("again.toml");
    assert!(std::fs::read_to_string(&path).unwrap().contains("https://x.example.com/v1"));
    p.replace = true;
    p.models = vec!["m2".into()];
    let added = add(&p, &src).unwrap();
    let (profile, _) = load(&added.path, "again");
    assert_eq!(profile.model.as_deref(), Some("byo/m2"));
}

#[test]
fn byo_endpoint_model_lists_parse_from_every_shape() {
    // OpenAI's and Anthropic's shape.
    let openai =
        r#"{"object":"list","data":[{"id":"qwen3","object":"model"},{"id":"org/coder-7b"}]}"#;
    assert_eq!(parse_models(openai).unwrap(), ["qwen3", "org/coder-7b"]);
    let anthropic =
        r#"{"data":[{"type":"model","id":"big","display_name":"Big"}],"has_more":false}"#;
    assert_eq!(parse_models(anthropic).unwrap(), ["big"]);
    // A local server's own shape: `name` or `model`.
    let local = r#"{"models":[{"name":"llama3:8b","model":"llama3:8b"},{"model":"phi4"}]}"#;
    assert_eq!(parse_models(local).unwrap(), ["llama3:8b", "phi4"]);
    // Repeats, ids the profile may not hold, and non-strings are left out.
    let messy =
        r#"{"data":[{"id":"a"},{"id":"a"},{"id":"two words"},{"id":"${HOME}"},{"id":7},"b"]}"#;
    assert_eq!(parse_models(messy).unwrap(), ["a", "b"]);
    assert!(parse_models("<html>").is_err());
    assert!(parse_models(r#"{"error":"nope"}"#).is_err());
    let many =
        json!({"data": (0..500).map(|i| json!({"id": format!("m{i}")})).collect::<Vec<_>>()});
    assert_eq!(parse_models(&many.to_string()).unwrap().len(), MAX_MODELS);
    // Where each API lists its models.
    assert_eq!(
        models_url(Kind::OpenAi, "http://127.0.0.1:1234/v1/"),
        "http://127.0.0.1:1234/v1/models"
    );
    assert_eq!(
        models_url(Kind::Anthropic, "https://gw.example.com"),
        "https://gw.example.com/v1/models"
    );
    assert_eq!(
        models_url(Kind::Anthropic, "https://gw.example.com/v1"),
        "https://gw.example.com/v1/models"
    );
    // A query stays a query: /models goes on the path.
    assert_eq!(
        models_url(Kind::OpenAi, "https://gw.example.com/openai/v1/?api-version=2026-01-01"),
        "https://gw.example.com/openai/v1/models?api-version=2026-01-01"
    );
    assert_eq!(
        models_url(Kind::Anthropic, "https://gw.example.com?team=a"),
        "https://gw.example.com/v1/models?team=a"
    );
}

#[test]
fn byo_endpoint_model_lists_filter_before_the_cap() {
    let mut rows = (0..MAX_MODELS)
        .map(|i| json!({"id": format!("utility-{i}"), "type": "embedding"}))
        .collect::<Vec<_>>();
    rows.extend([
        json!({"id": "first/chat", "type": "language"}),
        json!({"id": "second/image", "type": "language"}),
        json!({"id": "third/chat"}),
    ]);
    let vercel = json!({"data": rows}).to_string();
    assert_eq!(
        parse_model_list(&vercel, Some("ai-gateway.vercel.sh"), None).unwrap(),
        ["first/chat", "third/chat"]
    );
}

#[test]
fn byo_endpoint_model_lists_accept_together_arrays_and_exclude_non_chat_models() {
    let together = r#"[
        {"id":"org/chat"}, {"id":"org/text-embed-code"}, {"id":"org/text-embedding-3"},
        {"id":"org/Whisper-large"}, {"id":"org/llama-guard"}, {"id":"org/tts-1"},
        {"id":"org/moderation"}, {"id":"org/mistral-ocr"}, {"id":"org/reranker"},
        {"id":"org/image-gen"}, {"id":"org/text-to-video"}, {"id":"org/vision-chat"}
    ]"#;
    assert_eq!(parse_models(together).unwrap(), ["org/chat", "org/vision-chat"]);
    let morph = r#"{"data":[{"id":"morph-v3-fast"},{"id":"morph-v3-large"},{"id":"auto"},{"id":"morph-kimik31"}]}"#;
    assert_eq!(parse_model_list(morph, Some("api.morphllm.com"), None).unwrap(), ["morph-kimik31"]);
}

#[test]
fn byo_endpoint_google_400_reports_a_refused_key_without_returning_the_body() {
    assert_eq!(
        model_list_status_error(400, Some(b"Please pass a valid API key. Details: test-secret")),
        "the endpoint refused the key (HTTP 400)",
    );
    assert_eq!(
        model_list_status_error(400, Some(b"Invalid model")),
        "the endpoint answered HTTP 400 for its model list",
    );
}

#[test]
fn byo_endpoint_opencode_minimax_and_interleaved_reasoning() {
    const MINIMAX_PLAN_BASE: &str = "https://api.minimax.io/anthropic/v1";
    let env = opencode_env("MiniMax", MINIMAX_PLAN_BASE, &["MiniMax-M3.1-Flash".into()], true);
    let config: Value = serde_json::from_str(&env["OPENCODE_CONFIG_CONTENT"]).unwrap();
    assert_eq!(config["provider"]["byo"]["npm"], "@ai-sdk/anthropic");
    assert_eq!(config["provider"]["byo"]["options"]["baseURL"], MINIMAX_PLAN_BASE);
    assert_eq!(models_url(Kind::OpenAi, MINIMAX_PLAN_BASE), "https://api.minimax.io/v1/models");
    for base in ["https://api.deepseek.com", "https://api.moonshot.ai/v1"] {
        let env = opencode_env("Provider", base, &["thinking-model".into()], true);
        let config: Value = serde_json::from_str(&env["OPENCODE_CONFIG_CONTENT"]).unwrap();
        let model = &config["provider"]["byo"]["models"]["thinking-model"];
        assert_eq!(model["interleaved"]["field"], "reasoning_content");
        let mut config = json!({"provider": {"byo": {"options": {"baseURL": base}, "models": {"old": {"name": "old"}}}}}).to_string();
        configure_opencode_session(&mut config, "chat");
        let config: Value = serde_json::from_str(&config).unwrap();
        assert_eq!(
            config["provider"]["byo"]["models"]["old"]["interleaved"]["field"],
            "reasoning_content"
        );
    }
}

/// A one-thread fake `/v1/models` on 127.0.0.1: the list for `Bearer
/// GOOD_KEY` (or any request when `open`), else 401; the auth headers seen.
fn fake_models(open: bool, seen: Arc<std::sync::Mutex<Vec<String>>>) -> u16 {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut line = String::new();
            let _ = reader.read_line(&mut line);
            let path = line.split_whitespace().nth(1).unwrap_or("").to_owned();
            let mut auth = String::new();
            loop {
                let mut header = String::new();
                if reader.read_line(&mut header).is_err() || header.trim_end().is_empty() {
                    break;
                }
                if let Some((name, value)) = header.trim_end().split_once(':') {
                    let name = name.trim().to_ascii_lowercase();
                    if name == "authorization" || name == "x-api-key" {
                        auth = value.trim().to_owned();
                        seen.lock().unwrap().push(format!("{name}: {auth}"));
                    }
                }
            }
            let (status, body) = if path != "/v1/models" {
                ("404 Not Found", "Not Found".to_owned())
            } else if !open && auth != format!("Bearer {GOOD_KEY}") && auth != GOOD_KEY {
                ("401 Unauthorized", r#"{"error":"bad key"}"#.to_owned())
            } else {
                ("200 OK", r#"{"data":[{"id":"served-a"},{"id":"served-b"}]}"#.to_owned())
            };
            let mut stream = stream;
            let _ = write!(
                stream,
                "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
        }
    });
    port
}

#[tokio::test(flavor = "multi_thread")]
async fn byo_endpoint_fetches_the_model_list_and_fills_in_star() {
    let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
    let port = fake_models(false, seen.clone());
    let base = format!("http://127.0.0.1:{port}/v1");
    let t = Duration::from_secs(5);
    assert_eq!(
        fetch_models(Kind::OpenAi, &base, Some(GOOD_KEY), t).await.unwrap(),
        ["served-a", "served-b"]
    );
    // Anthropic: `<base>/v1/models`, the key as a bearer token and x-api-key.
    let root_base = format!("http://127.0.0.1:{port}");
    assert_eq!(
        fetch_models(Kind::Anthropic, &root_base, Some(GOOD_KEY), t).await.unwrap().len(),
        2
    );
    assert!(seen.lock().unwrap().iter().any(|h| h.starts_with("x-api-key")));
    // A refused key, a wrong path and a closed port each say so, never with the key.
    let e = fetch_models(Kind::OpenAi, &base, Some(BAD_KEY), t).await.unwrap_err();
    assert!(e.contains("refused the key") && !e.contains(BAD_KEY), "{e}");
    let e = fetch_models(Kind::OpenAi, &format!("http://127.0.0.1:{port}/api"), None, t)
        .await
        .unwrap_err();
    assert!(e.contains("no model list"), "{e}");
    let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let e = fetch_models(Kind::OpenAi, &format!("http://127.0.0.1:{closed}/v1"), None, t)
        .await
        .unwrap_err();
    assert!(e.contains("not reached"), "{e}");
    // Plain http only to this machine.
    let e = fetch_models(Kind::OpenAi, "http://llm.example.com/v1", None, t).await.unwrap_err();
    assert!(e.contains("https"), "{e}");

    // The add's `*`: typed models first, then the endpoint's, the key read from the item.
    let mut p = params("openai-endpoint", "fetch", &base, "mine,*", Some("byo-test/key"));
    let looked = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let log = looked.clone();
    let fetch_root = scratch("fetch-src");
    let fsrc = sources(&fetch_root);
    admin::fetch_endpoint_models(&mut p, None, &fsrc, move |service, account| {
        log.lock().unwrap().push(format!("{service}/{}", account.unwrap_or("")));
        Ok(GOOD_KEY.to_owned())
    })
    .await
    .unwrap();
    assert_eq!(p.models, ["mine", "served-a", "served-b"]);
    assert_eq!(*looked.lock().unwrap(), ["byo-test/key"]);
    let root = scratch("fetch");
    let added = add(&p, &sources(&root)).unwrap();
    let (profile, _) = load(&added.path, "fetch");
    assert_eq!(profile.models.len(), 3);
    // No key in the Keychain: asked without one; the endpoint's refusal is the error.
    let mut p = params("openai-endpoint", "fetch", &base, "*", None);
    let e = admin::fetch_endpoint_models(&mut p, None, &fsrc, |_, _| Err("not found".into()))
        .await
        .unwrap_err();
    assert!(e.message().contains("refused the key"), "{e}");
    // A keyless local server answers without one.
    let open = fake_models(true, Arc::new(std::sync::Mutex::new(Vec::new())));
    let mut p =
        params("openai-endpoint", "local", &format!("http://127.0.0.1:{open}/v1"), "*", None);
    admin::fetch_endpoint_models(&mut p, None, &fsrc, |_, _| Err("not found".into()))
        .await
        .unwrap();
    assert_eq!(p.models, ["served-a", "served-b"]);
    // Without `*` nothing is asked.
    let mut p = params("openai-endpoint", "x", "http://127.0.0.1:9/v1", "m", None);
    admin::fetch_endpoint_models(&mut p, None, &fsrc, |_, _| panic!("no lookup")).await.unwrap();
    assert_eq!(p.models, ["m"]);
    // The key the add brings is used as is: no Keychain lookup.
    let mut p = params("openai-endpoint", "fetch", &base, "*", None);
    admin::fetch_endpoint_models(&mut p, Some(GOOD_KEY), &fsrc, |_, _| panic!("no lookup"))
        .await
        .unwrap();
    assert_eq!(p.models, ["served-a", "served-b"]);
}

/// Added to `written` once the fake is done writing (far past any byte count).
const DONE: usize = 1 << 40;

/// A fake `/v1/models` that answers 200 with a body past the cap: chunked (no
/// length), or with a declared length past it and nothing after; the bytes it
/// managed to write, for the reader's stop.
fn fake_huge_models(declared: bool) -> (u16, Arc<AtomicUsize>) {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let written = Arc::new(AtomicUsize::new(0));
    let count = written.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).is_err() || line.trim_end().is_empty() {
                    break;
                }
            }
            let mut stream = stream;
            if declared {
                let _ = write!(
                    stream,
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
                    MAX_LIST_BYTES * 4
                );
                continue;
            }
            let _ = write!(
                stream,
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ntransfer-encoding: chunked\r\n\r\n"
            );
            let chunk = vec![b' '; 64 * 1024];
            // Up to sixteen times the cap (more than the cap and every socket buffer between); a
            // reader that stops at the cap closes the socket, and a write fails first.
            for _ in 0..(MAX_LIST_BYTES * 16 / chunk.len()) {
                if write!(stream, "{:x}\r\n", chunk.len()).is_err()
                    || stream.write_all(&chunk).is_err()
                    || stream.write_all(b"\r\n").is_err()
                {
                    break;
                }
                count.fetch_add(chunk.len(), Ordering::SeqCst);
            }
            let _ = stream.write_all(b"0\r\n\r\n");
            // Done writing: `written` holds what went out before the reader closed.
            count.fetch_add(DONE, Ordering::SeqCst);
        }
    });
    (port, written)
}

#[tokio::test(flavor = "multi_thread")]
async fn byo_endpoint_a_model_list_past_the_cap_is_refused_while_it_streams() {
    let t = Duration::from_secs(10);
    let (port, written) = fake_huge_models(false);
    let e = fetch_models(Kind::OpenAi, &format!("http://127.0.0.1:{port}/v1"), None, t)
        .await
        .unwrap_err();
    assert!(e.contains("too large"), "{e}");
    // The reader stopped near the cap, not after the whole body: the writer's next writes failed.
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while written.load(Ordering::SeqCst) < DONE && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    let sent = written.load(Ordering::SeqCst);
    assert!(sent >= DONE, "the writer never finished");
    assert!(sent - DONE < MAX_LIST_BYTES * 16, "the whole body was read");
    // A declared length past the cap is refused before any of the body is read.
    let (port, _) = fake_huge_models(true);
    let e = fetch_models(Kind::OpenAi, &format!("http://127.0.0.1:{port}/v1"), None, t)
        .await
        .unwrap_err();
    assert!(e.contains("too large"), "{e}");
}

// ------------------------------------------------- doctor's hello turn

/// A one-thread fake Anthropic Messages API on 127.0.0.1: 200 with "OK" for
/// `Bearer GOOD_KEY` and model `good-model`, else Anthropic's 401 or 404.
fn fake_endpoint(hits: Arc<AtomicUsize>) -> u16 {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            hits.fetch_add(1, Ordering::SeqCst);
            let _ = answer(stream);
        }
    });
    port
}

fn answer(stream: std::net::TcpStream) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut line = String::new();
    reader.read_line(&mut line)?;
    let path = line.split_whitespace().nth(1).unwrap_or("").to_owned();
    let (mut length, mut auth) = (0usize, String::new());
    loop {
        let mut header = String::new();
        reader.read_line(&mut header)?;
        let header = header.trim_end();
        if header.is_empty() {
            break;
        }
        if let Some((name, value)) = header.split_once(':') {
            match name.trim().to_ascii_lowercase().as_str() {
                "content-length" => length = value.trim().parse().unwrap_or(0),
                "authorization" => auth = value.trim().to_owned(),
                _ => {}
            }
        }
    }
    let mut body = vec![0u8; length];
    reader.read_exact(&mut body)?;
    let request: Value = serde_json::from_slice(&body).unwrap_or(Value::Null);
    let (status, reply) = if path != "/v1/messages" {
        ("404 Not Found", "Not Found".to_owned())
    } else if auth != format!("Bearer {GOOD_KEY}") {
        (
            "401 Unauthorized",
            json!({"type": "error", "error": {"type": "authentication_error", "message": "invalid x-api-key"}}).to_string(),
        )
    } else if request["model"] != "good-model" {
        (
            "404 Not Found",
            json!({"type": "error", "error": {"type": "not_found_error", "message": format!("model: {}", request["model"])}}).to_string(),
        )
    } else {
        (
            "200 OK",
            json!({"id": "msg_1", "type": "message", "role": "assistant", "model": "good-model",
                "content": [{"type": "text", "text": "OK"}], "stop_reason": "end_turn",
                "usage": {"input_tokens": 5, "output_tokens": 1}})
            .to_string(),
        )
    };
    let mut stream = stream;
    write!(
        stream,
        "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{reply}",
        reply.len()
    )?;
    stream.flush()
}

/// The fake `claude`, copied executable into `root`.
fn fake_claude(root: &Path) -> PathBuf {
    let path = root.join("claude");
    crate::test_exec::write_executable(&path, std::fs::read(fake_claude_script()).unwrap());
    path
}

/// A config with one endpoint harness `byo` on the fake claude.
fn endpoint_config(root: &Path, url: &str, model: &str) -> Config {
    let mut p = params("anthropic-endpoint", "byo", url, model, Some("byo-test/key"));
    p.replace = true;
    let added = add(&p, &sources(root)).unwrap();
    let (mut profile, meta) = load(&added.path, "byo");
    profile.argv[0] = fake_claude(root).to_string_lossy().into_owned();
    config("byo", profile, meta)
}

fn options(key: &'static str, prompt: bool) -> DoctorOptions {
    DoctorOptions {
        folder: None,
        prompt,
        timeout: Duration::from_secs(30),
        lookup_env: Box::new(|_| None),
        lookup_keychain: Box::new(move |service, account| match (service, account) {
            ("byo-test", Some("key")) => Ok(key.to_owned()),
            _ => Err("not found".into()),
        }),
        extra_env: Default::default(),
    }
}

fn step<'a>(report: &'a DoctorReport, name: &str) -> &'a Step {
    report
        .steps
        .iter()
        .find(|s| s.step == name)
        .unwrap_or_else(|| panic!("no step {name}: {}", report.text()))
}

#[tokio::test(flavor = "multi_thread")]
async fn byo_endpoint_doctor_runs_a_real_turn_and_names_the_fix() {
    let root = scratch("doctor");
    let hits = Arc::new(AtomicUsize::new(0));
    let port = fake_endpoint(hits.clone());
    let url = format!("http://127.0.0.1:{port}");

    // The right key and model: the turn answers.
    let cfg = endpoint_config(&root, &url, "good-model");
    let report = doctor(&cfg, "byo", &options(GOOD_KEY, true)).await;
    assert!(report.ok, "{}", report.text());
    assert_eq!(step(&report, "prompt").status, StepStatus::Pass, "{}", report.text());
    assert_eq!(report.reply.as_deref(), Some("OK"), "{}", report.text());
    assert!(hits.load(Ordering::SeqCst) >= 1);

    // A wrong key: the fix says so, and the key the harness printed is masked.
    let report = doctor(&cfg, "byo", &options(BAD_KEY, true)).await;
    assert!(!report.ok, "{}", report.text());
    let prompt = step(&report, "prompt");
    assert_eq!(prompt.status, StepStatus::Fail, "{}", report.text());
    assert!(prompt.fix.as_deref().unwrap_or("").contains("check the key"), "{}", report.text());
    let json = serde_json::to_string(&report).unwrap();
    let wire = admin::doctor_value(&report).to_string();
    for text in [&json, &wire, &report.text()] {
        assert!(!text.contains(BAD_KEY), "the key leaked: {text}");
    }
    assert!(json.contains("***"), "the printed key was not masked: {json}");

    // A model the endpoint does not have.
    let cfg = endpoint_config(&root, &url, "missing-model");
    let report = doctor(&cfg, "byo", &options(GOOD_KEY, true)).await;
    let prompt = step(&report, "prompt");
    assert_eq!(prompt.status, StepStatus::Fail, "{}", report.text());
    assert!(prompt.fix.as_deref().unwrap_or("").contains("no longer offered"), "{}", report.text());

    // Nothing listens at the base URL.
    let dead = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let dead_url = format!("http://127.0.0.1:{}", dead.local_addr().unwrap().port());
    drop(dead);
    let cfg = endpoint_config(&root, &dead_url, "good-model");
    let report = doctor(&cfg, "byo", &options(GOOD_KEY, true)).await;
    let prompt = step(&report, "prompt");
    assert_eq!(prompt.status, StepStatus::Fail, "{}", report.text());
    assert!(
        prompt.fix.as_deref().unwrap_or("").contains("check the base URL"),
        "{}",
        report.text()
    );

    // Without the prompt nothing reaches the endpoint.
    let cfg = endpoint_config(&root, &url, "good-model");
    let before = hits.load(Ordering::SeqCst);
    let report = doctor(&cfg, "byo", &options(GOOD_KEY, false)).await;
    assert!(report.ok, "{}", report.text());
    assert_eq!(step(&report, "prompt").status, StepStatus::Skip, "{}", report.text());
    assert_eq!(hits.load(Ordering::SeqCst), before);
}

/// A store that records each (account argv, stdin) and may fail.
/// The account (item name) a store command writes, from its argv and stdin. On macOS argv is only
/// `security -i` and the item is the `-a` word of the stdin line; elsewhere it is the word after
/// `account` in `secret-tool store`'s argv. The tests ran only the second shape and so failed on
/// every Mac (the item is never in a Mac's argv).
fn stored_account(argv: &[String], stdin: &str) -> Option<String> {
    if argv == ["/usr/bin/security", "-i"] {
        let rest = stdin.strip_prefix("add-generic-password ")?.split_once(" -a \"")?.1;
        Some(rest.split_once('"')?.0.to_owned())
    } else {
        let at = argv.iter().position(|a| a == "account")?;
        argv.get(at + 1).cloned()
    }
}

fn recording(
    fail: bool,
) -> (Arc<std::sync::Mutex<Vec<String>>>, impl Fn(&StoreCommand) -> anyhow::Result<()> + Sync) {
    let log = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let seen = log.clone();
    (log, move |c: &StoreCommand| {
        if fail {
            anyhow::bail!("the store is locked");
        }
        seen.lock().unwrap().push(format!("{} | {}", c.argv.join(" "), &*c.stdin));
        Ok(())
    })
}

#[test]
fn byo_endpoint_concurrent_adds_of_one_id_store_one_key_under_its_own_profile() {
    let root = scratch("race");
    let src = sources(&root);
    let (log, store) = recording(false);
    let keys = ["sk-race-first-1a2b3c", "sk-race-second-4d5e6f"];
    let barrier = std::sync::Barrier::new(keys.len());
    let results: Vec<_> = std::thread::scope(|s| {
        let handles: Vec<_> = keys
            .iter()
            .map(|key| {
                let (src, store, barrier) = (&src, &store, &barrier);
                s.spawn(move || {
                    let p =
                        params("openai-endpoint", "race", "https://api.example.com/v1", "m", None);
                    barrier.wait();
                    admin::add_endpoint_keyed(
                        &p,
                        src,
                        &admin::EndpointKey { value: Some(key), store, ..admin::EndpointKey::NONE },
                    )
                    .map(|_| *key)
                })
            })
            .collect();
        handles.into_iter().map(|h| h.join().unwrap()).collect()
    });
    // Exactly one wins; the other is refused before its key is stored.
    let won: Vec<&str> = results.iter().filter_map(|r| r.as_ref().ok().copied()).collect();
    assert_eq!(won.len(), 1, "{results:?}");
    assert!(
        results.iter().any(
            |r| matches!(r, Err(e @ AdminError::Exists(_)) if e.reason() == Some("harness.exists"))
        ),
        "{results:?}"
    );
    let log = log.lock().unwrap();
    assert_eq!(log.len(), 1, "{log:?}");
    assert!(log[0].contains(won[0]) && log[0].contains("race/CMUX_BYO_API_KEY"), "{log:?}");
    // The surviving profile names that one item: its own, by id.
    let (profile, _) = load(&root.join("harnesses").join("race.toml"), "race");
    let account = own_account(&profile, "race", OPENAI_KEY_ENV);
    assert!(log[0].contains(&account), "{log:?}");

    // An id another source has (a built-in) is refused too, before any key is stored.
    let (log, store) = recording(false);
    let p = params("openai-endpoint", "claude", "https://api.example.com/v1", "m", None);
    let taken = |id: &str| id == "claude";
    let e = admin::add_endpoint_keyed(
        &p,
        &src,
        &admin::EndpointKey { value: Some(keys[0]), store: &store, taken: &taken },
    )
    .unwrap_err();
    assert_eq!(e.reason(), Some("harness.exists"), "{e}");
    assert!(log.lock().unwrap().is_empty());
    assert!(!root.join("harnesses").join("claude.toml").exists());
}

#[test]
fn byo_endpoint_a_keyed_add_keeps_or_rolls_back_its_profile() {
    let root = scratch("keyed");
    let src = sources(&root);
    let path = root.join("harnesses").join("team.toml");
    // A key and a keychainItem together are refused (the key goes in the profile's own item).
    let (_, store) = recording(false);
    let mut p = params("openai-endpoint", "team", "https://api.example.com/v1", "m", Some("x/y"));
    let e = admin::add_endpoint_keyed(
        &p,
        &src,
        &admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE },
    )
    .unwrap_err();
    assert!(matches!(e, AdminError::Invalid(_)), "{e}");
    // A store that fails: no profile is left that names a key that is not there.
    p.keychain_item = None;
    let (_, failing) = recording(true);
    let e = admin::add_endpoint_keyed(
        &p,
        &src,
        &admin::EndpointKey { value: Some(GOOD_KEY), store: &failing, ..admin::EndpointKey::NONE },
    )
    .unwrap_err();
    assert!(e.message().contains("not stored") && !e.message().contains(GOOD_KEY), "{e}");
    assert!(!path.exists());
    // A profile an older app wrote names `.../API_KEY`: a replace without a key (same URL) keeps
    // that item.
    add(&params("openai-endpoint", "team", "https://api.example.com/v1", "m", Some("x/y")), &src)
        .unwrap();
    let text =
        std::fs::read_to_string(&path).unwrap().replace("\"x/y\"", "\"cmux-harness/team/API_KEY\"");
    std::fs::write(&path, text).unwrap();
    p.replace = true;
    p.models = vec!["m2".into()];
    add(&p, &src).unwrap();
    let (profile, _) = load(&path, "team");
    assert_eq!(profile.env[OPENAI_KEY_ENV], "${keychain:cmux-harness/team/API_KEY}");
    assert_eq!(profile.model.as_deref(), Some("byo/m2"));
    // A replace whose store fails puts the profile back as it was.
    let before = std::fs::read_to_string(&path).unwrap();
    p.models = vec!["m3".into()];
    admin::add_endpoint_keyed(
        &p,
        &src,
        &admin::EndpointKey { value: Some(GOOD_KEY), store: &failing, ..admin::EndpointKey::NONE },
    )
    .unwrap_err();
    assert_eq!(std::fs::read_to_string(&path).unwrap(), before);
}

#[tokio::test(flavor = "multi_thread")]
async fn byo_endpoint_a_keyless_endpoint_names_no_key_and_its_env_resolves() {
    let root = scratch("keyless");
    let src = sources(&root);
    let p = params("openai-endpoint", "local", "http://127.0.0.1:11434/v1", "qwen3", None);
    let added = add(&p, &src).unwrap();
    let text = std::fs::read_to_string(&added.path).unwrap();
    assert!(!text.contains("keychain ="), "{text}");
    let (mut profile, meta) = load(&added.path, "local");
    assert!(!profile.env.contains_key(OPENAI_KEY_ENV), "{:?}", profile.env);
    // Any program that is there: the env step comes after the command step.
    profile.argv[0] = fake_claude(&root).to_string_lossy().into_owned();
    let inline: Value = serde_json::from_str(&profile.env["OPENCODE_CONFIG_CONTENT"]).unwrap();
    // No apiKey at all: a CMUX_BYO_API_KEY in some env (the daemon's, a login shell's) never
    // reaches a keyless endpoint.
    assert!(inline["provider"]["byo"]["options"].get("apiKey").is_none(), "{inline}");
    // The doctor's env step (what startup resolves) passes with no Keychain at all.
    let cfg = config("local", profile, meta);
    let mut opts = options(GOOD_KEY, false);
    opts.lookup_keychain = Box::new(|_, _| Err("no Keychain".into()));
    let report = doctor(&cfg, "local", &opts).await;
    assert_eq!(step(&report, "env").status, StepStatus::Pass, "{}", report.text());
}

#[tokio::test(flavor = "multi_thread")]
async fn byo_endpoint_a_removed_endpoints_key_is_deleted_and_never_reused_by_a_fresh_add() {
    let root = scratch("stale");
    let src = sources(&root);
    let home = root.join("home");
    let (log, store) = recording(false);
    let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
    let added = admin::add_endpoint_keyed(
        &p,
        &src,
        &admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE },
    )
    .unwrap();
    let (profile, meta) = load(&added.path, "team");
    let cfg = config("team", profile, meta);
    // A remove that forgets the key (a caller dropping its own add for good): this id's own item goes too.
    let forgot = std::sync::Mutex::new(Vec::<Vec<String>>::new());
    let forget = |c: &StoreCommand| -> anyhow::Result<()> {
        assert!(c.stdin.is_empty());
        forgot.lock().unwrap().push(c.argv.clone());
        Ok(())
    };
    admin::remove("team", &cfg, &src, &home, Some(&forget)).unwrap();
    let forgot = forgot.into_inner().unwrap();
    assert_eq!(forgot.len(), 1, "{forgot:?}");
    assert!(forgot[0].iter().any(|a| a.starts_with("team/CMUX_BYO_API_KEY.")), "{forgot:?}");
    assert!(forgot[0].iter().all(|a| !a.contains(GOOD_KEY)));
    // A fresh add of the same id without a key (another URL) names no item, even if one were left,
    // and its `*` is asked for without any key: no lookup at all.
    let mut fresh = params("openai-endpoint", "team", "http://127.0.0.1:9/v1", "m2", None);
    let added = admin::add_endpoint_keyed(&fresh, &src, &admin::EndpointKey::NONE).unwrap();
    let (profile, _) = load(&added.path, "team");
    assert!(!profile.env.contains_key(OPENAI_KEY_ENV), "{:?}", profile.env);
    let open = fake_models(true, Arc::new(std::sync::Mutex::new(Vec::new())));
    fresh.base_url = Some(format!("http://127.0.0.1:{open}/v1"));
    fresh.models = vec!["*".into()];
    admin::fetch_endpoint_models(&mut fresh, None, &src, |_, _| panic!("a fresh add read a key"))
        .await
        .unwrap();
    assert_eq!(fresh.models, ["served-a", "served-b"]);
    assert_eq!(log.lock().unwrap().len(), 1);
    // A profile that is not an endpoint, or an item outside this id's space: nothing deleted.
    let other =
        "schema = 1\nid = \"x\"\ncommand = \"x\"\n[env]\nK = { keychain = \"cmux-harness/x/K\" }\n";
    std::fs::write(root.join("harnesses").join("x.toml"), other).unwrap();
    let none = |_: &StoreCommand| -> anyhow::Result<()> { panic!("deleted a key it does not own") };
    admin::remove("x", &Config::default(), &src, &home, Some(&none)).unwrap();
}

#[test]
fn byo_endpoint_adds_wait_on_an_os_lock_other_processes_share() {
    let root = scratch("flock");
    let src = sources(&root);
    let dir = root.join("harnesses");
    std::fs::create_dir_all(&dir).unwrap();
    // Another process (here: another open file) holds the add lock.
    let held = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(".endpoint-add.lock"))
        .unwrap();
    held.lock().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let src2 = src.clone();
    let worker = std::thread::spawn(move || {
        let p = params("openai-endpoint", "locked", "https://api.example.com/v1", "m", None);
        let r = admin::add_endpoint_keyed(&p, &src2, &admin::EndpointKey::NONE).map(|a| a.id);
        tx.send(r).unwrap();
    });
    assert!(
        rx.recv_timeout(Duration::from_millis(300)).is_err(),
        "the add did not wait for the lock"
    );
    assert!(!dir.join("locked.toml").exists());
    held.unlock().unwrap();
    assert_eq!(rx.recv_timeout(Duration::from_secs(10)).unwrap().unwrap(), "locked");
    worker.join().unwrap();
}

#[test]
fn byo_endpoint_a_remove_and_an_add_of_one_id_never_leave_a_profile_without_its_key() {
    // A form's cleanup removes `team` while another add of `team` (with a new key) runs: the remove
    // and the add take the same OS lock, so the remove never deletes the key of an add that came
    // between its move and its deletion.
    for round in 0..20 {
        let root = scratch(&format!("rmrace{round}"));
        let src = sources(&root);
        let home = root.join("home");
        let events = std::sync::Mutex::new(Vec::<&'static str>::new());
        let store = |_: &StoreCommand| -> anyhow::Result<()> {
            events.lock().unwrap().push("store");
            Ok(())
        };
        let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
        let first = admin::add_endpoint_keyed(
            &p,
            &src,
            &admin::EndpointKey {
                value: Some(GOOD_KEY),
                store: &store,
                ..admin::EndpointKey::NONE
            },
        )
        .unwrap();
        let (profile, meta) = load(&first.path, "team");
        let cfg = config("team", profile, meta);
        let forget = |_: &StoreCommand| -> anyhow::Result<()> {
            events.lock().unwrap().push("delete");
            Ok(())
        };
        let barrier = std::sync::Barrier::new(2);
        let path = first.path.clone();
        std::thread::scope(|s| {
            s.spawn(|| {
                barrier.wait();
                let _ = admin::remove("team", &cfg, &src, &home, Some(&forget));
            });
            s.spawn(|| {
                barrier.wait();
                let p = params("openai-endpoint", "team", "https://two.example.com/v1", "m", None);
                let _ = admin::add_endpoint_keyed(
                    &p,
                    &src,
                    &admin::EndpointKey {
                        value: Some(BAD_KEY),
                        store: &store,
                        ..admin::EndpointKey::NONE
                    },
                );
            });
        });
        let events = events.into_inner().unwrap();
        // Either the add came first (refused: the profile was there) and the remove then took it
        // and its key, or the remove came first and the add's profile and key both stand.
        if path.exists() {
            assert_eq!(
                events.last(),
                Some(&"store"),
                "round {round}: a profile whose key was deleted: {events:?}"
            );
            assert!(std::fs::read_to_string(&path).unwrap().contains("two.example.com"));
        } else {
            assert_eq!(events.last(), Some(&"delete"), "round {round}: {events:?}");
        }
    }
}

#[test]
fn byo_endpoint_an_add_never_writes_over_another_sources_id_even_with_replace() {
    let root = scratch("othersrc");
    let src = sources(&root);
    let (log, store) = recording(false);
    let taken = |id: &str| id == "corp";
    let mut p = params("openai-endpoint", "corp", "https://api.example.com/v1", "m", None);
    p.replace = true;
    let e = admin::add_endpoint_keyed(
        &p,
        &src,
        &admin::EndpointKey { value: Some(GOOD_KEY), store: &store, taken: &taken },
    )
    .unwrap_err();
    assert_eq!(e.reason(), Some("harness.exists"), "{e}");
    assert!(e.message().contains("another source"), "{e}");
    assert!(log.lock().unwrap().is_empty());
    assert!(!root.join("harnesses").join("corp.toml").exists());
}

#[test]
fn byo_endpoint_remove_then_undo_brings_back_a_working_endpoint_with_its_key() {
    let root = scratch("undo");
    let src = sources(&root);
    let home = root.join("home");
    let (log, store) = recording(false);
    let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
    let key =
        admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE };
    let added = admin::add_endpoint_keyed(&p, &src, &key).unwrap();
    assert_eq!(log.lock().unwrap().len(), 1);
    let (profile, meta) = load(&added.path, "team");
    let original = meta.credential_instance.clone().unwrap();
    let cfg = config("team", profile, meta);
    // Settings' Remove (with Undo): the profile goes to the backups, the key stays in the Keychain.
    let removed = admin::remove("team", &cfg, &src, &home, None).unwrap();
    assert!(!added.path.exists());
    let backup = std::fs::read_to_string(admin::backup_dir(&home).join(&removed.backup)).unwrap();
    assert!(!backup.contains(GOOD_KEY), "plaintext in a backup");
    assert!(backup.contains("cmux-harness/team/CMUX_BYO_API_KEY"), "{backup}");
    // Undo: the same profile, and its env resolves the key from the item that stayed.
    let restored = admin::restore(&removed.backup, &src, &home).unwrap();
    let (profile, meta) = load(&restored.path, "team");
    assert_ne!(meta.credential_instance.unwrap(), original);
    let mut env = profile.env.clone();
    let own = own_account(&profile, "team", OPENAI_KEY_ENV);
    assert!(log.lock().unwrap()[0].contains(&own), "Undo names another item than was stored");
    profiles::resolve_env_refs(&mut env, &|_| None, &|service, account| match (service, account) {
        ("cmux-harness", Some(a)) if a == own => Ok(GOOD_KEY.to_owned()),
        _ => Err("not found".into()),
    })
    .unwrap();
    assert_eq!(env.get(OPENAI_KEY_ENV).map(String::as_str), Some(GOOD_KEY));
    // The key was stored once and never deleted on the way.
    assert_eq!(log.lock().unwrap().len(), 1);
}

#[test]
fn byo_endpoint_a_taken_id_is_refused_before_the_models_read() {
    let root = scratch("idfirst");
    let src = sources(&root);
    let (_, store) = recording(false);
    let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
    let key =
        admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE };
    admin::add_endpoint_keyed(&p, &src, &key).unwrap();
    // A `*` add of that id (whose models read could fail some other way) is `exists` first.
    let mut again = params("openai-endpoint", "team", "http://127.0.0.1:9/v1", "*", None);
    let refused = admin::endpoint_id_free(&again, &src, &|_| false).unwrap_err();
    assert!(matches!(refused, AdminError::Exists(_)), "{refused:?}");
    // Another source's id, `replace` or not.
    let other = params("openai-endpoint", "builtin", "http://127.0.0.1:9/v1", "*", None);
    assert!(matches!(
        admin::endpoint_id_free(&other, &src, &|id| id == "builtin").unwrap_err(),
        AdminError::Exists(_)
    ));
    // This folder's own file with `replace`, and a free id, pass.
    again.replace = true;
    admin::endpoint_id_free(&again, &src, &|_| false).unwrap();
    let free = params("openai-endpoint", "fresh", "http://127.0.0.1:9/v1", "*", None);
    admin::endpoint_id_free(&free, &src, &|_| false).unwrap();
}

#[test]
fn byo_endpoint_a_key_that_cannot_be_deleted_is_reported_never_claimed_gone() {
    use std::os::unix::fs::PermissionsExt;
    let root = scratch("forget-fails");
    let src = sources(&root);
    let home = root.join("home");
    let (_, store) = recording(false);
    let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
    let key =
        admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE };
    let added = admin::add_endpoint_keyed(&p, &src, &key).unwrap();
    let (profile, meta) = load(&added.path, "team");
    let cfg = config("team", profile, meta);
    let refuse = |_: &StoreCommand| -> anyhow::Result<()> {
        anyhow::bail!("security failed (exit status: 51)")
    };
    let removed = admin::remove("team", &cfg, &src, &home, Some(&refuse)).unwrap();
    // The profile is gone (Undo works), and the answer says the key stayed, with the reason.
    assert!(!added.path.exists());
    assert_eq!(removed.key_error.as_deref(), Some("security failed (exit status: 51)"));
    assert_eq!(
        removed.key_warning().as_deref(),
        Some(
            "removed team, but its key could not be deleted from Keychain: security failed (exit status: 51)"
        )
    );
    let json = serde_json::to_value(&removed).unwrap();
    assert_eq!(json["keyError"], json!("security failed (exit status: 51)"));
    assert!(!json.to_string().contains(GOOD_KEY));
    // A delete that worked says nothing, and a remove that keeps the key (Undo) deletes nothing.
    let added = admin::add_endpoint_keyed(&p, &src, &key).unwrap();
    let (profile, meta) = load(&added.path, "team");
    let cfg = config("team", profile, meta);
    let removed = admin::remove("team", &cfg, &src, &home, Some(&|_| Ok(()))).unwrap();
    assert!(removed.key_error.is_none() && removed.key_warning().is_none());
    assert!(serde_json::to_value(&removed).unwrap().get("keyError").is_none());
    let added = admin::add_endpoint_keyed(&p, &src, &key).unwrap();
    let (profile, meta) = load(&added.path, "team");
    let cfg = config("team", profile, meta);
    let kept = admin::remove("team", &cfg, &src, &home, None).unwrap();
    assert!(kept.key_error.is_none());
    // run_delete: an item already gone (`security` exits 44) is fine; any other failure is not.
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let script = |name: &str, code: i32| {
        let path = bin.join(name);
        std::fs::write(&path, format!("#!/bin/sh\nexit {code}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        StoreCommand { argv: vec![path.display().to_string()], stdin: Default::default() }
    };
    use crate::harness_secret::run_delete;
    run_delete(&script("security", 44)).unwrap();
    run_delete(&script("security", 0)).unwrap();
    let failed = run_delete(&script("security", 51)).unwrap_err().to_string();
    assert!(failed.contains("failed"), "{failed}");
    // Exit 44 means "not found" only for `security`.
    std::fs::remove_file(bin.join("security")).unwrap();
    assert!(run_delete(&script("secret-tool", 44)).is_err());
}

#[test]
fn byo_endpoint_restore_waits_on_the_add_lock() {
    let root = scratch("restorelock");
    let src = sources(&root);
    let home = root.join("home");
    let dir = root.join("harnesses");
    let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
    let added = admin::add_endpoint_keyed(&p, &src, &admin::EndpointKey::NONE).unwrap();
    let (profile, meta) = load(&added.path, "team");
    let cfg = config("team", profile, meta);
    let removed = admin::remove("team", &cfg, &src, &home, None).unwrap();
    // An add (here: another open file) holds the lock: the restore waits for it.
    let held = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(".endpoint-add.lock"))
        .unwrap();
    held.lock().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let (src2, home2, backup) = (src.clone(), home.clone(), removed.backup.clone());
    let worker = std::thread::spawn(move || {
        tx.send(admin::restore(&backup, &src2, &home2).map(|r| r.id)).unwrap();
    });
    assert!(
        rx.recv_timeout(Duration::from_millis(300)).is_err(),
        "the restore did not wait for the lock"
    );
    assert!(!dir.join("team.toml").exists());
    held.unlock().unwrap();
    assert_eq!(rx.recv_timeout(Duration::from_secs(10)).unwrap().unwrap(), "team");
    worker.join().unwrap();
}

#[test]
fn byo_endpoint_a_user_file_another_source_overrides_is_refused_even_with_replace() {
    let root = scratch("stalefile");
    let src = sources(&root);
    let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
    let added = admin::add_endpoint_keyed(&p, &src, &admin::EndpointKey::NONE).unwrap();
    let (profile, meta) = load(&added.path, "team");
    // The folder's own file: not taken elsewhere, so `replace` writes it again.
    let own = config("team", profile.clone(), meta.clone());
    let plain = profile.clone();
    let mut again = params("openai-endpoint", "team", "https://two.example.com/v1", "m", None);
    again.replace = true;
    admin::endpoint_id_free(&again, &src, &admin::taken_elsewhere(&own, &src)).unwrap();
    // A managed profile of that id wins over the (now stale) user file: refused, `replace` or not.
    let managed = config(
        "team",
        profile,
        ProfileMeta {
            source: ProfileSource::Managed,
            source_path: root.join("managed.toml").display().to_string(),
            ..meta
        },
    );
    let refused =
        admin::endpoint_id_free(&again, &src, &admin::taken_elsewhere(&managed, &src)).unwrap_err();
    assert!(matches!(refused, AdminError::Exists(_)), "{refused:?}");
    let key = admin::EndpointKey {
        taken: &admin::taken_elsewhere(&managed, &src),
        ..admin::EndpointKey::NONE
    };
    assert!(matches!(
        admin::add_endpoint_keyed(&again, &src, &key).unwrap_err(),
        AdminError::Exists(_)
    ));
    // A built-in (no profile file at all) is taken too.
    let mut builtin = Config::default();
    builtin.harnesses.insert("opencode".into(), plain);
    assert!(admin::taken_elsewhere(&builtin, &src)("opencode"));
    assert!(!admin::taken_elsewhere(&builtin, &src)("free"));
}

#[test]
fn byo_endpoint_no_reader_sees_a_profile_before_its_key_is_stored() {
    let root = scratch("keyfirst");
    let src = sources(&root);
    let path = root.join("harnesses").join("team.toml");
    // A fresh add: while the (slow) store runs, there is no profile to load.
    let seen = std::sync::Mutex::new(Vec::<bool>::new());
    let store = |_: &StoreCommand| -> anyhow::Result<()> {
        seen.lock().unwrap().push(path.exists());
        Ok(())
    };
    let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
    let key =
        admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE };
    admin::add_endpoint_keyed(&p, &src, &key).unwrap();
    assert_eq!(*seen.lock().unwrap(), [false]);
    assert!(path.exists());
    // A replace at another URL: while its key is stored, readers still see the old profile (old URL).
    let mut again = params("openai-endpoint", "team", "https://two.example.com/v1", "m", None);
    again.replace = true;
    let during = std::sync::Mutex::new(String::new());
    let store = |c: &StoreCommand| -> anyhow::Result<()> {
        if !c.stdin.is_empty() {
            *during.lock().unwrap() = std::fs::read_to_string(&path).unwrap();
        }
        Ok(())
    };
    let key =
        admin::EndpointKey { value: Some(BAD_KEY), store: &store, ..admin::EndpointKey::NONE };
    admin::add_endpoint_keyed(&again, &src, &key).unwrap();
    let during = during.into_inner().unwrap();
    assert!(during.contains("one.example.com") && !during.contains("two.example.com"), "{during}");
    assert!(std::fs::read_to_string(&path).unwrap().contains("two.example.com"));
    // A store that fails publishes nothing.
    let fresh = params("openai-endpoint", "other", "https://one.example.com/v1", "m", None);
    let (_, refuse) = recording(true);
    let key =
        admin::EndpointKey { value: Some(GOOD_KEY), store: &refuse, ..admin::EndpointKey::NONE };
    assert!(admin::add_endpoint_keyed(&fresh, &src, &key).is_err());
    assert!(!root.join("harnesses").join("other.toml").exists());
}

#[test]
fn byo_endpoint_a_replace_stores_its_key_in_a_new_item_the_old_profile_never_reads() {
    use std::os::unix::fs::PermissionsExt;
    let root = scratch("generation");
    let src = sources(&root);
    let dir = root.join("harnesses");
    let path = dir.join("team.toml");
    let (log, store) = recording(false);
    let key = |value| admin::EndpointKey {
        value: Some(value),
        store: &store,
        ..admin::EndpointKey::NONE
    };
    let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
    admin::add_endpoint_keyed(&p, &src, &key(GOOD_KEY)).unwrap();
    let (profile, original) = load(&path, "team");
    let first = own_account(&profile, "team", OPENAI_KEY_ENV);
    // A replace with a new key at a new URL: the new key goes to a new item (the profile still
    // there, at the old URL, reads its own item up to the rename), and the old item goes after.
    let mut again = params("openai-endpoint", "team", "https://two.example.com/v1", "m", None);
    again.replace = true;
    admin::add_endpoint_keyed(&again, &src, &key(BAD_KEY)).unwrap();
    let (profile, replacement) = load(&path, "team");
    assert!(original.credential_instance.is_some());
    assert_eq!(original.credential_instance, replacement.credential_instance);
    let second = own_account(&profile, "team", OPENAI_KEY_ENV);
    assert_ne!(first, second);
    {
        let log = log.lock().unwrap();
        assert_eq!(log.len(), 3, "{log:?}");
        assert!(log[0].contains(&first) && log[0].contains(GOOD_KEY));
        assert!(log[1].contains(&second) && log[1].contains(BAD_KEY));
        assert!(!log[1].contains(&format!("{first} ")), "the old item was written: {log:?}");
        assert!(log[2].contains(&first) && log[2].ends_with("| "), "{log:?}");
    }
    // A replace whose publish fails: its new item goes, and the profile there keeps naming its own
    // item, which nothing wrote. (Skipped where a read-only folder is still writable: root.)
    let before = std::fs::read_to_string(&path).unwrap();
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o500)).unwrap();
    let writable = std::fs::write(dir.join("probe"), "").is_ok();
    if !writable {
        let mut third =
            params("openai-endpoint", "team", "https://three.example.com/v1", "m", None);
        third.replace = true;
        log.lock().unwrap().clear();
        assert!(admin::add_endpoint_keyed(&third, &src, &key(GOOD_KEY)).is_err());
        let log = log.lock().unwrap();
        assert_eq!(log.len(), 2, "{log:?}");
        // The item word: bare in secret-tool's argv, quoted on `security -i`'s stdin line.
        let staged = log[0]
            .split(' ')
            .map(|a| a.trim_matches('"'))
            .find(|a| a.starts_with("team/"))
            .unwrap()
            .to_owned();
        assert_ne!(staged, second);
        assert!(log[1].contains(&staged) && log[1].ends_with("| "), "not rolled back: {log:?}");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), before);
    }
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn byo_endpoint_a_replace_keeps_the_key_only_for_the_same_url_and_kind() {
    let root = scratch("sameurl");
    let src = sources(&root);
    let path = root.join("harnesses").join("team.toml");
    let (log, store) = recording(false);
    let keyed =
        admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE };
    let no_key = admin::EndpointKey { store: &store, ..admin::EndpointKey::NONE };
    let p = params("openai-endpoint", "team", "https://one.example.com/v1", "m", None);
    admin::add_endpoint_keyed(&p, &src, &keyed).unwrap();
    let (profile, _) = load(&path, "team");
    let first = own_account(&profile, "team", OPENAI_KEY_ENV);
    // Same URL (written another way), other models: the profile keeps its item; nothing deleted.
    let mut same = params("openai-endpoint", "team", "https://one.example.com/v1/", "m2", None);
    same.replace = true;
    admin::add_endpoint_keyed(&same, &src, &no_key).unwrap();
    let (profile, _) = load(&path, "team");
    assert_eq!(own_account(&profile, "team", OPENAI_KEY_ENV), first);
    assert_eq!(log.lock().unwrap().len(), 1);
    // Its `*` read with replace, same URL: the key of that item.
    let open = fake_models(true, Arc::new(std::sync::Mutex::new(Vec::new())));
    let url = format!("http://127.0.0.1:{open}/v1");
    let read = |want: Option<String>| {
        move |service: &str, account: Option<&str>| {
            assert_eq!(
                Some(format!("{service}/{}", account.unwrap_or(""))),
                want,
                "read another key"
            );
            Ok::<_, String>(GOOD_KEY.to_owned())
        }
    };
    let mut star = params("openai-endpoint", "team", &url, "*", None);
    star.replace = true;
    // Another URL: the read never takes the old profile's key along.
    admin::fetch_endpoint_models(&mut star, None, &src, read(None)).await.unwrap();
    // A new URL, no key: the replace names no item, and the old profile's own item goes.
    let mut moved = params("openai-endpoint", "team", "https://two.example.com/v1", "m", None);
    moved.replace = true;
    admin::add_endpoint_keyed(&moved, &src, &no_key).unwrap();
    let (profile, _) = load(&path, "team");
    assert!(!profile.env.contains_key(OPENAI_KEY_ENV), "{:?}", profile.env);
    {
        let log = log.lock().unwrap();
        assert_eq!(log.len(), 2, "{log:?}");
        assert!(log[1].contains(&first) && log[1].ends_with("| "), "{log:?}");
    }
    // The same URL again with a key, then its `*` read: that item's key.
    let mut back = params("openai-endpoint", "team", &url, "m", None);
    back.replace = true;
    admin::add_endpoint_keyed(&back, &src, &keyed).unwrap();
    let (profile, _) = load(&path, "team");
    let own = own_account(&profile, "team", OPENAI_KEY_ENV);
    let mut star = params("openai-endpoint", "team", &url, "*", None);
    star.replace = true;
    admin::fetch_endpoint_models(&mut star, None, &src, read(Some(format!("cmux-harness/{own}"))))
        .await
        .unwrap();
    assert_eq!(star.models, ["served-a", "served-b"]);
    // Another kind at that URL: no item either (an Anthropic profile never reads an OpenAI key).
    let mut other = params("anthropic-endpoint", "team", &url, "m", None);
    other.replace = true;
    admin::add_endpoint_keyed(&other, &src, &no_key).unwrap();
    let (profile, _) = load(&path, "team");
    assert!(!profile.env.contains_key("ANTHROPIC_AUTH_TOKEN"), "{:?}", profile.env);
    assert!(!profile.env.contains_key(OPENAI_KEY_ENV), "{:?}", profile.env);
}

#[test]
fn byo_endpoint_preset_edit_requires_a_new_key_for_a_new_url() {
    for (id, url) in [
        ("azure", "https://old.openai.azure.com/openai/v1"),
        ("bedrock", "https://bedrock-mantle.us-east-1.api.aws/v1"),
        ("meta", "https://api.llama.com/compat/v1"),
    ] {
        let root = scratch(id);
        let src = sources(&root);
        let (log, store) = recording(false);
        let keyed =
            admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE };
        let no_key = admin::EndpointKey { store: &store, ..admin::EndpointKey::NONE };
        let create = params("openai-endpoint", id, url, "original-model", None);
        let added = admin::add_endpoint_keyed(&create, &src, &keyed).unwrap();
        let original = std::fs::read_to_string(&added.path).unwrap();

        let mut edit =
            params("openai-endpoint", id, "https://proxy.example.com/v1", "new-model", None);
        edit.replace = true;
        edit.edit_endpoint = Some(profiles::content_revision(&original));
        // Even a client sending the generic preset cannot remove the original preset or its key.
        edit.endpoint_preset = Some("endpoint".into());
        let error = admin::add_endpoint_keyed(&edit, &src, &no_key).unwrap_err();
        assert!(error.message().contains("Enter an API key"), "{error}");
        assert_eq!(std::fs::read_to_string(&added.path).unwrap(), original);
        assert_eq!(log.lock().unwrap().len(), 1, "the old item was touched");

        admin::add_endpoint_keyed(&edit, &src, &keyed).unwrap();
        let (profile, meta) = load(&added.path, id);
        assert_eq!(meta.endpoint_preset.as_deref(), Some(id));
        assert!(profile.env["OPENCODE_CONFIG_CONTENT"].contains("https://proxy.example.com/v1"));

        let changed = std::fs::read_to_string(&added.path).unwrap();
        edit.edit_endpoint = Some(profiles::content_revision(&changed));
        edit.base_url = Some("https://another.example.com/v1".into());
        let error = admin::add_endpoint_keyed(&edit, &src, &no_key).unwrap_err();
        assert!(error.message().contains("Enter an API key"), "{error}");
        assert_eq!(std::fs::read_to_string(&added.path).unwrap(), changed);
        assert_eq!(log.lock().unwrap().len(), 3, "expected two stores and the old item's deletion");
    }
}

#[test]
fn byo_endpoint_cloudflare_requires_vendor_model_ids() {
    let root = scratch("cloudflare-models");
    let sources = sources(&root);
    let mut draft = params(
        "openai-endpoint",
        "cloudflare",
        "https://api.cloudflare.com/client/v4/accounts/1234567890abcdef1234567890abcdef/ai/v1",
        "@cf/vendor/model",
        Some("test/item"),
    );
    draft.endpoint_preset = Some("cloudflare".into());
    assert!(add(&draft, &sources).unwrap_err().message().contains("vendor/model"));
    draft.models = vec!["openai/gpt-4.1".into()];
    let added = add(&draft, &sources).unwrap();
    let (profile, _) = load(&added.path, "cloudflare");
    assert_eq!(profile.model.as_deref(), Some("byo/openai/gpt-4.1"));
}

#[test]
fn byo_endpoint_cloudflare_edit_retains_saved_legacy_models() {
    let root = scratch("cloudflare-legacy-models");
    let src = sources(&root);
    let mut draft = params(
        "openai-endpoint",
        "legacy-gateway",
        "https://gateway.ai.cloudflare.com/v1/1234567890abcdef1234567890abcdef/default/compat",
        "@cf/meta/llama-3.1-8b-instruct",
        Some("test/item"),
    );
    draft.models.push("openai/gpt-4.1".into());
    let added = add(&draft, &src).unwrap();
    let original = std::fs::read_to_string(&added.path).unwrap();
    draft.display_name = Some("Renamed gateway".into());
    draft.keychain_item = None;
    draft.endpoint_preset = Some("cloudflare".into());
    draft.replace = true;
    draft.edit_endpoint = Some(profiles::content_revision(&original));

    draft.models.push("@cf/meta/another-model".into());
    assert!(add(&draft, &src).unwrap_err().message().contains("vendor/model"));
    draft.models.pop();
    add(&draft, &src).unwrap();
    let (profile, _) = load(&added.path, "legacy-gateway");
    assert_eq!(profile.model.as_deref(), Some("byo/@cf/meta/llama-3.1-8b-instruct"));
    assert_eq!(
        profile.models.iter().map(|model| model.id()).collect::<Vec<_>>(),
        ["byo/@cf/meta/llama-3.1-8b-instruct", "byo/openai/gpt-4.1"]
    );
}

#[test]
fn byo_endpoint_edit_can_rename_and_rotate_a_key_with_a_saved_query() {
    let root = scratch("saved-query");
    let src = sources(&root);
    let base = "https://team.openai.azure.com/openai/v1";
    let legacy_base =
        "https://team.openai.azure.com/openai/deployments/main?api-version=2024-10-21&prefix=team/";
    let mut request = params("openai-endpoint", "legacy-query", base, "main", None);
    let (log, store) = recording(false);
    let old_key =
        admin::EndpointKey { value: Some(GOOD_KEY), store: &store, ..admin::EndpointKey::NONE };
    let new_key =
        admin::EndpointKey { value: Some(BAD_KEY), store: &store, ..admin::EndpointKey::NONE };
    let added = admin::add_endpoint_keyed(&request, &src, &old_key).unwrap();
    let (profile, _) = load(&added.path, "legacy-query");
    let original_account = own_account(&profile, "legacy-query", OPENAI_KEY_ENV);
    let original = std::fs::read_to_string(&added.path).unwrap().replace(base, legacy_base);
    std::fs::write(&added.path, &original).unwrap();

    request.base_url = Some(legacy_base.into());
    request.display_name = Some("Renamed endpoint".into());
    request.replace = true;
    request.edit_endpoint = Some(profiles::content_revision(&original));
    add(&request, &src).unwrap();
    let renamed = std::fs::read_to_string(&added.path).unwrap();
    let (profile, _) = load(&added.path, "legacy-query");
    assert!(renamed.contains("name = \"Renamed endpoint\""));
    assert!(profile.env["OPENCODE_CONFIG_CONTENT"].contains(legacy_base));
    assert_eq!(own_account(&profile, "legacy-query", OPENAI_KEY_ENV), original_account);

    request.edit_endpoint = Some(profiles::content_revision(&renamed));
    request.base_url = Some(format!("{base}?api-version=2024-10-22"));
    assert!(admin::add_endpoint_keyed(&request, &src, &new_key).is_err());
    assert_eq!(log.lock().unwrap().len(), 1);

    request.base_url = Some(legacy_base.into());
    admin::add_endpoint_keyed(&request, &src, &new_key).unwrap();
    let (profile, _) = load(&added.path, "legacy-query");
    assert!(profile.env["OPENCODE_CONFIG_CONTENT"].contains(legacy_base));
    assert_ne!(own_account(&profile, "legacy-query", OPENAI_KEY_ENV), original_account);
    assert_eq!(log.lock().unwrap().len(), 3);

    let secret_url = format!("{base}?api-key=placeholder");
    let invalid = std::fs::read_to_string(&added.path).unwrap().replace(legacy_base, &secret_url);
    std::fs::write(&added.path, &invalid).unwrap();
    request.base_url = Some(secret_url);
    request.edit_endpoint = Some(profiles::content_revision(&invalid));
    assert!(matches!(
        admin::add_endpoint_keyed(&request, &src, &new_key),
        Err(AdminError::SecretInline(_))
    ));
    assert_eq!(log.lock().unwrap().len(), 3);
}

#[test]
fn byo_endpoint_edit_can_rename_a_keyless_legacy_endpoint_with_a_saved_query() {
    let root = scratch("saved-query-keyless");
    let src = sources(&root);
    let base = "https://inference.example.com/v1";
    let legacy_base = "https://team.openai.azure.com/openai/v1?api-version=2024-10-21";
    let mut request = params("openai-endpoint", "keyless-query", base, "main", None);
    let added = add(&request, &src).unwrap();
    let original = std::fs::read_to_string(&added.path).unwrap().replace(base, legacy_base);
    std::fs::write(&added.path, &original).unwrap();

    request.base_url = Some(legacy_base.into());
    request.display_name = Some("Renamed endpoint".into());
    request.replace = true;
    request.edit_endpoint = Some(profiles::content_revision(&original));
    add(&request, &src).unwrap();
    let (profile, _) = load(&added.path, "keyless-query");
    assert!(profile.env["OPENCODE_CONFIG_CONTENT"].contains(legacy_base));
    assert!(!profile.env.contains_key(OPENAI_KEY_ENV));
}

#[test]
fn byo_endpoint_preset_url_validation() {
    let root = scratch("preset-url");
    let src = sources(&root);
    for (id, host) in [
        ("azure-openai", "team.openai.azure.com"),
        ("azure-cognitive", "team.cognitiveservices.azure.com"),
    ] {
        let mut azure = params(
            "openai-endpoint",
            id,
            &format!("https://{host}/"),
            "deployment",
            Some("test/item"),
        );
        azure.endpoint_preset = Some("azure".into());
        let added = add(&azure, &src).unwrap();
        let (profile, _) = load(&added.path, id);
        assert!(
            profile.env["OPENCODE_CONFIG_CONTENT"].contains(&format!("https://{host}/openai/v1"))
        );
        let saved = std::fs::read_to_string(&added.path).unwrap();
        azure.replace = true;
        azure.edit_endpoint = Some(profiles::content_revision(&saved));
        for (path, message) in [
            ("/openai/deployments/deployment/embeddings", "/openai/v1"),
            ("/openai/v1/chat/completions", "/openai/v1"),
            ("/openai/v1?api-version=1", "query string"),
        ] {
            azure.base_url = Some(format!("https://{host}{path}"));
            let error = add(&azure, &src).unwrap_err();
            assert!(error.message().contains(message), "{error}");
        }
        assert_eq!(std::fs::read_to_string(&added.path).unwrap(), saved);
    }
    let custom =
        params("openai-endpoint", "custom-query", "http://localhost:1234/v1?", "model", None);
    assert!(add(&custom, &src).unwrap_err().message().contains("query string"));
}

#[tokio::test(flavor = "multi_thread")]
async fn byo_endpoint_an_add_never_names_an_item_cmux_stored_for_another_endpoint() {
    let root = scratch("ownitems");
    let src = sources(&root);
    // Every spelling of cmux's own service, the bare one too (with no account it would match
    // any endpoint's key, and `*` would send it to this URL).
    for item in [
        "cmux-harness/team/CMUX_BYO_API_KEY",
        "keychain:cmux-harness/other/K.1a2b",
        "cmux-harness",
        "keychain:cmux-harness",
        "CMUX-Harness",
        "cmux-harness/",
    ] {
        let p = params("openai-endpoint", "mine", "https://two.example.com/v1", "m", Some(item));
        let e = add(&p, &src).unwrap_err();
        assert!(matches!(e, AdminError::Invalid(_)), "{e}");
        assert!(e.message().contains("give the key itself"), "{e}");
        let mut star = params("openai-endpoint", "mine", "http://127.0.0.1:9/v1", "*", Some(item));
        let e = admin::fetch_endpoint_models(&mut star, None, &src, |_, _| panic!("read a key"))
            .await
            .unwrap_err();
        assert!(matches!(e, AdminError::Invalid(_)), "{e}");
    }
    assert!(!root.join("harnesses").join("mine.toml").exists());
    // Any other item is the person's own choice for this endpoint.
    add(
        &params("openai-endpoint", "mine", "https://two.example.com/v1", "m", Some("acme/key")),
        &src,
    )
    .unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn byo_endpoint_spawn_never_passes_an_inherited_byo_key() {
    let root = scratch("byokey");
    let src = sources(&root);
    let env_of = |profile: &HarnessProfile| -> Vec<(String, Option<String>)> {
        let cmd = crate::agent::harness_command("x", profile, &root, None, None).unwrap();
        cmd.as_std()
            .get_envs()
            .map(|(k, v)| {
                (k.to_string_lossy().into_owned(), v.map(|v| v.to_string_lossy().into_owned()))
            })
            .collect()
    };
    let get = |envs: &[(String, Option<String>)], key: &str| {
        envs.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone())
    };
    // A keyless endpoint, of either kind: the variable is removed, whatever the daemon inherited.
    for (example, id) in [("openai-endpoint", "local"), ("anthropic-endpoint", "local-claude")] {
        let added =
            add(&params(example, id, "http://127.0.0.1:11434/v1", "qwen3", None), &src).unwrap();
        let (profile, _) = load(&added.path, id);
        assert_eq!(get(&env_of(&profile), OPENAI_KEY_ENV), Some(None), "{example}");
    }
    // A keyed one: its own (resolved) key is what the harness gets.
    let added = add(
        &params("openai-endpoint", "keyed", "https://api.example.com/v1", "m", Some("acme/key")),
        &src,
    )
    .unwrap();
    let (mut profile, _) = load(&added.path, "keyed");
    profile.env.insert(OPENAI_KEY_ENV.into(), "resolved-key".into());
    assert_eq!(get(&env_of(&profile), OPENAI_KEY_ENV), Some(Some("resolved-key".into())));
    // A harness that is not an endpoint keeps its env as it was.
    let (mut plain, _) = load(&added.path, "keyed");
    plain.env.clear();
    assert_eq!(get(&env_of(&plain), OPENAI_KEY_ENV), None);
}

#[test]
fn byo_endpoint_every_keychain_read_reads_only_its_own_item_by_exact_account() {
    let asked = std::sync::Mutex::new(Vec::<(String, Option<String>)>::new());
    let lookup = |service: &str, account: Option<&str>| -> Result<String, String> {
        asked.lock().unwrap().push((service.to_owned(), account.map(str::to_owned)));
        Ok(GOOD_KEY.to_owned())
    };
    let read = |id: Option<&str>, service: &str, account: Option<&str>| {
        endpoint_keychain_lookup(id, service, account, &lookup)
    };
    // Its own item, exact account: read, with the exact account.
    assert!(read(Some("team"), "cmux-harness", Some("team/CMUX_BYO_API_KEY.1a2b")).is_ok());
    assert!(read(Some("team"), "cmux-harness", Some("team/CMUX_BYO_API_KEY")).is_ok());
    // The bare service (no account), another id's item, a malformed account: never read.
    for (service, account) in [
        ("cmux-harness", None),
        ("CMUX-HARNESS", None),
        (" cmux-harness", None),
        ("cmux-harness", Some("other/CMUX_BYO_API_KEY.1a2b")),
        ("cmux-harness", Some("team")),
        ("cmux-harness", Some("team/CMUX_BYO_API_KEY.")),
        ("cmux-harness", Some("team/CMUX_BYO_API_KEY.zz")),
        ("Cmux-Harness", Some("other/K")),
    ] {
        let e = read(Some("team"), service, account).unwrap_err();
        assert!(e.contains("its own item"), "{service} {account:?}: {e}");
    }
    assert_eq!(asked.lock().unwrap().len(), 2);
    // The person's own item for this endpoint: read as named.
    assert!(read(Some("team"), "acme", None).is_ok());
    assert_eq!(asked.lock().unwrap().last(), Some(&("acme".to_owned(), None)));

    // The profile env resolver (spawn, doctor, run, sign-in) goes through the same gate for an
    // endpoint: a hand-edited bare `cmux-harness` reference never resolves.
    asked.lock().unwrap().clear();
    let mut env: std::collections::BTreeMap<String, String> = [
        (OWN_ENDPOINT_KEY.to_owned(), "openai".to_owned()),
        (OPENAI_KEY_ENV.to_owned(), "${keychain:cmux-harness}".to_owned()),
    ]
    .into();
    let e = profiles::resolve_env_refs(&mut env.clone(), &|_| None, &lookup).unwrap_err();
    assert!(e.contains("its own item"), "{e}");
    assert!(asked.lock().unwrap().is_empty());
    env.insert(OPENAI_KEY_ENV.into(), "${keychain:cmux-harness/team/CMUX_BYO_API_KEY.1a2b}".into());
    profiles::resolve_env_refs(&mut env, &|_| None, &lookup).unwrap();
    assert_eq!(env[OPENAI_KEY_ENV], GOOD_KEY);
    // Any other harness resolves as before (the bare service is its own business).
    let mut plain: std::collections::BTreeMap<String, String> =
        [("K".to_owned(), "${keychain:cmux-harness}".to_owned())].into();
    profiles::resolve_env_refs(&mut plain, &|_| None, &lookup).unwrap();
}

const PROD_MODELS: &str = "https://cmux-platform-production.debussy.workers.dev/v1/inference";
const STAGING: &str = "https://cmux-platform-staging.debussy.workers.dev";

#[test]
fn byo_endpoint_cmux_models_urls_are_the_three_platforms_routers() {
    for platform in [
        "https://cmux-platform-production.debussy.workers.dev",
        STAGING,
        "https://cmux-platform-development.debussy.workers.dev",
    ] {
        let base = cmux_models_base(&format!("{platform}/"));
        assert_eq!(base, format!("{platform}/v1/inference"));
        assert!(is_cmux_models_url(&base) && is_cmux_models_url(&format!("{base}/")), "{base}");
        // The router lists its models at `<base>/models`, not `<base>/v1/models`.
        assert_eq!(models_url(Kind::Anthropic, &base), format!("{base}/models"));
    }
    for other in [
        "https://cmux-platform-production.debussy.workers.dev",
        "https://cmux-platform-production.debussy.workers.dev/v1",
        "https://evil.example.com/v1/inference",
        "http://cmux-platform-production.debussy.workers.dev/v1/inference",
    ] {
        assert!(!is_cmux_models_url(other), "{other}");
    }
    assert_eq!(
        models_url(Kind::Anthropic, "https://llm.example.com"),
        "https://llm.example.com/v1/models"
    );
}

#[tokio::test]
async fn byo_endpoint_cmux_models_add_signs_with_the_cmux_token_of_the_signed_in_platform() {
    let root = scratch("cmux-models");
    let src = sources(&root);
    let cmux = PathBuf::from("/Applications/cmux DEV.app/Contents/Resources/bin/cmux");
    let mut p = params("anthropic-endpoint", "cmux-models", PROD_MODELS, "kimi-k2", None);
    // A DEV app's token is staging's: the add follows the issuer, not the URL the page sent.
    let asked: Arc<std::sync::Mutex<Option<PathBuf>>> = Arc::new(std::sync::Mutex::new(None));
    let seen = asked.clone();
    admin::resolve_cmux_models(&mut p, false, Some(cmux.clone()), move |at: PathBuf| async move {
        *seen.lock().unwrap() = Some(at);
        Ok::<_, String>(STAGING.to_owned())
    })
    .await
    .unwrap();
    assert_eq!(asked.lock().unwrap().as_deref(), Some(cmux.as_path()));
    assert_eq!(p.base_url.as_deref(), Some(format!("{STAGING}/v1/inference").as_str()));

    let added = admin::add_endpoint_keyed(&p, &src, &admin::EndpointKey::NONE).unwrap();
    let text = std::fs::read_to_string(&added.path).unwrap();
    assert!(!text.contains("keychain") && !text.contains("AUTH_TOKEN"), "{text}");
    let (profile, _) = load(&added.path, "cmux-models");
    assert_eq!(profile.kind, HarnessKind::ClaudeStdio);
    assert_eq!(profile.argv[..2], ["claude".to_owned(), "--settings".to_owned()]);
    let settings: Value = serde_json::from_str(&profile.argv[2]).unwrap();
    assert_eq!(
        settings,
        json!({"apiKeyHelper": "'/Applications/cmux DEV.app/Contents/Resources/bin/cmux' auth token --inference"})
    );
    assert_eq!(profile.env[CMUX_HELPER_TTL_ENV], CMUX_HELPER_TTL_MS);
    assert_eq!(profile.env["ANTHROPIC_BASE_URL"], format!("{STAGING}/v1/inference"));
    assert_eq!(profile.env["ANTHROPIC_MODEL"], "kimi-k2");
    assert!(!profile.env.contains_key("ANTHROPIC_AUTH_TOKEN"), "{:?}", profile.env);
    assert_eq!(Kind::of_env(&profile.env), Some(Kind::Anthropic));

    // Any other endpoint: untouched, the platform never asked.
    let mut other = params("anthropic-endpoint", "gw", "https://llm.example.com", "m", None);
    admin::resolve_cmux_models(&mut other, false, Some(cmux), |_| async {
        Err::<String, String>("asked the platform for another endpoint".into())
    })
    .await
    .unwrap();
    assert_eq!(other.base_url.as_deref(), Some("https://llm.example.com"));
    assert!(other.cmux_helper.is_none());
}

#[tokio::test]
async fn byo_endpoint_cmux_models_refuse_a_key_a_missing_sign_in_and_another_route() {
    let cmux = || Some(PathBuf::from("/usr/local/bin/cmux"));
    let fine = |_: PathBuf| async { Ok::<_, String>(STAGING.to_owned()) };
    let cmux_params = || params("anthropic-endpoint", "cmux-models", PROD_MODELS, "m", None);
    // A key, or a Keychain item: the cmux sign-in signs, never a key.
    let e = admin::resolve_cmux_models(&mut cmux_params(), true, cmux(), fine).await.unwrap_err();
    assert!(e.message().contains("cmux sign-in"), "{e}");
    let mut itemed = cmux_params();
    itemed.keychain_item = Some("acme/key".into());
    assert!(admin::resolve_cmux_models(&mut itemed, false, cmux(), fine).await.is_err());
    // OpenAI's kind: the router is the Anthropic Messages API here.
    let mut openai = params("openai-endpoint", "cmux-models", PROD_MODELS, "m", None);
    assert!(admin::resolve_cmux_models(&mut openai, false, cmux(), fine).await.is_err());
    // No CLI next to acpmux.
    assert!(admin::resolve_cmux_models(&mut cmux_params(), false, None, fine).await.is_err());
    // Not signed in: the reason the app maps to its own sentence, and the CLI's text kept.
    let e = admin::resolve_cmux_models(&mut cmux_params(), false, cmux(), |_| async {
        Err::<String, String>("Sign in to cmux first.".to_owned())
    })
    .await
    .unwrap_err();
    assert_eq!(e.reason(), Some("harness.cmux_models_signed_out"));
    assert_eq!(e.message(), "Sign in to cmux first.");
    // An add of the router's URL that skipped the sign-in (an old app, a hand-made call) has no
    // way to sign: refused, never written keyless.
    let root = scratch("cmux-models-unsigned");
    let e = admin::add_endpoint_keyed(&cmux_params(), &sources(&root), &admin::EndpointKey::NONE)
        .unwrap_err();
    assert!(e.message().contains("sign-in"), "{e}");
}

#[test]
fn byo_endpoint_cmux_models_states_have_reasons_and_fixes_name_the_router() {
    for state in [CmuxModels::Off, CmuxModels::Empty, CmuxModels::Busy, CmuxModels::Down] {
        let said = format!("{} (HTTP 503)", state.message());
        assert_eq!(CmuxModels::of_message(&said), Some(state));
        assert!(state.reason().starts_with("harness.cmux_models_"));
    }
    assert_eq!(CmuxModels::of_message("the endpoint lists no models: type the model ids"), None);
    let fix = |p: Problem, d: &str| cmux_models_fix(p, d);
    let forbidden = "API Error: 403 {\"error\":{\"code\":\"auth.forbidden\",\"message\":\"this team cannot use the model router here yet\"}}";
    assert!(fix(Problem::Key, forbidden).contains("not open to this team"));
    assert!(fix(Problem::Other, "API Error: 429 rate_limited").contains("busy"));
    assert!(fix(Problem::Other, "API Error: 503 Service Unavailable").contains("not answering"));
    assert!(fix(Problem::Key, "API Error: 401").contains("sign in to cmux"));
    assert!(fix(Problem::Model, "model not found").contains("fetch the cmux models again"));
}

#[test]
fn a_checked_base_url_passes_the_egress_gate_and_nothing_else_does() {
    cmux_egress::set_mode(cmux_egress::Mode::Enforce);
    assert!(check_base_url("https://byo-endpoint-named-test.org/v1").is_ok());
    assert!(cmux_egress::check("byo-endpoint-named-test.org", "test").is_ok());
    assert!(cmux_egress::check("unrelated-byo-endpoint-test.org", "test").is_err());
}

#[test]
fn byo_endpoint_private_http_stays_local() {
    for url in [
        "http://10.0.0.3/v1",
        "http://172.27.0.2/v1",
        "http://192.168.1.50/v1",
        "http://100.64.8.9/v1",
        "http://computer.local/v1",
    ] {
        assert!(check_base_url(url).is_ok(), "{url}");
        assert!(check_cloud_base_url(url).is_err(), "{url}");
    }
    for url in [
        "http://8.8.8.8/v1",
        "http://172.32.0.2/v1",
        "http://100.128.0.1/v1",
        "http://computer.local.example/v1",
    ] {
        assert!(check_base_url(url).is_err(), "{url}");
    }
}

#[test]
fn byo_endpoint_model_listing_prefers_tools_and_maps_provider_status() {
    let body = r#"{"data":[{"id":"text-only","supported_parameters":[]},
        {"id":"unknown"}, {"id":"tool-model","supported_parameters":["tools"]}]}"#;
    assert_eq!(parse_models(body).unwrap(), ["tool-model", "unknown", "text-only"]);
    assert!(model_list_status_error(402, None).contains("out of credit"));
    assert!(model_list_status_error(429, None).contains("rate limited"));
    for message in ["429 insufficient balance", "429 no resource package", "403 code 1113"] {
        assert_eq!(classify(message), Problem::Credit);
    }
}

#[tokio::test]
async fn byo_endpoint_preflight_checks_typed_models_before_the_profile_is_saved() {
    let headers = Arc::new(std::sync::Mutex::new(Vec::new()));
    let port = fake_models(false, headers.clone());
    let base = format!("http://127.0.0.1:{port}/v1");
    let root = scratch("typed-preflight");
    let sources = sources(&root);
    let mut draft = params("openai-endpoint", "typed", &base, "served-b", None);
    let error = admin::prepare_endpoint_models(
        &mut draft,
        Some("fixture-refused"),
        &sources,
        |_, _| panic!("no lookup"),
        true,
    )
    .await
    .unwrap_err();
    assert!(matches!(error, AdminError::EndpointCheck(_)));
    assert_eq!(headers.lock().unwrap().len(), 1);
    admin::prepare_endpoint_models(
        &mut draft,
        Some(GOOD_KEY),
        &sources,
        |_, _| panic!("no lookup"),
        true,
    )
    .await
    .unwrap();
    assert_eq!(headers.lock().unwrap().len(), 2);
    assert_eq!(draft.models, ["served-b"]);
}
