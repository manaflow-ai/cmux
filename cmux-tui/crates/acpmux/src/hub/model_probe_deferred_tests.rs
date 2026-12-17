use super::*;

/// A signed-out Grok's probe fails and records no list. Before, only its binary stood in, so a
/// `grok login` (its `auth.json` written) was seen only after Refresh models or the next minute's
/// read ("for grok i have to press refresh model for the models to load", 2026-12-13). The auth
/// files that probe saw stand in too: the next read after the sign-in probes it again, once.
#[tokio::test]
async fn a_signed_out_grok_whose_probe_failed_is_probed_again_after_its_login() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("grok");
    std::fs::write(&bin, b"grok-2.0.15").unwrap();
    let home = dir.path().join("grok-home");
    std::fs::create_dir_all(&home).unwrap();
    let hub = hub_with_harnesses(json!({
        "grok": {"argv": [bin, "agent", "stdio"], "env": {"GROK_HOME": home}},
    }));
    let env =
        std::collections::BTreeMap::from([("GROK_HOME".to_owned(), home.display().to_string())]);
    let signed_out = crate::harness_health::agent_files::auth_fingerprint("grok", &env).unwrap();
    hub.probe_stamps
        .binaries
        .lock()
        .unwrap()
        .insert("grok".into(), crate::live_models::CacheKey::of(&bin).unwrap());
    hub.probe_stamps.auths.lock().unwrap().insert("grok".into(), signed_out);
    assert_eq!(hub.model_lists.acp("grok"), None, "the signed-out probe listed nothing");
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "nothing changed");

    std::fs::write(home.join("auth.json"), br#"{"token":"fixture"}"#).unwrap();
    let changed = hub.changed_acp_fingerprints().await;
    assert_eq!(changed, std::collections::BTreeSet::from(["grok".to_owned()]), "its login");
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "one probe per login");
}

#[cfg(unix)]
#[tokio::test]
async fn gemini_background_probe_with_stale_oauth_never_launches_browser_or_retries() {
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("home");
    std::fs::create_dir_all(home.join(".gemini")).unwrap();
    // Stale cached OAuth file so `setup_owed_refusal` lets the background probe spawn `gemini`.
    std::fs::write(home.join(".gemini/oauth_creds.json"), r#"{"refresh_token":"stale"}"#).unwrap();

    let browser_opened = dir.path().join("browser-opened");
    let spawns = dir.path().join("spawns");
    let fake_gemini = dir.path().join("gemini");
    let script = format!(
        r#"#!/bin/sh
echo "spawned" >> "{spawns}"
if [ "${{NO_BROWSER:-}}" != "true" ] || [ "${{NO_OPEN_BROWSER:-}}" != "1" ]; then
    echo "unsolicited-oauth" > "{browser_opened}"
    exit 1
fi
while IFS= read -r line; do
    case "$line" in
        *'"initialize"'*)
            id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
            printf '{{"jsonrpc":"2.0","id":%s,"result":{{"protocolVersion":1}}}}\n' "$id"
            ;;
        *'"session/new"'*)
            id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
            printf '{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32000,"message":"Manual authorization is required but the current session is non-interactive. Please run the Gemini CLI in an interactive terminal to log in, provide a GEMINI_API_KEY, or ensure Application Default Credentials are configured."}}}}\n' "$id"
            exit 0
            ;;
    esac
done
"#,
        spawns = spawns.display(),
        browser_opened = browser_opened.display(),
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
    let only = std::collections::BTreeSet::from(["gemini".to_owned()]);
    hub.probe_models_with(true, true, Some(only)).await;

    assert!(
        !browser_opened.exists(),
        "background gemini model probe must set NO_BROWSER=true and never launch a browser"
    );
    let spawn_count = std::fs::read_to_string(&spawns).unwrap_or_default().lines().count();
    assert_eq!(spawn_count, 1, "stale-auth gemini probe should run once without retrying");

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
}
