//! `_acpmux/harnesses` walks the daemon's chats once per reply, not once per harness.
//!
//! NIGHTLY 4776397360201 (2026-12-07): each `harnesses_view` row's `reported` (`reported_options`)
//! cloned every chat in the daemon, locked each one's metadata and sorted them, once per harness:
//! 29 harnesses over every chat in memory, 80-107 ms of handler time per reply (measured on the live
//! daemon), and Chief asks for the catalog before each helper session (212 replies in 10 minutes,
//! 35.5 s of handler time). One walk groups the chats by harness for the whole reply.

use super::*;
use serde_json::json;

fn profile() -> crate::config::HarnessProfile {
    serde_json::from_value(json!({"kind": "acp", "argv": ["agent"]})).unwrap()
}

fn meta(id: &str, harness: &str, updated: u64, mode: &str) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": harness,
        "cwd": "/tmp", "status": "closed", "createdAt": 1, "updatedAt": updated,
        "modes": {"currentModeId": mode, "availableModes": [{"id": mode, "name": mode}]},
    }))
    .unwrap()
}

fn reported_modes(view: &Value, harness: &str) -> Vec<String> {
    view["harnesses"][harness]["reported"]["modes"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|m| m["id"].as_str().map(str::to_owned))
        .collect()
}

#[tokio::test]
async fn one_reply_walks_the_chats_once_and_keeps_each_harness_newest_report() {
    let mut cfg = Config::default();
    let harnesses = ["alpha", "beta", "gamma", "delta"];
    for name in harnesses {
        cfg.harnesses.insert(name.into(), profile());
    }
    let hub = Hub::new(cfg, Box::new(crate::store::MemoryStore::default()));
    // Per harness an older chat in mode `old-*` and a newer one in `new-*`; 200 chats in all.
    for i in 0..25u64 {
        for name in harnesses {
            drop(hub.load_test_session(meta(
                &format!("{name}-old-{i}"),
                name,
                10 + i,
                &format!("old-{name}"),
            )));
            drop(hub.load_test_session(meta(
                &format!("{name}-new-{i}"),
                name,
                1000 + i,
                &format!("new-{name}"),
            )));
        }
    }
    let configured = hub.config.read().await.harnesses.len();
    assert!(configured >= harnesses.len(), "fixture: {configured} harnesses");

    SESSION_WALKS.with(|w| w.set(0));
    let view = hub.harnesses_view().await;
    let walks = SESSION_WALKS.with(std::cell::Cell::get);
    assert_eq!(
        walks, 1,
        "one _acpmux/harnesses reply walked every chat {walks} times ({configured} harnesses)"
    );
    for name in harnesses {
        assert_eq!(
            reported_modes(&view, name),
            vec![format!("new-{name}")],
            "{name}: its newest chat's modes"
        );
    }
    hub.shutdown_all().await;
}

/// The reply's cost with 30 harnesses over 30,000 chats (the live daemon: 29 harnesses), in ms:
/// `cargo test -p acpmux --lib -- --ignored harness_view_cost_bench --nocapture`.
#[tokio::test]
#[ignore = "bench: prints the time of one _acpmux/harnesses reply"]
async fn harness_view_cost_bench() {
    let mut cfg = Config::default();
    let names: Vec<String> = (0..30).map(|i| format!("h{i}")).collect();
    for name in &names {
        cfg.harnesses.insert(name.clone(), profile());
    }
    let hub = Hub::new(cfg, Box::new(crate::store::MemoryStore::default()));
    for i in 0..30_000u64 {
        let name = &names[(i % 30) as usize];
        drop(hub.load_test_session(meta(&format!("c{i}"), name, i, "default")));
    }
    let mut times = Vec::new();
    for _ in 0..5 {
        let at = std::time::Instant::now();
        std::hint::black_box(hub.harnesses_view().await);
        times.push(at.elapsed().as_secs_f64() * 1000.0);
    }
    times.sort_by(f64::total_cmp);
    println!(
        "harnesses_view over 30000 chats, 30 harnesses: median {:.2} ms, runs {times:?}",
        times[2]
    );
    hub.shutdown_all().await;
}

fn opencode_config() -> Config {
    let mut cfg = Config::default();
    let profile = serde_json::from_value(json!({"argv": ["/bin/opencode", "acp"]})).unwrap();
    cfg.harnesses.insert("opencode".into(), profile);
    cfg.defaults.entry("opencode".into()).or_default().model = Some("configured".into());
    cfg
}

