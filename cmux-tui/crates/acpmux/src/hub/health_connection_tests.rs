//! GitHub Copilot (OpenCode) and OpenRouter launch on a cmux connection saved in Models when one
//! serves them (`route_switch.rs`; the probe uses it too, `probe_early_options.rs`), so that
//! connection is their sign-in: the health check reads them signed in, where only a key in the
//! environment or OpenCode's own auth store counted, and the picker offered Connect OpenRouter
//! to a person who had connected it (2026-12-14).

use super::*;
use crate::config::StoreMode;

#[cfg(unix)]
#[tokio::test]
async fn a_models_connection_signs_in_openrouter_for_the_health_check() {
    use std::os::unix::fs::PermissionsExt as _;
    let root = tempfile::tempdir().unwrap();
    let opencode = root.path().join("opencode");
    std::fs::write(&opencode, "#!/bin/sh\necho 1.19.6\n").unwrap();
    std::fs::set_permissions(&opencode, std::fs::Permissions::from_mode(0o755)).unwrap();
    let routes = root.path().join("routes");
    std::fs::create_dir_all(&routes).unwrap();
    let secret = root.path().join("or-key");
    std::fs::write(&secret, "sk-or-v1-test").unwrap();
    crate::private_file::owner_only(&secret);
    let toml = format!(
        "kind = \"direct-api-key\"\nprovider = \"openrouter\"\nfamilies = [\"openrouter\"]\nopenai_base_url = \"https://openrouter.ai/api/v1\"\nsecret = \"file:{}\"\n",
        secret.display()
    );
    std::fs::write(routes.join("openrouter-models.toml"), toml).unwrap();

    let env = json!({"HOME": root.path(), "XDG_DATA_HOME": root.path().join("data")});
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {
        "openrouter": {"argv": [opencode, "acp"], "family": "openrouter", "env": env},
    }}))
    .unwrap();
    cfg.profile_sources.cmux_json = Some(root.path().join("cmux.json"));
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, root.path()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.health.attach(crate::harness_health::Settings {
        home: root.path().into(),
        cache: Some(root.path().join("health.json")),
        auto_update: Some(root.path().join("auto-update.json")),
        ..Default::default()
    });
    let rows = hub.health.check(hub.health_subjects().await, false).await;
    let row = rows.iter().find(|row| row.id == "openrouter").expect("an openrouter row");
    assert_eq!(row.auth, crate::harness_health::Auth::SignedIn, "{:?}", row.auth_detail);
}
