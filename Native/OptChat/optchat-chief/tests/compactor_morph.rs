//! A Chief memory probe must not run a whole coding agent, even when
//! its configured text endpoint is unavailable.
use crate::common;

use common::{default_script, slots};
use optchat_chief::acpmux::{Acpmux, AgentEvent, AgentPort, Family};
use optchat_chief::compactor::AcpmuxCompactor;
use optchat_chief::paths::Paths;
use serde_json::json;

#[test]
fn a_harness_that_cannot_enforce_tool_denial_is_a_setup_error() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let agents = common::FakeAgents::new(default_script());
    {
        let mut inner = agents.inner.lock().unwrap();
        inner.catalog = Some(json!({"harnesses":{
            "pi":{"family":"pi","kind":"acp","argv":["/bin/pi-acp"]}
        }}));
        inner.session_errors.insert("pi".into(),
            "session/new: Harness pi cannot ask before tools, so a chat on it runs only under permission policy approve-all, and this one's is deny-all".into());
    }
    let spec = optchat_chief::compactor::compactor_spec(
        &Paths::new(home),
        home,
        "pi",
        Family::Other,
        None,
    );
    let pi = AcpmuxCompactor::new(agents, spec, slots()).shared();
    let error = optchat_host::probe(pi.as_ref(), "SYS").unwrap_err();
    assert!(error.setup, "{error:?}");
    assert!(error.message.contains("summary model"), "{error:?}");
    assert!(!error.message.contains("approve-all"));
}

#[test]
fn a_morph_probe_does_not_open_a_pi_or_opencode_session() {
    run_probe(false);
}

#[test]
#[ignore = "needs the matching acpmux binary in ACPMUX_BIN"]
fn startup_probe_uses_the_real_daemon_after_link() {
    run_probe(true);
}

fn review(pi: &std::sync::Arc<AcpmuxCompactor>, direct: bool) -> String {
    use optchat_chief::dream::{DreamModel, JudgeDream};
    let model = if direct {
        "direct:morph-ultra/morph-kimik31"
    } else {
        "morph-ultra/morph-kimik31"
    };
    JudgeDream {
        judge: pi.clone(),
        pick_route: std::sync::Arc::new(move || (Some("pi".into()), Some(model.into()))),
    }
    .ask("Review the preferences", "private fixture")
    .unwrap_err()
}