#[test]
fn opencode_compaction_keeps_policy_profiles_and_routing_on_the_agent() {
    let cfg = opencode_config();
    assert_eq!(plain_opencode(&cfg, false), Some("/bin/opencode"));
    assert!(plain_opencode(&cfg, true).is_none());
    for overrides in [
        json!({"env": {"OPENCODE_CONFIG": "/private/account"}}),
        json!({"prefer": ["opencode-private"]}),
        json!({"effort": "high"}),
        json!({"permissionMode": "ask"}),
    ] {
        let mut cfg = opencode_config();
        cfg.defaults.insert("opencode".into(), serde_json::from_value(overrides).unwrap());
        assert!(plain_opencode(&cfg, false).is_none());
    }
    for overrides in [
        json!({"argv": ["wrapper", "acp"]}),
        json!({"argv": ["opencode", "acp", "--custom"]}),
        json!({"env": {"OPENCODE_CONFIG": "alt"}}),
        json!({"family": "other"}),
        json!({"kind": "terminal"}),
        json!({"fallback": "other"}),
    ] {
        let mut cfg = opencode_config();
        let mut profile = json!({"argv": ["opencode", "acp"]});
        profile.as_object_mut().unwrap().extend(overrides.as_object().unwrap().clone());
        cfg.harnesses.insert("opencode".into(), serde_json::from_value(profile).unwrap());
        assert!(plain_opencode(&cfg, false).is_none());
    }
}

#[test]
fn opencode_compaction_checks_the_effective_child_environment() {
    let mut env = std::collections::BTreeMap::from([("HOME".to_owned(), "/home/test".to_owned())]);
    let mut settings = crate::agent_env::AgentEnv::default();
    let normal = opencode_dirs(&env, &settings).unwrap();
    assert_eq!(normal["config"], "/home/test/.config/opencode");
    assert_eq!(normal["data"], "/home/test/.local/share/opencode");
    env.insert("XDG_DATA_HOME".into(), "/other".into());
    assert_ne!(opencode_dirs(&env, &settings), Some(normal));
    env.insert("OPENCODE_CONFIG_CONTENT".into(), "machine override".into());
    assert!(opencode_dirs(&env, &settings).is_none());
    env.remove("OPENCODE_CONFIG_CONTENT");
    settings.set.insert("OPENCODE_CONFIG".into(), "custom".into());
    assert!(opencode_dirs(&env, &settings).is_none());
    settings.set.clear();
    settings.exclude.push("XDG_*".into());
    assert!(opencode_dirs(&env, &settings).is_none());
}

#[tokio::test]
async fn opencode_compaction_reads_current_settings_without_walking_chats() {
    let tmp = tempfile::tempdir().unwrap();
    let bin = tmp.path().join("node_modules/opencode-ai/bin/opencode.exe");
    std::fs::create_dir_all(bin.parent().unwrap()).unwrap();
    std::fs::write(&bin, "#!/bin/sh").unwrap();
    assert!(!stock_opencode(bin.to_str().unwrap(), tmp.path()));
    assert!(!stock_opencode("opencode", tmp.path()));
    std::fs::write(&bin, b"\x7fELF").unwrap();
    let wrapper = tmp.path().join("opencode");
    std::fs::write(&wrapper, "#!/bin/sh").unwrap();
    assert!(!stock_opencode(wrapper.to_str().unwrap(), tmp.path()));
    std::fs::remove_file(&wrapper).unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(&bin, &wrapper).unwrap();
    #[cfg(not(unix))]
    let wrapper = bin;
    let mut cfg = opencode_config();
    cfg.harnesses.get_mut("opencode").unwrap().argv[0] = wrapper.display().to_string();
    let hub = Hub::new(cfg, Box::new(crate::store::MemoryStore::default()));
    let dirs = current_opencode_dirs(wrapper.to_str().unwrap());
    let params = json!({"opencodeCompaction": dirs});
    let denied = json!({"opencodeCompaction": false});
    SESSION_WALKS.with(|w| w.set(0));
    assert_eq!(hub.harnesses_reply(&params, true).await.unwrap(), denied);
    assert_eq!(
        hub.harnesses_reply(&json!({"opencodeCompaction": "relative"}), false).await.unwrap(),
        denied
    );
    let expected = dirs.is_some() && crate::lockdown::current().is_none();
    assert_eq!(
        hub.harnesses_reply(&params, false).await.unwrap(),
        json!({"opencodeCompaction": expected})
    );
    hub.config.write().await.harnesses.remove("opencode");
    assert_eq!(hub.harnesses_reply(&params, false).await.unwrap(), denied);
    assert_eq!(SESSION_WALKS.with(std::cell::Cell::get), 0);
    hub.shutdown_all().await;
}

