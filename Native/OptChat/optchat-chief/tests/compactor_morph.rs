//! A Chief memory probe must not run a whole coding agent, even when
//! its configured text endpoint is unavailable.
mod common;

use common::{FakeAgents, default_script, slots};
use optchat_chief::acpmux::Family;
use optchat_chief::compactor::{AcpmuxCompactor, compactor_spec};
use optchat_chief::paths::Paths;
use serde_json::json;

#[test]
fn a_morph_probe_does_not_open_an_opencode_session() {
    // Run with an isolated user config without mutating the test process's
    // environment or reaching an external provider.
    if std::env::var_os("TEST_MORPH_CONFIG").is_none() {
        let dir = tempfile::tempdir().unwrap();
        let config = dir.path().join("opencode");
        std::fs::create_dir(&config).unwrap();
        let provider = json!({"provider": {"morph-ultra": {
            "npm": "@ai-sdk/openai-compatible",
            "options": {"baseURL": "https://127.0.0.1:0/v1", "apiKey": "test-only"},
            "models": {"morph-dsv41flash": {"name": "Flash"}}
        }}});
        std::fs::write(config.join("opencode.json"), provider.to_string()).unwrap();
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .env("TEST_MORPH_CONFIG", "1")
            .env("XDG_CONFIG_HOME", dir.path())
            .env("HOME", dir.path())
            .env_remove("OPENCODE_CONFIG")
            .env_remove("OPENCODE_CONFIG_DIR")
            .env_remove("OPENCODE_CONFIG_CONTENT")
            .arg("--nocapture")
            .status()
            .unwrap();
        assert!(status.success());
        return;
    }

    let dir = tempfile::tempdir().unwrap();
    let agents = FakeAgents::new(default_script());
    agents.inner.lock().unwrap().catalog = Some(json!({"harnesses": {
        "opencode": {"family": "opencode", "argv": ["/bin/opencode", "acp"]}
    }}));
    let home = dir.path();
    let mut spec = compactor_spec(
        &Paths::new(home),
        home,
        "opencode",
        Family::Other,
        Some("morph-ultra/morph-dsv41flash"),
    );
    spec.work = home.join("work");
    let compactor = AcpmuxCompactor::new(agents.clone(), spec, slots()).shared();
    let result = optchat_host::probe(compactor.as_ref(), "SYS");
    assert!(
        agents.inner.lock().unwrap().specs.is_empty(),
        "the memory probe started a coding agent"
    );
    assert!(result.is_err(), "the endpoint is intentionally unreachable");
}
