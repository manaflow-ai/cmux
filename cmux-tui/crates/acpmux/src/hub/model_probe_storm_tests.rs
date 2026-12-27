//! Regression tests for model probe storm suppression and interactive OAuth stdout fast-fail.

use super::*;
use std::collections::BTreeSet;
use std::time::{Duration, Instant};

#[cfg(unix)]
#[tokio::test]
async fn gemini_interactive_oauth_prompt_on_stdout_fails_fast_without_hanging_or_retrying() {
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("home");
    std::fs::create_dir_all(home.join(".gemini")).unwrap();
    // Stale cached OAuth file so `setup_owed_refusal` lets the probe spawn `gemini`.
    std::fs::write(home.join(".gemini/oauth_creds.json"), r#"{"refresh_token":"stale"}"#).unwrap();

    let spawns = dir.path().join("spawns");
    let fake_gemini = dir.path().join("gemini");
    // Mirrors live daemon.log: Gemini prints ANSI + interactive OAuth prompt and blocks
    // forever reading an authorization code from stdin.
    let script = format!(
        r#"#!/bin/sh
echo "spawned" >> "{spawns}"
printf '\033[?1049h\033[2J\033[HPlease visit the following URL to authorize the application:\n'
printf 'https://accounts.google.com/o/oauth2/v2/auth?client_id=test\n'
printf '\033[1G\033[0JEnter the authorization code: '
sleep 30
"#,
        spawns = spawns.display(),
    );
    std::fs::write(&fake_gemini, script).unwrap();
    std::fs::set_permissions(&fake_gemini, std::fs::Permissions::from_mode(0o755)).unwrap();

    let hub = hub_with_harnesses(json!({
        "gemini": {
            "argv": [fake_gemini, "--experimental-acp"],
            "family": "gemini",
            "env": {"HOME": home, "GEMINI_CLI_HOME": home}
        }
    }));

    let started = Instant::now();
    let only = BTreeSet::from(["gemini".to_owned()]);
    hub.probe_models_with(true, true, Some(only)).await;
    let elapsed = started.elapsed();

    assert!(
        elapsed < Duration::from_secs(5),
        "interactive OAuth stdout prompt must fail fast instead of hanging until timeout (took {elapsed:?})"
    );
    let spawn_count = std::fs::read_to_string(&spawns).unwrap_or_default().lines().count();
    assert_eq!(spawn_count, 1, "interactive OAuth failure must not trigger transient retries");

    let catalog = hub.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|h| h["harness"] == "gemini")
        .cloned()
        .expect("gemini row in models catalog");
    let err = row["probeError"].as_str().unwrap_or("");
    assert!(err.contains("Gemini CLI is not signed in"), "{row}");
    assert_eq!(row["probeSignIn"].as_bool(), Some(true), "{row}");
    assert_ne!(row["probeStatus"].as_str(), Some("checking"), "{row}");

    // Standing sign-in refusal must not be re-probed after 60 s or 5 m; only at 15 m+.
    let now = Instant::now();
    assert!(hub.stale_acp_probes(now + Duration::from_secs(60)).await.is_empty());
    assert!(hub.stale_acp_probes(now + Duration::from_secs(5 * 60)).await.is_empty());
    let standing = super::super::super::probe_retry::STANDING_REPROBE_BACKOFF[0];
    assert_eq!(
        hub.stale_acp_probes(now + standing + Duration::from_secs(1)).await,
        BTreeSet::from(["gemini".to_owned()])
    );
}

#[tokio::test]
async fn stale_acp_probes_skips_harnesses_with_an_active_probe() {
    let hub = hub_with_harnesses(json!({
        "acme": {"argv": ["true"]}
    }));
    let t0 = Instant::now();
    hub.acp_ages.lock().unwrap().started("acme", t0);
    let _run = hub
        .probe_started(
            "acme",
            super::super::super::probe_retry::ProbeKind::Acp,
            super::super::super::probe_retry::ProbeOrigin::Fresh,
        )
        .await;
    let later = t0 + super::super::super::live_ages::LIVE_MAX_AGE + Duration::from_secs(60);
    let due = hub.stale_acp_probes(later).await;
    assert!(due.is_empty(), "in-flight probe must not be reclaimed as stale: {due:?}");
}

#[cfg(unix)]
#[tokio::test]
async fn missing_executable_appearing_later_triggers_changed_acp_fingerprints() {
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("custom-cli");
    let hub = hub_with_harnesses(json!({
        "custom-cli": {"argv": [&bin]}
    }));
    let (_, generation) = hub.probe_state().started_with_generation(
        "custom-cli",
        super::super::super::probe_retry::ProbeKind::Acp,
        super::super::super::probe_retry::ProbeOrigin::Fresh,
    );
    hub.probe_state().failed_for_generation(
        "custom-cli",
        super::super::super::probe_retry::ProbeKind::Acp,
        generation,
        "custom-cli is not installed or not on the daemon's PATH",
    );
    hub.probe_state().ended("custom-cli", super::super::super::probe_retry::ProbeKind::Acp);

    assert!(hub.changed_acp_fingerprints().await.is_empty(), "still missing");

    std::fs::write(&bin, "#!/bin/sh\nexit 0\n").unwrap();
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert_eq!(
        hub.changed_acp_fingerprints().await,
        BTreeSet::from(["custom-cli".to_owned()]),
        "installing a previously missing binary must trigger immediate re-probe"
    );
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "claimed once per install");
}