#[test]
fn pi_compaction_requires_the_stock_profile_and_effective_home() {
    let mut cfg = Config::default();
    let profile = serde_json::from_value(json!({"argv": ["/bin/pi-acp"]})).unwrap();
    cfg.harnesses.insert("pi".into(), profile);
    assert_eq!(plain_pi(&cfg, false), Some("/bin/pi-acp"));
    assert!(plain_pi(&cfg, true).is_none());
    cfg.harnesses.get_mut("pi").unwrap().argv.push("--custom".into());
    assert!(plain_pi(&cfg, false).is_none());
    let mut env = std::collections::BTreeMap::from([("HOME".into(), "/home/test".into())]);
    let mut settings = crate::agent_env::AgentEnv::default();
    env.insert("PI_ACP_PI_COMMAND".into(), "work-account".into());
    assert!(pi_dirs(&env, &settings).is_none());
    env.remove("PI_ACP_PI_COMMAND");
    assert_eq!(pi_dirs(&env, &settings).unwrap()["home"], "/home/test");
    env.insert("PI_CODING_AGENT_DIR".into(), "/override".into());
    assert!(pi_dirs(&env, &settings).is_none());
    env.remove("PI_CODING_AGENT_DIR");
    settings.exclude.push("PI_*".into());
    assert!(pi_dirs(&env, &settings).is_none());
}

#[cfg(unix)]
#[tokio::test]
async fn pi_compaction_rechecks_the_daemon_without_sharing_credentials() {
    let tmp = tempfile::tempdir().unwrap();
    let package = tmp.path().join("node_modules/pi-acp");
    std::fs::create_dir_all(package.join("dist")).unwrap();
    let wrapper = tmp.path().join("pi-acp");
    let script = package.join("dist/index.js");
    std::fs::write(&script, "#!/usr/bin/env node").unwrap();
    std::os::unix::fs::symlink(&script, &wrapper).unwrap();
    let exe = wrapper.to_str().unwrap();
    assert!(!stock_pi(exe));
    std::fs::write(
        package.join("package.json"),
        r#"{"name":"pi-acp","bin":{"pi-acp":"dist/index.js"}}"#,
    )
    .unwrap();
    assert!(stock_pi(exe));
    let mut cfg = Config::default();
    cfg.harnesses.insert("pi".into(), serde_json::from_value(json!({"argv": [exe]})).unwrap());
    let hub = Hub::new(cfg, Box::new(crate::store::MemoryStore::default()));
    let dirs = current_pi_dirs(exe);
    let params = json!({"piCompaction": dirs});
    let denied = json!({"piCompaction": false});
    assert_eq!(hub.harnesses_reply(&params, true).await.unwrap(), denied);
    let allowed = dirs.is_some() && crate::lockdown::current().is_none();
    assert_eq!(
        hub.harnesses_reply(&params, false).await.unwrap(),
        json!({"piCompaction": allowed})
    );
    let other = json!({"piCompaction": {"home": "/other"}});
    assert_eq!(hub.harnesses_reply(&other, false).await.unwrap(), denied);
    hub.config.write().await.harnesses.remove("pi");
    assert_eq!(hub.harnesses_reply(&params, false).await.unwrap(), denied);
}

#[cfg(unix)]
#[test]
fn pi_compaction_requires_the_companion_on_the_adapters_path() {
    use std::os::unix::fs::symlink;
    let tmp = tempfile::tempdir().unwrap();
    let package = tmp.path().join("node_modules/@earendil-works/pi-coding-agent");
    std::fs::create_dir_all(package.join("dist/bundle")).unwrap();
    std::fs::write(
        package.join("package.json"),
        r#"{"name":"@earendil-works/pi-coding-agent","bin":{"pi":"dist/bundle/cli.js"}}"#,
    )
    .unwrap();
    let script = package.join("dist/bundle/cli.js");
    std::fs::copy("/usr/bin/false", &script).unwrap();
    symlink(&script, tmp.path().join("pi")).unwrap();
    let stock = tmp.path().display().to_string();
    let custom = tmp.path().join("work");
    std::fs::create_dir(&custom).unwrap();
    std::fs::copy("/usr/bin/false", custom.join("pi")).unwrap();
    assert!(stock_pi_companion(&stock));
    assert!(!stock_pi_companion(&format!("{}:{stock}", custom.display())));
    assert!(!stock_pi_companion(&format!("relative:{stock}")));
}
