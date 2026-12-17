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
async fn only_local_cmux_router_profiles_require_an_inference_mode_in_the_picker() {
    use cmux_cloud_client::backend::Backend;

    let mut cfg = Config::default();
    crate::config::add_cmux_models(
        &mut cfg.harnesses,
        Some("/bin/claude".into()),
        "/App/bin/cmux",
        Some(Backend::Production.platform().to_owned()),
    );
    let builtin = cfg.harnesses.get("cmux").unwrap().clone();
    for name in ["cmux-models", "cloud-v2", "custom"] {
        cfg.harnesses.insert(name.into(), builtin.clone());
    }
    let hub = Hub::new(cfg, Box::new(crate::store::MemoryStore::default()));
    let view = hub.harnesses_view().await;
    for name in ["cmux", "cmux-models"] {
        assert_eq!(view["harnesses"][name]["requiresInferenceMode"], true);
    }
    for name in ["cloud-v2", "custom"] {
        assert!(view["harnesses"][name].get("requiresInferenceMode").is_none());
    }

    // Same name, model ids and Particle branding, but a custom server.
    let mut custom = builtin;
    custom.env.insert("ANTHROPIC_BASE_URL".into(), "https://example.org/v1/inference".into());
    for name in ["cmux", "cmux-models"] {
        hub.config.write().await.harnesses.insert(name.into(), custom.clone());
    }
    let view = hub.harnesses_view().await;
    assert_eq!(view["harnesses"]["cmux"]["particle"], true);
    for name in ["cmux", "cmux-models"] {
        assert_eq!(view["harnesses"][name]["requiresInferenceMode"], false);
    }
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
