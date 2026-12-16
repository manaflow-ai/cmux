use super::*;
use crate::hub::probe_retry::{ProbeKind, ProbeOrigin};
use serde_json::json;
use std::sync::Arc;

const OMP_REFUSAL: &str = "omp: Authentication required: oh-my-pi has no model provider signed \
                           in. Run `omp login`.";

fn hub_with(harnesses: serde_json::Value) -> Arc<Hub> {
    let mut cfg: crate::config::Config =
        serde_json::from_value(json!({"harnesses": harnesses})).unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

async fn agents(hub: &Hub) -> Vec<(String, HarnessProfile)> {
    hub.config.read().await.harnesses.iter().map(|(n, p)| (n.clone(), p.clone())).collect()
}

async fn run(hub: &Arc<Hub>, wait: bool, all: bool) -> Vec<String> {
    let agents = agents(hub).await;
    hub.probes_to_run(agents, None, wait, all).await.into_iter().map(|(name, _)| name).collect()
}

/// A probe of `name` that was refused with `reason`, as a sweep's task records it.
async fn refused(hub: &Arc<Hub>, name: &str, reason: &str) {
    let run = hub.probe_started(name, ProbeKind::Acp, ProbeOrigin::Fresh).await;
    hub.probe_failed(name, reason.to_owned(), ProbeKind::Acp, run.generation()).await;
}

/// oh-my-pi with no provider, and the legacy Gemini CLI, answered every daemon start the same way,
/// each in the one background slot ahead of the lists the person waited on. A start now skips a
/// harness refused for a sign-in while its profile, binary and sign-in file are unchanged (and
/// serves the refusal), and never probes `gemini` in the background. A sign-in probes it again,
/// at the next start or at once in a running daemon; so do a person's probe and a targeted one.
#[tokio::test]
async fn a_sign_in_refusal_is_not_probed_again_at_start_until_its_sign_in_changes() {
    let home = tempfile::tempdir().unwrap();
    let cache = home.path().join("acp-models");
    let bin = home.path().join("omp");
    std::fs::write(&bin, b"omp-19.6.0").unwrap();
    let agent = home.path().join(".omp/agent");
    std::fs::create_dir_all(&agent).unwrap();
    std::fs::write(agent.join("agent.db"), b"no provider yet").unwrap();
    let new_hub = || {
        hub_with(json!({
            "acme": {"argv": [home.path().join("acme"), "acp"]},
            "gemini": {"argv": [home.path().join("gemini"), "--acp"]},
            "omp": {"argv": [&bin, "acp"], "family": "omp", "env": {"HOME": home.path()}},
        }))
    };

    let first = new_hub();
    first.load_acp_cache_from(cache.clone()).await;
    assert_eq!(run(&first, false, true).await, ["acme", "omp"], "gemini is never probed");
    refused(&first, "omp", OMP_REFUSAL).await;
    assert!(cache.join("omp.signedout").is_file());
    // The kept lists never read it as a list.
    assert!(crate::live_models::AcpCache::new(cache.clone()).load_all().is_empty());

    let next = new_hub();
    next.load_acp_cache_from(cache.clone()).await;
    assert_eq!(run(&next, false, true).await, ["acme"], "nothing changed: omp is skipped");
    let (reason, settled, checking) = next.probe_view("omp");
    assert_eq!(reason.as_deref(), Some(OMP_REFUSAL), "the picker offers its sign-in");
    assert!(settled && !checking);
    // Refresh models (a person waits) and a targeted probe run as before.
    assert_eq!(run(&next, true, true).await, ["acme", "gemini", "omp"]);
    assert_eq!(run(&next, false, false).await, ["acme", "omp"]);

    // `omp login` in a running daemon: the existing fingerprint check sees it at once.
    std::fs::write(agent.join("agent.db"), b"anthropic signed in").unwrap();
    assert_eq!(
        next.changed_acp_fingerprints().await,
        std::collections::BTreeSet::from(["omp".to_owned()])
    );
    // And at the next start.
    let signed_in = new_hub();
    signed_in.load_acp_cache_from(cache.clone()).await;
    assert_eq!(run(&signed_in, false, true).await, ["acme", "omp"]);

    // Its answer forgets the refusal, on disk too.
    signed_in.probe_answered("omp", Some(ProbeKind::Acp));
    assert!(!cache.join("omp.signedout").exists());
    assert!(signed_in.signed_out_harnesses().is_empty());
}

/// An updated binary probes again too, and a refusal that names no sign-in (a timeout) keeps
/// nothing.
#[tokio::test]
async fn an_update_or_a_transient_failure_is_probed_at_start() {
    let home = tempfile::tempdir().unwrap();
    let cache = home.path().join("acp-models");
    let bin = home.path().join("omp");
    std::fs::write(&bin, b"omp-19.6.0").unwrap();
    std::fs::create_dir_all(home.path().join(".omp/agent")).unwrap();
    std::fs::write(home.path().join(".omp/agent/agent.db"), b"no provider").unwrap();
    let new_hub = || {
        hub_with(json!({
            "omp": {"argv": [&bin, "acp"], "family": "omp", "env": {"HOME": home.path()}},
        }))
    };
    let first = new_hub();
    first.load_acp_cache_from(cache.clone()).await;
    first.note_probe_signed_out("omp", "the model probe timed out after 60 s").await;
    assert!(first.signed_out_harnesses().is_empty());
    first.note_probe_signed_out("omp", OMP_REFUSAL).await;
    assert!(cache.join("omp.signedout").is_file());

    std::fs::write(&bin, b"omp-19.7.0, a new build").unwrap();
    let updated = new_hub();
    updated.load_acp_cache_from(cache).await;
    assert_eq!(run(&updated, false, true).await, ["omp"]);
}

/// A harness with no sign-in file to watch (its login lives elsewhere) is never skipped: nothing
/// would notice its sign-in.
#[tokio::test]
async fn a_refusal_with_no_sign_in_file_to_watch_is_probed_at_start() {
    let home = tempfile::tempdir().unwrap();
    let cache = home.path().join("acp-models");
    let bin = home.path().join("unii");
    std::fs::write(&bin, b"unii").unwrap();
    let new_hub = || {
        hub_with(json!({
            "unii": {"argv": [&bin, "acp"], "family": "unii", "env": {"HOME": home.path()}},
        }))
    };
    let first = new_hub();
    first.load_acp_cache_from(cache.clone()).await;
    first
        .note_probe_signed_out("unii", "Authentication required: this computer is not signed in")
        .await;
    let next = new_hub();
    next.load_acp_cache_from(cache).await;
    assert_eq!(run(&next, false, true).await, ["unii"]);
}
