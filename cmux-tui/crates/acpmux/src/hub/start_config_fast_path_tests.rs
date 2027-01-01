//! `new_session` skips redundant `session/set_model` and effort `session/set_config_option`
//! RPC round trips when a freshly started or warm-pooled harness already reports the requested
//! start model and effort, while still sending them whenever the model changes or differs.

use super::*;
use crate::config::{Config, StoreMode};
use std::path::{Path, PathBuf};

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

fn bare_meta() -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "s-1",
        "name": "test",
        "harness": "codex",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap()
}

#[test]
fn cold_start_uses_only_the_active_models_reported_levels() {
    let mut meta = bare_meta();
    meta.config_options = Some(
        json!([
            {"id":"model","currentValue":"astra"},
            {"id":"reasoning_effort","options":[{"value":"ultra"}]}
        ])
        .into(),
    );
    assert!(session_offers(&meta, "astra", "ultra"));
    assert!(!session_offers(&meta, "sol", "ultra"));
    assert!(!session_offers(&meta, "astra", "persistent"));
}

#[test]
fn already_on_start_model_matches_reported_legacy_and_config_option() {
    let mut meta = bare_meta();
    assert!(!already_on_start_model(&meta, "gpt-6.2-sol"));

    // Legacy ACP `models.currentModelId` match (Codex / Antigravity / Gemini).
    meta.models = Some(
        json!({
            "currentModelId": "gpt-6.2-sol",
            "availableModels": [{"modelId": "gpt-6.2-sol", "name": "GPT-6.2 Sol"}]
        })
        .into(),
    );
    assert!(already_on_start_model(&meta, "gpt-6.2-sol"));
    assert!(!already_on_start_model(&meta, "gpt-6-luna"));

    // Config-option `"model"` match with consistent legacy field.
    meta.config_options = Some(
        json!([
            {
                "id": "model",
                "category": "model",
                "type": "select",
                "currentValue": "gpt-6.2-sol",
                "options": [
                    {"value": "gpt-6.2-sol", "name": "GPT-6.2 Sol"},
                    {"value": "gpt-6-luna", "name": "GPT-6 Luna"}
                ]
            }
        ])
        .into(),
    );
    assert!(already_on_start_model(&meta, "gpt-6.2-sol"));
    assert!(!already_on_start_model(&meta, "gpt-6-luna"));

    // Disagreeing legacy `models.currentModelId` forces the RPC so both stay in sync.
    meta.models = Some(json!({"currentModelId": "gpt-6-luna"}).into());
    assert!(!already_on_start_model(&meta, "gpt-6.2-sol"));
}

#[test]
fn already_on_start_effort_handles_all_effort_ids_and_model_changes() {
    for option_id in ["effort", "reasoning_effort", "thinking_level", "thought_level"] {
        let mut meta = bare_meta();
        meta.config_options = Some(
            json!([
                {"id": option_id, "currentValue": "high"}
            ])
            .into(),
        );
        assert!(already_on_start_effort(&meta, "high", false), "option {option_id}");
        assert!(!already_on_start_effort(&meta, "medium", false), "option {option_id}");
        assert!(
            !already_on_start_effort(&meta, "high", true),
            "model change must force effort re-assertion for {option_id}"
        );
    }

    let mut ultra = bare_meta();
    ultra.config_options = Some(
        json!([
            {"id": crate::claude_stdio::ULTRACODE_OPTION, "currentValue": "on"},
            {"id": "effort", "currentValue": "xhigh"}
        ])
        .into(),
    );
    assert!(already_on_start_effort(&ultra, "ultracode", false));
    assert!(!already_on_start_effort(&ultra, "xhigh", false));
    assert!(!already_on_start_effort(&ultra, "ultracode", true));
}