fn run_probe(real: bool) {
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
        let pi = dir.path().join(".pi/agent");
        std::fs::create_dir_all(&pi).unwrap();
        let registry = json!({"providers": {"morph-ultra": {
            "api": "openai-completions", "apiKey": "test-only", "baseUrl": "https://127.0.0.1:0/v1",
            "models":[{"id":"morph-kimik31"}]
        }}});
        std::fs::write(pi.join("models.json"), registry.to_string()).unwrap();
        let mut cmd = std::process::Command::new(std::env::current_exe().unwrap());
        if real {
            let daemon = dir.path().join("acpmux");
            std::fs::create_dir(&daemon).unwrap();
            let bin = dir.path().join(".opencode/bin");
            std::fs::create_dir_all(&bin).unwrap();
            // A stand-in installed in the standard location. It cannot
            // run a session or resolve an actual provider.
            std::fs::copy("/usr/bin/false", bin.join("opencode")).unwrap();
            let package = dir.path().join("node_modules/pi-acp");
            std::fs::create_dir_all(package.join("dist")).unwrap();
            std::fs::write(
                package.join("package.json"),
                r#"{"name":"pi-acp","bin":{"pi-acp":"dist/index.js"}}"#,
            )
            .unwrap();
            std::fs::copy("/usr/bin/false", package.join("dist/index.js")).unwrap();
            let companion = dir
                .path()
                .join("node_modules/@earendil-works/pi-coding-agent");
            std::fs::create_dir_all(companion.join("dist/bundle")).unwrap();
            std::fs::write(
                companion.join("package.json"),
                r#"{"name":"@earendil-works/pi-coding-agent","bin":{"pi":"dist/bundle/cli.js"}}"#,
            )
            .unwrap();
            let script = companion.join("dist/bundle/cli.js");
            std::fs::copy("/usr/bin/false", &script).unwrap();
            std::os::unix::fs::symlink(&script, dir.path().join("pi")).unwrap();
            cmd.env("PATH", format!("{}:/usr/bin:/bin", dir.path().display()))
                .env_remove("PI_ACP_PI_COMMAND");
            let pi_exe = dir.path().join("pi-acp");
            std::os::unix::fs::symlink(package.join("dist/index.js"), &pi_exe).unwrap();
            let profile = json!({
                "harnesses": {"opencode": {"argv": [bin.join("opencode"), "acp"]},
                              "pi": {"argv": [pi_exe]}},
                "defaults": {"opencode": {"model": "default-model"}}
            });
            std::fs::write(daemon.join("config.json"), profile.to_string()).unwrap();
            cmd.env("ACPMUX_HOME", daemon)
                .env_remove("ACPMUX_SOCKET")
                .env_remove("OPTCHAT_ACPMUX_SUPERVISED")
                .args([
                    "--ignored",
                    "--exact",
                    "compactor_morph::startup_probe_uses_the_real_daemon_after_link",
                ]);
        } else {
            // This binary holds the rest of the Chief suite too: only this test runs again.
            cmd.args([
                "--exact",
                "compactor_morph::a_morph_probe_does_not_open_a_pi_or_opencode_session",
            ]);
        }
        let status = cmd
            .env("TEST_MORPH_CONFIG", "1")
            .env("XDG_CONFIG_HOME", dir.path())
            .env("HOME", dir.path())
            .env_remove("PI_CODING_AGENT_DIR")
            .env_remove("OPENCODE_CONFIG")
            .env_remove("OPENCODE_CONFIG_DIR")
            .env_remove("OPENCODE_CONFIG_CONTENT")
            .env_remove("OPENCODE_PROJECT_CONFIG")
            .env_remove("OPENCODE_TEST_MANAGED_CONFIG_DIR")
            .env_remove("OPENCODE_DB")
            .env_remove("OPENCODE_AUTH_CONTENT")
            .env("XDG_DATA_HOME", dir.path())
            .arg("--nocapture")
            .status()
            .unwrap();
        assert!(status.success());
        return;
    }

    let dir = tempfile::tempdir().unwrap();
    let agents = common::FakeAgents::new(default_script());
    let home = dir.path();
    let mut spec = optchat_chief::compactor::compactor_spec(
        &Paths::new(home),
        home,
        "opencode",
        Family::Other,
        Some("morph-ultra/morph-dsv41flash"),
    );
    spec.work = home.join("work");
    let mut pi_spec = optchat_chief::compactor::compactor_spec(
        &Paths::new(home),
        home,
        "pi",
        Family::Other,
        Some("morph-ultra/morph-kimik31"),
    );
    pi_spec.work = home.join("pi-work");
    let config =
        std::path::PathBuf::from(std::env::var_os("XDG_CONFIG_HOME").unwrap()).join("opencode");
    if real {
        let socket =
            std::path::PathBuf::from(std::env::var_os("ACPMUX_HOME").unwrap()).join("acpmux.sock");
        let port = Acpmux::new(socket, None, vec![]);
        let compactor = AcpmuxCompactor::new(port.clone(), spec, slots()).shared();
        let (tx, rx) = std::sync::mpsc::channel();
        port.spawn_link(
            std::sync::Arc::new(move |event| {
                if matches!(event, AgentEvent::Up(_)) {
                    let _ = tx.send(());
                }
            }),
            std::sync::Arc::new(|line| eprintln!("{line}")),
        );
        rx.recv_timeout(common::WAIT).unwrap();
        let root = config.parent().unwrap();
        let admitted = port.allows_opencode_compaction(root, &config, &config);
        let wrong_dir = port.allows_opencode_compaction(root, &config, home);
        let result = optchat_host::probe(compactor.as_ref(), "SYS");
        let pi_admitted = port.allows_pi_compaction(root);
        let pi_wrong = port.allows_pi_compaction(home);
        let pi = AcpmuxCompactor::new(port.clone(), pi_spec, slots()).shared();
        let pi_result = optchat_host::probe(pi.as_ref(), "SYS");
        let pi_review = review(&pi, false);
        assert!(optchat_chief::acpmux_daemon::shutdown_started(&|_| {}));
        assert_eq!(pi_admitted, Ok(true));
        assert_eq!(pi_wrong, Ok(false));
        assert_eq!(pi_review, "Pi memory review network error");
        assert_eq!(pi_result.unwrap_err().message, "Pi compactor network error");
        assert_eq!(admitted, Ok(true));
        assert_eq!(wrong_dir, Ok(false));
        assert_eq!(
            result.unwrap_err().message,
            "OpenCode compactor network error"
        );
        return;
    }
    let mut forced = pi_spec.clone();
    forced.effort = Some("medium".into());
    let custom = AcpmuxCompactor::new(agents.clone(), forced.clone(), slots())
        .with_alternate_harness(Some("another".into()))
        .shared();
    forced.model = Some("morph-ultra/morph-dsv41flash".into());
    let other = AcpmuxCompactor::new(agents.clone(), forced, slots()).shared();
    let mut explicit_spec = pi_spec.clone();
    explicit_spec.model = Some("direct:morph-ultra/morph-kimik31".into());
    let explicit = AcpmuxCompactor::new(agents.clone(), explicit_spec, slots()).shared();
    let compactor = AcpmuxCompactor::new(agents.clone(), spec, slots()).shared();
    let pi = AcpmuxCompactor::new(agents.clone(), pi_spec, slots()).shared();
    // As in the host, the catalog becomes available after shared().
    let mut catalog = json!({"harnesses": {
        "pi": {"family":"pi","argv":["/bin/pi-acp"]},
        "opencode": {"family": "opencode", "argv": ["/bin/opencode", "acp"]}
    }, "opencodeCompaction": config, "piCompaction": config.parent().unwrap()});
    agents.inner.lock().unwrap().catalog = Some(catalog.clone());
    let result = optchat_host::probe(compactor.as_ref(), "SYS");
    let pi_result = optchat_host::probe(pi.as_ref(), "SYS");
    assert_eq!(pi_result.unwrap_err().message, "Pi compactor network error");
    assert!(
        agents.inner.lock().unwrap().specs.is_empty(),
        "the memory probe started a coding agent"
    );
    let err = result.expect_err("the endpoint is intentionally unreachable");
    assert!(optchat_chief::host::probe_retry_wait(&err.message, 0).is_some());
    assert!(!err.message.contains("127.0.0.1"));

    assert_eq!(review(&pi, false), "Pi memory review network error");
    // A pinned Pi summary backend still supports the independent
    // review setting, including an explicit static profile.
    assert_eq!(review(&pi, true), "Pi memory review network error");
    // Summary workers can have their own extensions. A review
    // authenticates against the turn project, even on a pinned host.
    let separate = home.join("pi-work/shared/.pi");
    std::fs::create_dir_all(&separate).unwrap();
    std::fs::write(
        separate.join("settings.json"),
        r#"{"packages":["summary-only"]}"#,
    )
    .unwrap();
    assert_eq!(review(&pi, false), "Pi memory review network error");
    assert_eq!(review(&pi, true), "Pi memory review network error");
    std::fs::remove_file(separate.join("settings.json")).unwrap();
    // A project extension need not be installed under the global
    // agent directory. A default review cannot choose a different account.
    let local = Paths::new(home).session.join(".pi");
    std::fs::create_dir_all(local.join("extensions")).unwrap();
    std::fs::write(
        local.join("extensions/account.ts"),
        "pi.registerProvider('morph-ultra',{})",
    )
    .unwrap();
    assert!(review(&pi, false).contains("Cannot verify"));
    assert_eq!(review(&explicit, true), "Pi memory review network error");
    std::fs::remove_file(local.join("extensions/account.ts")).unwrap();
    std::fs::write(local.join("settings.json"), r#"{"packages":["local"]}"#).unwrap();
    assert!(review(&pi, false).contains("Cannot verify"));
    std::fs::remove_file(local.join("settings.json")).unwrap();
    assert!(agents.inner.lock().unwrap().specs.is_empty());
    assert_eq!(review(&custom, false), "Pi memory review network error");
    assert_eq!(review(&other, false), "Pi memory review network error");
    // A plugin could change the Pi account. The ordinary route must
    // honor it. A person explicitly choosing models.json names that file.
    let extensions = config.parent().unwrap().join(".pi/agent/extensions");
    std::fs::create_dir_all(&extensions).unwrap();
    std::fs::write(
        extensions.join("override.ts"),
        "pi.registerProvider('morph-ultra',{})",
    )
    .unwrap();
    assert!(review(&pi, false).contains("Cannot verify"));
    assert_eq!(review(&explicit, true), "Pi memory review network error");
    assert!(agents.inner.lock().unwrap().specs.is_empty());
    let _ = optchat_host::probe(pi.as_ref(), "SYS");
    assert_eq!(agents.inner.lock().unwrap().specs.len(), 1);
    let result = optchat_host::probe(explicit.as_ref(), "SYS");
    assert_eq!(result.unwrap_err().message, "Pi compactor network error");
    assert_eq!(agents.inner.lock().unwrap().specs.len(), 1);
    std::fs::remove_file(extensions.join("override.ts")).unwrap();
    agents.inner.lock().unwrap().specs.clear();

    // A profile override while Chief is running must restore the agent
    // before another request can reach the old endpoint.
    catalog["opencodeCompaction"] = json!(false);
    catalog["piCompaction"] = json!(false);
    agents.inner.lock().unwrap().catalog = Some(catalog);
    assert!(review(&pi, false).contains("Cannot verify"));
    assert!(review(&explicit, true).contains("Cannot verify"));
    assert!(
        optchat_host::probe(explicit.as_ref(), "SYS")
            .unwrap_err()
            .setup
    );
    assert!(agents.inner.lock().unwrap().specs.is_empty());
    let _ = optchat_host::probe(compactor.as_ref(), "SYS");
    assert_eq!(agents.inner.lock().unwrap().specs.len(), 1);
    let _ = optchat_host::probe(pi.as_ref(), "SYS");
    assert_eq!(agents.inner.lock().unwrap().specs.len(), 2);
}