fn picker_hub(
    models: &str,
    default_model: Option<&str>,
    default_effort: Option<&str>,
    pooled: bool,
) -> (Arc<Hub>, tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let calls = dir.path().join("calls.jsonl");
    let mut defaults = serde_json::Map::new();
    if let Some(m) = default_model {
        defaults.insert("model".into(), json!(m));
    }
    if let Some(e) = default_effort {
        defaults.insert("effort".into(), json!(e));
    }
    let cfg_val = json!({
        "harnesses": {
            "codex": {
                "argv": ["python3", FAKE],
                "env": {
                    "FAKE_PICKER": "1",
                    "FAKE_MODELS": models,
                    "FAKE_CALLS": calls.to_str().unwrap(),
                    "CODEX_HOME": dir.path().join("codex-home").to_str().unwrap()
                }
            }
        },
        "defaultHarness": "codex",
        "permissionPolicy": "approve-all",
        "defaults": {"codex": defaults},
        "pool": {"enabled": pooled, "debounceMs": 0}
    });
    let mut cfg: Config = serde_json::from_value(cfg_val).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    (hub, dir, calls)
}

fn read_calls(calls: &Path) -> Vec<(String, String)> {
    let text = std::fs::read_to_string(calls).unwrap_or_default();
    text.lines()
        .map(|line| serde_json::from_str::<Value>(line).unwrap())
        .map(|v| match v["method"].as_str().unwrap() {
            "session/set_model" => {
                ("model".to_owned(), v["params"]["modelId"].as_str().unwrap().to_owned())
            }
            _ => (
                v["params"]["configId"].as_str().unwrap().to_owned(),
                v["params"]["value"].as_str().unwrap().to_owned(),
            ),
        })
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn matching_start_model_and_effort_send_zero_config_rpcs() {
    let (hub, _dir, calls) =
        picker_hub("gpt-6.2-sol,gpt-6-luna", Some("gpt-6.2-sol"), Some("high"), false);
    let req = NewRequest {
        harness: Some("codex".into()),
        cwd: Some(std::env::temp_dir()),
        ..NewRequest::default()
    };
    let session = hub.new_session(req).await.unwrap();
    assert_eq!(read_calls(&calls), Vec::<(String, String)>::new());
    let applied = session.applied.lock().unwrap().clone();
    assert_eq!(applied.model.as_deref(), Some("gpt-6.2-sol"));
    assert_eq!(applied.effort.as_deref(), Some("high"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn mismatched_start_model_still_sets_model_and_reasserts_effort() {
    // Harness starts on gpt-6-luna with effort=high; chat asks for gpt-6.2-sol + effort=high.
    // Because the model changed, effort must still be re-asserted after session/set_model.
    let (hub, _dir, calls) =
        picker_hub("gpt-6-luna,gpt-6.2-sol", Some("gpt-6.2-sol"), Some("high"), false);
    let req = NewRequest {
        harness: Some("codex".into()),
        cwd: Some(std::env::temp_dir()),
        ..NewRequest::default()
    };
    let _session = hub.new_session(req).await.unwrap();
    assert_eq!(
        read_calls(&calls),
        vec![
            ("model".to_owned(), "gpt-6.2-sol".to_owned()),
            ("effort".to_owned(), "high".to_owned()),
        ]
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn matching_model_with_mismatched_effort_only_sets_effort() {
    // Harness starts on gpt-6.2-sol with effort=high; chat asks for gpt-6.2-sol + effort=medium.
    // Only effort differs, so session/set_model is skipped and only effort is sent.
    let (hub, _dir, calls) =
        picker_hub("gpt-6.2-sol,gpt-6-luna", Some("gpt-6.2-sol"), Some("medium"), false);
    let req = NewRequest {
        harness: Some("codex".into()),
        cwd: Some(std::env::temp_dir()),
        ..NewRequest::default()
    };
    let session = hub.new_session(req).await.unwrap();
    assert_eq!(read_calls(&calls), vec![("effort".to_owned(), "medium".to_owned())]);
    let applied = session.applied.lock().unwrap().clone();
    assert_eq!(applied.model.as_deref(), Some("gpt-6.2-sol"));
    assert_eq!(applied.effort.as_deref(), Some("medium"));
}

const LATE: &str = "morph-ultra/morph-kimik31";

async fn delayed_catalog(
    harness: &str,
    case: &str,
) -> (Result<String, String>, Vec<(String, String)>) {
    let dir = tempfile::tempdir().unwrap();
    let calls = dir.path().join("calls.jsonl");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {(harness): {"argv":["python3",concat!(env!("CARGO_MANIFEST_DIR"),"/tests/late_model_agent.py"),case,calls,LATE]}},
        "defaultHarness":harness,"permissionPolicy":"approve-all","pool":{"enabled":false},
        "defaults":if case=="soft"{json!({(harness):{"model":LATE}})}else{json!({})}
    })).unwrap();
    #[cfg(unix)]
    if matches!(harness, "opencode-v2" | "openrouter" | "github-copilot") {
        use std::os::unix::fs::PermissionsExt;
        let profile = cfg.harnesses.get_mut(harness).unwrap();
        profile.family = Some(harness.into());
        // The OpenRouter launch path requires a connection setting.
        // Only the local scripted ACP child receives this placeholder.
        if harness == "openrouter" {
            profile.env.insert("OPENROUTER_API_KEY".into(), "offline-test".into());
        }
        let program = if harness == "opencode-v2" { "opencode2" } else { "opencode" };
        let bin = dir.path().join(program);
        std::fs::write(
            &bin,
            concat!("#!/usr/bin/env python3\n", include_str!("../../tests/late_model_agent.py")),
        )
        .unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        profile.argv[0] = bin.to_string_lossy().into_owned();
        profile.argv[1] = "acp".into();
    }
    if harness == "team-kimi" {
        let argv = cfg.harnesses.remove(harness).unwrap().argv;
        folder_picker(&mut cfg, dir.path(), &argv);
    }
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest {
        harness: Some(harness.into()),
        cwd: Some(dir.path().into()),
        model: (case != "soft" && !case.starts_with("interactive")).then(|| LATE.into()),
        effort: case.starts_with("effort").then(|| "high".to_owned()),
        ..NewRequest::default()
    };
    let mut created = hub.new_session(req).await;
    if case.starts_with("interactive")
        && let Ok(s) = &created
    {
        match hub.set_model(s, LATE).await {
            Err(err) => created = Err(err),
            Ok(value) if case == "interactive-richer" => {
                assert!(
                    advertises(value.get("configOptions"), "extra/provider"),
                    "the web client got a stale answer"
                );
            }
            Ok(_) => {}
        }
    }
    let answer = created
        .map(|s| {
            let m = s.meta();
            if case == "effort-depth-ok" {
                assert_eq!(s.applied.lock().unwrap().effort.as_deref(), Some("high"));
            }
            if case == "soft" {
                assert_ne!(s.applied.lock().unwrap().model.as_deref(), Some(LATE));
                assert_eq!(m.models.as_ref().unwrap()["currentModelId"], "origin/current");
            }
            if case == "richer" || case == "interactive-richer" {
                assert!(
                    advertises(m.config_options.as_deref(), "extra/provider"),
                    "a stale answer replaced newer options"
                );
            }
            current_model(&m).unwrap_or_default()
        })
        .map_err(|e| e.message);
    (answer, read_calls(&calls))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_late_catalog_retries_only_the_newly_advertised_model() {
    for case in ["before", "after"] {
        let (answer, calls) = delayed_catalog("opencode", case).await;
        assert_eq!(answer, Ok(LATE.into()), "{case}: {calls:?}");
        assert_eq!(calls, vec![("model".to_owned(), LATE.to_owned()); 2]);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_late_catalog_allows_for_a_slow_first_selection() {
    let (answer, calls) = delayed_catalog("opencode", "slow-catalog").await;
    assert_eq!(answer, Ok(LATE.into()), "{calls:?}");
    assert_eq!(calls, vec![("model".to_owned(), LATE.to_owned()); 2]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_late_catalog_never_guesses_another_model_or_replays_other_errors() {
    for (harness, case, tries) in [
        ("opencode", "different", 1),
        ("opencode", "wrong", 2),
        ("opencode", "empty", 2),
        ("opencode", "foreign", 1),
        ("opencode", "mismatch", 1),
        ("opencode", "denied", 1),
        ("other", "after", 1),
        ("opencode", "twice", 2),
    ] {
        let (answer, calls) = delayed_catalog(harness, case).await;
        assert!(answer.is_err(), "{case}: {answer:?}");
        if harness == "opencode" {
            assert!(
                !answer.unwrap_err().contains("; models:"),
                "a stale catalog is not a recovery instruction"
            );
        }
        assert_eq!(calls, vec![("model".to_owned(), LATE.to_owned()); tries], "{case}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_rejects_unconfirmed_first_selections() {
    for case in ["first-wrong", "first-empty"] {
        let (answer, calls) = delayed_catalog("opencode", case).await;
        assert!(answer.is_err(), "{case}: {answer:?}");
        assert_eq!(calls.len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_a_soft_model_rejection_keeps_the_real_default() {
    let (answer, calls) = delayed_catalog("opencode", "soft").await;
    assert_eq!(calls.len(), 1);
    assert_eq!(answer, Ok("origin/current".into()));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_respects_the_answer_after_an_earlier_option_update() {
    let (answer, calls) = delayed_catalog("opencode", "late-current").await;
    assert_eq!(calls.len(), 2);
    assert!(answer.is_err(), "{answer:?}");
    let (answer, calls) = delayed_catalog("opencode", "richer").await;
    assert_eq!(calls.len(), 2);
    assert_eq!(answer, Ok(LATE.into()));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_legacy_session_can_learn_the_config_picker() {
    let (answer, calls) = delayed_catalog("opencode", "legacy").await;
    assert_eq!(answer, Ok(LATE.into()), "{calls:?}");
    assert_eq!(calls, vec![("model".to_owned(), LATE.to_owned()); 2]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_effort_ack_must_confirm_the_actual_level() {
    let (answer, calls) = delayed_catalog("opencode", "effort-wrong").await;
    assert!(answer.is_err(), "{answer:?}, {calls:?}");
    assert_eq!(calls.last(), Some(&("effort".into(), "high".into())));
    let (answer, calls) = delayed_catalog("opencode", "effort-ok").await;
    assert_eq!(answer, Ok(LATE.into()), "{calls:?}");
    assert_eq!(calls.last(), Some(&("effort".into(), "high".into())));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_effort_cannot_silently_replace_the_requested_model() {
    let (answer, calls) = delayed_catalog("opencode", "effort-reset").await;
    assert!(answer.is_err(), "{answer:?}, {calls:?}");
    assert_eq!(calls.last(), Some(&("effort".into(), "high".into())));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_interactive_selection_also_honors_wire_order() {
    for case in ["interactive-wrong", "interactive-reset"] {
        let (answer, calls) = delayed_catalog("opencode", case).await;
        assert!(answer.is_err(), "{case}: {answer:?} {calls:?}");
        assert_eq!(calls.len(), 1);
    }
    let (answer, calls) = delayed_catalog("opencode", "interactive-richer").await;
    assert_eq!(answer, Ok(LATE.into()), "{calls:?}");
    assert_eq!(calls.len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_does_not_overwrite_a_contradictory_legacy_report() {
    let (answer, calls) = delayed_catalog("opencode", "legacy-wrong").await;
    assert!(answer.is_err(), "{answer:?}");
    assert_eq!(calls.len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_fallback_does_not_impose_its_picker_on_another_harness() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg: Config=serde_json::from_value(json!({
        "harnesses":{
            "opencode":{"argv":["/usr/bin/env","FAKE_AUTH_FAIL=1","python3",FAKE],"fallback":"other"},
            "other":{"argv":["/usr/bin/env","FAKE_FALLBACK=1","FAKE_MODE_OPTION=1","FAKE_BARE_OPTION_ANSWER=1","python3",FAKE]}
        },
        "defaultHarness":"opencode","permissionPolicy":"approve-all","pool":{"enabled":false}
    })).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let s = hub
        .new_session(NewRequest { cwd: Some(dir.path().into()), ..NewRequest::default() })
        .await
        .unwrap();
    hub.prompt(&s, vec![json!({"type":"text","text":"slow-limit"})], "test", false).await.unwrap();
    assert_eq!(s.meta().harness, "other");
    let r = hub.set_config(&s, "effort", json!("high")).await.unwrap();
    assert_eq!(r, json!({}));
}

// A trusted, explicitly enabled folder harness isn't in cfg.harnesses.
// Its ACP implementation still owns the picker and all of its updates.
fn folder_picker(cfg: &mut Config, root: &Path, argv: &[String]) {
    use crate::config::folder_profiles::{FolderGate, enable, load_one, profile_dir};
    use crate::trust;
    let root = &root.canonicalize().unwrap();
    let gate = FolderGate {
        enable_record: root.join("acpmux/enabled.json"),
        trust: trust::Paths {
            claude_json: root.join("claude.json"),
            codex_config: root.join("config.toml"),
            record: root.join("acpmux/trust.json"),
            agent_home: None,
            cmux_worktrees: None,
            peer_scratch: None,
        },
    };
    let id = "team-kimi";
    let file = format!(
        "schema = 1\nid = \"{id}\"\nname = \"Team Kimi\"\nfamily = \"opencode\"\ncommand = \"python3\"\nargs = {}\n",
        json!(&argv[1..])
    );
    std::fs::create_dir_all(profile_dir(root)).unwrap();
    std::fs::write(profile_dir(root).join(format!("{id}.toml")), file).unwrap();
    trust::set(&gate.trust, &root.to_string_lossy(), "trusted").unwrap();
    let sha = load_one(cfg, &gate, root, id).unwrap().sha256.unwrap();
    enable(cfg, &gate, root, id, &sha).unwrap();
    cfg.folder_gate = Some(gate);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_folder_harness_refuses_a_contradictory_start() {
    let (answer, calls) = delayed_catalog("team-kimi", "legacy-wrong").await;
    assert_eq!(calls.len(), 1, "{answer:?}");
    assert!(answer.is_err(), "{answer:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_folder_harness_validates_the_live_picker() {
    let (answer, calls) = delayed_catalog("team-kimi", "interactive-wrong").await;
    assert_eq!(calls.len(), 1, "{answer:?}");
    assert!(answer.is_err(), "{answer:?}");
    let (answer, calls) = delayed_catalog("team-kimi", "after").await;
    assert_eq!(answer, Ok(LATE.into()), "{calls:?}");
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_v2_and_provider_profiles_can_discover_a_late_catalog() {
    for name in ["opencode-v2", "openrouter", "github-copilot"] {
        let (answer, calls) = delayed_catalog(name, "after").await;
        assert_eq!(answer, Ok(LATE.into()), "{name} {calls:?}");
        assert_eq!(calls, vec![("model".to_owned(), LATE.to_owned()); 2]);
        let (answer, calls) = delayed_catalog(name, "interactive-wrong").await;
        assert!(answer.is_err(), "{name}: {answer:?}, {calls:?}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opencode_depth_category_must_confirm_the_requested_effort() {
    let (answer, calls) = delayed_catalog("opencode", "effort-depth-wrong").await;
    assert_eq!(calls.last(), Some(&("depth".into(), "high".into())));
    assert!(answer.is_err(), "{answer:?}, {calls:?}");
    let (answer, calls) = delayed_catalog("opencode", "effort-depth-ok").await;
    assert_eq!(calls.last(), Some(&("depth".into(), "high".into())));
    assert_eq!(answer, Ok(LATE.into()), "{calls:?}");
}
